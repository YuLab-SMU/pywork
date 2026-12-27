"""Example pywork v2 adapter: column-oriented output + checkpoint/resume.

Demonstrates two generic protocol features needed by heavy multi-stage
methods: `ids = "input_cols"` (feature x input-ID columns) and
`job.checkpoints` (adapter-managed, opaque resume state).

    def run(job):
        ...
        return {"auc": df}   # df.columns == job.input_ids
"""
import time
from pathlib import Path


def run(job):
    cp = Path(job.checkpoints)
    cp.mkdir(exist_ok=True)
    step1 = cp / "step1.txt"
    if step1.exists():
        scale = float(step1.read_text().strip())
    else:
        scale = float(job.params.get("scale", 1.0))
        time.sleep(0.05)
        step1.write_text(str(scale))
    # features x cells DataFrame (columns must equal job.input_ids)
    import pandas as pd
    cols = list(job.input_ids)
    return {"auc": pd.DataFrame(
        [[scale * (i + 1) for i in range(len(cols))],
         [scale * 2 * (i + 1) for i in range(len(cols))]],
        index=["reg1", "reg2"], columns=cols)}
