# ---- pid liveness -----------------------------------------------------------

# Linux /proc first (cheap, no subprocess), ps fallback.
.pywork_pid_alive <- function(pid) {
    if (is.null(pid) || length(pid) == 0 || is.na(pid)) return(FALSE)
    pid <- as.integer(pid)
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
.pywork_signal <- function(pid, sig = c("INT", "TERM", "KILL")) {
    sig <- match.arg(sig)
    system2("/bin/kill", c(paste0("-", sig), as.character(pid)),
            stdout = FALSE, stderr = FALSE)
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
        if (.pywork_pid_alive(ref$pid)) {
            st <- "running"
        } else {
            st <- if (file.exists(file.path(ref$dir, "manifest.json")))
                "succeeded" else "failed"
            js$status <- st; js$reconciled <- TRUE
            js$finished_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
            .pywork_write_json(file.path(ref$dir, "job.json"), js)
            ref$reconciled <- TRUE
        }
    }
    ref$status <- st
    invisible(ref)
}
