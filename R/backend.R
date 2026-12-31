# Execution backends for pywork jobs.
#
# A backend owns four operations: submit a launcher command into a job dir,
# report whether the job is alive, cancel it, and describe itself for
# provenance. "local" uses processx (the original behaviour). "slurm" uses
# sbatch/squeue/scancel.
#
# Contract assumption: the job directory is visible to the compute node under
# the same path (shared filesystem). The launcher still writes logs/child.pid
# and logs/exit_code there, so attach/status/collect need no backend-specific
# knowledge beyond liveness and cancellation.

#' List available execution backends
#'
#' **`"local"` is the right choice in almost all cases**, including when R
#' itself is started by Slurm (`sbatch run.R` / `srun Rscript run.R`): the
#' launcher and its Python child stay inside the same allocation/cgroup, so
#' they inherit the CPU, memory, GPU and node limits, and `scancel` of the
#' outer job kills the whole tree. Submitting a second `sbatch` from inside
#' an allocation would double-charge resources and is an anti-pattern.
#'
#' `"slurm"` is an escape hatch for a different topology: R runs on a
#' **login/submit node outside any allocation** and wants to hand a long
#' job to a compute node asynchronously, then return (or reconnect later
#' from another node with [pywork_attach()]). It uses `sbatch` /
#' `squeue` / `scancel` with `--parsable` to record the cluster job id.
#'
#' Both cases require the job directory (and, for `"slurm"`, the Python
#' interpreter path) to be visible to the compute node under the same
#' absolute path — a shared filesystem. pywork does not schedule, retry or
#' build dependency DAGs; resource management belongs to the caller.
#'
#' @return Character vector of backend names.
#' @export
pywork_backends <- function() c("local", "slurm")

.pywork_backend_names <- pywork_backends

# backend spec: a scalar name, or a list(name=..., <options>)
.pywork_backend_spec <- function(backend) {
    if (is.null(backend)) return(list(name = "local"))
    if (is.character(backend) && length(backend) == 1L) {
        return(list(name = backend))
    }
    if (is.list(backend) && is.character(backend$name) &&
        length(backend$name) == 1L) {
        return(backend)
    }
    stop("pywork: 'backend' must be a name or list(name = ..., ...)",
         call. = FALSE)
}

.pywork_backend_validate <- function(spec) {
    spec <- .pywork_backend_spec(spec)
    if (!spec$name %in% .pywork_backend_names()) {
        stop("pywork: unknown backend '", spec$name, "'; available: ",
             paste(.pywork_backend_names(), collapse = ", "), call. = FALSE)
    }
    if (identical(spec$name, "slurm") && !nzchar(Sys.which("sbatch"))) {
        stop("pywork: backend 'slurm' needs 'sbatch' on PATH", call. = FALSE)
    }
    invisible(spec)
}

# ---- hooks ------------------------------------------------------------------

# Returns a list with `pid` (an OS pid used as the launcher pid for local
# jobs; NA for remote jobs) and optional `backend_info` for job.json.
.pywork_backend_submit <- function(spec, cmd, jobdir, out_f, err_f, detach) {
    if (identical(spec$name, "slurm")) {
        # Prefer an interpreter resolvable on the compute node: an explicit
        # `python` in the backend spec, else the env's interpreter if it is
        # an absolute path on a shared filesystem (envdir), else "python3"
        # (the cluster's module/venv must provide the dependencies).
        spec$python <- spec$python %||% cmd[[1]]
        return(.pywork_slurm_submit(spec, cmd[-1], jobdir, out_f, err_f))
    }
    proc <- processx::process$new(
        cmd[[1]], cmd[-1],
        stdout = out_f, stderr = err_f,
        env = .pywork_clean_env(NULL),
        wd = jobdir,
        cleanup = !isTRUE(detach)
    )
    list(proc = proc, pid = proc$get_pid(),
         backend_info = list(name = "local"))
}

.pywork_backend_alive <- function(ref, js) {
    name <- js$backend$name %||% "local"
    if (identical(name, "slurm")) {
        return(.pywork_slurm_alive(ref, js))
    }
    .pywork_pid_alive(ref$pid) || .pywork_child_alive(ref$dir)
}

.pywork_backend_cancel <- function(ref, js, sig) {
    name <- js$backend$name %||% "local"
    if (identical(name, "slurm")) {
        return(.pywork_slurm_cancel(ref, js, sig))
    }
    .pywork_signal_ref(ref, sig)
}

# ---- Slurm backend ----------------------------------------------------------

.pywork_slurm_sbatch_args <- function(spec) {
    as.character(spec$sbatch_args %||% character())
}

.pywork_slurm_submit <- function(spec, cmd, jobdir, out_f, err_f) {
    # A shell wrapper keeps the launcher semantics (cwd, stream redirection,
    # environment sanitation) identical to the local backend. sbatch executes
    # it on the compute node; the wrapper's own pid is not known to R, so
    # liveness comes from squeue via the recorded job id.
    sh <- file.path(jobdir, "logs", "slurm_job.sh")
    py <- spec$python %||% "python3"
    lines <- c(
        "#!/bin/sh",
        paste0("cd ", shQuote(jobdir)),
        "unset LD_LIBRARY_PATH PYTHONHOME PYTHONPATH",
        paste0("exec ", shQuote(py), " ",
               paste(shQuote(cmd), collapse = " "),
               " > ", shQuote(out_f), " 2> ", shQuote(err_f)))
    writeLines(lines, sh)
    Sys.chmod(sh, "0755")
    args <- c(.pywork_slurm_sbatch_args(spec),
              "--job-name", paste0("pywork-", basename(jobdir)),
              "--output", out_f, "--error", err_f,
              "--parsable", sh)
    out <- suppressWarnings(system2("sbatch", args, stdout = TRUE,
                                    stderr = TRUE))
    status <- attr(out, "status") %||% 0L
    if (!identical(as.integer(status), 0L)) {
        stop("pywork: sbatch failed (status ", status, "): ",
             paste(out, collapse = "\n"), call. = FALSE)
    }
    # --parsable prints "jobid" or "jobid;cluster"
    jid <- sub(";.*$", "", trimws(paste(out, collapse = "")))
    if (!grepl("^[0-9]+$", jid)) {
        stop("pywork: could not parse sbatch job id from: ",
             paste(out, collapse = " "), call. = FALSE)
    }
    writeLines(jid, file.path(jobdir, "logs", "slurm_jobid"))
    list(proc = NULL, pid = NA_integer_,
         backend_info = list(name = "slurm", jobid = jid,
                             python = spec$python,
                             sbatch_args = .pywork_slurm_sbatch_args(spec),
                             submit_script = "logs/slurm_job.sh"))
}

.pywork_slurm_jobid <- function(ref, js) {
    jid <- js$backend$jobid %||% NULL
    if (!is.null(jid)) return(as.character(jid))
    f <- file.path(ref$dir, "logs", "slurm_jobid")
    if (file.exists(f)) trimws(readLines(f, n = 1L, warn = FALSE)) else NULL
}

# States that mean the Slurm job can still produce results.
.pywork_slurm_pending_states <- c(
    "PENDING", "CONFIGURING", "RUNNING", "COMPLETING", "RESIZING",
    "SUSPENDED", "REQUEUE_FED", "REQUEUE_HOLD", "REQUEUED", "STAGE_OUT")

.pywork_slurm_alive <- function(ref, js) {
    jid <- .pywork_slurm_jobid(ref, js)
    if (is.null(jid) || !nzchar(jid)) return(FALSE)
    if (!nzchar(Sys.which("squeue"))) {
        # No Slurm client here: the only trustworthy signal is the launcher's
        # exit_code file, written on the compute node into the shared job dir.
        # Never probe the local pid space — child.pid belongs to the compute
        # node and a colliding local pid would be a false positive.
        return(is.null(.pywork_read_exit_code(ref$dir)))
    }
    out <- suppressWarnings(system2("squeue",
        c("-j", shQuote(jid), "-h", "-o", "%T"),
        stdout = TRUE, stderr = FALSE))
    st <- trimws(paste(out, collapse = ""))
    # An unknown/dead job id makes squeue exit non-zero with empty output:
    # the job is gone (completed and purged), not alive.
    if (!nzchar(st)) return(FALSE)
    toupper(st) %in% .pywork_slurm_pending_states
}

.pywork_slurm_cancel <- function(ref, js, sig) {
    jid <- .pywork_slurm_jobid(ref, js)
    if (!nzchar(Sys.which("scancel"))) return(invisible(NULL))
    if (!is.null(jid) && nzchar(jid)) {
        suppressWarnings(system2("scancel", shQuote(jid),
                                 stdout = FALSE, stderr = FALSE))
    }
    invisible(NULL)
}
