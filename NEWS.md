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
