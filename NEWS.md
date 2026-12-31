# pywork 0.1.0.031

* `pywork_job_gc()` and `pywork_job_delete()` no longer crash on Slurm
  jobs: `job.json` stores `pid` as the string `"NA"` for remote backends,
  which broke `.pywork_pid_alive()` with `missing value where TRUE/FALSE
  needed`. The pid is now coerced with `as.integer()` like
  `pywork_attach()` does.
* `pywork_input_store_list()` / `pywork_input_store_gc()` no longer fail
  on contracts with multi-path inputs (`pywork_input(c(...))`): each key
  in `inputs[[nm]]$store` is now counted individually instead of indexing
  `refs` with a length>1 vector.
* `pywork_run_contract()` no longer writes `contract.json` twice (once
  directly, once inside `pywork_submit_contract()`), halving the
  checkpoint-copy and input-linking IO for `resume_from` jobs.
* `pywork_status()` and `pywork_collect()` with a job directory / job id
  (character) now reconcile against the OS like `pywork_attach()`, instead
  of returning the stale `"running"` snapshot from `job.json` for a
  detached job whose process has exited.
* Slurm liveness no longer probes the local pid space: `child.pid` is a
  pid on the compute node, so a colliding local pid could keep a finished
  job "running" forever and `pywork_job_delete(force = TRUE)` could signal
  an unrelated local process. Without `squeue`, liveness falls back to the
  launcher's `exit_code` file; an empty `squeue` answer means the job is
  gone. `pywork_job_delete()` now also handles Slurm handles (`proc = NULL`).
* Manifest validation rejects outputs the contract does not declare, and
  artifact paths (including `input_ids_path` and v1 `.ids` files) that
  escape the job directory.
* `pywork_contract()` re-validates hand-built `pywork_input_desc` /
  `pywork_output_desc` objects through their constructors (a json output
  with an ID contract can no longer bypass the check), and rejects a plain
  list `spatial` instead of silently dropping it.
* `pywork_output(id_col = 0)` and other non-positive / non-integer numeric
  `id_col` values are rejected (they produced out-of-range indices).
* CSV/TSV ID parsing is quote-aware: a quoted ID containing the separator
  (`"a,b"`) is read as one ID instead of being split.
* `pywork_contract_write()` preserves empty subdirectories when copying
  `resume_from` checkpoints, and reports a missing `input_ids_path` under
  the job directory instead of failing later in Python.

# pywork 0.1.0.030

* CI: pre-install the package on Windows before `R CMD check` so Quarto's
  Rscript child can find it when re-building the `.qmd` vignettes. This
  works around quarto-dev/quarto-r#217 (the `R_LIBS` environment variable
  is not inherited across `quarto.exe` -> Rscript on Windows).

# pywork 0.1.0.029

* Add two Quarto vignettes (`.qmd`, `VignetteBuilder: quarto`):
  `vignette("pywork")` covers running Python methods from R (the v2
  contract, reading artifacts, the job lifecycle, environments and
  backends), and `vignette("adapter-authoring")` covers writing a v2
  adapter (contract fields, output ID modes, column-oriented matrices,
  JSON outputs, checkpoint resume and environment gates). Both examples
  use only a stock Python 3 interpreter and are skipped when Python is
  unavailable.
* `pywork_job_gc()` no longer errors when no job is selected for
  collection (the empty result now keeps its `mode` column).
* `pywork_status()` / `pywork_wait()` no longer report `"succeeded"` for a
  process that exits 0 without writing `manifest.json`; the manifest remains
  the success marker, matching `pywork_attach()` and the documentation.
* `pywork_output()` rejects `min_rows` / `n_cols` on JSON outputs instead of
  silently ignoring them; docs for `format`, `ids` and `.json` inference
  updated (also regenerated `man/pywork_output.Rd`).

# pywork 0.1.0.028

* CI: use the `macos-15-intel` runner instead of `macos-latest` (now arm64
  with capacity constraints); the macOS job was not being acquired by a
  hosted runner for four consecutive runs.

# pywork 0.1.0.027

* Harden the Slurm backend: `squeue`/`scancel` are checked with
  `Sys.which()` before use, and POSIX-only mock tests are skipped on
  Windows (CI-found).

# pywork 0.1.0.026

* Execution backend abstraction: `pywork_submit()` gains `backend = "local"`
  (default) or `"slurm"`; `pywork_run()`, `pywork_run_contract()` and
  `pywork_submit_contract()` pass it through. `pywork_backends()` lists the
  backends; `job.json$backend` records the backend and (for Slurm) the
  cluster job id. Status, attach, wait and cancel now use backend hooks, so
  a Slurm job submitted from a login node can be reattached from anywhere.
* Slurm backend uses `sbatch`/`squeue`/`scancel` with `--parsable`, a thin
  shell wrapper preserving launcher semantics, and `spec$python` /
  `sbatch_args` for compute-node configuration. Mock-tested without a
  cluster. Documented: inside a Slurm allocation keep `local` (the child
  inherits the cgroup and limits); `slurm` is only for asynchronous
  submission from a login/submit node.

# pywork 0.1.0.025

* Normalise `pywork_home()` to forward slashes on every platform so the
  roots' paths compare cleanly on Windows; the root-layout test now
  normalises paths before comparison (CI-found).

# pywork 0.1.0.024

* All pywork files now live under the application data directory:
  `pywork_home()` uses `yulab.utils::user_dir("pywork", which = "data")`
  (e.g. `~/.local/share/R/pywork`), with `jobs/`, `envs/` and `inputs/`
  beneath it; nothing is created directly in the user's home. Override
  with `options(pywork.home=)` or `PYWORK_HOME`; the individual roots keep
  their own options / `PYWORK_ENVS` / `PYWORK_INPUT_STORE`.
* `pywork_content_key()` normalises any sparseMatrix through
  `CsparseMatrix` before hashing, so a `dgTMatrix` and the same matrix as
  `dgCMatrix` produce the same key (found by a real-data regression).
* README/docs updated: current sclet adapter set, v2 quick start without
  `engine=`, implemented GC, application directory layout.

# pywork 0.1.0.023

* `format = "json"` v2 outputs for small non-tabular results (label vectors,
  metadata lists), with independent JSON syntax validation and
  `pywork_read_json_artifact()`; mixed-format contracts (JSON + parquet with
  different ID contracts) supported.
* Fix `pywork_output(id_col = "<name>")`: string column names are preserved
  instead of being coerced to integer indices; the runner no longer tries to
  insert a duplicate ID column when the named column already exists.

# pywork 0.1.0.022

* `pywork_write_mtx()` writes a format-neutral mtx directory (`matrix.mtx`,
  `features.tsv`, `barcodes.tsv`) from a dense or sparse R matrix, validating
  dimensions and names. Extracted from three adapters (CellPhoneDB, pySCENIC,
  CellOracle) that previously hand-wrote the same four lines; avoids anndata
  version coupling between R's zellkonverter and target Python environments.

# pywork 0.1.0.021

* Fourth-adapter generality improvements (driven by a multi-stage pySCENIC
  adapter, no downstream coupling):
  - `ids = "input_cols"` output contract for feature x input-ID matrices
    (column IDs verified against input IDs, re-indexed to input order;
    `pywork_read_table/matrix(orient = "columns")` transposes back);
  - `resume_from` in `pywork_contract()`: copies prior `checkpoints/` into
    the new job's opaque `job.checkpoints` (never hard-links, so in-place
    checkpoint writes cannot corrupt the previous job);
  - multi-path inputs (`pywork_input(vector_of_paths)`) with per-file
    SHA-256 and content-addressed input reuse, for reference panels / DBs.

# pywork 0.1.0.020

* `pywork_job_gc()`: retention-based job cleanup (`keep_last`,
  `max_age_days`, `keep_failed`, `keep_running`, `dry_run`). `"light"` mode
  removes `inputs/` and `artifacts/` while preserving `job.json`,
  `contract.json`, `manifest.json` and `logs/` for audit; `"full"` deletes
  the whole job directory. Running detached jobs are never collected, and
  hard-linked shared inputs survive cleanup.

# pywork 0.1.0.019

* Content-addressed input store: `pywork_input_store()`,
  `pywork_input_commit()`, `pywork_input_path()`, `pywork_input_link()`,
  `pywork_content_key()`, `pywork_input_store_list()`,
  `pywork_input_store_gc()`. v2 contracts automatically commit each declared
  input once (file or directory) and hard-link it into job dirs (copy
  fallback across filesystems / Windows), so repeated jobs share one
  physical copy; store entries are read-only and carry a `.meta.json`
  recording the true file SHA-256 so alias keys (e.g. from an R object
  content key) cannot silently collide.

# pywork 0.1.0.018

* Windows CI fix: env helper subprocesses now go through `processx::run()`
  with a named env vector instead of `system2(env = "NAME=value")`, which
  only works under POSIX shells and broke `uv venv` on Windows.

# pywork 0.1.0.017

* v2 contracts support `format = "parquet"` outputs: the runner writes
  parquet via pandas/pyarrow with an explicit `"id"` column (no `.ids`
  sidecars), and `pywork_read_table()` / `pywork_read_matrix()` /
  `pywork_validate_manifest()` read parquet via `arrow` (Suggests) with
  the same exact ID / dims checks. Measured ~10x faster cross-language
  IO than csv.gz at comparable size.

# pywork 0.1.0.016

* v2 contracts support directory inputs (e.g. 10x / CellPhoneDB mtx
  directories) with a stable composite SHA-256 verified identically on the
  R and Python sides; fixed `pywork_output()` default `ids = NULL` (a
  `match.arg` default previously inferred `ids = "input"` when omitted).

# pywork 0.1.0.015

* Environment recipes and gates: `pywork_env_lock()` exports exact `==`
  pins to a shippable `pywork-env.lock`; `pywork_env_create(lock =,
  verify =)` recreates from a lock and verifies real module imports with
  `pywork_env_verify()` (pip install success is not proof an env works);
  `pywork_contract(env_verify =)` gates v2 jobs on imports and records
  `manifest$env` (python version, platform, module versions).

# pywork 0.1.0.014

* All three sclet adapters (scVI, cell2location, CellPhoneDB) migrated to
  contract v2 and smoke-verified; docs/adapters.md reference list updated.

# pywork 0.1.0.013

* Contract v2 (single-source `contract.json` + generic `pywork.runner`):
  R writes one immutable contract (inputs + SHA-256, params, output
  descriptors, ID contract, spatial metadata); adapters become a plain
  `run(job)` function returning output paths or `(value, ids)` pairs,
  with no argparse, no `write_manifest()` and no `.ids` sidecars.
  `pywork_contract()` / `pywork_input()` / `pywork_output()` /
  `pywork_run_contract()` / `pywork_submit_contract()` added;
  `pywork_validate_manifest()` auto-detects v2 contracts and independently
  re-reads output row IDs and dimensions on the R side. v1 APIs unchanged.

* Windows CI fixes: the job launcher passes the standard streams explicitly
  to the adapter child (on Windows the child did not inherit the redirected
  handles, so `logs/stderr.log` stayed empty); the platform/env tests compare
  normalized paths and accept the `Scripts/python.exe` venv layout.
  `.Rbuildignore` excludes `.github` from the source tarball.

# pywork 0.1.0.011

* Contract hardening after code + design audit:
  - `pywork_schema()` trimmed to the fields the validator enforces
    (`spatial`, `outputs[].id_file/subset_ok/min_rows/n_cols`); decorative
    `input_layer`/`feature_id`/`matrix`/`id_column` and `kind` removed.
    `min_rows`/`n_cols` are now checked against manifest `dims`.
  - the validator rejects a manifest spatial block when the schema has
    none, and rejects an output declaring `id_file` when no input IDs are
    available (missing `inputs/cell_ids.txt`).
  - manifest carries `schema_version` (written by `write_manifest()`,
    unknown versions refused); `write_manifest()` refuses to write while a
    declared output or `.ids` sidecar is missing on disk.
  - `pywork_read_table(ids=)` requires the artifact's row IDs to match
    `ids` exactly (no missing, no extra rows); `id_col = NULL` with `ids`
    gives a clear error.
  - `pywork_jobdir(prefix)` allocates a unique job directory whose name is
    the job id, so `pywork_attach(id)` works for adapter jobs; submitting
    into a directory that already holds a `manifest.json` is refused.
  - `pywork_submit()` writes `job.json` after process start (pid present
    from the beginning); `.pywork_jobs` registry entries are dropped on
    terminal states.
* Detached job fate is exact: every job runs under a launcher that records
  the adapter pid (`logs/child.pid`) and exit code (`logs/exit_code`);
  `pywork_attach()` treats manifest + exit 0 (or no recorded code) as
  success and a non-zero exit as failure; cancel on a ref signals launcher
  and child.
* New job management API: `pywork_jobs()` (summary data.frame) and
  `pywork_job_delete(job, force = FALSE)` (refuses non-job dirs and
  running jobs unless `force`).
* New `pywork_python_lib()` for running adapter scripts standalone
  (`PYTHONPATH=$(Rscript -e 'cat(pywork::pywork_python_lib())') python ...`).
* Cross-platform (Linux/macOS/Windows): process liveness/signalling via
  the `ps` package (Windows cancel degrades to terminate), venv layouts
  `bin/python3` and `Scripts/python.exe` both recognised, launcher
  Windows-safe. Fixes two env-resolution bugs: venv python symlinks were
  resolved to the base interpreter (losing site-packages) and an env
  directory could be mistaken for a python executable.
* pywork no longer knows downstream env names (sclet adapters resolve
  their own env to a python path); README/docs updated, man pages
  generated (R CMD check: OK), GitHub Actions matrix for
  ubuntu/macos/windows added.

# pywork 0.1.0.010

* Python-side adapter helpers, auto-injected: `inst/python/pywork/`
  ships `pywork.cli.base_parser()` (standard --manifest/--device/
  --seed/--adapter-version flags) and `pywork.manifest.write_manifest()
  (+ sha256_file/rel_path)`. `pywork_submit()` puts the dir on the
  job's PYTHONPATH, so adapter scripts `import pywork.cli` /
  `import pywork.manifest` with zero setup — manifest JSON assembly
  (~50 lines per adapter) collapses to one call.

# pywork 0.1.0.009

* `pywork_read_table()`/`pywork_read_matrix()` generalized after the
  third adapter (CellPhoneDB): `sep` for TSV/other delimited artifacts
  and `id_col` for named ID columns (`1` default, name, or `NULL`).
* docs/adapters.md: `inputs.*` dims clarified as file-orientation
  provenance (`n_rows`/`n_cols`, `n_obs`/`n_vars` legacy aliases), and
  the ID-less output path documented.

# pywork 0.1.0.008

* docs/adapters.md: third reference adapter (sclet CellPhoneDB) added;
  documented the ID-less output path (`id_file = NULL`) exercised by
  ligand-receptor x cell-type-pair tables.

# pywork 0.1.0.007

* pywork_read_table()/pywork_read_matrix() docstring: clarify csv/csv.gz
  scope (other formats use their own readers). Protocol review round 2
  concluded no further API changes needed — remaining adapter
  boilerplate is method-specific by design.

# pywork 0.1.0.006

* New high-level pipeline API for downstream adapters:
  `pywork_run()` (submit -> wait -> contract-validated collect in one
  call), `pywork_failure_reason()` (status + exit code + stderr tail),
  `pywork_read_table()`/`pywork_read_matrix()` (artifact readers with
  optional ID re-indexing). `pywork_collect()` errors now embed the
  stderr tail instead of pointing at log files.
* `docs/adapters.md` bumped to protocol v2: `pywork_run()` as the
  recommended entry point, formalized ID-file naming
  (`cell_ids.txt`/`var_names.txt`/`<input>_ids.txt`), standard CLI
  flags, `spatial` semantics (coordinates consumed, not assay type),
  and manifest `params` requested-vs-resolved convention.

# pywork 0.1.0.005

* docs/adapters.md: sclet's cell2location adapter added as the second
  reference implementation (first `kind = "table"` output, first
  multi-input/multi-hour GPU job through the contract).

# pywork 0.1.0.004

* Architecture correction: pywork is protocol + runtime + docs only.
  The scVI adapter moved to sclet (`sclet_pywork_run_scvi()` +
  `inst/adapters/scvi_job.py`); `engine = "pywork"` in
  `RunIntegration()` now calls the sclet-side adapter.
* New `docs/adapters.md`: the adapter authoring protocol (job dir
  layout, manifest.json spec, .ids contract, schema declaration, env
  spec, testing requirements) for downstream packages.

# pywork 0.1.0.003

* `epochs = NULL` default now omits `--epochs` so scvi-tools' own
  max_epochs heuristic applies — identical to sclet's basilisk
  RunIntegration path (parity requirement for the pywork engine).

# pywork 0.1.0.002

* P1: `detach = TRUE` default — jobs survive R session exit/R kill;
  `pywork_attach()` reconnects by job id/dir with pid-liveness reconcile
  (manifest => succeeded, no manifest => failed, `reconciled` flag).
* `pywork_env_create()`/`pywork_env_list()`/`pywork_env_root()`: uv-based
  env management under `~/pywork/envs`; named envs resolve in
  `pywork_python()` alongside sclet envs.
* `pywork_cancel()` works on attached refs via direct pid signals.

# pywork 0.1.0.001

* Initial development version (formal baseline 0.1.0).
* Contract schema (`pywork_schema()`/`pywork_spatial()`) + manifest/ID/unit
  validation with mock-adapter negative tests.
* In-session job runtime: `pywork_submit()/status()/wait()/logs()/cancel()/collect()`
  over processx; job dirs under `~/pywork/jobs/`.
* First adapter: `pywork_run_scvi()` (SCE counts+batch -> scVI latent ->
  reducedDim) via `inst/adapters/scvi.py`.
