# pywork

Run Python-only single-cell, spatial-transcriptomics and deep-learning
analyses from R — **without leaving R and without learning Python**.

Python is an implementation detail. Users call R functions; adapters
exchange files under a shared manifest contract that validates IDs, matrix
axes, units and provenance before results are written back to R objects.

## What it is not

- **Not a reticulate/basilisk replacement** for interactive small tasks —
  those still fit in-process Python. pywork targets *heavy, long-running*
  methods (scVI training, cell2location, scGPT-class models).
- **Not a Python object bridge.** No `r_to_py`/`py_to_r`. Large data moves
  as files (h5ad/csv/parquet); small parameters as CLI args/JSON.
- **Not a job scheduler.** One job = one local Python process (processx).
  Cluster submission is a planned backend, not a commitment.
- **Not zero-Python development.** Writing a new *adapter* still requires
  Python. pywork lowers the barrier for *users* and the correctness
  barrier for everyone.

## Architecture

```
R adapter (pywork_run_scvi, ...)          <- user-facing, R objects in/out
  -> job dir (inputs/, artifacts/, logs/, job.json, manifest.json)
  -> python adapter script (inst/adapters/*.py)
  -> pywork_collect(): manifest + schema validation -> R object
```

Contract = shared `pywork_schema()` + per-adapter manifest. The validator
rejects duplicate/unknown/missing IDs, unit and coordinate-system
mismatches, missing artifacts, and exit-0-without-output lies.

## Quick start

```r
library(pywork)
library(SingleCellExperiment)

# sce has a counts assay and a batch column in colData
sce <- pywork_run_scvi(sce, batch = "batch",
                       env = "sclet_gpu_env",   # or "sclet_scvi_env" for CPU
                       epochs = 200, device = "cuda", seed = 1)
reducedDim(sce, "scVI")   # cells x 10 latent, IDs validated on write-back
```

Lower-level job API (for adapter authors):

```r
job <- pywork_submit("inst/adapters/scvi_job.py",
                     args = c("--data", "inputs/data.h5ad", ...),
                     env = "sclet_gpu_env", jobdir = "~/pywork/jobs/myjob")
pywork_status(job); pywork_logs(job); pywork_wait(job)
res <- pywork_collect(job, schema = my_schema)
```

## Status

P0 scope (this version): in-session submit/wait/cancel/collect, contract
schema + validation, scVI adapter. Deferred: `attach()` across R
restarts, uv-based `env_create()`, Slurm backend, additional adapters.
