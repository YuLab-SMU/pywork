"""manifest.json writer for pywork adapters (contract schema_version 1).

Usage:
    from pywork.manifest import write_manifest, sha256_file, rel_path

    write_manifest(
        a.manifest,
        adapter="my-method",
        adapter_version=__version__,
        device=a.device,
        params={"epochs": epochs_resolved, "seed": a.seed},
        inputs={"data_h5ad": {"path": rel_path(a.data),
                             "sha256": sha256_file(a.data),
                             "n_rows": adata.n_obs, "n_cols": adata.n_vars}},
        outputs=[{"name": "latent", "path": rel_path(a.out),
                  "id_file": "latent.ids",
                  "subset_ok": False,
                  "dims": {"n_rows": int(latent.shape[0]),
                           "n_cols": int(latent.shape[1])}}],
        timings={"train_s": round(t_train, 3),
                 "total_s": round(time.time() - t0, 3)},
    )
"""
import hashlib
import json
import sys
from pathlib import Path


def sha256_file(path, chunk=1 << 20):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(chunk), b""):
            h.update(b)
    return h.hexdigest()


def sha256_path(path):
    """SHA-256 of a file, or a stable composite hash of a directory's files."""
    p = Path(path)
    if p.is_file():
        return sha256_file(p)
    if not p.is_dir():
        raise FileNotFoundError(f"sha256_path: not found: {p}")
    h = hashlib.sha256()
    for f in sorted(x for x in p.rglob("*") if x.is_file()):
        rel = f.relative_to(p).as_posix()
        h.update(f"{rel}:{sha256_file(f)}\n".encode("utf-8"))
    return h.hexdigest()


def rel_path(path):
    """Path relative to the job dir (cwd); falls back to absolute."""
    try:
        return str(Path(path).resolve().relative_to(Path.cwd().resolve()))
    except ValueError:
        return str(path)


def write_manifest(path, *, adapter, adapter_version="0.1.0", device="cpu",
                   params=None, inputs=None, outputs=None, spatial=None,
                   packages=None, timings=None, job_id=None, extra=None,
                   schema_version=1):
    """Write contract manifest.json. Returns the manifest dict.

    Required contract fields (job_id, adapter, python, outputs) are always
    populated; adapter_version/python/packages/device/params/inputs/
    spatial/outputs/timings are the adapter's provenance payload.
    """
    wd = Path.cwd()
    manifest = {
        "job_id": job_id or wd.name,
        "adapter": adapter,
        "adapter_version": adapter_version,
        "schema_version": int(schema_version),
        "python": sys.version.split()[0],
        "packages": packages or {},
        "device": device,
        "params": params or {},
        "inputs": inputs or {},
        "spatial": spatial,
        "outputs": outputs or [],
        "timings": timings or {},
    }
    if extra:
        manifest.update(extra)
    # The manifest is the success marker: refuse to write it while a
    # declared output (or its .ids sidecar) is not on disk yet, so an
    # adapter that writes the manifest too early fails loudly here.
    for o in manifest["outputs"]:
        p = o.get("path")
        if p and not Path(p).exists():
            raise FileNotFoundError(
                f"write_manifest: declared output missing: {p}")
        idf = o.get("id_file")
        if idf and not (Path("artifacts") / idf).exists():
            raise FileNotFoundError(
                f"write_manifest: declared id_file missing: artifacts/{idf}")
    Path(path).write_text(json.dumps(manifest, indent=2))
    return manifest
