# pywork adapter authoring protocol (v2)

pywork is a **protocol + runtime**, not a method library. It provides the
job lifecycle, the file contract, the schema validator, environment
resolution, and — since 0.1.0.006 — a one-call pipeline API that removes
most of the boilerplate. **Adapters live in downstream packages** — the
package that owns the method ships its own R function and Python script.

Reference implementations (in sclet):

- `sclet:::sclet_pywork_run_scvi` + `inst/adapters/scvi_job.py`
  (single-cell; h5ad in / latent csv.gz out)
- `sclet:::sclet_pywork_run_c2l` + `inst/adapters/c2l_job.py`
  (spatial deconvolution; two h5ad inputs / abundance table out —
  first `kind = "table"` output and first multi-hour GPU job)
- `sclet:::sclet_pywork_cpidb` + `inst/adapters/cpidb_job.py`
  (CellPhoneDB; CSV inputs / interaction tables out — first adapter
  whose outputs carry NO row IDs, exercising the `id_file = NULL`
  contract path)

## 0. The easy path: `pywork_run()`

For most adapters the entire R-side job is:

```r
yourpkg_run_method <- function(object, ..., env = "yourpkg_method_env",
                               wait = TRUE) {
    # ... validate input, subset, write inputs/*.h5ad + ids files ...
    res <- pywork::pywork_run(
        script   = system.file("adapters", "method_job.py",
                               package = "yourpkg", mustWork = TRUE),
        args     = c("--data", "inputs/data.h5ad",
                     "--out",  "artifacts/result.csv.gz",
                     "--ids",  "artifacts/result.ids",
                     "--manifest", "manifest.json"),
        env      = env,
        params   = list(adapter = "method", seed = seed, ...),
        schema   = yourpkg_schema(),          # see §3; NULL = passthrough
        input_ids = cell_ids,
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
3. `pywork_submit()`/`pywork_run()` creates `<jobdir>/{inputs,artifacts,
   logs}/` automatically — write inputs into `inputs/`:
   - data files (h5ad/csv/parquet — adapter's choice;
     zellkonverter/anndataR recommended, not required)
   - ID files (see §2 naming)
4. Pass `params` for provenance (seed, epochs, device, method-specific
   knobs). These are the **requested** values; the manifest records the
   **resolved** values — see §4.
5. Read artifacts back with `pywork_read_table()`/`pywork_read_matrix()`
   (`ids=` re-indexes rows and fails loudly on missing IDs).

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
    input_layer = "counts",                    # enum; new layers = schema v2
    feature_id  = "index",                     # "symbol"|"ensembl"|"index"
    matrix      = "cells_x_features",          # orientation claim
    id_column   = "cell_id",                   # name of the ID column
    spatial     = NULL,                        # see below
    outputs     = list(
        latent = list(kind = "reduced_dim", id_file = "latent.ids"),
        deconv = list(kind = "table",      id_file = "deconv.ids")))
```

- `kind` is adapter-defined (`reduced_dim`, `table`, `graph_edges`,
  `model`, …) — free-form but should be documented per adapter.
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
  `pywork_spatial(unit = "um", coord_system = "...", ...)` and the
  manifest must echo it — unit/coord mismatches are rejected.
- `schema = NULL` in `pywork_run()`/`pywork_collect()` = passthrough
  mode: manifest + artifact existence still verified, no ID rules —
  for outputs with no row IDs.

## 4. manifest.json (required fields)

```json
{
  "job_id": "…", "adapter": "your-method", "adapter_version": "…",
  "python": "3.12.x",
  "packages": {"yourpkg": "…"},
  "device": "cpu|cuda",
  "params": {"…": "…"},
  "inputs": {"data_h5ad": {"path": "inputs/data.h5ad", "sha256": "…",
                           "n_rows": 0, "n_cols": 0}},
  "spatial": null,
  "outputs": [{"name": "latent", "path": "artifacts/latent.csv.gz",
               "kind": "reduced_dim", "id_file": "latent.ids",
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

**`inputs.*.n_rows`/`n_cols` (or legacy `n_obs`/`n_vars`)** describe the
file's own dimensions in its own orientation — for an AnnData h5ad that
is obs x vars; for a genes x cells CSV it is genes x cells. They are
provenance for audit, not a contract claim the validator enforces.

## 5. Environments

`env` accepts: python path, env dir, sclet env name, or pywork-managed
env (`pywork_env_create()`). **Never guess an environment** — the
adapter's package convention decides; record the resolved interpreter
in manifest `python` and the env spec in `job.json.params`/adapter
params.

## 6. Job semantics adapters inherit

- `detach = TRUE` default: survives R exit/kill; `pywork_attach()`
  reconnects by id/dir.
- Five-state machine; exit-0-without-manifest is `failed`.
- `pywork_cancel()`: SIGINT → grace → SIGKILL.
- `pywork_failure_reason()`: status + exit code + stderr tail in one
  string — use it in adapter error paths.
- Logs always in `<jobdir>/logs/`.

## 7. Testing requirements

- Positive: tiny synthetic object end-to-end (skip_on_cran + env guard).
- Negative: ≥1 mock manifest violating the ID contract must be rejected
  by `pywork_validate_manifest()`.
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
