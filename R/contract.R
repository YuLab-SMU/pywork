# pywork v2: single-source contract + generic Python runner.
#
# contract.json (written by R, immutable) is the ONLY statement of job
# expectations: inputs, params, output descriptors, ID contract, spatial
# metadata. manifest.json (written by pywork.runner) is the independent
# delivery report. pywork_validate_manifest() checks delivery against the
# contract, including an independent R-side read of output row IDs.

# ---- descriptor constructors ------------------------------------------------

#' Describe a job input file (v2 contract)
#'
#' @param path Path to the input file, relative to `root` (or absolute).
#' @param sha256 If TRUE, compute the input's SHA-256 for integrity checking.
#' @param dims Optional named integer vector `c(n_rows =, n_cols =)` recorded
#'   as provenance.
#' @return List describing one input.
#' @export
pywork_input <- function(path, sha256 = TRUE, dims = NULL) {
    if (!is.character(path) || !length(path) || any(!nzchar(path))) {
        stop("pywork_input: 'path' must be a non-empty character vector",
             call. = FALSE)
    }
    desc <- list(path = .pywork_fwd(path))
    if (isTRUE(sha256)) desc$sha256 <- rep(NA_character_, length(path))
    if (!is.null(dims)) desc$dims <- as.list(as.integer(dims))
    class(desc) <- "pywork_input_desc"
    desc
}

#' Describe an expected job output (v2 contract)
#'
#' @param path Output path relative to the job dir (e.g.
#'   `"artifacts/latent.csv.gz"`).
#' @param format Output format: `"csv"`, `"tsv"`, `"parquet"` or `"json"`.
#'   Inferred from extension when NULL (`.parquet` -> parquet,
#'   `.json` -> json, `.tsv` / `.tab` -> tsv, otherwise csv; `.gz` suffix
#'   ignored). `json` outputs hold arbitrary JSON-serialisable values
#'   (e.g. small metadata / label vectors) and cannot declare `ids`,
#'   `min_rows` or `n_cols`.
#' @param ids ID contract: `"input"` (row IDs must equal the job's input
#'   IDs exactly), `"input_cols"` (column IDs must equal the job's input
#'   IDs exactly — for feature x cell matrices), `"self"` (output carries
#'   its own row IDs), or NULL (no row ID contract, e.g. ligand-receptor
#'   tables).
#' @param id_col Column name holding row IDs, or NULL for the first column.
#'   Integer indices are 1-based on the R side and converted for Python.
#' @param min_rows Minimum number of data rows required.
#' @param n_cols Exact number of value columns required (excluding IDs).
#' @return List describing one expected output.
#' @export
pywork_output <- function(path, format = NULL, ids = NULL,
                          id_col = NULL, min_rows = NULL, n_cols = NULL) {
    if (!is.character(path) || length(path) != 1L || !nzchar(path)) {
        stop("pywork_output: 'path' must be a non-empty character(1)",
             call. = FALSE)
    }
    if (is.null(format)) {
        base <- sub("\\.gz$", "", tolower(path))
        format <- if (grepl("\\.parquet$", base)) "parquet" else if (
            grepl("\\.json$", base)) "json" else if (
            grepl("\\.(tsv|tab)(\\.|$)", base)) "tsv" else "csv"
    }
    format <- match.arg(format, c("csv", "tsv", "parquet", "json"))
    if (identical(format, "json") && !is.null(ids)) {
        stop("pywork_output: json outputs cannot declare an ID contract",
             call. = FALSE)
    }
    if (identical(format, "json") && (!is.null(min_rows) || !is.null(n_cols))) {
        stop("pywork_output: json outputs cannot declare min_rows/n_cols",
             call. = FALSE)
    }
    if (!is.null(ids)) ids <- match.arg(ids, c("input", "input_cols", "self"))
    desc <- list(path = .pywork_fwd(path), format = format, ids = ids)
    if (!is.null(id_col)) {
        if (is.numeric(id_col)) {
            if (length(id_col) != 1L || is.na(id_col) || id_col < 1 ||
                id_col != as.integer(id_col)) {
                stop("pywork_output: numeric 'id_col' must be a positive ",
                     "integer (1-based)", call. = FALSE)
            }
            desc$id_col <- as.integer(id_col) - 1L
        } else if (is.character(id_col)) {
            if (length(id_col) != 1L || !nzchar(id_col)) {
                stop("pywork_output: 'id_col' must be a non-empty string ",
                     "or a positive integer", call. = FALSE)
            }
            desc$id_col <- id_col
        } else {
            stop("pywork_output: 'id_col' must be a non-empty string ",
                 "or a positive integer", call. = FALSE)
        }
    }
    if (!is.null(min_rows)) desc$min_rows <- as.integer(min_rows)
    if (!is.null(n_cols)) desc$n_cols <- as.integer(n_cols)
    class(desc) <- "pywork_output_desc"
    desc
}

# Stable composite hash of a directory: sorted "relpath:sha256\n" lines,
# identical to pywork.manifest.sha256_path() on the Python side.
.pywork_dir_sha256 <- function(dir) {
    files <- sort(list.files(dir, recursive = TRUE, full.names = FALSE))
    lines <- if (length(files)) {
        hashes <- vapply(file.path(dir, files),
                         function(f) unname(digest::digest(file = f,
                                                           algo = "sha256")),
                         character(1))
        paste0(paste0(gsub("\\\\", "/", files), ":", hashes), collapse = "\n")
    } else ""
    unname(digest::digest(object = paste0(lines, "\n"), algo = "sha256",
                          serialize = FALSE))
}

.pywork_fwd <- function(p) gsub("\\\\", "/", as.character(p))

# Split one delimited line, honouring RFC-4180-style double quotes so a
# quoted field containing the separator (e.g. "a,b",1) stays one field.
# Fast path when the line has no quote character at all.
.pywork_split_delim <- function(line, sep) {
    if (!grepl("\"", line, fixed = TRUE)) {
        return(strsplit(line, sep, fixed = TRUE)[[1]])
    }
    chars <- strsplit(line, "", fixed = TRUE)[[1]]
    out <- character()
    cur <- character()
    in_q <- FALSE
    i <- 1L
    n <- length(chars)
    while (i <= n) {
        ch <- chars[i]
        if (ch == "\"") {
            if (in_q && i < n && chars[i + 1L] == "\"") {
                cur <- c(cur, "\"")
                i <- i + 2L
                next
            }
            in_q <- !in_q
        } else if (ch == sep && !in_q) {
            out <- c(out, paste0(cur, collapse = ""))
            cur <- character()
        } else {
            cur <- c(cur, ch)
        }
        i <- i + 1L
    }
    c(out, paste0(cur, collapse = ""))
}

# Resolve an artifact path inside a job directory and refuse anything that
# escapes it (absolute paths, "..", symlinks pointing outside).
.pywork_artifact_fullpath <- function(jobdir, relpath) {
    relpath <- .pywork_fwd(relpath)
    # Lexical check first: normalizePath() only collapses ".." for paths that
    # exist on this platform, so a missing escaping path would slip through.
    parts <- strsplit(relpath, "/", fixed = TRUE)[[1]]
    if (is_abs_path(relpath) || any(parts == "..")) {
        stop("pywork contract: artifact path escapes the job directory: ",
             relpath, call. = FALSE)
    }
    root <- .pywork_fwd(normalizePath(jobdir, mustWork = FALSE))
    full <- .pywork_fwd(normalizePath(file.path(jobdir, relpath),
                                      mustWork = FALSE))
    if (!identical(full, root) &&
        !startsWith(full, paste0(root, "/"))) {
        stop("pywork contract: artifact path escapes the job directory: ",
             relpath, call. = FALSE)
    }
    full
}

# Re-validate a descriptor object through its constructor so a hand-built
# `structure(list(...), class = "pywork_output_desc")` cannot bypass the
# constructor's rules (e.g. format = "json" with ids = "input").
.pywork_normalize_output_desc <- function(v) {
    if (!inherits(v, "pywork_output_desc")) return(pywork_output(v))
    id_col <- v$id_col
    if (is.numeric(id_col)) id_col <- as.integer(id_col) + 1L
    pywork_output(v$path, format = v$format, ids = v$ids,
                  id_col = id_col, min_rows = v$min_rows, n_cols = v$n_cols)
}

.pywork_normalize_input_desc <- function(v) {
    if (!inherits(v, "pywork_input_desc")) return(pywork_input(v))
    dims <- if (is.list(v$dims)) unlist(v$dims) else v$dims
    pywork_input(v$path, sha256 = !is.null(v$sha256), dims = dims)
}

# ---- contract construction --------------------------------------------------

#' Build a pywork v2 job contract
#'
#' The contract is the single source of truth for job expectations; it is
#' written to `<jobdir>/contract.json` at submit time and enforced by
#' [pywork_run_contract()] / [pywork_validate_manifest()].
#'
#' @param entry Adapter entry point as `"path/to/adapter.py:run"` or
#'   `"package.module:run"` (defaults to `:run` when omitted).
#' @param inputs Named list of input files: relative paths (resolved against
#'   `root`) or [pywork_input()] descriptors. SHA-256 is computed for each.
#' @param outputs Named list of expected outputs: paths or [pywork_output()]
#'   descriptors.
#' @param params Named list of method parameters passed to `run(job)` as
#'   `job.params`.
#' @param input_ids Optional character vector of expected input row IDs.
#'   Written to `input_ids_path` (default `inputs/cell_ids.txt`) at submit
#'   time unless that file already exists and matches.
#' @param input_ids_path Path to an existing file of input row IDs, relative
#'   to `root`. Mutually exclusive with a mismatching `input_ids`.
#' @param spatial Optional `pywork_spatial()` object.
#' @param adapter Adapter name recorded in the manifest.
#' @param adapter_version Adapter package version recorded in the manifest.
#' @param device Device passed as `job.device` (e.g. `"cpu"`, `"cuda"`).
#' @param seed Numeric seed passed as `job.seed`.
#' @param resume_from Optional prior job directory or checkpoint directory
#'   to resume from. Its `checkpoints/` contents are materialised into the
#'   new job's `checkpoints/` (hard links, copy fallback) and exposed to
#'   `run(job)` as `job.checkpoints`; pywork imposes no format on them.
#' @param packages Character vector of Python package names whose versions
#'   are recorded in the manifest (discovered by the runner).
#' @param env_verify Character vector of Python modules that must import in
#'   the job's interpreter before `run(job)` starts. The runner records each
#'   module's version in `manifest$env$modules`, so a broken environment
#'   fails immediately with a clear message and every job carries its
#'   environment fingerprint.
#' @param root Job directory containing the written inputs; defaults to
#'   `getwd()`. Used to resolve relative input paths and sha256 computation.
#' @return Object of class `"pywork_contract"`.
#' @export
pywork_contract <- function(entry, inputs, outputs, params = list(),
                            input_ids = NULL, input_ids_path = NULL,
                            spatial = NULL, adapter = NULL,
                            adapter_version = NULL, device = "cpu",
                            seed = NULL, packages = character(),
                            env_verify = character(), resume_from = NULL,
                            root = NULL) {
    root <- root %||% getwd()
    root <- normalizePath(root, mustWork = FALSE)
    if (!is.character(entry) || length(entry) != 1L || !nzchar(entry)) {
        stop("pywork_contract: 'entry' is required", call. = FALSE)
    }
    if (!grepl(":", entry)) entry <- paste0(entry, ":run")
    # Resolve a file-based entry to an absolute path so cwd changes cannot
    # break it.
    parts <- strsplit(entry, ":", fixed = TRUE)[[1]]
    mod <- parts[1]
    fn <- paste(parts[-1], collapse = ":")
    if (grepl("\\.py$", mod) || grepl("[/\\\\]", mod)) {
        cand <- if (file.exists(mod)) mod else file.path(root, mod)
        if (!file.exists(cand)) stop("pywork_contract: entry file not found: ",
                                     mod, call. = FALSE)
        mod <- normalizePath(cand)
    }
    entry <- paste0(mod, ":", fn)

    if (!is.list(inputs) || !length(names(inputs)) || anyDuplicated(names(inputs))) {
        stop("pywork_contract: 'inputs' must be a named list", call. = FALSE)
    }
    if (!is.list(outputs) || !length(names(outputs)) || anyDuplicated(names(outputs))) {
        stop("pywork_contract: 'outputs' must be a named list", call. = FALSE)
    }
    in_desc <- lapply(names(inputs), function(nm) {
        v <- inputs[[nm]]
        d <- .pywork_normalize_input_desc(v)
        p <- ifelse(is_abs_path(d$path), d$path, file.path(root, d$path))
        if (!all(file.exists(p))) {
            stop("pywork_contract: input '", nm, "' not found: ",
                 paste(p[!file.exists(p)], collapse = ", "),
                 call. = FALSE)
        }
        if (!is.null(d$sha256)) {
            d$sha256 <- vapply(p, function(pp) {
                if (dir.exists(pp)) .pywork_dir_sha256(pp) else
                    unname(digest::digest(file = pp, algo = "sha256"))
            }, character(1), USE.NAMES = FALSE)
            if (length(d$sha256) == 1L) d$sha256 <- d$sha256[[1]]
        }
        if (length(d$path) == 1L) d$path <- d$path[[1]]
        d
    })
    names(in_desc) <- names(inputs)

    out_desc <- lapply(names(outputs), function(nm) {
        .pywork_normalize_output_desc(outputs[[nm]])
    })
    names(out_desc) <- names(outputs)

    if (is.null(input_ids_path)) input_ids_path <- "inputs/cell_ids.txt"
    input_ids_path <- .pywork_fwd(input_ids_path)
    id_count <- NULL
    id_file_exists <- FALSE
    if (!is.null(input_ids)) {
        input_ids <- as.character(input_ids)
        if (anyDuplicated(input_ids)) {
            stop("pywork_contract: duplicate input IDs", call. = FALSE)
        }
        id_count <- length(input_ids)
        id_file_exists <- TRUE  # written at contract_write()
        existing <- file.path(root, input_ids_path)
        if (file.exists(existing)) {
            if (!identical(readLines(existing, warn = FALSE), input_ids)) {
                stop("pywork_contract: existing '", input_ids_path,
                     "' does not match input_ids", call. = FALSE)
            }
        }
    } else {
        p <- if (is_abs_path(input_ids_path)) input_ids_path else
            file.path(root, input_ids_path)
        if (file.exists(p)) {
            id_count <- length(readLines(p, warn = FALSE))
            id_file_exists <- TRUE
        }
    }
    if (!id_file_exists) input_ids_path <- NULL

    sp <- if (is.null(spatial)) NULL else if (inherits(spatial, "pywork_spatial")) {
        list(unit = spatial$unit, coord_system = spatial$coord_system)
    } else {
        stop("pywork_contract: 'spatial' must be a pywork_spatial() object ",
             "(not a plain list)", call. = FALSE)
    }

    ct <- list(
        contract_version = 2L,
        entry = entry,
        adapter = adapter %||% basename(mod),
        adapter_version = as.character(adapter_version %||% ""),
        device = device,
        seed = seed,
        params = params,
        inputs = in_desc,
        outputs = out_desc,
        input_ids = input_ids,
        input_ids_path = input_ids_path,
        input_ids_count = id_count,
        spatial = sp,
        packages = as.list(as.character(packages)),
        # Always JSON arrays, even for length 1 (auto_unbox would turn a
        # single module name into a scalar string, iterated char-by-char).
        env_verify = as.list(as.character(env_verify)),
        resume_from = if (!is.null(resume_from))
            normalizePath(resume_from, mustWork = FALSE) else NULL,
        checkpoints = "checkpoints"
    )
    class(ct) <- "pywork_contract"
    ct
}

is_abs_path <- function(p) {
    grepl("^([A-Za-z]:[\\\\/]|/|\\\\\\\\)", p)
}

#' Write a v2 contract to a job directory
#'
#' @param contract A `pywork_contract` object.
#' @param jobdir Job directory (inputs/ must exist).
#' @return Invisibly, the path to `contract.json`.
#' @export
pywork_contract_write <- function(contract, jobdir) {
    if (!inherits(contract, "pywork_contract")) {
        stop("pywork_contract_write: expected a pywork_contract object",
             call = FALSE)
    }
    jobdir <- normalizePath(jobdir, mustWork = FALSE)
    if (!dir.exists(file.path(jobdir, "inputs"))) {
        stop("pywork_contract_write: jobdir has no inputs/ directory",
             call = FALSE)
    }
    # Inline input_ids are materialised here, once, into input_ids_path.
    if (!is.null(contract$input_ids)) {
        idf <- file.path(jobdir, contract$input_ids_path %||% "inputs/cell_ids.txt")
        dir.create(dirname(idf), recursive = TRUE, showWarnings = FALSE)
        if (file.exists(idf)) {
            if (!identical(readLines(idf, warn = FALSE), contract$input_ids)) {
                stop("pywork_contract_write: input_ids_path exists and differs",
                     call. = FALSE)
            }
        } else {
            writeLines(contract$input_ids, idf)
        }
    } else if (!is.null(contract$input_ids_path)) {
        # The contract referenced an existing ID file (relative to `root` at
        # construction time); it must be present under the job dir too.
        idf <- file.path(jobdir, contract$input_ids_path)
        if (!file.exists(idf)) {
            stop("pywork_contract_write: input_ids_path '",
                 contract$input_ids_path, "' not found under jobdir",
                 call. = FALSE)
        }
    }
    out <- contract
    out$input_ids <- NULL  # the on-disk file is authoritative
    out$job_id <- basename(jobdir)
    out$manifest <- "manifest.json"
    # Materialise prior checkpoints (if any) into this job's checkpoints/.
    cp_dir <- file.path(jobdir, out$checkpoints %||% "checkpoints")
    dir.create(cp_dir, recursive = TRUE, showWarnings = FALSE)
    if (!is.null(out$resume_from)) {
        src <- out$resume_from
        prev <- file.path(src, "checkpoints")
        if (dir.exists(prev)) src <- prev
        if (!dir.exists(src)) {
            stop("pywork_contract_write: resume_from not found: ", src,
                 call. = FALSE)
        }
        for (f in list.files(src, all.files = TRUE, no.. = TRUE,
                             recursive = TRUE, full.names = FALSE)) {
            dst <- file.path(cp_dir, f)
            dir.create(dirname(dst), recursive = TRUE, showWarnings = FALSE)
            # Copy, never hard-link: the new job may update its checkpoints
            # in place, and hard links would corrupt the previous job's state.
            file.copy(file.path(src, f), dst, copy.mode = TRUE,
                      overwrite = TRUE)
        }
        # list.files() returns files only; preserve empty subdirectories too.
        for (dd in list.dirs(src, recursive = TRUE, full.names = FALSE)) {
            if (nzchar(dd)) {
                dir.create(file.path(cp_dir, dd), recursive = TRUE,
                           showWarnings = FALSE)
            }
        }
    }
    # Content-addressed dedup: every declared input is committed once to
    # the shared store and hard-linked into this job dir (copy fallback).
    for (nm in names(out$inputs)) {
        d <- out$inputs[[nm]]
        p <- d$path
        keys <- if (is.null(d$sha256)) rep(NA_character_, length(p)) else d$sha256
        stores <- character()
        for (i in seq_along(p)) {
            pp <- p[[i]]
            src <- if (is_abs_path(pp)) pp else file.path(jobdir, pp)
            dst <- src
            if (file.exists(src)) {
                res <- pywork_input_link(src, dst, key = keys[[i]])
                if (!is.null(res$key)) stores <- c(stores, res$key)
            }
        }
        if (length(stores)) out$inputs[[nm]]$store <- stores
    }
    # jsonlite::toJSON refuses classed lists (pywork_contract /
    # pywork_*_desc): strip S3 classes recursively before serialising.
    strip <- function(x) {
        if (is.list(x)) lapply(x, strip) else x
    }
    .pywork_write_json(file.path(jobdir, "contract.json"), strip(unclass(out)),
                       null = "null")
}

# ---- validation (independent R-side check of delivery vs contract) ----------

.pywork_read_id_col <- function(path, format, id_col) {
    if (identical(format, "parquet")) {
        if (!requireNamespace("arrow", quietly = TRUE)) {
            stop("reading parquet artifacts requires the 'arrow' package",
                 call. = FALSE)
        }
        d <- arrow::read_parquet(path)
        nm <- if (is.character(id_col)) id_col else if (is.numeric(id_col))
            names(d)[as.integer(id_col) + 1L] else
            if ("id" %in% names(d)) "id" else names(d)[1]
        if (is.null(nm) || !(nm %in% names(d))) {
            stop("pywork contract: id_col '", nm, "' absent from '",
                 basename(path), "'", call. = FALSE)
        }
        return(as.character(d[[nm]]))
    }
    sep <- if (identical(format, "tsv")) "\t" else ","
    is_gz <- grepl("\\.gz$", path)
    con <- if (is_gz) gzfile(path, "rt") else file(path, "rt")
    on.exit(close(con), add = TRUE)
    header <- readLines(con, n = 1L, warn = FALSE)
    if (!length(header)) return(character())
    fields <- .pywork_split_delim(header, sep)
    idx <- if (is.null(id_col)) 1L else if (is.character(id_col)) {
        hit <- which(fields == id_col)
        if (!length(hit)) {
            stop("pywork contract: id_col '", id_col, "' absent from '",
                 basename(path), "'", call. = FALSE)
        }
        hit[1]
    } else as.integer(id_col) + 1L
    out <- character()
    repeat {
        line <- readLines(con, n = 1L, warn = FALSE)
        if (!length(line)) break
        parts <- .pywork_split_delim(line, sep)
        if (length(parts) < idx) {
            stop("pywork contract: row missing ID column in '",
                 basename(path), "'", call. = FALSE)
        }
        out <- c(out, parts[idx])
    }
    out
}

# Read column IDs from the header of a column-oriented artifact
# (first header field is the row/feature-name column).
.pywork_read_col_ids <- function(path, format) {
    if (identical(format, "parquet")) {
        if (!requireNamespace("arrow", quietly = TRUE)) {
            stop("reading parquet artifacts requires the 'arrow' package",
                 call. = FALSE)
        }
        return(as.character(names(arrow::read_parquet(path)))[-1])
    }
    sep <- if (identical(format, "tsv")) "\t" else ","
    is_gz <- grepl("\\.gz$", path)
    con <- if (is_gz) gzfile(path, "rt") else file(path, "rt")
    on.exit(close(con), add = TRUE)
    header <- readLines(con, n = 1L, warn = FALSE)
    if (!length(header)) return(character())
    .pywork_split_delim(header, sep)[-1]
}

.pywork_file_dims <- function(path, format, id_col, ids = NULL) {
    if (identical(format, "parquet")) {
        if (!requireNamespace("arrow", quietly = TRUE)) {
            stop("reading parquet artifacts requires the 'arrow' package",
                 call. = FALSE)
        }
        d <- arrow::read_parquet(path)
        has_id <- !is.null(ids) || !is.null(id_col) ||
            "id" %in% names(d)
        return(c(nrow(d), max(ncol(d) - as.integer(has_id), 0L)))
    }
    sep <- if (identical(format, "tsv")) "\t" else ","
    is_gz <- grepl("\\.gz$", path)
    con <- if (is_gz) gzfile(path, "rt") else file(path, "rt")
    on.exit(close(con), add = TRUE)
    header <- readLines(con, n = 1L, warn = FALSE)
    if (!length(header)) return(c(0L, 0L))
    fields <- .pywork_split_delim(header, sep)
    has_id <- !is.null(ids) || !is.null(id_col) || identical(fields[1], "")
    n_rows <- 0L
    repeat {
        line <- readLines(con, n = 1L, warn = FALSE)
        if (!length(line)) break
        n_rows <- n_rows + 1L
    }
    c(n_rows, max(length(fields) - as.integer(has_id), 0L))
}

.pywork_validate_v2 <- function(manifest, jobdir, contract) {
    if (identical(as.integer(manifest$contract_version %||% NA), 2L) == FALSE) {
        stop("pywork contract: manifest is not contract_version 2",
             call. = FALSE)
    }
    mouts <- .pywork_manifest_outputs(manifest)
    by_name <- setNames(mouts, vapply(mouts, function(o)
        o$name %||% o$path %||% "output", character(1)))
    expected <- contract$outputs

    # The contract is the single source of truth: a manifest may not declare
    # outputs the contract does not expect (they would otherwise bypass every
    # ID/dims/spatial check and still be returned by pywork_collect()).
    extra <- setdiff(names(by_name), names(expected))
    if (length(extra)) {
        stop("pywork contract: manifest declares undeclared output(s): ",
             paste(extra, collapse = ", "), call. = FALSE)
    }

    # Expected input IDs: contract input_ids_path or inline vector.
    expected_ids <- contract$input_ids
    if (is.null(expected_ids) && !is.null(contract$input_ids_path)) {
        idf <- .pywork_artifact_fullpath(jobdir, contract$input_ids_path)
        if (file.exists(idf)) expected_ids <- readLines(idf, warn = FALSE)
    }
    if (!is.null(contract$input_ids_count) &&
        !is.null(expected_ids) &&
        length(expected_ids) != as.integer(contract$input_ids_count)) {
        stop("pywork contract: input IDs count mismatch", call. = FALSE)
    }

    for (nm in names(expected)) {
        spec <- expected[[nm]]
        mout <- by_name[[nm]]
        if (is.null(mout)) {
            stop("pywork contract: expected output '", nm,
                 "' missing from manifest", call. = FALSE)
        }
        if (!identical(.pywork_fwd(mout$path), .pywork_fwd(spec$path))) {
            stop("pywork contract: output '", nm, "' path '",
                 mout$path, "' != expected '", spec$path, "'", call. = FALSE)
        }
        full <- .pywork_artifact_fullpath(jobdir, mout$path)
        if (!file.exists(full)) {
            stop("pywork contract: declared output '", nm,
                 "' artifact missing: ", mout$path, call. = FALSE)
        }
        if (identical(spec$format %||% "csv", "json")) {
            # Existence is verified; validate JSON syntax independently.
            tryCatch(jsonlite::fromJSON(full, simplifyVector = TRUE),
                     error = function(e) {
                         stop("pywork contract: output '", nm,
                              "' invalid JSON: ", conditionMessage(e),
                              call. = FALSE)
                     })
            next
        }
        # Independent R-side dims check (not just trusting manifest numbers)
        dims <- .pywork_file_dims(full, spec$format %||% "csv",
                                  spec$id_col, spec$ids)
        if (!is.null(spec$min_rows) && dims[1] < as.integer(spec$min_rows)) {
            stop("pywork contract: output '", nm, "' has ", dims[1],
                 " rows, contract requires >= ", spec$min_rows, call. = FALSE)
        }
        if (!is.null(spec$n_cols) && dims[2] != as.integer(spec$n_cols)) {
            stop("pywork contract: output '", nm, "' has ", dims[2],
                 " columns, contract requires ", spec$n_cols, call. = FALSE)
        }
        ids_mode <- spec$ids %||% NULL
        if (!identical(mout$id_check, ids_mode)) {
            stop("pywork contract: output '", nm, "' id_check '",
                 mout$id_check %||% "<none>", "' != contract '",
                 ids_mode %||% "<none>", "'", call. = FALSE)
        }
        if (identical(ids_mode, "input")) {
            if (is.null(expected_ids)) {
                stop("pywork contract: output '", nm,
                     "' requires input IDs but none available", call. = FALSE)
            }
            got <- .pywork_read_id_col(full, spec$format %||% "csv", spec$id_col)
            if (!identical(got, as.character(expected_ids))) {
                stop("pywork contract: output '", nm,
                     "' row IDs differ from input IDs", call. = FALSE)
            }
        } else if (identical(ids_mode, "input_cols")) {
            if (is.null(expected_ids)) {
                stop("pywork contract: output '", nm,
                     "' requires input IDs but none available", call. = FALSE)
            }
            got <- .pywork_read_col_ids(full, spec$format %||% "csv")
            if (!identical(got, as.character(expected_ids))) {
                stop("pywork contract: output '", nm,
                     "' column IDs differ from input IDs", call. = FALSE)
            }
        } else if (identical(ids_mode, "self")) {
            got <- .pywork_read_id_col(full, spec$format %||% "csv", spec$id_col)
            if (!length(got) || anyDuplicated(got)) {
                stop("pywork contract: output '", nm,
                     "' declares self IDs but they are missing or duplicated",
                     call. = FALSE)
            }
        }
    }

    # Environment gate: manifest must record every declared module.
    want_mods <- contract$env_verify
    if (length(want_mods)) {
        got_mods <- names(manifest$env$modules %||% list())
        missing_mods <- setdiff(as.character(want_mods), got_mods)
        if (length(missing_mods)) {
            stop("pywork contract: manifest missing env_verify modules: ",
                 paste(missing_mods, collapse = ", "), call. = FALSE)
        }
    }

    # Spatial must match in both directions, same rule as v1.
    if (is.null(contract$spatial)) {
        if (!is.null(manifest$spatial)) {
            stop("pywork contract: manifest declares spatial but contract has none",
                 call. = FALSE)
        }
    } else {
        sp <- manifest$spatial
        if (is.null(sp) ||
            !identical(sp$unit, contract$spatial$unit) ||
            !identical(sp$coord_system, contract$spatial$coord_system)) {
            stop("pywork contract: spatial unit/coord_system mismatch vs contract",
                 call. = FALSE)
        }
    }
    invisible(TRUE)
}

# ---- submit / run -----------------------------------------------------------

#' Run a v2 contract end-to-end
#'
#' Writes `contract.json` into `jobdir`, submits the generic pywork runner,
#' waits for completion and validates the delivered `manifest.json` against
#' the contract. This is the recommended v2 entry point.
#'
#' @param contract A `pywork_contract` object.
#' @param backend Execution backend passed to [pywork_submit()]; see
#'   [pywork_backends()].
#' @inheritParams pywork_run
#' @return [pywork_collect()] result: `list(manifest, jobdir, artifacts, job)`;
#'   or the `pywork_job` handle when `wait = FALSE`.
#' @export
pywork_run_contract <- function(contract, env = NULL, jobdir = NULL,
                                timeout = Inf, wait = TRUE,
                                backend = "local", ...) {
    if (!inherits(contract, "pywork_contract")) {
        stop("pywork_run_contract: expected a pywork_contract object",
             call. = FALSE)
    }
    if (is.null(jobdir)) jobdir <- pywork_jobdir(contract$adapter %||% "job")
    # pywork_submit_contract() writes contract.json itself; calling
    # pywork_contract_write() here too would duplicate checkpoint copies
    # and input-store linking.
    job <- pywork_submit_contract(contract, env = env, jobdir = jobdir,
                                  backend = backend, ...)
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
    pywork_collect(job)
}

#' Submit a v2 contract job without waiting
#'
#' @param contract A `pywork_contract` object.
#' @inheritParams pywork_submit
#' @param ... Extra args passed to [pywork_submit()] (e.g. `stdout_file`).
#' @return A `pywork_job` handle.
#' @export
pywork_submit_contract <- function(contract, env = NULL, jobdir = NULL,
                                   detach = TRUE, backend = "local", ...) {
    if (!inherits(contract, "pywork_contract")) {
        stop("pywork_submit_contract: expected a pywork_contract object",
             call. = FALSE)
    }
    if (is.null(jobdir)) jobdir <- pywork_jobdir(contract$adapter %||% "job")
    pywork_contract_write(contract, jobdir)
    runner <- system.file("python", "pywork", "runner.py", package = "pywork")
    if (!nzchar(runner) || !file.exists(runner)) {
        stop("pywork runner.py not found in installation", call. = FALSE)
    }
    pywork_submit(runner, args = c("--contract", "contract.json"), env = env,
                  params = contract$params, jobdir = jobdir,
                  detach = detach, backend = backend, ...)
}
