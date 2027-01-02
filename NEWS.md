# pywork 0.1.1

pywork now runs Python analyses from R through a single declarative contract,
with durable detached jobs, content-addressed inputs and reproducible
environments.

## Contract v2

* New `pywork_contract()`, `pywork_input()`, `pywork_output()`,
  `pywork_run_contract()` and `pywork_submit_contract()`. R writes one
  `contract.json` (inputs with SHA-256, params, output descriptors, ID
  contract, spatial metadata); adapters are plain `run(job)` functions that
  return output paths or `(value, ids)` pairs. V1 APIs unchanged.
* Outputs support CSV/TSV (quote-aware ID parsing), Parquet
  (`format = "parquet"`, read via the `arrow` package, about 10x faster than
  csv.gz) and JSON (`format = "json"`, read with `pywork_read_json_artifact()`),
  in the same contract. `id_col` accepts a column name or `NULL`; `ids = "input_cols"`
  declares feature x input-ID matrices.
* Inputs accept directories (e.g. 10x mtx) and multiple paths
  (`pywork_input(c(...))`), each content-keyed.
* `resume_from` in `pywork_contract()` copies a previous job's checkpoints into
  the new job before it runs.
* Validation: manifests may not declare undeclared outputs or paths outside the
  job directory; `pywork_output()` rejects invalid `id_col` and JSON-only
  dimension options; `pywork_contract()` re-validates hand-built input/output
  descriptors.

## Running and managing jobs

* `pywork_run()` runs submit, wait and a contract-validated collect in one call,
  and `pywork_failure_reason()` summarises status, exit code and stderr.
  `pywork_read_table()` and `pywork_read_matrix()` read artifacts with optional
  ID re-indexing.
* Jobs are detached by default (`detach = TRUE`) and survive the R session.
  `pywork_attach()`, `pywork_status()` and `pywork_collect()` reconcile a job
  against the OS instead of trusting a stale snapshot; `manifest.json` is the
  success marker.
* New `pywork_jobs()`, `pywork_job_delete()` and `pywork_job_gc()` (retention
  policy, `keep_last`, `max_age_days`, `keep_failed`, `dry_run`; `"light"` mode
  keeps metadata and logs). Running jobs are never collected.
* `pywork_python_lib()` exposes the bundled Python helper package: adapters can
  `import pywork.cli` and `import pywork.manifest` without extra setup.
* `pywork_submit()` gains `backend = "slurm"` for asynchronous submission from a
  login node; `pywork_backends()` lists backends. Slurm liveness uses `squeue`
  rather than probing local PIDs.

## Inputs, environments and locations

* Content-addressed input store: `pywork_input_store()`, `pywork_input_commit()`,
  `pywork_input_path()`, `pywork_input_link()`, `pywork_content_key()`,
  `pywork_input_store_list()`, `pywork_input_store_gc()`. V2 contracts commit
  and hard-link declared inputs automatically, so repeated jobs share one copy.
* Environment management with uv: `pywork_env_create()` / `pywork_env_list()` /
  `pywork_env_root()`. `pywork_env_lock()` writes a pinned
  `pywork-env.lock`; `pywork_env_create(lock = )` rebuilds from it, and
  `pywork_env_verify()` checks real imports rather than pip success. Contract
  `env_verify =` gates jobs on imports and records versions in
  `manifest$env`.
* `pywork_write_mtx()` writes a format-neutral mtx directory from an R matrix.
* Files live under the application data directory (`pywork_home()`, e.g.
  `~/.local/share/R/pywork`) with `jobs/`, `envs/` and `inputs/` beneath it.
  Override with `options(pywork.home=)` or `PYWORK_HOME`.

## Documentation and adapters

* New vignettes `vignette("pywork")` and `vignette("adapter-authoring")`, and
  `docs/adapters.md` describing the adapter protocol.
* The scVI adapter moved to sclet; pywork is protocol, runtime and docs.
  Cross-platform support for Linux, macOS and Windows.
