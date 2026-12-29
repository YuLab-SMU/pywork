# pywork adapter authoring protocol (contract v1 & v2)

pywork is a **protocol + runtime**, not a method library. It provides the
job lifecycle, the file contract, the schema validator, environment
resolution, and — since 0.1.0.006 — a one-call pipeline API that removes
most of the boilerplate. **Adapters live in downstream packages** — the
package that owns the method ships its own R function and Python script.

Reference implementations (in sclet, all contract v2):
`sclet:::sclet_pywork_run_scvi` + `inst/adapters/scvi_v2.py` (matrix + input IDs),
`sclet:::sclet_pywork_run_c2l` + `inst/adapters/c2l_v2.py` (two h5ad inputs,
DataFrame output + spot IDs), `sclet:::sclet_pywork_cpidb` +
`inst/adapters/cpidb_v2.py` (passthrough to a third-party CLI, `ids = NULL`
outputs). The v1 `*_job.py` scripts remain in sclet for reference.

## 0. Recommended: single-source contract + generic runner (`contract_version = 2`)

Contract v2 removes the two-language boilerplate. **One `contract.json`,
written by R, is the only statement of expectations** (inputs + SHA-256,
params, output descriptors, ID contract, spatial metadata). Python ships
**no argparse, no `write_manifest()` call, no `.ids` sidecar**: a generic
runner (`pywork.runner`) loads the adapter's `run(job)` function, promotes
/writes outputs, verifies IDs and dims, and emits `manifest.json` as the
independent delivery report. `pywork_validate_manifest()` checks delivery
against the contract, including an **independent R-side re-read of output
row IDs and dimensions** — expectation and delivery stay separate.

R side (the only contract declaration; inputs/ already written to `jobdir`):

```r
jobdir <- pywork::pywork_jobdir("my_method")
# ... write jobdir/inputs/data.h5ad + inputs/cell_ids.txt ...
ct <- pywork::pywork_contract(
    entry   = paste0(system.file("adapters", "my_method.py",
                                 package = "yourpkg", mustWork = TRUE), ":run"),
    inputs  = list(data = "inputs/data.h5ad"),
    outputs = list(latent = pywork::pywork_output(
                       "artifacts/latent.csv.gz", ids = "input",
                       min_rows = 1, n_cols = NULL)),
    params  = list(epochs = 200, seed = 1),
    input_ids = cell_ids,           # written to input_ids_path at submit
    adapter = "my_method", adapter_version = as.character(packageVersion("yourpkg")),
    root = jobdir)
res <- pywork::pywork_run_contract(ct, env = python_path, jobdir = jobdir,
                                   wait = wait)
if (wait) pywork::pywork_read_matrix(res$artifacts$latent, ids = cell_ids)
```

Python side (the entire adapter):

```python
def run(job):
    adata = ad.read_h5ad(job.inputs["data"])
    model = SCVI(adata, **job.params)
    model.train()
    return {"latent": (model.get_latent_representation(), adata.obs_names)}
```

`run(job)` gets `job.inputs` (paths relative to the job dir), `job.params`,
`job.input_ids`, `job.device`, `job.seed`, `job.spatial`, `job.outputs`.
Return values per output name:

- `(matrix_or_dataframe, ids)` — runner writes the table under the contract
  path with `ids` as the first column;
- `matrix_or_dataframe` — runner uses `job.input_ids` when `ids = "input"`;
- `Path` / `str` — file already produced (e.g. by a third-party CLI);
  runner promotes it to the contract path if needed, then reads dims/IDs.

`pywork_output(path, format = NULL, ids = c(NULL, "input", "input_cols", "self"),
id_col = NULL, min_rows = NULL, n_cols = NULL)`:
`ids = "input"` requires exact equality with the contract's input IDs;
`ids = "input_cols"` requires exact equality between the output's column IDs
and the input IDs (feature x cell matrices);
`ids = "self"` requires non-empty, unique row IDs (named via `id_col`,
e.g. CellPhoneDB's `id_cp_interaction`), no input ID comparison;
`ids = NULL` for ID-less outputs. `format` is inferred from extension
(`.parquet` → parquet, `.json` → json, `.tsv`/`.tab` → tsv, else csv;
`.gz` suffix ignored). JSON outputs cannot declare `ids`, `min_rows` or
`n_cols`.
Parquet outputs use an explicit `"id"` column (overridable via `id_col`)
so R `arrow` and Python `pyarrow` agree on row IDs; `pywork_read_matrix()`
auto-detects `.parquet`. No `.ids` sidecars.

`pywork_input(path, sha256 = TRUE, dims = NULL)` describes an input; the
runner verifies every declared input's SHA-256 before calling `run(job)`.

### Environment recipes and gates

Ship an exact `pywork-env.lock` with your method package so users do not
have to guess version combinations:

```r
# once, by the method package author, from a working environment:
pywork::pywork_env_lock("/path/to/working/env",
                        path = "inst/env/my_method.lock")

# on a user's machine:
pywork::pywork_env_create("my_method",
                          lock = system.file("env", "my_method.lock",
                                             package = "yourpkg"),
                          python = "3.12",
                          verify = c("anndata", "my_method_module"))
```

`pywork_env_verify(env, modules)` checks real `importlib.import_module()`
with cleaned library variables; `pywork_env_create(..., verify = ...)`
calls it before declaring success. On the contract side,
`pywork_contract(..., env_verify = c("my_method_module"))` makes the runner
gate `run(job)` on those imports and record `manifest$env` (python version,
platform, executable, module versions). `pywork_validate_manifest()`
verifies the manifest carries every declared module.

### Input deduplication

When `pywork_contract_write()` writes `contract.json`, every declared input
(file or directory) is committed once under a SHA-256 key in
`pywork_input_store()` and hard-linked into the job dir (copy fallback).
To skip writing an unchanged input altogether:

```r
key <- pywork_content_key(sce_subset)   # or a digest including obs labels
if (is.null(pywork_input_path(key))) {
    zellkonverter::writeH5AD(sce_subset, file.path(jobdir, "inputs", "data.h5ad"))
    pywork_input_commit(file.path(jobdir, "inputs", "data.h5ad"), key = key)
} else {
    pywork_input_link(pywork_input_path(key),
                      file.path(jobdir, "inputs", "data.h5ad"), key = key)
}
```

`contract$inputs[[nm]]$sha256` still records the real file SHA-256 for
runner integrity checks; `.meta.json` beside each store entry binds an
alias key to that SHA-256. `pywork_input_store_list()` shows references
from live job contracts, and `pywork_input_store_gc()` removes unreferenced
entries (dry run by default).

### Multi-stage methods: checkpoints, column IDs and reference files

- `ids = "input_cols"` binds the artifact's **column** IDs to `input_ids`
  (feature x cell matrices). The runner re-indexes columns to `input_ids`
  order and checks exact set equality; R reads them back with
  `pywork_read_matrix(..., orient = "columns")` (cells x features).
- `resume_from = <prior jobdir or checkpoint dir>` copies that directory's
  `checkpoints/` into the new job's `checkpoints/` (copies, never hard
  links: the new job may update checkpoints in place). `run(job)` sees
  `job.checkpoints` and `job.resume_from`; pywork imposes no checkpoint
  format. `manifest$resume_from` records provenance.
- `format = "json"` outputs hold arbitrary JSON-serialisable values (small
  metadata, label vectors) with no ID/dims contract; read back with
  `pywork_read_json_artifact()`. A contract may mix JSON and parquet/CSV
  outputs (each with its own `ids` mode).
- Multi-path inputs: `pywork_input(c("inputs/db1.feather", ...))` declares
  a list of files with per-file SHA-256; `job.inputs[nm]` is a list of
  paths (or a single string when only one path is declared).

Compatibility: all v1 APIs (`pywork_schema()`, `pywork_run()`,
`pywork.cli`/`pywork.manifest`, `.ids` sidecars) remain intact and tested;
v2 is auto-detected by the presence of `contract.json` with
`contract_version = 2`. `pywork_submit_contract()` gives a fire-and-forget
v2 handle; every other lifecycle function (`status`, `wait`, `logs`,
`cancel`, `attach`, `jobs`, `job_delete`, `collect`) is shared unchanged.
Working examples: `inst/examples/matrix_job.py`, `inst/examples/passthrough_job.py`.

---

## 0. The easy path: `pywork_run()`

For most adapters the entire R-side job is:

```r
yourpkg_run_method <- function(object, ..., env = python_path,
                               wait = TRUE) {
    jobdir <- pywork::pywork_jobdir("method")   # unique dir + job id
    # ... validate input, subset, write jobdir/inputs/*.h5ad + ids files ...
    res <- pywork::pywork_run(
        script   = system.file("adapters", "method_job.py",
                               package = "yourpkg", mustWork = TRUE),
        args     = c("--data", "inputs/data.h5ad",
                     "--out",  "artifacts/result.csv.gz",
                     "--ids",  "artifacts/result.ids",
                     "--manifest", "manifest.json"),
        env      = env,          # python path or env dir; resolve your own
                                 # env names (e.g. "myenv") to a path first
        params   = list(adapter = "method", seed = seed, ...),
        schema   = yourpkg_schema(),          # see §3; NULL = passthrough
        input_ids = cell_ids,
        jobdir   = jobdir,
        wait     = wait)
    if (!wait) return(res)                     # job handle
    pywork::pywork_read_matrix(res$artifacts$result, ids = cell_ids)
}
```

`pywork_run()` = `pywork_submit()` → `pywork_wait()` → status check →
`pywork_collect()`. On failure it raises an error containing
`pywork_failure_reason()` output (status + exit code + stderr tail) —
no manual log digging. On timeout the job keeps running and the error
message gives the jobdir/id for `pywork_attach()`.

Use the lower-level `pywork_submit()/pywork_wait()/pywork_collect()`
only when you need the live handle (progress polling, mid-flight cancel,
fire-and-forget with `wait = FALSE`).

## 1. What an adapter is

An adapter = **one R function + one Python entry script**:

```
yourpkg/
  R/your_method.R            # yourpkg_run_<method>()
  inst/adapters/<method>.py  # python entry, contract-following
```

### R side responsibilities

1. Validate the R input (assay, colData columns, ID uniqueness).
2. Subset/strip to what the method needs; **record the IDs of every
   row axis the outputs will carry**.
3. Allocate the job directory with `pywork_jobdir(prefix)`: it creates a
   unique directory under the job root with `inputs/`, `artifacts/`,
   `logs/`, and its name becomes the job id (so `pywork_attach(id)`
   works). Write inputs into `inputs/`:
   - data files (h5ad/csv/parquet — adapter's choice;
     zellkonverter/anndataR recommended, not required)
   - ID files (see §2 naming)
4. Pass `params` for provenance (seed, epochs, device, method-specific
   knobs). These are the **requested** values; the manifest records the
   **resolved** values — see §4.
5. Read artifacts back with `pywork_read_table()`/`pywork_read_matrix()`
   (`ids=` requires the artifact's row IDs to match `ids` exactly - no
   missing, no extra - and re-indexes rows to that order).

### Python side responsibilities

1. Read inputs from `inputs/` (cwd = jobdir).
2. Run the method.
3. Write every declared output under `artifacts/`.
4. For every **id-bearing** output write `artifacts/<name>.ids` —
   one ID per line, in output row order. The validator rejects
   duplicates, unknown IDs, and (unless `subset_ok`) missing IDs.
5. Write `manifest.json` **last** — its presence is the success marker.

**Use the injected helpers** — `pywork.cli` / `pywork.manifest` are on
every job's PYTHONPATH automatically (`pywork_submit` sets it), so
adapter scripts start with:

```python
from pywork.cli import base_parser          # --manifest/--device/--seed/
                                            # --adapter-version built in
from pywork.manifest import write_manifest, sha256_file, rel_path

ap = base_parser("my-method adapter")
ap.add_argument("--data", required=True)   # domain flags only
a = ap.parse_args()
# ... run method, write artifacts ...
write_manifest(a.manifest, adapter="my-method",
               adapter_version=a.adapter_version, device=a.device,
               params={...}, inputs={...}, outputs=[...], timings={...})
```

This replaces ~50 lines of argparse/sha256/JSON boilerplate per
adapter and keeps the manifest contract single-sourced.

**Running an adapter script standalone (debugging).** The helpers are
importable without pywork only if the helper directory is on PYTHONPATH:

```bash
cd <jobdir>
PYTHONPATH=$(Rscript -e 'cat(pywork::pywork_python_lib())') \
    python /path/to/yourpkg/inst/adapters/method_job.py --data inputs/data.h5ad ...
```

### Standard CLI flags (convention, not enforced)

Every adapter script SHOULD accept:

```
--manifest PATH     where to write manifest.json (usually "manifest.json")
--device cpu|cuda   execution device
--seed N            RNG seed (methods without RNG may ignore it)
```

Input/output paths are adapter-specific but SHOULD live under
`inputs/` and `artifacts/` respectively, passed as relative paths.

## 2. Job directory layout & ID-file naming

```
<jobdir>/
  job.json               # written by pywork_submit (R-side provenance)
  manifest.json          # written by the python script (success marker)
  inputs/
    data.h5ad            # adapter-chosen data files
    cell_ids.txt         # IDs of the PRIMARY output axis (see below)
    var_names.txt        # feature/gene IDs (optional but recommended)
    <other>.ids.txt      # IDs for additional input axes, named after
                         # the input they belong to (e.g. ref_cell_ids.txt)
  artifacts/
    <name>.<ext>         # declared outputs
    <name>.ids           # ID sidecar per id-bearing output
  logs/{stdout,stderr}.log
```

**ID-file convention** (formalized from the two sclet adapters):

- `inputs/cell_ids.txt` = IDs of the entity the **primary** output is
  keyed by (cells for scVI latent, spots for c2l deconv). This is also
  the default `input_ids` for `pywork_collect()`.
- `inputs/var_names.txt` = feature/gene IDs in matrix column order.
- Any additional ID-bearing input gets `<inputname>_ids.txt`
  (c2l uses `ref_cell_ids.txt` for reference cells — provenance only,
  not contract-validated).
- Output sidecars are always `artifacts/<output_name>.ids`.

## 3. Schema declaration

```r
schema <- pywork::pywork_schema(
    spatial = NULL,                            # see below
    outputs = list(
        latent = list(id_file = "latent.ids"),           # ID-bearing
        deconv = list(id_file = "deconv.ids",
                      min_rows = 10, n_cols = 8)))        # dims expectations
```

Every schema field is enforced; descriptive claims about the method
(input layer, feature namespace, matrix orientation) go in the adapter's
`params` / manifest `params`, not in the schema. Per-output keys:
`id_file` (basename of the `.ids` sidecar, or omitted for ID-less
outputs), `subset_ok` (output IDs may be a subset of input IDs),
`min_rows` (lower bound on the row count) and `n_cols` (exact column
count); `min_rows`/`n_cols` are checked against the manifest's `dims`
when the manifest reports them.
- **ID-less outputs are first-class**: omit `id_file` in both the
  schema spec and the manifest output and the validator skips ID
  checks for that output entirely (`check_one` returns early). Use
  this for tables keyed by entities the method derives (e.g. ligand-
  receptor pairs x cell-type combinations in CellPhoneDB), not by
  input cells/spots. `inputs/cell_ids.txt` may still be written for
  provenance — it is only consulted for outputs that declare IDs.
- **`spatial` semantics**: it declares coordinates the method *consumes*
  for its computation — NOT whether the assay is spatial. cell2location
  is a spatial method that uses only counts, so `spatial = NULL` is
  correct. If the method reads x/y/array coordinates, declare
  `pywork_spatial(unit = "um", coord_system = "...")` and the
  manifest must echo it — unit/coord mismatches are rejected.
- `schema = NULL` in `pywork_run()`/`pywork_collect()` = passthrough
  mode: manifest + artifact existence still verified, no ID rules —
  for outputs with no row IDs.

## 4. manifest.json (required fields)

```json
{
  "job_id": "…", "adapter": "your-method", "adapter_version": "…",
  "schema_version": 1,
  "python": "3.12.x",
  "packages": {"yourpkg": "…"},
  "device": "cpu|cuda",
  "params": {"…": "…"},
  "inputs": {"data_h5ad": {"path": "inputs/data.h5ad", "sha256": "…",
                           "n_rows": 0, "n_cols": 0}},
  "spatial": null,
  "outputs": [{"name": "latent", "path": "artifacts/latent.csv.gz",
               "id_file": "latent.ids",
               "subset_ok": false, "dims": {"n_rows": 0, "n_cols": 10}}],
  "timings": {"read_s": 0, "train_s": 0, "total_s": 0}
}
```

**`params` semantics — requested vs resolved.** `job.json.params` records
what R asked for; `manifest.params` records what python actually used.
When a parameter has a computed default (e.g. `epochs = NULL` → scvi-tools
heuristic), the manifest should record the resolved value or an explicit
sentinel (`"heuristic"`) — never silently echo the request. This is what
makes cross-engine parity checks meaningful.

**`schema_version`** (written by `write_manifest()`, default 1) names the
contract version; the validator refuses versions it does not understand
(absent = 1 for older manifests).

**Dims expectations.** The schema may declare `min_rows` (lower bound on
the output row count) and `n_cols` (exact column count) per output; the
validator checks them against `dims` in the manifest when the manifest
reports `dims`.

**`inputs.*.n_rows`/`n_cols` (or legacy `n_obs`/`n_vars`)** describe the
file's own dimensions in its own orientation — for an AnnData h5ad that
is obs x vars; for a genes x cells CSV it is genes x cells. They are
provenance for audit, not a contract claim the validator enforces.

## 4.1 Execution backends

`pywork_submit()`'s `backend` argument is `"local"` by default; the
`pywork_run*` family passes it through. When R is itself launched by Slurm,
**use `"local"`**: the launcher inherits the allocation's cgroup and limits,
and `scancel` of the outer job kills the whole process tree. `sbatch` from
inside an allocation is an anti-pattern.

`backend = list(name = "slurm", sbatch_args = ...)` is for R on a
login/submit node outside an allocation that wants to dispatch a job
asynchronously and reconnect later with `pywork_attach()`; it uses
`sbatch`/`squeue`/`scancel` with `--parsable` and records the job id in
`job.json$backend$jobid`. `job.json$backend` carries provenance for both
cases. The job dir (and for Slurm the interpreter) must be visible on the
compute node at the same absolute path. pywork does not schedule, retry or
manage dependencies.

## 5. Environments

pywork's own files live under the application data directory returned by
`pywork_home()` (`yulab.utils::user_dir("pywork", which = "data")`), with
`jobs/`, `envs/` and `inputs/` beneath it; nothing is written directly into
the user's home. Open `pywork_job_root()` / `pywork_env_root()` /
`pywork_input_store()` to see the resolved paths on a given machine. Each
can be redirected with the matching `options(pywork.*_root)` or
`PYWORK_*` variable. A downstream package is free to keep its own env
cache (sclet: `yulab.utils::user_dir("sclet", which = "cache")/envs`,
overridable via `SCLET_ENV_ROOT`).

`env` accepts: python path, env dir, or pywork-managed env
(`pywork_env_create()`). A downstream package with its own env naming
(sclet's `"sclet_scvi_env"`, ...) resolves the name to a python path in
its adapter before calling pywork — the runtime stays free of downstream
package knowledge. **Never guess an environment** — the adapter's package
convention decides; record the resolved interpreter in manifest `python`
and the env spec in `job.json.params`/adapter params.

## 6. Job semantics adapters inherit

- `detach = TRUE` default: survives R exit/kill; `pywork_attach()`
  reconnects by id/dir. The job id is the job directory name under the
  job root — `pywork_jobdir()` makes it unique.
- Submitting into a directory that already holds a `manifest.json` is
  refused, so a stale result cannot be mistaken for a new job.
- Every job runs under a small launcher (`inst/python/pywork/launcher.py`)
  that records the adapter's pid in `logs/child.pid` and its exit code in
  `logs/exit_code`; `pywork_attach()` uses both, so a detached job's fate
  is exact after R is gone: manifest present AND exit code 0 (or unknown
  for pre-launcher jobs) is success, a non-zero exit code is failure.
- Five-state machine; exit-0-without-manifest is `failed`.
- `pywork_cancel()`: SIGINT -> grace -> SIGKILL on POSIX; on Windows
  Windows has no signal delivery to another process, so cancel is a hard
  terminate of the process tree. Keep manifest-last semantics so a
  killed job never looks succeeded.
- Platform: Linux, macOS and Windows (pid liveness/signalling via `ps`;
  venv layouts `bin/python3` and `Scripts/python.exe` both recognised).
- `pywork_failure_reason()`: status + exit code + stderr tail in one
  string — use it in adapter error paths.
- Logs always in `<jobdir>/logs/`.

## 7. Testing requirements

- Positive: tiny synthetic object end-to-end (skip_on_cran + env guard).
- Negative: mock manifests violating the contract must be rejected by
  `pywork_validate_manifest()` — duplicate/unknown/missing IDs, missing
  `cell_ids.txt` when an output declares `id_file`, spatial block when
  the schema has none, dims below `min_rows`/mismatched `n_cols`, missing
  artifact, stale jobdir on submit.
- Parity (recommended for methods with an existing implementation):
  same env/seed/params; acceptance = **cross-backend delta ≤
  same-backend rerun delta** on distribution-free metrics — stochastic
  trainers are NOT bit-reproducible (see
  `sclet-runs/pywork-parity/PARITY-REPORT.md`).

## 8. Versioning

`adapter_version` in the manifest should track the downstream package
version (pass it from R via `--adapter-version` or write it in python
from package metadata). pywork's contract is `schema_version = 1`;
breaking the manifest/ID contract requires a schema bump, not silent
drift.
