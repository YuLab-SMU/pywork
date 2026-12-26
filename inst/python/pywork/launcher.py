"""pywork job launcher: run an adapter script and record its exit code.

Invoked by pywork_submit as:  python launcher.py <adapter.py> [args...]

Runs the adapter in a child process (same interpreter), forwards
SIGINT/SIGTERM to it, writes the child pid to logs/child.pid and, when the
child exits, its exit code to logs/exit_code. The launcher then exits with
the same code.

Why: a detached job keeps running after R exits or is killed, so R cannot
observe its exit status. Without the recorded code, attach() could only
infer success from manifest.json being present. With logs/exit_code the
reconciliation is exact: manifest present AND exit code 0 (or unknown for
older jobs) is success; a non-zero exit code is failure even if a manifest
was written.
"""
import os
import signal
import subprocess
import sys
from pathlib import Path


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("usage: launcher.py <script> [args...]\n")
        sys.exit(2)
    script, args = sys.argv[1], sys.argv[2:]
    logs = Path("logs")
    logs.mkdir(parents=True, exist_ok=True)

    # Pass the standard streams explicitly: on Windows the child does not
    # reliably inherit the launcher's redirected handles otherwise, and its
    # stderr would vanish from logs/stderr.log.
    child = subprocess.Popen([sys.executable, script, *args],
                             stdin=sys.stdin, stdout=sys.stdout,
                             stderr=sys.stderr)
    (logs / "child.pid").write_text(f"{child.pid}\n")

    def forward(signum, frame):
        try:
            if os.name == "nt":
                # Windows cannot deliver SIGINT/SIGTERM to another process;
                # terminate the child instead (cancel degrades to a hard
                # terminate on Windows).
                child.terminate()
            else:
                child.send_signal(signum)
        except Exception:
            pass

    signal.signal(signal.SIGINT, forward)
    signal.signal(signal.SIGTERM, forward)

    rc = child.wait()
    code = rc if rc >= 0 else 128 - rc
    try:
        (logs / "exit_code").write_text(f"{code}\n")
    except OSError:
        pass
    sys.exit(code)


if __name__ == "__main__":
    main()
