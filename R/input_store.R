# Content-addressed input store for pywork v2 jobs.
#
# The store holds one physical copy of each distinct input (identified by
# SHA-256, or by an explicit content key). Job directories hold hard links
# into the store (falling back to copies on filesystems / Windows setups
# where hard links are not permitted), so N jobs on the same input use 1
# copy of the disk and deleting a job never removes shared inputs.

#' Root directory of the content-addressed input store
#'
#' Defaults to `<pywork_home()>/inputs`. Override with
#'   `options(pywork.input_store = ...)` or `PYWORK_INPUT_STORE`. Set the
#'   option to `FALSE` to disable automatic input deduplication.
#' @return character(1) path (created if missing), or NULL when disabled.
#' @export
pywork_input_store <- function() {
    opt <- getOption("pywork.input_store",
                     Sys.getenv("PYWORK_INPUT_STORE", unset = ""))
    if (identical(opt, FALSE)) return(NULL)
    root <- if (nzchar(opt)) opt else file.path(pywork_home(), "inputs")
    root <- path.expand(root)
    dir.create(root, recursive = TRUE, showWarnings = FALSE)
    root
}

# SHA-256 of a file, or a stable composite hash of a directory's files.
# Matches pywork.manifest.sha256_path() on the Python side.
.pywork_sha256_path <- function(p) {
    if (dir.exists(p)) .pywork_dir_sha256(p) else
        unname(digest::digest(file = p, algo = "sha256"))
}

# Atomic-ish commit of a file or directory tree into the store under `key`
# (either the file SHA-256 or an explicit content alias). A sibling
# `<dest>.meta.json` records the real file SHA-256 so aliases cannot be
# silently reused for different content, without polluting directory inputs.
.pywork_store_commit <- function(src, key, file_sha, store) {
    dest <- file.path(store, key)
    meta <- paste0(dest, ".meta.json")
    if (dir.exists(dest) || file.exists(dest)) {
        cur <- .pywork_sha256_path(dest)
        rec <- .pywork_read_json(meta)
        known <- if (!is.null(rec$file_sha256)) rec$file_sha256 else
            if (identical(key, file_sha)) cur else NULL
        if (!identical(known, file_sha)) {
            stop("pywork input store: key '", key,
                 "' already exists with different content", call. = FALSE)
        }
        return(dest)
    }
    tmp <- paste0(dest, ".tmp-", Sys.getpid())
    on.exit(unlink(tmp, recursive = TRUE, force = TRUE), add = TRUE)
    if (dir.exists(src)) {
        dir.create(tmp, recursive = TRUE, showWarnings = FALSE)
        ok <- file.copy(list.files(src, all.files = TRUE, no.. = TRUE,
                                   full.names = TRUE),
                        tmp, recursive = TRUE, copy.mode = TRUE)
        if (!all(ok)) stop("pywork input store: failed to copy '", src, "'",
                           call. = FALSE)
    } else {
        ok <- file.copy(src, tmp, copy.mode = TRUE)
        if (!isTRUE(ok)) stop("pywork input store: failed to copy '", src, "'",
                              call. = FALSE)
    }
    file.rename(tmp, dest)
    # Protect shared inputs from accidental in-place writes through a hard
    # link (which would silently corrupt every other job using this key).
    fs <- if (dir.exists(dest)) {
        list.files(dest, recursive = TRUE, full.names = TRUE)
    } else dest
    try(Sys.chmod(fs, mode = "0444"), silent = TRUE)
    .pywork_write_json(meta, list(key = key, file_sha256 = file_sha,
                                  created = format(Sys.time(),
                                                   "%Y-%m-%dT%H:%M:%S%z")))
    dest
}

# Hard-link a file or directory tree; returns FALSE if any link failed.
.pywork_link_tree <- function(src, dst) {
    if (dir.exists(src)) {
        dir.create(dst, recursive = TRUE, showWarnings = FALSE)
        files <- list.files(src, all.files = TRUE, no.. = TRUE,
                            recursive = TRUE, full.names = FALSE)
        for (f in files) {
            target <- file.path(dst, f)
            dir.create(dirname(target), recursive = TRUE, showWarnings = FALSE)
            if (!suppressWarnings(file.link(file.path(src, f), target))) {
                return(FALSE)
            }
        }
        TRUE
    } else {
        dir.create(dirname(dst), recursive = TRUE, showWarnings = FALSE)
        isTRUE(suppressWarnings(file.link(src, dst)))
    }
}

#' Commit an input file or directory to the input store
#'
#' Stores one physical copy under `pywork_input_store()/<key>`, where `key`
#' defaults to the content SHA-256. Repeated calls with the same content
#' (or same explicit key) are no-ops.
#'
#' @param src Path to an existing file or directory.
#' @param key Optional explicit cache key (e.g. from [pywork_content_key()],
#'   which lets an adapter skip writing an unchanged h5ad/mtx altogether).
#'   Defaults to the file SHA-256. When the key already exists with
#'   different content, an error is raised rather than silently overwriting.
#' @param store Optional store root; default [pywork_input_store()].
#' @return Invisibly, the path inside the store.
#' @export
pywork_input_commit <- function(src, key = NULL, store = NULL) {
    if (!file.exists(src)) stop("pywork_input_commit: not found: ", src,
                                call. = FALSE)
    store <- store %||% pywork_input_store()
    if (is.null(store)) return(normalizePath(src))
    content_sha <- .pywork_sha256_path(src)
    key <- as.character(key %||% content_sha)
    invisible(.pywork_store_commit(normalizePath(src), key, content_sha, store))
}

#' Path to a cached input by key, if present
#'
#' @param key Cache key (SHA-256 or explicit key from
#'   [pywork_content_key()]).
#' @param store Optional store root; default [pywork_input_store()].
#' @return Path inside the store, or NULL when not cached.
#' @export
pywork_input_path <- function(key, store = NULL) {
    store <- store %||% pywork_input_store()
    if (is.null(store) || is.null(key) || !length(key) ||
        is.na(key) || !nzchar(key)) return(NULL)
    p <- file.path(store, as.character(key))
    if (file.exists(p) || dir.exists(p)) p else NULL
}

#' Link an input into a job directory via the content-addressed store
#'
#' Commits `src` to the store and hard-links it (or its files, for a
#' directory) to `dst`. Falls back to copying when hard links are not
#' supported (e.g. cross-volume or restricted Windows filesystems).
#'
#' @param src Existing file or directory.
#' @param dst Destination path inside the job directory.
#' @inheritParams pywork_input_commit
#' @return Invisibly, a list with `path`, `store`, `key` and `linked` (TRUE
#'   when hard links succeeded, FALSE when copied).
#' @export
pywork_input_link <- function(src, dst, key = NULL, store = NULL) {
    store <- store %||% pywork_input_store()
    if (is.null(store)) {
        return(invisible(list(path = dst, store = NULL, key = NULL,
                              linked = FALSE)))
    }
    src <- normalizePath(src)
    file_sha <- .pywork_sha256_path(src)
    key <- as.character(key %||% file_sha)
    sp <- .pywork_store_commit(src, key, file_sha, store)
    dst <- normalizePath(dst, mustWork = FALSE)
    if (identical(sp, dst)) {
        return(invisible(list(path = dst, store = sp, key = key,
                              linked = TRUE)))
    }
    # Replace any existing file at dst (typically the copy just written by
    # the adapter) with a link to the store copy.
    if (dir.exists(dst)) unlink(dst, recursive = TRUE, force = TRUE)
    else if (file.exists(dst)) unlink(dst, force = TRUE)
    linked <- .pywork_link_tree(sp, dst)
    if (!linked) {
        unlink(dst, recursive = TRUE, force = TRUE)
        if (dir.exists(sp)) {
            dir.create(dst, recursive = TRUE, showWarnings = FALSE)
            ok <- file.copy(list.files(sp, all.files = TRUE, no.. = TRUE,
                                       full.names = TRUE),
                            dst, recursive = TRUE, copy.mode = TRUE)
            if (!all(ok)) stop("pywork_input_link: failed to copy '", sp, "'",
                               call. = FALSE)
        } else {
            ok <- file.copy(sp, dst, copy.mode = TRUE)
            if (!isTRUE(ok)) stop("pywork_input_link: failed to copy '", sp, "'",
                                  call. = FALSE)
        }
    }
    invisible(list(path = dst, store = sp, key = key,
                   sha256 = file_sha, linked = linked))
}

#' Stable content key for an R matrix or SummarizedExperiment
#'
#' Hashes dimensions, dimnames and numeric data so an adapter can check
#' [pywork_input_path()] before writing an expensive h5ad/mtx file: a cache
#' hit means zero input IO for the new job.
#'
#' @param x A matrix, `Matrix::sparseMatrix`, or SummarizedExperiment with
#'   a `counts` assay.
#' @return character(1) lowercase hex SHA-256.
#' @export
pywork_content_key <- function(x) {
    if (inherits(x, "SummarizedExperiment")) {
        if (!requireNamespace("SummarizedExperiment", quietly = TRUE)) {
            stop("pywork_content_key: SummarizedExperiment is required",
                 call. = FALSE)
        }
        x <- SummarizedExperiment::assay(x, "counts")
    }
    if (inherits(x, "sparseMatrix")) {
        # Normalise through dgCMatrix first: dgTMatrix carries @j/@i triplets
        # instead of @p, and a raw component hash would differ for the same
        # content in different sparse representations.
        y <- if (methods::is(x, "CsparseMatrix")) x else
            methods::as(x, "CsparseMatrix")
        payload <- list(dim = dim(y),
                        dimnames = dimnames(y),
                        x = as.numeric(y@x),
                        i = as.integer(y@i),
                        p = as.integer(y@p))
    } else if (is.matrix(x)) {
        payload <- list(dim = dim(x), dimnames = dimnames(x),
                        x = as.numeric(x))
    } else {
        stop("pywork_content_key: expected a matrix, sparseMatrix or ",
             "SummarizedExperiment with a 'counts' assay", call. = FALSE)
    }
    unname(digest::digest(payload, algo = "sha256"))
}

#' List input store entries and their referencing jobs
#'
#' @param store Optional store root; default [pywork_input_store()].
#' @return data.frame with `key`, `size_mb`, `n_refs`, `jobs`.
#' @export
pywork_input_store_list <- function(store = NULL) {
    store <- store %||% pywork_input_store()
    if (is.null(store)) {
        return(data.frame(key = character(), size_mb = numeric(),
                          n_refs = integer(), jobs = character(),
                          stringsAsFactors = FALSE))
    }
    keys <- basename(list.files(store, full.names = FALSE))
    keys <- keys[!grepl("\\.tmp-|\\.meta\\.json$", keys)]
    # Scan contracts of all jobs (including deleted? only live job dirs).
    root <- pywork_job_root()
    refs <- setNames(vector("list", length(keys)), keys)
    for (d in list.dirs(root, recursive = FALSE, full.names = TRUE)) {
        cf <- file.path(d, "contract.json")
        if (!file.exists(cf)) next
        ct <- .pywork_read_json(cf)
        for (inp in ct$inputs %||% list()) {
            # inp$store is a vector when an input declares multiple paths
            # (pywork_input(c(...))); iterate each key individually.
            ks <- inp$store %||% inp$sha256
            for (k in as.list(ks)) {
                if (!is.null(k) && !is.na(k) && k %in% keys) {
                    refs[[k]] <- c(refs[[k]], basename(d))
                }
            }
        }
    }
    do.call(rbind, lapply(keys, function(k) {
        p <- file.path(store, k)
        sz <- if (dir.exists(p)) {
            sum(file.info(list.files(p, recursive = TRUE,
                                     full.names = TRUE))$size, na.rm = TRUE)
        } else file.info(p)$size
        data.frame(key = k, size_mb = round(sz / (1024^2), 3),
                   n_refs = length(unique(refs[[k]])),
                   jobs = paste(unique(refs[[k]]), collapse = ","),
                   stringsAsFactors = FALSE)
    }))
}

#' Garbage-collect unreferenced entries from the input store
#'
#' @param dry_run If TRUE (default), report what would be removed without
#'   deleting anything.
#' @param store Optional store root; default [pywork_input_store()].
#' @return Invisibly, character vector of removed (or would-remove) keys.
#' @export
pywork_input_store_gc <- function(dry_run = TRUE, store = NULL) {
    store <- store %||% pywork_input_store()
    if (is.null(store)) return(invisible(character()))
    tab <- pywork_input_store_list(store)
    orphan <- tab$key[tab$n_refs == 0L]
    if (!dry_run && length(orphan)) {
        unlink(c(file.path(store, orphan),
                 paste0(file.path(store, orphan), ".meta.json")),
               recursive = TRUE, force = TRUE)
    }
    invisible(orphan)
}
