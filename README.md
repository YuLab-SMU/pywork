# pywork

Run Python-only single-cell, spatial-transcriptomics and deep-learning
analyses from R - **without leaving R and without learning Python**.

Python is an implementation detail. Users call R functions; adapters
exchange files under a shared manifest contract that validates IDs, declared
dims, units and provenance before results are written back to R objects.

## What it is not

- **Not a reticulate/basilisk replacement** for interactive small tasks -
  those still fit in-process Python. pywork targets *heavy, long-running*
  methods (scVI training, cell2location, CellPhoneDB, scGPT-class models).
- **Not a Python object bridge.** No `r_to_py`/`py_to_r`. Large data moves
  as files (h5ad/csv/parquet); small parameters as CLI args/JSON.
- **Not a job scheduler.** One job = one local Python process (processx).
  Cluster submission is a planned backend, not a commitment.
- **Not zero-Python development.** Writing a new *adapter* still requires
  Python. pywork lowers the barrier for *users* and the correctness
  barrier for everyone.

## Architecture

pywork is the **protocol + runtime**; method adapters live in the package
that owns the method (the sclet package ships adapters for scVI,
cell2location, CellPhoneDB, pySCENIC, CellOracle, CellRank and RegVelo):

```
user calls R API (e.g. sclet::RunIntegration(method = "scVI"))
  -> adapter in the method package writes inputs/ (mtx/parquet/csv + IDs)
  -> pywork_run_contract() writes contract.json and starts pywork.runner
  -> pywork.runner calls the adapter's run(job), writes artifacts/ +
     manifest.json as the delivery report
  -> pywork_collect(): contract + manifest validation -> R object
```

Two contract styles share the same runtime and lifecycle:
- **v2 (recommended, `contract_version = 2`)**: one R-written `contract.json`
  holds all expectations; a generic `pywork.runner` calls the adapter's
  `run(job)` and emits `manifest.json` as the delivery report. Adapters need
  no argparse, no manifest writing and no `.ids` sidecars. See
  `docs/adapters.md` §0 and `inst/examples/`.
- **v1 (classic, still fully supported)**: `pywork_schema()` + per-adapter
  manifest via `pywork.cli`/`pywork.manifest` helpers and `.ids` sidecars.

The validator rejects duplicate/unknown/missing IDs, unit and
coordinate-system mismatches, missing artifacts, declared dims violations,
input SHA-256 mismatches and exit-0-without-manifest lies.

## Quick start

Run a Python-only method through an adapter package (sclet):

```r
library(sclet)

# sce has a counts assay and a batch column in colData
sce <- RunIntegration(sce, method = "scVI", batch = "batch",
                      device = "cpu", epochs = 200, seed = 1)
reducedDim(sce, "scVI")   # cells x latent, IDs validated on write-back

# spatial deconvolution and cell-cell communication use the same engine
sce <- RunSpatialDeconvolution(sce, sce_ref = ref,
                               ref_group_key = "cell_type")
sce <- RunCellPhoneDB(sce, group = "cell_type")
```

Authoring a new adapter (a method package): see
[docs/adapters.md](docs/adapters.md) for the full protocol - job directory
layout, `manifest.json` spec, `.ids` contract, schema declaration and the
python helpers (`pywork_cli` / `pywork.manifest`) that remove the
boilerplate. A minimal adapter is one R function + one python script under
`inst/adapters/` in the method package.

Lower-level job API (for scripts that need job handles):

```r
library(pywork)

jobdir <- pywork_jobdir("myjob")            # unique dir under the job root
# ... write inputs into jobdir/inputs ...
script <- system.file("adapters", "my_job.py", package = "mypkg")
res <- pywork_run(script, args = c("--data", "inputs/data.h5ad", ...),
                  env = python_path, jobdir = jobdir,
                  schema = my_schema, input_ids = cell_ids)

# or drive the job by hand
job <- pywork_submit(script, args = ..., env = python_path,
                     jobdir = jobdir)
pywork_status(job); pywork_logs(job); pywork_wait(job)
res <- pywork_collect(job, schema = my_schema)
```

## Quarto vignettes

- `vignette("pywork")` — running Python methods from R: the v2 contract,
  reading artifacts, the job lifecycle, environments and backends.
- `vignette("adapter-authoring")` — writing a v2 adapter: contract
  fields, output ID modes, column-oriented matrices, JSON outputs,
  checkpoint resume and environment gates.

## Jobs survive the R session

`pywork_submit()` defaults to `detach = TRUE`: the Python process is
launched with `cleanup = FALSE`, so closing R, restarting RStudio, or
even `kill -9` on R leaves the job running. Reconnect from any later
session:

```r
ref <- pywork_attach("20261226-174938-lhdm")   # job id, dir, or job.json
pywork_status(ref)      # reconciles via pid liveness + manifest
pywork_wait(ref); pywork_collect(ref)
pywork_cancel(ref)      # signals the pid directly (INT -> KILL)
```

Job ids are the job directory name under `pywork_job_root()`
(`pywork_jobdir()` makes them unique). Reconciled statuses are flagged
`reconciled = TRUE` in `job.json`: a dead process is "succeeded" when a
manifest exists and the recorded exit code (`logs/exit_code`, written by
the job launcher) is 0 or absent, "failed" otherwise.

## Job management

```r
pywork_jobs()                      # data.frame of jobs under the root
pywork_job_delete("20261226-174938-lhdm")   # only accepts job dirs
```

## Platform support

Linux, macOS and Windows. Process liveness and signalling go through the
`ps` package, and both venv layouts are recognised (`bin/python3` on
POSIX, `Scripts/python.exe` on Windows). On Windows cancelling a job is a
hard terminate - Windows has no SIGINT delivery to another process - so
the graceful KeyboardInterrupt path is POSIX-only.

## Format-neutral IO helper

`pywork_write_mtx(mat, path, features, barcodes)` writes a standard mtx
directory (features x barcodes) read natively by scipy, CellPhoneDB, 10x
tools and similar methods — no h5ad / anndata version coupling between R
and the job's Python environment.

## Multi-stage methods

v2 contracts support `ids = "input_cols"` (feature x input-ID matrices),
multi-path inputs (`pywork_input(c(...))`), and `resume_from` for
checkpoint/resume: R copies a prior job's `checkpoints/` into the new
job's `job.checkpoints` (opaque to pywork), and `manifest$resume_from`
records the provenance. A failed multi-hour job never needs to restart
completed stages.

## Job retention / cleanup

`pywork_jobs()` lists jobs and `pywork_job_delete()` removes one;
`pywork_job_gc()` applies a retention policy (`keep_last`, `max_age_days`,
`keep_failed`, `keep_running`, `dry_run = TRUE` by default). `"light"` mode
reclaims the large `inputs/` and `artifacts/` trees while keeping the
manifest, contract and logs for audit; never collects a running detached
job, and shared input-store entries survive cleanup.

## Input deduplication (v2)

`pywork_contract_write()` commits each declared input once to a
content-addressed store (`pywork_input_store()`, default `<pywork_home()>/inputs`)
and hard-links it into job directories (copy fallback on cross-device or
restricted Windows filesystems). Repeated jobs on the same input take one
physical copy; `pywork_job_delete()` never removes shared inputs. Adapters
can skip writing unchanged inputs entirely via `pywork_content_key()` +
`pywork_input_path()` + `pywork_input_commit()`; `pywork_input_store_gc()`
reclaims unreferenced entries. Set `options(pywork.input_store = FALSE)` to
disable.

## Environments and reproducible recipes

`pywork_env_create()` builds a uv venv; `pywork_env_lock()` exports exact
`==` pins to `pywork-env.lock` (a requirements file you can ship inside a
method package, e.g. `inst/env/<method>.lock`), and `pywork_env_create(
name, lock = <path>, verify = c("scvi", "scanpy"))` recreates it and
verifies that key modules actually **import** — `pip install` succeeding is
not proof an environment works.

Every v2 contract can declare `env_verify = c(...)`: the runner imports
those modules before calling `run(job)` and records the Python version,
platform and module versions in `manifest$env`, so a broken environment
fails immediately and every job carries its environment fingerprint.

## Environments

`env` accepts a python path, an env directory, or a pywork-managed env.
Downstream packages with their own env naming (sclet's `"sclet_scvi_env"`,
...) resolve that name to a python path in their adapter before calling
pywork:

```r
pywork_env_create("my-env", packages = c("anndata", "scanpy"))  # needs uv
pywork_env_list()
```

## Execution backends

`pywork_submit()` accepts `backend = "local"` (default) or
`backend = "slurm"`; `pywork_run()` / `pywork_run_contract()` /
`pywork_submit_contract()` pass it through. `pywork_backends()` lists them.

**When R itself runs under Slurm, keep `local`.** The launcher and its Python
child inherit the allocation's cgroup, CPU/memory/GPU limits and node binding;
`scancel` of the outer job kills the whole tree. Calling `sbatch` again from
inside an allocation double-charges resources and is an anti-pattern.

`"slurm"` exists for one topology: R on a login/submit node outside any
allocation, handing a long job to a compute node asynchronously and returning
(or reconnecting later from another node via `pywork_attach()`). It wraps
`sbatch`/`squeue`/`scancel` with `--parsable`; the real cluster job id is
recorded in `job.json$backend$jobid`:

```r
pywork_run_contract(ct, backend = list(name = "slurm",
                                       sbatch_args = c("--partition=gpu",
                                                       "--gres=gpu:1",
                                                       "--time=2:00:00")))
```

Both cases require the job directory (and for `"slurm"` the interpreter path)
to be visible on the compute node at the same absolute path. pywork does not
schedule, retry or build dependency DAGs — that belongs to the caller or a
workflow engine.

## Application directory layout

pywork keeps all of its files under one application data directory obtained
from `yulab.utils::user_dir("pywork", which = "data")` — e.g.
`~/.local/share/R/pywork` on Linux — **never a top-level `~/pywork`
folder**. Override with `options(pywork.home = ...)` or `PYWORK_HOME`.

```r
pywork_home()        # ~/.local/share/R/pywork
pywork_job_root()    # <home>/jobs     — detached jobs, logs, manifests
pywork_env_root()    # <home>/envs     — pywork-managed uv venvs
pywork_input_store() # <home>/inputs   — shared content-addressed inputs
```

A downstream package can keep its own interpreter cache (sclet uses
`yulab.utils::user_dir("sclet", which = "cache")/envs`, overridable via
`SCLET_ENV_ROOT`); pywork does not impose a directory on its hosts. The
three options `pywork.job_root`, `pywork.env_root` and
`pywork.input_store` (plus the `PYWORK_ENVS` / `PYWORK_INPUT_STORE`
environment variables) redirect individual roots. Older releases used
`~/pywork/{jobs,envs,inputs}`; set `PYWORK_HOME` to that path if you need
to keep using old jobs.

## Status

Protocol v2 + runtime + python adapter helpers (0.1.0.x), with seven
reference adapters in sclet. Implemented: detached jobs, `pywork_attach()`,
uv-based `pywork_env_create()` with exact lock files, `pywork_run()` /
`pywork_run_contract()`, single-source contract validation, artifact
readers, content-addressed input store, `pywork_jobs()` /
`pywork_job_delete()` / `pywork_job_gc()`, JSON/parquet/CSV/TSV/mtx IO,
checkpoint resume, local and Slurm execution backends. Deferred: progress
API, additional downstream hosts.
