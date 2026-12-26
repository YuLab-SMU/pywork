"""Example pywork v2 adapter: passthrough to a third-party CLI.

The inputs are handed to an external tool as file paths, which writes its
own TSV into a scratch location. The adapter returns Path objects; the
runner promotes them to the contract paths, reads dims/IDs and writes the
manifest. This is the CellPhoneDB pattern.
"""
import csv
import shutil
from pathlib import Path


def run(job):
    scratch = Path("scratch")
    scratch.mkdir(exist_ok=True)
    with open(job.inputs["counts"], newline="") as f:
        rows = list(csv.reader(f))
    # Stand-in for a third-party CLI writing its own named output.
    raw = scratch / "third_party_results.tsv"
    with open(raw, "w", newline="") as f:
        w = csv.writer(f, delimiter="\t", lineterminator="\n")
        w.writerow(["id_interaction", "pvalue"])
        for row in rows[1:]:
            w.writerow([row[0], "0.01"])
    return {"results": raw}
