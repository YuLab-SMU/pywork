#' Submit a Python job
#'
#' Creates a job directory, launches `script` under `env`'s Python via
#' processx, and returns an in-session job handle. The job writes its own
#' `manifest.json` and `artifacts/`; `pywork_collect()` validates them
#' against the contract before anything is treated as a result.
#'
#' @param script Path to the Python entry script (e.g. an adapter under
#'   `system.file("adapters", package = "pywork")`).
#' @param args Character vector of extra CLI args appended after `script`.
#' @param env Environment spec: python binary path, env directory
#'   (`<env>/bin/python3`), or a named pywork-managed env. See [pywork_python()].
#' @param params Named list recorded into job.json for provenance (seed,
#'   epochs, device, ...). Not passed to the script; scripts read their own
#'   args. Kept for the manifest/audit trail.
#' @param jobdir Optional explicit job directory. Default: fresh dir under
#'   [pywork_job_root()].
#' @param stdout_file,stderr_file Where to redirect streams. Default: files
#'   inside the jobdir (`logs/stdout.log`, `logs/stderr.log`).
#' @param detach If TRUE (default), the Python process is launched with
#'   `cleanup = FALSE` so it **survives the R session** — closing R,
#'   RStudio or even `kill -9` on R leaves the job running; reconnect later
#'   with [pywork_attach()]. If FALSE, processx cleans up the child when
#'   the job object is garbage-collected or R exits normally.
#'
#' @return An object of class `"pywork_job"` (list with `id`, `dir`,
#'   `script`, `env`, `params`, and the live processx handle `proc`).
#' @export
pywork_submit <- function(script, args = character(), env = NULL,
                          params = list(), jobdir = NULL,
                          stdout_file = NULL, stderr_file = NULL,
                          detach = TRUE) {
    if (!file.exists(script)) stop("script not found: ", script, call. = FALSE)
    python <- pywork_python(env)
    envdir <- .pywork_envdir(env)

    if (is.null(jobdir)) {
        id <- .pywork_new_job_id()
        jobdir <- file.path(pywork_job_root(), id)
    } else {
        jobdir <- normalizePath(jobdir, mustWork = FALSE)
        # the job id is the directory name, so pywork_attach(id) can find
        # jobs under the job root (adapters allocate dirs with pywork_jobdir())
        id <- basename(jobdir)
    }
    if (file.exists(file.path(jobdir, "manifest.json"))) {
        stop("jobdir '", jobdir, "' already contains a manifest.json from ",
             "a finished job; use a fresh jobdir", call. = FALSE)
    }
    dir.create(file.path(jobdir, "inputs"),  recursive = TRUE, showWarnings = FALSE)
    dir.create(file.path(jobdir, "artifacts"), recursive = TRUE, showWarnings = FALSE)
    dir.create(file.path(jobdir, "logs"),      recursive = TRUE, showWarnings = FALSE)

    out_f <- stdout_file %||% file.path(jobdir, "logs", "stdout.log")
    err_f <- stderr_file %||% file.path(jobdir, "logs", "stderr.log")

    # Run the adapter under the launcher so the child's exit code is written
    # to logs/exit_code (and its pid to logs/child.pid) even after R is gone.
    launcher <- system.file("python", "pywork", "launcher.py",
                            package = "pywork")
    cmd <- if (nzchar(launcher) && file.exists(launcher)) {
        c(launcher, normalizePath(script), args)
    } else {
        c(normalizePath(script), args)
    }
    proc <- processx::process$new(
        python,
        cmd,
        stdout = out_f, stderr = err_f,
        env    = .pywork_clean_env(envdir),
        wd     = jobdir,
        cleanup = !isTRUE(detach)
    )

    # Write job.json after the process starts so the pid is in the file
    # from the beginning: if R is killed right after submit, attach() can
    # still see the job is alive instead of reading pid = NA.
    job_json <- list(
        job_id   = id,
        script   = normalizePath(script),
        python   = python,
        env      = if (is.null(env)) "<PATH>" else as.character(env),
        params   = params,
        detach   = isTRUE(detach),
        status   = "running",
        submitted_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
        pid      = proc$get_pid()
    )
    .pywork_write_json(file.path(jobdir, "job.json"), job_json)

    job <- list(id = id, dir = normalizePath(jobdir), script = script,
                python = python, env = env, params = params, proc = proc,
                started_at = Sys.time())
    class(job) <- "pywork_job"
    .pywork_jobs[[id]] <- job
    # refresh status once in case the process already exited
    invisible(pywork_status(job))
    job
}

#' Job status
#'
#' @param job A `pywork_job` handle, or a job directory path / job id
#'   (character) — the latter reads `job.json` only (no live handle).
#' @return Character status: "submitted", "running", "succeeded",
#'   "failed", "cancelled", or "cleanup_incomplete".
#' @export
pywork_status <- function(job) {
    if (inherits(job, "pywork_job_ref")) {
        # reconcile returns an updated copy (R lists are pass-by-value);
        # use its status, don't read the stale field on `job`.
        return(.pywork_reconcile_ref(job)$status)
    }
    if (is.character(job)) {
        # job dir or id -> read job.json
        dir <- if (dir.exists(job)) job else file.path(pywork_job_root(), job)
        js <- .pywork_read_json(file.path(dir, "job.json"))
        if (is.null(js)) stop("unknown job: ", job, call. = FALSE)
        return(js$status %||% "unknown")
    }
    proc <- job$proc
    alive <- proc$is_alive()
    js <- .pywork_read_json(file.path(job$dir, "job.json"))
    status <- js$status %||% "submitted"

    if (alive) {
        if (status != "running") {
            status <- "running"
            js$status <- "running"; js$pid <- proc$get_pid()
            .pywork_write_json(file.path(job$dir, "job.json"), js)
        }
    } else {
        code <- proc$get_exit_status()
        new <- if (identical(code, 0L) || identical(code, 0)) "succeeded" else "failed"
        if (!identical(status, new) && status %in% c("submitted", "running")) {
            status <- new
            js$status <- new; js$exit_code <- code
            js$finished_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
            .pywork_write_json(file.path(job$dir, "job.json"), js)
        }
        # detach handle on terminal states
        if (status %in% c("succeeded", "failed", "cancelled")) {
            try(proc$finalize(), silent = TRUE)
            if (exists(job$id, envir = .pywork_jobs, inherits = FALSE)) {
                rm(list = job$id, envir = .pywork_jobs)
            }
        }
    }
    status
}

#' Wait for a job to finish
#'
#' @param job A `pywork_job` handle.
#' @param timeout Seconds; `Inf` (default) waits indefinitely. On timeout the
#'   job keeps running — call [pywork_cancel()] to stop it.
#' @param poll Poll interval in seconds (default 0.5).
#' @return The job status at return ("succeeded"/"failed"/"cancelled"), or
#'   "running" on timeout.
#' @export
pywork_wait <- function(job, timeout = Inf, poll = 0.5) {
    t0 <- Sys.time()
    repeat {
        st <- pywork_status(job)
        if (!st %in% c("submitted", "running")) return(st)
        if (is.finite(timeout) &&
            as.numeric(difftime(Sys.time(), t0, units = "secs")) > timeout) {
            return("running")
        }
        Sys.sleep(poll)
    }
}

#' Job logs
#'
#' @param job A `pywork_job` handle or job dir/id.
#' @param tail Number of trailing lines to return (default 50); NULL = whole file.
#' @param stream "stdout", "stderr", or "both".
#' @return Character vector of log lines.
#' @export
pywork_logs <- function(job, tail = 50L, stream = c("stdout", "stderr", "both")) {
    stream <- match.arg(stream)
    dir <- if (is.character(job)) {
        if (dir.exists(job)) job else file.path(pywork_job_root(), job)
    } else job$dir
    read_one <- function(f) {
        if (!file.exists(f)) return(character())
        lines <- readLines(f, warn = FALSE)
        if (!is.null(tail) && length(lines) > tail) lines <- tail(lines, tail)
        lines
    }
    out <- character()
    if (stream %in% c("stdout", "both")) {
        out <- c(out, paste0("[stdout] ", read_one(file.path(dir, "logs", "stdout.log"))))
    }
    if (stream %in% c("stderr", "both")) {
        out <- c(out, paste0("[stderr] ", read_one(file.path(dir, "logs", "stderr.log"))))
    }
    out
}

#' Cancel a running job
#'
#' Sends SIGINT (python KeyboardInterrupt path) first, waits `grace`
#' seconds, then kills the process tree. Status becomes "cancelled" only
#' after the process is confirmed gone; otherwise "cleanup_incomplete".
#'
#' @param job A `pywork_job` handle.
#' @param grace Grace period for SIGINT before SIGKILL (default 10s).
#' @export
pywork_cancel <- function(job, grace = 10) {
    if (inherits(job, "pywork_job_ref")) {
        # No processx handle: signal the launcher and its recorded adapter
        # child directly.
        if (!.pywork_ref_alive(job)) {
            return(invisible(pywork_status(job)))
        }
        .pywork_signal_ref(job, "INT")
        t0 <- Sys.time()
        while (.pywork_ref_alive(job) &&
               as.numeric(difftime(Sys.time(), t0, units = "secs")) < grace) {
            Sys.sleep(0.2)
        }
        if (.pywork_ref_alive(job)) {
            .pywork_signal_ref(job, "KILL")
            Sys.sleep(0.5)
        }
        js <- .pywork_read_json(file.path(job$dir, "job.json"))
        if (!.pywork_ref_alive(job)) {
            js$status <- "cancelled"
            ec <- .pywork_read_exit_code(job$dir)
            if (!is.null(ec)) js$exit_code <- ec
            js$finished_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
        } else {
            js$status <- "cleanup_incomplete"
        }
        .pywork_write_json(file.path(job$dir, "job.json"), js)
        return(invisible(js$status))
    }
    proc <- job$proc
    if (!proc$is_alive()) {
        return(invisible(pywork_status(job)))
    }
    # SIGINT path (graceful KeyboardInterrupt in python). On some platforms
    # (Windows console semantics) interrupt may not be deliverable; the
    # kill_tree below is the fallback after the grace period.
    try(proc$interrupt(), silent = TRUE)
    t0 <- Sys.time()
    while (proc$is_alive() &&
           as.numeric(difftime(Sys.time(), t0, units = "secs")) < grace) {
        Sys.sleep(0.2)
    }
    if (proc$is_alive()) {
        proc$kill_tree()
        Sys.sleep(0.5)
    }
    alive <- proc$is_alive()
    js <- .pywork_read_json(file.path(job$dir, "job.json"))
    if (!alive) {
        js$status <- "cancelled"
        js$finished_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
    } else {
        js$status <- "cleanup_incomplete"
    }
    .pywork_write_json(file.path(job$dir, "job.json"), js)
    invisible(js$status)
}

#' Collect and validate a finished job
#'
#' Requires status "succeeded" (exit 0 AND manifest+artifacts present —
#' exit 0 alone is not success). Validates against `schema` when given.
#'
#' @param job A `pywork_job` handle or job dir/id.
#' @param schema Optional `pywork_schema` object.
#' @param input_ids Optional character vector of expected IDs; default reads
#'   `<jobdir>/inputs/cell_ids.txt`.
#' @return List with `manifest` (parsed manifest.json), `jobdir`,
#'   `artifacts` (named list of resolved artifact paths).
#' @export
pywork_collect <- function(job, schema = NULL, input_ids = NULL) {
    dir <- if (is.character(job)) {
        if (dir.exists(job)) job else file.path(pywork_job_root(), job)
    } else job$dir
    js <- .pywork_read_json(file.path(dir, "job.json"))
    st <- js$status %||% "unknown"
    if (!identical(st, "succeeded")) {
        stop("pywork: job '", js$job_id %||% dir, "' is '", st,
             "', not 'succeeded':\n", pywork_failure_reason(dir),
             call. = FALSE)
    }
    manifest <- .pywork_read_json(file.path(dir, "manifest.json"))
    pywork_validate_manifest(manifest, dir, schema = schema,
                             input_ids = input_ids)
    mouts <- .pywork_manifest_outputs(manifest)
    # validation above guarantees every declared output has a path that
    # exists under the jobdir
    arts <- lapply(mouts, function(o) {
        normalizePath(file.path(dir, o$path), mustWork = FALSE)
    })
    names(arts) <- vapply(mouts,
                          function(o) o$name %||% o$path %||% "output",
                          character(1))
    list(manifest = manifest, jobdir = dir, artifacts = arts,
         job = js)
}
