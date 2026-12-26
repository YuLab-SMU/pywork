"""Example pywork v2 adapter: matrix output bound to input IDs.

No argparse, no manifest writing, no .ids sidecar. The runner supplies
`job.inputs`, `job.params`, `job.input_ids`, etc., and writes manifest.json
from the returned output dict.

    def run(job):
        ...
        return {"latent": (matrix, ids)}
"""
import csv


def run(job):
    with open(job.inputs["data"], newline="") as f:
        rows = list(csv.reader(f))
    header, body = rows[0], rows[1:]
    scale = float(job.params.get("scale", 1.0))
    matrix = [[float(x) * scale for x in row[1:]] for row in body]
    ids = [row[0] for row in body]
    return {"latent": (matrix, ids)}
