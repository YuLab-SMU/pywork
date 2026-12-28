# ---- pid liveness (cross-platform) ------------------------------------------

# ps first (works on Linux, macOS and Windows); /proc or ps(1) fallback.
.pywork_pid_alive <- function(pid) {
    if (is.null(pid) || length(pid) == 0 || is.na(pid)) return(FALSE)
    pid <- as.integer(pid)
    if (pid <= 0L) return(FALSE)
    if (requireNamespace("ps", quietly = TRUE)) {
        h <- tryCatch(ps::ps_handle(pid), error = function(e) NULL)
        if (is.null(h)) return(FALSE)
        return(isTRUE(tryCatch(ps::ps_is_running(h),
                               error = function(e) FALSE)))
    }
    if (dir.exists("/proc")) {
        return(dir.exists(file.path("/proc", as.character(pid))))
    }
    out <- tryCatch(
        system2("ps", c("-p", as.character(pid), "-o", "pid="),
                stdout = TRUE, stderr = FALSE),
        error = function(e) character())
    length(out) > 0 && nzchar(paste(out, collapse = ""))
}

# Send a signal to a pid (used by attach()-ed refs for cancel).
# POSIX: SIGINT/SIGTERM/SIGKILL via ps_send_signal. Windows has no
# signal delivery to another process: ps_terminate (TerminateProcess)
# is used for every signal, so cancel on Windows is a hard terminate.
.pywork_signal <- function(pid, sig = c("INT", "TERM", "KILL")) {
    sig <- match.arg(sig)
    pid <- as.integer(pid)
    if (requireNamespace("ps", quietly = TRUE)) {
        h <- tryCatch(ps::ps_handle(pid), error = function(e) NULL)
        if (!is.null(h)) {
            ok <- tryCatch({
                if (isTRUE(ps::ps_os_type()[["WINDOWS"]])) {
                    ps::ps_terminate(h)
                } else {
                    ps::ps_send_signal(h, switch(sig, INT = 2L, TERM = 15L,
                                                 KILL = 9L))
                }
                TRUE
            }, error = function(e) FALSE)
            if (ok) return(invisible(NULL))
        }
    }
    if (.Platform$OS.type == "windows") {
        system2("taskkill", c("/PID", as.character(pid), "/F"),
                stdout = FALSE, stderr = FALSE)
    } else {
        system2("/bin/kill", c(paste0("-", sig), as.character(pid)),
                stdout = FALSE, stderr = FALSE)
    }
    invisible(NULL)
}

# Exit code / child pid recorded by the job launcher (inst/python/pywork/
# launcher.py) so a detached job's fate is known even after R is gone.
.pywork_read_exit_code <- function(dir) {
    f <- file.path(dir, "logs", "exit_code")
    if (!file.exists(f)) return(NULL)
    v <- suppressWarnings(as.integer(trimws(readLines(f, 1, warn = FALSE))))
    if (!length(v) || is.na(v)) NULL else v
}

.pywork_child_pid <- function(dir) {
    f <- file.path(dir, "logs", "child.pid")
    if (!file.exists(f)) return(NULL)
    v <- suppressWarnings(as.integer(trimws(readLines(f, 1, warn = FALSE))))
    if (!length(v) || is.na(v)) NULL else v
}

.pywork_child_alive <- function(dir) {
    cpid <- .pywork_child_pid(dir)
    !is.null(cpid) && .pywork_pid_alive(cpid)
}

# A job ref is alive while either the launcher or its adapter child lives.
.pywork_ref_alive <- function(ref) {
    .pywork_pid_alive(ref$pid) || .pywork_child_alive(ref$dir)
}

# Signal a ref's process tree: launcher pid + the recorded child pid.
.pywork_signal_ref <- function(ref, sig) {
    if (.pywork_pid_alive(ref$pid)) .pywork_signal(ref$pid, sig)
    cpid <- .pywork_child_pid(ref$dir)
    if (!is.null(cpid) && cpid != ref$pid && .pywork_pid_alive(cpid)) {
        .pywork_signal(cpid, sig)
    }
    invisible(NULL)
}

# ---- attach -----------------------------------------------------------------

#' Reconnect to a job after the R session that launched it is gone
#'
#' Reads `job.json` under the job directory and reconciles status against
#' the OS: a "running" job whose pid is alive is still running; a dead pid
#' is inferred "succeeded" when `manifest.json` exists (Python adapters
#' write it last) and "failed" otherwise — `reconciled = TRUE` marks that
#' the status was inferred, not observed. The returned `pywork_job_ref`
#' works with [pywork_status()], [pywork_logs()], [pywork_wait()],
#' [pywork_cancel()] and [pywork_collect()].
#'
#' @param job Job id, job directory path, or path to a `job.json`.
#' @return Object of class `"pywork_job_ref"`.
#' @export
pywork_attach <- function(job) {
    dir <- if (is.null(job)) stop("job required", call. = FALSE) else {
        if (dir.exists(job)) job
        else if (file.exists(file.path(job, "job.json"))) job
        else if (file.exists(job) && basename(job) == "job.json") dirname(job)
        else file.path(pywork_job_root(), job)
    }
    js <- .pywork_read_json(file.path(dir, "job.json"))
    if (is.null(js)) stop("no job.json under '", dir, "'", call. = FALSE)

    pid <- suppressWarnings(as.integer(js$pid %||% NA_integer_))
    ref <- list(id = js$job_id %||% basename(dir),
                dir = normalizePath(dir), pid = pid,
                status = js$status %||% "unknown",
                reconciled = isTRUE(js$reconciled),
                submitted_at = js$submitted_at)
    class(ref) <- c("pywork_job_ref", "pywork_job")
    invisible(.pywork_reconcile_ref(ref))
}

# Reconcile a ref's status against the live OS. Updates job.json when the
# inferred status changes. Returns the ref invisibly? No — returns status
# string; the ref object's $status is refreshed by caller where needed.
.pywork_reconcile_ref <- function(ref) {
    js <- .pywork_read_json(file.path(ref$dir, "job.json"))
    st <- js$status %||% ref$status %||% "unknown"
    if (st %in% c("submitted", "running")) {
        if (.pywork_backend_alive(ref, js)) {
            st <- "running"
        } else {
            # manifest.json is the success marker, and a recorded non-zero
            # exit code overrides it (a manifest written before a crash).
            ec <- .pywork_read_exit_code(ref$dir)
            st <- if (file.exists(file.path(ref$dir, "manifest.json")) &&
                      (is.null(ec) || identical(ec, 0L)))
                "succeeded" else "failed"
            js$status <- st; js$reconciled <- TRUE
            if (!is.null(ec)) js$exit_code <- ec
            js$finished_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
            .pywork_write_json(file.path(ref$dir, "job.json"), js)
            ref$reconciled <- TRUE
        }
    }
    ref$status <- st
    invisible(ref)
}
