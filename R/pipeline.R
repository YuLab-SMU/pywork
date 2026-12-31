# High-level pipeline helpers: the "easy path" for downstream adapters.
#
# Adapter authors should reach for pywork_run() - one call covering
# submit -> wait -> contract validation -> collect - instead of wiring
# pywork_submit/pywork_wait/pywork_collect by hand. The lower-level
# functions remain for jobs that need the live handle (progress polling,
# cancel mid-flight, wait = FALSE fire-and-forget).

#' Run a Python adapter script end-to-end
#'
#' Submits `script` under `env`, waits up to `timeout` seconds, then runs
#' [pywork_collect()] contract validation. This is the recommended entry
#' point for downstream adapter functions; use [pywork_submit()] directly
#' only when the caller needs the live job handle.
#'
#' @param script Path to the Python entry script (e.g.
#'   `system.file("adapters", "<method>.py", package = "yourpkg")`).
#' @inheritParams pywork_submit
#' @param schema Optional `pywork_schema()` object enforced by
#'   [pywork_collect()]. Pass `NULL` for the passthrough mode: manifest
#'   presence + declared artifact files are still verified, but no
#'   ID/unit/dimension rules are applied - suitable for methods whose
#'   outputs carry no cell/spot IDs.
#' @param input_ids Optional character vector of expected row IDs;
#'   default reads `<jobdir>/inputs/cell_ids.txt` inside collect.
#' @param timeout Seconds to wait; `Inf` (default) waits indefinitely.
#'   On timeout the job keeps running - the error message carries the
#'   jobdir and id so [pywork_attach()] can reconnect.
#' @param wait If FALSE, returns the `pywork_job` handle immediately
#'   (fire-and-forget); the caller drives status/wait/cancel itself.
#' @param ... Extra args passed to [pywork_submit()] (e.g. `detach`).
#' @return The [pywork_collect()] result: list with `manifest`, `jobdir`,
#'   `artifacts` (named list of resolved paths), `job` (job.json); or the
#'   `pywork_job` handle when `wait = FALSE`.
#' @export
pywork_run <- function(script, args = character(), env = NULL,
                       params = list(), jobdir = NULL,
                       schema = NULL, input_ids = NULL,
                       timeout = Inf, wait = TRUE, ...) {
    job <- pywork_submit(script, args = args, env = env, params = params,
                         jobdir = jobdir, ...)
    if (!wait) return(job)
    st <- pywork_wait(job, timeout = timeout)
    if (identical(st, "running")) {
        stop("pywork job '", job$id, "' still running after ",
             format(timeout, digits = 3), "s; it keeps running detached - ",
             "reconnect with pywork_attach('", job$id, "') or dir '",
             job$dir, "'", call. = FALSE)
    }
    if (!identical(st, "succeeded")) {
        stop("pywork job '", job$id, "' ended '", st, "':\n",
             pywork_failure_reason(job), call. = FALSE)
    }
    pywork_collect(job, schema = schema, input_ids = input_ids)
}

#' Human-readable failure summary for a pywork job
#'
#' Returns status, exit code and the tail of `logs/stderr.log` - everything
#' an adapter author needs to see why a job failed without opening files.
#' Accepts a job handle, job dir, or job id.
#'
#' @param job A `pywork_job` handle, job directory, or job id.
#' @param tail Number of trailing stderr lines (default 20).
#' @return character(1).
#' @export
pywork_failure_reason <- function(job, tail = 20L) {
    dir <- if (is.character(job)) {
        if (dir.exists(job)) job else file.path(pywork_job_root(), job)
    } else job$dir
    js <- .pywork_read_json(file.path(dir, "job.json"))
    st <- js$status %||% "unknown"
    head <- paste0("status: ", st,
                   if (!is.null(js$exit_code))
                       paste0(" (exit ", js$exit_code, ")") else "",
                   if (!is.null(js$job_id)) paste0(" [", js$job_id, "]") else "")
    err <- file.path(dir, "logs", "stderr.log")
    lines <- if (file.exists(err)) {
        l <- readLines(err, warn = FALSE)
        if (length(l) > tail) l <- utils::tail(l, tail)
        l
    } else character()
    if (length(lines)) {
        paste0(head, "\n--- stderr (tail ", length(lines), " lines) ---\n",
               paste(lines, collapse = "\n"))
    } else {
        paste0(head, "\n(no stderr output)")
    }
}

#' Read a tabular artifact produced by a pywork job
#'
#' Reads delimited text artifacts (`csv`/`csv.gz`/`tsv`/`txt`) via
#' `read.csv`, and `.parquet` artifacts via `arrow` (listed in Suggests;
#' the ID column defaults to `"id"` for parquet). `id_col` picks which
#' column becomes the row names: `1` (default) = first column, a column
#' name, or `NULL` to keep every column as data.
#'
#' When `ids` is given the artifact's row names must be exactly that set
#' (no missing, no extra rows) and rows are re-indexed to `ids` order - the
#' job contract has already validated the sidecar ID set, so a mismatch
#' here means the artifact itself drifted from its contract.
#'
#' @param path Artifact path (e.g. `res$artifacts$latent`).
#' @param ids Optional character vector the artifact rows must match.
#' @param sep Field separator (default `","`; use `"\\t"` for TSV).
#' @param id_col Column used as row names: `1` (default), a column name,
#'   or `NULL` for no row names.
#' @param orient For `ids = "input_cols"` artifacts (feature x ID columns),
#'   `"columns"` transposes the table so rows become `ids` and columns become
#'   features; `"rows"` (default) keeps the on-disk orientation.
#' @return data.frame with row names = IDs (unless `id_col = NULL`).
#' @export
pywork_read_table <- function(path, ids = NULL, sep = ",", id_col = 1,
                              orient = c("rows", "columns")) {
    orient <- match.arg(orient)
    if (!is.null(ids) && is.null(id_col)) {
        stop("cannot re-index by ids with id_col = NULL; ",
             "set id_col to the ID column", call. = FALSE)
    }
    if (grepl("\\.parquet$", path, ignore.case = TRUE)) {
        if (!requireNamespace("arrow", quietly = TRUE)) {
            stop("reading parquet artifacts requires the 'arrow' package",
                 call. = FALSE)
        }
        df <- as.data.frame(arrow::read_parquet(path))
        rn <- if (identical(orient, "columns")) NULL else if (is.null(id_col))
            NULL else if (is.numeric(id_col)) {
            i <- as.integer(id_col)
            if (i == 1L && "id" %in% names(df)) "id" else names(df)[i]
        } else id_col
        if (!is.null(rn)) {
            if (!(rn %in% names(df))) {
                stop("parquet artifact '", basename(path),
                     "' has no ID column '", rn, "'", call. = FALSE)
            }
            ids_col <- as.character(df[[rn]])
            df <- df[, setdiff(names(df), rn), drop = FALSE]
            rownames(df) <- ids_col
        }
    } else {
        rn <- if (identical(orient, "columns")) NULL else
            if (is.null(id_col)) NULL else id_col
        df <- utils::read.csv(path, row.names = rn, check.names = FALSE, sep = sep)
    }
    if (!is.null(ids) && !identical(orient, "columns")) {
        missing <- setdiff(ids, rownames(df))
        if (length(missing)) {
            stop("artifact '", basename(path), "' is missing ",
                 length(missing), " requested IDs (e.g. '",
                 missing[1], "')", call. = FALSE)
        }
        extra <- setdiff(rownames(df), ids)
        if (length(extra)) {
            stop("artifact '", basename(path), "' has ", length(extra),
                 " ID(s) not in the requested set (e.g. '",
                 extra[1], "')", call. = FALSE)
        }
        df <- df[ids, , drop = FALSE]
    }
    if (identical(orient, "columns")) {
        # First column holds feature names; remaining columns are the IDs.
        feat <- as.character(df[[1]])
        df <- as.data.frame(t(df[, -1, drop = FALSE]))
        colnames(df) <- feat
        if (!is.null(ids)) {
            if (!setequal(rownames(df), ids)) {
                stop("artifact '", basename(path),
                     "' column IDs do not match requested IDs", call. = FALSE)
            }
            df <- df[ids, , drop = FALSE]
        }
        return(df)
    }
    df
}

#' Read a tabular artifact as a matrix
#'
#' @inheritParams pywork_read_table
#' @return matrix with row names = IDs, column names preserved.
#' @export
pywork_read_matrix <- function(path, ids = NULL, sep = ",", id_col = 1,
                               orient = c("rows", "columns")) {
    as.matrix(pywork_read_table(path, ids = ids, sep = sep, id_col = id_col,
                                orient = orient))
}

#' Read a JSON artifact produced by a pywork job
#'
#' @param path Artifact path (e.g. `res$artifacts$terminal_states`).
#' @return Parsed R object (`jsonlite::fromJSON(..., simplifyVector = TRUE)`).
#' @export
pywork_read_json_artifact <- function(path) {
    jsonlite::fromJSON(path, simplifyVector = TRUE)
}
