# pywork 0.1.0.001

* Initial development version (formal baseline 0.1.0).
* Contract schema (`pywork_schema()`/`pywork_spatial()`) + manifest/ID/unit
  validation with mock-adapter negative tests.
* In-session job runtime: `pywork_submit()/status()/wait()/logs()/cancel()/collect()`
  over processx; job dirs under `~/pywork/jobs/`.
* First adapter: `pywork_run_scvi()` (SCE counts+batch -> scVI latent ->
  reducedDim) via `inst/adapters/scvi.py`.
