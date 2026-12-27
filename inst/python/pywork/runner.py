"""Generic pywork v2 job runner.

Usage:
    python -m pywork.runner --contract contract.json

The contract (written by R's pywork_contract()) is the single source of
truth for a job's expectations: inputs, params, output descriptors, ID
contract and spatial metadata. An adapter is a plain Python function

    def run(job):
        ...
        return {"latent": (matrix, cell_ids)}

or, for third-party CLIs that write their own files (passthrough),

    def run(job):
        third_party(job.inputs["counts"], outdir=...)
        return {"pvalues": Path("artifacts/pvalues.txt")}

The runner handles input integrity, entry loading, output writing /
promotion, ID checks, dims checks, timings and manifest.json. Adapters
never write manifest.json or argparse boilerplate under v2.
"""
import argparse
import csv
import gzip
import hashlib
import importlib
import importlib.metadata
import importlib.util
import json
import shutil
import sys
import time
from pathlib import Path

from pywork.manifest import sha256_path, write_manifest


class Job:
    """The contract view handed to an adapter's run(job) function."""

    def __init__(self, contract, input_ids, jobdir):
        self.contract = contract
        self.jobdir = jobdir
        self.job_id = contract["job_id"]
        self.adapter = contract.get("adapter") or ""
        self.adapter_version = contract.get("adapter_version") or ""
        # Paths stay relative to the job dir so they can be handed straight
        # to third-party CLIs; cwd of the runner is always the job dir.
        self.inputs = {
            k: (v["path"] if isinstance(v["path"], str)
                else (v["path"][0] if len(v["path"]) == 1 else list(v["path"])))
            for k, v in contract.get("inputs", {}).items()
        }
        self.outputs = contract.get("outputs", {})
        self.params = dict(contract.get("params", {}))
        self.device = contract.get("device", "cpu")
        self.seed = contract.get("seed")
        self.spatial = contract.get("spatial")
        self.input_ids = input_ids
        # Opaque adapter-managed checkpoint directory. When the contract
        # declares resume_from, R materialised prior checkpoints here.
        self.checkpoints = Path(contract.get("checkpoints", "checkpoints"))
        self.resume_from = contract.get("resume_from")


def load_entry(entry):
    """Resolve 'path/to/adapter.py:run' or 'pkg.module:run'."""
    if ":" not in entry:
        raise ValueError(f"entry must be 'module:func' or 'file.py:func': {entry}")
    mod_part, func_name = entry.rsplit(":", 1)
    if not mod_part or not func_name:
        raise ValueError(f"malformed entry: {entry}")
    p = Path(mod_part)
    if mod_part.endswith(".py") or "/" in mod_part or "\\" in mod_part:
        if not p.is_absolute():
            p = Path.cwd() / p
        if not p.exists():
            raise FileNotFoundError(f"entry module not found: {p}")
        name = "_pywork_adapter_" + hashlib.sha1(str(p.resolve()).encode()).hexdigest()[:12]
        spec = importlib.util.spec_from_file_location(name, p)
        if spec is None or spec.loader is None:
            raise ImportError(f"cannot load entry module: {p}")
        mod = importlib.util.module_from_spec(spec)
        sys.modules[name] = mod
        spec.loader.exec_module(mod)
    else:
        mod = importlib.import_module(mod_part)
    fn = getattr(mod, func_name, None)
    if not callable(fn):
        raise AttributeError(f"entry function '{func_name}' not found in {mod_part}")
    return fn


def _open_text(path, mode="rt"):
    if str(path).endswith(".gz"):
        return gzip.open(path, mode + "t", newline="")
    return open(path, mode, newline="")


def _scalar(v):
    if hasattr(v, "item"):
        try:
            return v.item()
        except Exception:
            pass
    return v


def _as_rows(value):
    if hasattr(value, "to_numpy"):
        value = value.to_numpy()
    rows = []
    for row in value:
        if hasattr(row, "__len__") and not isinstance(row, (str, bytes)):
            rows.append([_scalar(x) for x in row])
        else:
            rows.append([_scalar(row)])
    return rows


def _col_names(value, ncols):
    if hasattr(value, "columns"):
        return [str(c) for c in value.columns]
    return [f"V{i + 1}" for i in range(ncols)]


def _column_ids(value, given_ids, spec, job):
    """Column IDs for an `ids = "input_cols"` output (cells as columns)."""
    if hasattr(value, "columns"):
        cols = [str(x) for x in value.columns]
    else:
        ncols = len(value[0]) if len(value) else 0
        cols = [f"V{i + 1}" for i in range(ncols)]
    if given_ids is not None and list(given_ids) != cols:
        raise ValueError(
            f"output '{spec.get('name')}': returned column IDs differ from table columns")
    if spec.get("ids") == "input_cols" and job.input_ids is not None:
        if cols != list(job.input_ids):
            raise ValueError(
                f"output '{spec.get('name')}': column IDs differ from input IDs "
                f"(got {len(cols)}, expected {len(job.input_ids)})")
    return cols


def _write_table(value, ids, out_path, spec, given_ids=None, job=None):
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    if spec.get("format") == "json":
        out_path.write_text(json.dumps(
            value, default=lambda o: str(o), ensure_ascii=False))
        return
    if spec.get("format") == "parquet":
        try:
            import pandas as pd
        except ImportError as e:
            raise RuntimeError("format='parquet' requires pandas and pyarrow") from e
        rows = _as_rows(value)
        ncols = len(rows[0]) if rows else 0
        df = pd.DataFrame(rows, columns=_col_names(value, ncols))
        has_ids = ids is not None and len(ids) > 0
        if has_ids and len(ids) != len(df):
            raise ValueError(
                f"output '{spec.get('name')}': {len(ids)} IDs for {len(df)} rows")
        if spec.get("ids") == "input_cols":
            col_ids = _column_ids(value, given_ids, spec, job)
            feat = ([str(x) for x in value.index]
                    if hasattr(value, "index") and len(value.index) == len(df)
                    else [f"V{i + 1}" for i in range(len(df))])
            df.insert(0, "feature", feat)
            df.columns = ["feature"] + [str(x) for x in col_ids]
        elif has_ids:
            id_name = spec.get("id_col") if isinstance(spec.get("id_col"), str) else "id"
            if id_name not in df.columns:
                df.insert(0, id_name, [str(x) for x in ids])
        df.to_parquet(out_path, index=False)
        return
    sep = "\t" if spec.get("format") == "tsv" else ","
    rows = _as_rows(value)
    ncols = len(rows[0]) if rows else 0
    header = _col_names(value, ncols)
    has_ids = ids is not None and len(ids) > 0
    if has_ids and len(ids) != len(rows):
        raise ValueError(
            f"output '{spec.get('name')}': {len(ids)} IDs for {len(rows)} rows")
    if spec.get("ids") == "input_cols":
        col_ids = _column_ids(value, given_ids, spec, job)
        with _open_text(out_path, "wt") as f:
            w = csv.writer(f, delimiter=sep, lineterminator="\n")
            w.writerow([""] + [str(x) for x in col_ids])
            for row in rows:
                w.writerow(row)
        return
    with _open_text(out_path, "wt") as f:
        w = csv.writer(f, delimiter=sep, lineterminator="\n")
        w.writerow(([""] if has_ids else []) + header)
        for i, row in enumerate(rows):
            w.writerow(([str(ids[i])] if has_ids else []) + row)


def _promote(src, dst):
    src, dst = Path(src), Path(dst)
    if src.resolve() == dst.resolve():
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)


def _read_ids(path, spec):
    """Read row IDs from a produced table (no sidecar needed in v2)."""
    if spec.get("format") == "parquet":
        import pyarrow.parquet as pq
        schema = pq.ParquetFile(path).schema_arrow
        id_col = spec.get("id_col")
        name = id_col if isinstance(id_col, str) else (
            schema.field(0).name if isinstance(id_col, int) else
            ("id" if "id" in schema.names else schema.field(0).name))
        if name not in schema.names:
            raise ValueError(f"output '{spec.get('name')}': id_col '{name}' not in parquet")
        return [str(x.as_py()) for x in pq.read_table(path, columns=[name])[name]]
    id_col = spec.get("id_col")
    with _open_text(path, "rt") as f:
        r = csv.reader(f, delimiter="\t" if spec.get("format") == "tsv" else ",")
        try:
            header = next(r)
        except StopIteration:
            return []
        if isinstance(id_col, int):
            idx = id_col
        elif isinstance(id_col, str):
            if id_col not in header:
                raise ValueError(
                    f"output '{spec.get('name')}': id_col '{id_col}' not in header")
            idx = header.index(id_col)
        else:
            idx = 0
        out = []
        for row in r:
            if row:
                if idx >= len(row):
                    raise ValueError(
                        f"output '{spec.get('name')}': row missing ID column {idx}")
                out.append(str(row[idx]))
        return out


def _read_col_ids(path, spec):
    """Read column IDs from an `ids = "input_cols"` artifact."""
    if spec.get("format") == "parquet":
        import pyarrow.parquet as pq
        names = pq.ParquetFile(path).schema_arrow.names
    else:
        with _open_text(path, "rt") as f:
            r = csv.reader(f, delimiter="\t" if spec.get("format") == "tsv" else ",")
            try:
                names = next(r)
            except StopIteration:
                names = []
    return [str(x) for x in names[1:]] if names else []


def _dims(path, spec):
    """(n_rows, n_cols) from a table artifact; n_cols excludes the ID column."""
    if spec.get("format") == "json":
        return None, None
    if spec.get("format") == "parquet":
        import pyarrow.parquet as pq
        md = pq.ParquetFile(path).metadata
        schema = pq.ParquetFile(path).schema_arrow
        id_col = spec.get("id_col")
        has_id = (spec.get("ids") is not None or id_col is not None or
                  schema.field(0).name == "id")
        return md.num_rows, max(md.num_columns - (1 if has_id else 0), 0)
    id_col = spec.get("id_col")
    with _open_text(path, "rt") as f:
        r = csv.reader(f, delimiter="\t" if spec.get("format") == "tsv" else ",")
        try:
            header = next(r)
        except StopIteration:
            return 0, 0
        # First column holds row IDs whenever the output has an ID contract,
        # an explicit id_col, or an empty leading header field.
        has_id = (spec.get("ids") is not None or id_col is not None or
                  header[0] == "")
        n_cols = max(len(header) - (1 if has_id else 0), 0)
        n_rows = sum(1 for row in r if row)
        return n_rows, n_cols


def _resolve_output(value, name, spec, job):
    """Normalise an adapter's return value into a file at the contract path."""
    dst = Path(spec["path"])
    ids_mode = spec.get("ids")  # "input" | "self" | None
    given_ids = None
    if isinstance(value, tuple) and len(value) == 2:
        value, given_ids = value
        given_ids = list(given_ids)
    if ids_mode == "input":
        if job.input_ids is None:
            raise ValueError(
                f"output '{name}': contract requires input IDs but none available")
        if given_ids is not None and given_ids != list(job.input_ids):
            raise ValueError(
                f"output '{name}': returned IDs differ from input IDs")
        ids = job.input_ids
    elif ids_mode == "self":
        ids = given_ids
        if ids is None and hasattr(value, "index"):
            ids = [str(x) for x in value.index]
    else:
        ids = None

    if ids_mode == "input_cols" and job.input_ids is not None and \
            not isinstance(value, (str, Path)) and hasattr(value, "columns"):
        cols = [str(x) for x in value.columns]
        if len(set(cols)) != len(cols) or set(cols) != set(job.input_ids):
            raise ValueError(
                f"output '{name}': column IDs differ from input IDs "
                f"(got {len(cols)}, expected {len(job.input_ids)})")
        value = value[[c for c in job.input_ids]]

    if isinstance(value, (str, Path)):
        _promote(value, dst)
        return ids
    _write_table(value, ids, dst, spec, given_ids=given_ids, job=job)
    return ids


def main():
    ap = argparse.ArgumentParser(description="pywork v2 generic job runner")
    ap.add_argument("--contract", default="contract.json")
    a = ap.parse_args()

    t_start = time.time()
    jobdir = Path.cwd()
    contract = json.loads(Path(a.contract).read_text())
    if int(contract.get("contract_version", 0)) != 2:
        raise SystemExit("runner requires contract_version = 2")

    # Input integrity: every declared input must exist and match its sha256.
    for name, desc in contract.get("inputs", {}).items():
        paths = [desc["path"]] if isinstance(desc["path"], str) else desc["path"]
        wants = ([desc["sha256"]] if isinstance(desc.get("sha256"), str)
                 else (desc.get("sha256") or [None] * len(paths)))
        for p_str, want in zip(paths, wants):
            p = Path(p_str)
            if not p.exists():
                raise SystemExit(f"declared input '{name}' missing: {p}")
            if want and sha256_path(p) != want:
                raise SystemExit(f"declared input '{name}' sha256 mismatch: {p}")
    t_load = time.time() - t_start

    input_ids = None
    id_desc = contract.get("input_ids_path")
    if id_desc:
        id_path = Path(id_desc["path"] if isinstance(id_desc, dict) else id_desc)
        if not id_path.exists():
            raise SystemExit(f"declared input_ids missing: {id_path}")
        input_ids = [line for line in id_path.read_text().splitlines() if line != ""]
        expected_count = (id_desc.get("count") if isinstance(id_desc, dict)
                          else contract.get("input_ids_count"))
        if expected_count is not None and len(input_ids) != int(expected_count):
            raise SystemExit("input_ids count mismatch")

    job = Job(contract, input_ids, jobdir)
    # Environment gate: verify declared modules import in THIS interpreter
    # before an expensive method starts (pip install success is not proof).
    env_report = {
        "python": sys.version.split()[0],
        "platform": sys.platform,
        "executable": sys.executable,
        "modules": {},
    }
    for mod in contract.get("env_verify", []) or []:
        try:
            m = importlib.import_module(mod)
            env_report["modules"][mod] = getattr(m, "__version__", "ok")
        except Exception as e:
            raise SystemExit(
                f"env_verify: module '{mod}' cannot be imported in "
                f"{sys.executable}: {type(e).__name__}: {e}")
    run = load_entry(contract["entry"])
    t0 = time.time()
    produced = run(job)
    t_run = time.time() - t0
    if not isinstance(produced, dict):
        raise SystemExit("adapter run(job) must return a dict of outputs")

    outputs_spec = contract.get("outputs", {})
    if set(produced) != set(outputs_spec):
        raise SystemExit(
            f"adapter outputs {sorted(produced)} != contract outputs {sorted(outputs_spec)}")
    t_write = time.time()
    manifest_outputs = []
    assert_ids = {}
    for name, spec in outputs_spec.items():
        returned_ids = _resolve_output(produced[name], name, spec, job)
        path = Path(spec["path"])
        if not path.exists():
            raise SystemExit(f"output '{name}' not on disk: {path}")
        n_rows, n_cols = _dims(path, spec)
        if n_rows is not None:
            min_rows = spec.get("min_rows")
            if min_rows is not None and n_rows < int(min_rows):
                raise SystemExit(
                    f"output '{name}' has {n_rows} rows, contract requires >= {min_rows}")
            want_cols = spec.get("n_cols")
            if want_cols is not None and n_cols != int(want_cols):
                raise SystemExit(
                    f"output '{name}' has {n_cols} columns, contract requires {want_cols}")
        ids_mode = spec.get("ids")
        id_check = None
        if ids_mode == "input":
            got = _read_ids(path, spec)
            if got != list(job.input_ids):
                raise SystemExit(
                    f"output '{name}' row IDs differ from input IDs "
                    f"(got {len(got)}, expected {len(job.input_ids)})")
            id_check = "input"
            assert_ids[name] = got
        elif ids_mode == "input_cols":
            got = _read_col_ids(path, spec)
            if got != list(job.input_ids):
                raise SystemExit(
                    f"output '{name}' column IDs differ from input IDs "
                    f"(got {len(got)}, expected {len(job.input_ids)})")
            id_check = "input_cols"
            assert_ids[name] = got
        elif ids_mode == "self":
            got = _read_ids(path, spec)
            if not got:
                raise SystemExit(f"output '{name}' declares self IDs but none found")
            id_check = "self"
            assert_ids[name] = got
        manifest_outputs.append({
            "name": name,
            "path": str(path).replace("\\", "/"),
            "format": spec.get("format"),
            "dims": (None if n_rows is None else
                     {"n_rows": n_rows, "n_cols": n_cols}),
            "id_check": id_check,
        })
    t_write = time.time() - t_write

    packages = {}
    for pkg in contract.get("packages", []):
        try:
            packages[pkg] = importlib.metadata.version(pkg)
        except Exception:
            packages[pkg] = "unknown"

    write_manifest(
        contract.get("manifest", "manifest.json"),
        adapter=contract.get("adapter") or contract["entry"],
        adapter_version=contract.get("adapter_version", ""),
        device=contract.get("device", "cpu"),
        params=contract.get("params", {}),
        inputs=contract.get("inputs", {}),
        outputs=manifest_outputs,
        spatial=contract.get("spatial"),
        packages=packages,
        timings={"load_s": round(t_load, 3), "run_s": round(t_run, 3),
                 "write_s": round(t_write, 3),
                 "total_s": round(time.time() - t_start, 3)},
        job_id=contract["job_id"],
        extra={"contract_version": 2, "env": env_report,
               "resume_from": contract.get("resume_from")},
    )
    print("JOB_DONE", json.dumps({k: v["dims"] for k, v in
                                  zip(outputs_spec, manifest_outputs)}))


if __name__ == "__main__":
    main()
