# pywork adapter authoring protocol (v1)

pywork is a **protocol + runtime**, not a method library. It provides the
job lifecycle, the file contract, the schema validator, and environment
resolution. **Adapters live in downstream packages** — the package that owns
the method ships its own R function and Python script. This document is the
contract an adapter must satisfy; sclet's adapters are the reference
implementations — `sclet:::sclet_pywork_run_scvi` (single-cell, h5ad in /
latent csv.gz out) and `sclet:::sclet_pywork_run_c2l` (spatial
deconvolution, two h5ad inputs / abundance table out, first real user of
the `kind = "table"` output and the detached-job path for a multi-hour
GPU job).

## 1. What an adapter is

An adapter = **one R function + one Python entry script**, bundled in the
downstream package:

```
yourpkg/
  R/your_method.R            # yourpkg_run_<method>()
  inst/adapters/<method>.py  # python entry, contract-following
```

The R function's job:

1. Validate the R input object (assay, colData columns, IDs).
2. Subset/strip to what the method needs; **record cell and feature IDs**.
3. Create a job dir (`pywork_job_root()/…` or explicit `jobdir`), write
   `inputs/cell_ids.txt`, `inputs/var_names.txt` (or equivalent), and the
   data file (h5ad/csv/parquet — format is the adapter's choice;
   zellkonverter/anndataR are recommended, not required).
4. `pywork_submit(script, args, env, params, jobdir)`.
5. `pywork_wait()` / `pywork_collect(job, schema)`.
6. Read the validated artifact back into the R object (e.g. `reducedDim<-`).

The Python script's job:

1. Read inputs from `inputs/` (cwd = jobdir).
2. Run the method.
3. Write every declared output under `artifacts/`.
4. For every **id-bearing** output, write `artifacts/<name>.ids` — one ID
   per line, in the output's row order. The validator rejects duplicates,
   unknown IDs, and (unless `subset_ok`) missing input IDs.
5. Write `manifest.json` at the **end** (it is the success marker).

## 2. manifest.json (required fields)

```json
{
  "job_id": "…", "adapter": "your-method", "adapter_version": "…",
  "python": "3.12.x",
  "packages": {"yourpkg": "…"},
  "device": "cpu|cuda",
  "params": {"…": "…"},
  "inputs": {"h5ad": {"path": "inputs/data.h5ad", "sha256": "…",
                      "n_obs": 0, "n_vars": 0}},
  "spatial": null,
  "outputs": [{"name": "latent", "path": "artifacts/latent.csv.gz",
               "kind": "reduced_dim", "id_file": "latent.ids",
               "subset_ok": false, "dims": {"n_rows": 0, "n_cols": 10}}],
  "timings": {"read_s": 0, "train_s": 0, "total_s": 0}
}
```

`outputs[].kind` is adapter-defined (`reduced_dim`, `table`,
`graph_edges`, `model`, …) but `name`, `path`, `id_file` are contractual.

## 3. Schema declaration

The R side builds a `pywork_schema()` describing what the method consumes
and produces; `pywork_collect(job, schema)` enforces it:

- `input_layer`: `"counts"` | `"normalized"` (enum; new layers = schema v2)
- `feature_id`: `"symbol"` | `"ensembl"` | `"index"`
- `matrix`: `"cells_x_features"` | `"features_x_cells"`
- `id_column`: name of the ID column
- `spatial`: `pywork_spatial(unit, coord_system, …)` or NULL — spatial
  adapters MUST declare it; non-spatial MUST NOT
- `outputs`: named list mirroring the manifest's declared outputs

## 4. Environments

`env` accepts: a python path, an env dir (`<env>/bin/python3`), a sclet env
name (`"sclet_gpu_env"`, …), or a pywork-managed env
(`pywork_env_create()`). **Never guess an environment** — the caller or the
adapter's package convention decides; record it in `params`.

## 5. Job semantics the adapter inherits for free

- `detach = TRUE` default: job survives R exit/kill; `pywork_attach()`
  reconnects by id/dir.
- Five-state machine; exit-0-without-manifest is `failed`, not `succeeded`.
- `pywork_cancel()`: SIGINT → grace → SIGKILL.
- Logs always land in `<jobdir>/logs/{stdout,stderr}.log`.

## 6. Testing requirements for a new adapter

- Positive: tiny synthetic object end-to-end (skip_on_cran + env guard).
- Negative: at least one mock manifest violating the ID contract must be
  rejected by `pywork_validate_manifest()`.
- Parity (recommended): same env/seed/epochs as any existing implementation;
  acceptance = cross-backend delta ≤ same-backend rerun delta (methods with
  stochastic training are NOT bit-reproducible — see
  `sclet-runs/pywork-parity/PARITY-REPORT.md`).

## 7. Versioning

Adapter `adapter_version` in the manifest should track the downstream
package version. pywork's contract is `schema_version = 1`; breaking the
manifest/ID contract requires a schema version bump, not silent drift.
