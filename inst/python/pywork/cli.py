"""Standard CLI flags every pywork adapter script should accept.

    from pywork.cli import base_parser
    p = base_parser("my-method adapter")
    p.add_argument("--data", required=True)
    p.add_argument("--epochs", type=int, default=None)
    a = p.parse_args()

base_parser() supplies the contract-level flags:
    --manifest PATH        where to write manifest.json (default manifest.json)
    --device cpu|cuda      execution device (default cpu)
    --seed N               RNG seed (default 1)
    --adapter-version STR  adapter version recorded into manifest
Domain flags (--data/--out/--ids/...) are adapter-specific.
"""
import argparse


def base_parser(description=None):
    p = argparse.ArgumentParser(description=description)
    p.add_argument("--manifest", default="manifest.json",
                   help="where to write manifest.json (default: %(default)s)")
    p.add_argument("--device", default="cpu",
                   help="execution device (default: %(default)s)")
    p.add_argument("--seed", type=int, default=1,
                   help="RNG seed (default: %(default)s)")
    p.add_argument("--adapter-version", default="0.1.0",
                   help="adapter version recorded in manifest")
    return p
