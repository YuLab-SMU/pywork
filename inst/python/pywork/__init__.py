"""pywork python helpers — auto-injected into every pywork job's PYTHONPATH.

Adapter scripts can `import pywork.manifest` / `import pywork.cli` without
any path setup: pywork_submit() puts this directory on PYTHONPATH for the
child process. These helpers encode the manifest.json contract so adapters
do not hand-assemble it.
"""
__version__ = "0.1.0"
