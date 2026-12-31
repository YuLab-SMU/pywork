# Job directory management: listing and deletion.

#' List pywork jobs
#'
#' Reads every job directory under the job root and returns a summary
#' table (from `job.json`, plus the adapter name from `manifest.json` when
#' present). Read-only: statuses are the recorded ones; a detached job
#' whose process died is reconciled by [pywork_attach()] /
#' [pywork_status()], not here.
#'
#' @param root Jobs root directory; default [pywork_job_root()].
#' @return data.frame with columns `id`, `dir`, `status`, `exit_code`,
#'   `submitted_at`, `finished_at`, `adapter`; one row per job, newest
#'   first.
#' @export
pywork_jobs <- function(root = pywork_job_root()) {
    empty <- data.frame(id = character(), dir = character(),
                        status = character(), exit_code = integer(),
                        submitted_at = character(), finished_at = character(),
                        adapter = character(), stringsAsFactors = FALSE)
    dirs <- list.dirs(root, recursive = FALSE, full.names = TRUE)
    rows <- lapply(dirs, function(d) {
        js <- .pywork_read_json(file.path(d, "job.json"))
        if (is.null(js)) return(NULL)
        adapter <- NA_character_
        mf <- file.path(d, "manifest.json")
        if (file.exists(mf)) {
            m <- .pywork_read_json(mf)
            adapter <- m$adapter %||% NA_character_
        }
        data.frame(id = js$job_id %||% basename(d),
                   dir = d,
                   status = js$status %||% "unknown",
                   exit_code = if (is.null(js$exit_code)) NA_integer_
                               else as.integer(js$exit_code),
                   submitted_at = js$submitted_at %||% NA_character_,
                   finished_at = js$finished_at %||% NA_character_,
                   adapter = adapter,
                   stringsAsFactors = FALSE)
    })
    rows <- Filter(Negate(is.null), rows)
    if (!length(rows)) return(empty)
    out <- do.call(rbind, rows)
    out <- out[order(out$submitted_at, decreasing = TRUE, na.last = TRUE),
               , drop = FALSE]
    rownames(out) <- NULL
    out
}

#' Delete a pywork job directory
#'
#' Removes a job directory (inputs, artifacts, logs, job.json,
#' manifest.json). Only directories containing a `job.json` are accepted,
#' so a mistyped path cannot delete unrelated data. A running job is
#' refused unless `force = TRUE`, in which case its process tree is
#' killed first.
#'
#' @param job A `pywork_job` handle, `pywork_job_ref`, job directory, or
#'   job id.
#' @param force If TRUE, kill a still-running job before deleting.
#' @return The deleted directory path, invisibly.
#' @export
pywork_job_delete <- function(job, force = FALSE) {
    dir <- if (is.character(job)) {
        if (dir.exists(job)) job else file.path(pywork_job_root(), job)
    } else job$dir
    dir <- normalizePath(dir, mustWork = FALSE)
    if (!dir.exists(dir) || !file.exists(file.path(dir, "job.json"))) {
        stop("not a pywork job directory: '", dir, "'", call. = FALSE)
    }
    js <- .pywork_read_json(file.path(dir, "job.json"))
    jid <- js$job_id %||% basename(dir)
    # job.json may store pid as the string "NA" (Slurm backend writes
    # NA_integer_, which auto_unbox serialises as "NA"); coerce like
    # pywork_attach() does so .pywork_pid_alive() gets a real integer/NA.
    pid <- suppressWarnings(as.integer(js$pid %||% NA_integer_))

    is_handle <- inherits(job, "pywork_job") &&
        !inherits(job, "pywork_job_ref")
    has_proc <- is_handle && !is.null(job$proc)
    ref <- list(dir = dir, pid = pid)
    alive <- if (has_proc) {
        isTRUE(job$proc$is_alive())
    } else {
        # Backend-aware: a Slurm job's liveness comes from squeue/exit_code,
        # never from probing the compute node's child.pid in the local pid
        # space (a colliding local pid would be a false positive and could
        # be killed by force = TRUE).
        .pywork_backend_alive(ref, js)
    }
    if (alive) {
        if (!isTRUE(force)) {
            stop("job '", basename(dir), "' is still running; ",
                 "call pywork_cancel() first or pass force = TRUE",
                 call. = FALSE)
        }
        if (has_proc) {
            job$proc$kill_tree()
        } else {
            .pywork_backend_cancel(ref, js, "KILL")
        }
        Sys.sleep(0.3)
    }
    unlink(dir, recursive = TRUE, force = TRUE)
    if (dir.exists(dir)) {
        stop("failed to delete '", dir, "'", call. = FALSE)
    }
    if (exists(jid, envir = .pywork_jobs, inherits = FALSE)) {
        rm(list = jid, envir = .pywork_jobs)
    }
    invisible(dir)
}

# ---- retention / garbage collection ----------------------------------------

#' Garbage-collect old pywork jobs
#'
#' Applies a retention policy to job directories under `root`: jobs outside
#' the newest `keep_last` and older than `max_age_days` are eligible.
#' Running jobs are never touched; failed/cancelled jobs can be kept for
#' debugging (`keep_failed = TRUE`). `"light"` mode removes the large
#' `inputs/` and `artifacts/` trees while keeping `job.json`,
#' `contract.json`, `manifest.json` and `logs/` for audit; `"full"` mode
#' removes the whole job directory via [pywork_job_delete()]. Deleting
#' hard-linked inputs never removes shared entries from
#' [pywork_input_store()].
#'
#' @param root Jobs root directory; default [pywork_job_root()].
#' @param keep_last Keep at least this many of the newest jobs (by
#'   `submitted_at`). Use `0` to disable.
#' @param max_age_days Only consider jobs older than this many days. Use
#'   `Inf` to disable age-based selection.
#' @param keep_failed If TRUE (default), keep failed / cancelled /
#'   cleanup_incomplete jobs.
#' @param keep_running If TRUE (default), never collect a job whose process
#'   is alive (checked via pid, so detached jobs are safe).
#' @param mode `"light"` (default) removes `inputs/` and `artifacts/` only;
#'   `"full"` removes the whole job directory.
#' @param dry_run If TRUE (default), report what would be collected without
#'   deleting anything.
#' @return Invisibly, a data.frame of selected jobs with `id`, `dir`,
#'   `status`, `submitted_at`, `size_mb`, `mode`; empty when nothing matched.
#' @export
pywork_job_gc <- function(root = pywork_job_root(), keep_last = 5L,
                          max_age_days = 30, keep_failed = TRUE,
                          keep_running = TRUE, mode = c("light", "full"),
                          dry_run = TRUE) {
    mode <- match.arg(mode)
    dirs <- list.dirs(root, recursive = FALSE, full.names = TRUE)
    rows <- lapply(dirs, function(d) {
        js <- .pywork_read_json(file.path(d, "job.json"))
        if (is.null(js)) return(NULL)
        pid <- suppressWarnings(as.integer(js$pid %||% NA_integer_))
        alive <- isTRUE(.pywork_pid_alive(pid))
        st <- js$status %||% "unknown"
        if (alive && identical(st, "running")) st <- "running"
        size <- sum(file.info(list.files(d, recursive = TRUE,
                                         full.names = TRUE))$size, na.rm = TRUE)
        data.frame(id = js$job_id %||% basename(d), dir = d, status = st,
                   submitted_at = js$submitted_at %||% NA_character_,
                   alive = alive,
                   size_mb = round(size / (1024^2), 3),
                   stringsAsFactors = FALSE)
    })
    tab <- do.call(rbind, Filter(Negate(is.null), rows))
    if (is.null(tab) || !nrow(tab)) {
        return(invisible(data.frame(id = character(), dir = character(),
                                    status = character(),
                                    submitted_at = character(),
                                    size_mb = numeric(), mode = character(),
                                    stringsAsFactors = FALSE)))
    }
    tab <- tab[order(tab$submitted_at, decreasing = TRUE, na.last = TRUE), ,
               drop = FALSE]
    sel <- rep(TRUE, nrow(tab))
    if (keep_last > 0) sel[seq_len(min(as.integer(keep_last), nrow(tab)))] <- FALSE
    if (is.finite(max_age_days)) {
        ts <- suppressWarnings(as.POSIXct(tab$submitted_at,
                                          format = "%Y-%m-%dT%H:%M:%S%z"))
        age <- as.numeric(difftime(Sys.time(), ts, units = "days"))
        sel[is.na(age) | age <= max_age_days] <- FALSE
    }
    if (isTRUE(keep_running)) {
        sel[tab$alive | tab$status == "running"] <- FALSE
    }
    if (isTRUE(keep_failed)) {
        sel[tab$status %in% c("failed", "cancelled", "cleanup_incomplete")] <- FALSE
    }
    out <- tab[sel, c("id", "dir", "status", "submitted_at", "size_mb"),
               drop = FALSE]
    out$mode <- rep(mode, nrow(out))
    rownames(out) <- NULL
    if (!dry_run && nrow(out)) {
        for (i in seq_len(nrow(out))) {
            d <- out$dir[i]
            if (identical(mode, "light")) {
                unlink(file.path(d, "inputs"), recursive = TRUE, force = TRUE)
                unlink(file.path(d, "artifacts"), recursive = TRUE, force = TRUE)
                js <- .pywork_read_json(file.path(d, "job.json"))
                js$gc_light <- TRUE
                js$gc_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
                .pywork_write_json(file.path(d, "job.json"), js)
            } else {
                pywork_job_delete(d)
            }
        }
    }
    invisible(out)
}
