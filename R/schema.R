#' Contract schema for pywork jobs
#'
#' A schema is the shared, typed contract every adapter fills in. It declares
#' what outputs must be produced and, optionally, what spatial coordinates
#' the method consumes. Validation is semantic - IDs, declared dims, units -
#' not file-format; h5ad/csv reading is delegated to zellkonverter/anndataR
#' outside pywork. Every field of the schema is enforced by
#' [pywork_validate_manifest()]; descriptive claims about the method (input
#' layer, feature namespace, matrix orientation) belong in the adapter's
#' params, not here.
#'
#' @param spatial Optional `pywork_spatial()` spec. When given, the manifest
#'   must echo the same `unit` and `coord_system`; when `NULL`, the manifest
#'   must not carry a spatial block.
#' @param outputs Named list of declared outputs. Each element is a list with
#'   `id_file` (basename of the `.ids` file, or NULL for ID-less outputs),
#'   optional `subset_ok` (logical; output IDs may be a subset of input IDs),
#'   optional `min_rows` (lower bound on the output row count) and optional
#'   exact `n_cols`. The validator checks `min_rows`/`n_cols` against `dims`
#'   in the manifest when the manifest reports them.
#'
#' @return Object of class `"pywork_schema"`.
#' @export
pywork_schema <- function(spatial = NULL, outputs = list()) {
    schema <- list(
        schema_version = 1L,
        spatial        = spatial,
        outputs        = outputs
    )
    class(schema) <- "pywork_schema"
    schema
}

#' Spatial contract spec
#'
#' @param unit Coordinate unit: "um", "px" or "mm" (enum; mismatch rejects,
#'   no auto-conversion in v1).
#' @param coord_system Reference frame label, e.g. "pixel", "tissue",
#'   "micron". Free-form but must match between R spec and manifest.
#'
#' @return Object of class `"pywork_spatial"`.
#' @export
pywork_spatial <- function(unit = c("um", "px", "mm"),
                           coord_system = "tissue") {
    spec <- list(
        unit         = match.arg(unit),
        coord_system = coord_system
    )
    class(spec) <- "pywork_spatial"
    spec
}

# Normalize manifest$outputs to a list of per-output lists.
# jsonlite::read_json(simplifyVector = TRUE) collapses an array of objects
# into a data.frame, so manifest$outputs may be a df; rows become lists with
# NULL for missing/NA fields.
.pywork_manifest_outputs <- function(manifest) {
    outs <- manifest$outputs
    if (is.data.frame(outs)) {
        lapply(seq_len(nrow(outs)), function(i) {
            r <- as.list(outs[i, , drop = FALSE])
            lapply(r, function(x) {
                if (is.list(x) && length(x) == 1L && !is.null(x[[1]])) x <- x[[1]]
                if (length(x) == 1L && (is.na(x) || identical(x, ""))) NULL else x
            })
        })
    } else if (is.list(outs)) {
        lapply(outs, function(o) {
            if (!is.list(o)) return(list())
            lapply(o, function(x) {
                if (length(x) == 1L && (is.atomic(x) && (is.na(x) || identical(x, "")))) NULL else x
            })
        })
    } else {
        list()
    }
}

# ---- validation -------------------------------------------------------------

# Validate one declared output's ID file against the input ID set.
# ids_input: character vector of expected IDs (from inputs/cell_ids.txt).
# ids_output: character vector read from artifacts/<name>.ids (may be NULL).
# subset_ok: TRUE allows output IDs to be a declared subset of inputs.
# Returns invisible(NULL) on success, error otherwise.
.pywork_check_ids <- function(ids_input, ids_output, subset_ok = FALSE,
                              output_name = "output") {
    if (is.null(ids_output)) {
        stop("pywork contract: output '", output_name,
             "' has no .ids file", call. = FALSE)
    }
    ids_output <- as.character(ids_output)
    if (anyDuplicated(ids_output)) {
        stop("pywork contract: output '", output_name,
             "' contains duplicate IDs", call. = FALSE)
    }
    unknown <- setdiff(ids_output, ids_input)
    if (length(unknown)) {
        stop("pywork contract: output '", output_name,
             "' has ", length(unknown), " ID(s) not in input (e.g. ",
             paste(utils::head(unknown, 3), collapse = ", "), ")",
             call. = FALSE)
    }
    if (!subset_ok) {
        missing <- setdiff(ids_input, ids_output)
        if (length(missing)) {
            stop("pywork contract: output '", output_name,
                 "' is missing ", length(missing),
                 " input ID(s) (e.g. ",
                 paste(utils::head(missing, 3), collapse = ", "),
                 "); declare subset_ok = TRUE or fix the adapter",
                 call. = FALSE)
        }
    }
    invisible(NULL)
}

#' Validate a finished job's manifest and artifacts against a schema
#'
#' Exported for adapter authors and tests; [pywork_collect()] calls it.
#' Checks required manifest fields, schema_version, artifact existence,
#' output ID sets (against `input_ids` or `inputs/cell_ids.txt`), declared
#' `min_rows`/`n_cols`, and the spatial unit/coord_system contract.
#'
#' @param manifest Parsed manifest.json (list).
#' @param jobdir Job directory containing artifacts/.
#' @param schema A `pywork_schema` object, or NULL to skip schema checks
#'   (only structural manifest checks and manifest-declared id_files are
#'   checked then).
#' @param input_ids Character vector of input cell/spot IDs, or NULL to
#'   read `jobdir/inputs/cell_ids.txt`.
#' @return TRUE invisibly; stops with an error on any violation.
#' @export
pywork_validate_manifest <- function(manifest, jobdir,
                                     schema = NULL, input_ids = NULL) {
    # v2: contract.json is the single source of truth for expectations;
    # validate delivery against it directly (including an independent
    # R-side read of output row IDs and dimensions).
    cf <- file.path(jobdir, "contract.json")
    if (file.exists(cf)) {
        ct <- .pywork_read_json(cf)
        if (identical(as.integer(ct$contract_version %||% NA), 2L)) {
            return(.pywork_validate_v2(manifest, jobdir, ct))
        }
    }
    if (is.null(manifest) || !is.list(manifest)) {
        stop("pywork contract: manifest.json missing or unparseable",
             call. = FALSE)
    }
    for (f in c("job_id", "adapter", "python", "outputs")) {
        if (is.null(manifest[[f]])) {
            stop("pywork contract: manifest missing required field '", f, "'",
                 call. = FALSE)
        }
    }
    # Contract version: absent means schema v1 (older manifests); a value
    # other than the version this validator understands is refused.
    sv <- manifest$schema_version
    if (!is.null(sv) && !identical(as.integer(sv), 1L)) {
        stop("pywork contract: unsupported schema_version '", sv, "'",
             call. = FALSE)
    }
    mouts <- .pywork_manifest_outputs(manifest)
    if (!length(mouts)) {
        stop("pywork contract: manifest$outputs is empty", call. = FALSE)
    }

    if (is.null(input_ids)) {
        idf <- file.path(jobdir, "inputs", "cell_ids.txt")
        input_ids <- if (file.exists(idf)) {
            readLines(idf, warn = FALSE)
        } else NULL
    }

    # artifact existence for every manifest-declared output
    for (i in seq_along(mouts)) {
        out <- mouts[[i]]
        oname <- out$name %||% paste0("output", i)
        ok <- !is.null(out$path) &&
            file.exists(.pywork_artifact_fullpath(jobdir, out$path))
        if (!ok) {
            stop("pywork contract: declared output '", oname,
                 "' artifact missing: ", out$path %||% "<no path>",
                 call. = FALSE)
        }
    }

    # ID validation. When a schema is given, the schema is authoritative:
    # every schema output must appear in the manifest, and if the schema
    # declares id_file the manifest output must honour it (a manifest cannot
    # silently drop the ID contract). Without a schema, manifest-declared
    # id_files are checked as-is.
    check_one <- function(oname, id_file, subset_ok) {
        if (is.null(id_file)) return(invisible(NULL))
        if (is.null(input_ids)) {
            stop("pywork contract: output '", oname,
                 "' declares id_file '", id_file, "' but no input IDs ",
                 "are available (inputs/cell_ids.txt missing and ",
                 "input_ids = NULL)", call. = FALSE)
        }
        ids_path <- .pywork_artifact_fullpath(jobdir,
                                              file.path("artifacts", id_file))
        ids_out <- if (file.exists(ids_path)) {
            readLines(ids_path, warn = FALSE)
        } else NULL
        .pywork_check_ids(input_ids, ids_out,
                          subset_ok = isTRUE(subset_ok),
                          output_name = oname)
    }

    if (!is.null(schema)) {
        for (nm in names(schema$outputs)) {
            spec <- schema$outputs[[nm]]
            idx <- which(vapply(mouts,
                                function(o) identical(o$name %||% o$path, nm),
                                logical(1)))
            if (!length(idx)) {
                stop("pywork contract: schema output '", nm,
                     "' not produced by job", call. = FALSE)
            }
            mout <- mouts[[idx[1]]]
            # schema demands IDs -> manifest must declare the same id_file
            if (!is.null(spec$id_file) &&
                (is.null(mout$id_file) || !identical(mout$id_file, spec$id_file))) {
                stop("pywork contract: output '", nm,
                     "' manifest id_file '", mout$id_file %||% "<none>",
                     "' does not honour schema id_file '", spec$id_file, "'",
                     call. = FALSE)
            }
            # Optional dims expectations from the schema: min_rows is a lower
            # bound on the row count, n_cols is an exact column count. They
            # are checked only when the manifest reports dims.
            dims <- mout$dims
            if (!is.null(dims) && is.list(dims)) {
                if (!is.null(spec$min_rows) && !is.null(dims$n_rows) &&
                    dims$n_rows < spec$min_rows) {
                    stop("pywork contract: output '", nm, "' has ",
                         dims$n_rows, " rows, schema requires at least ",
                         spec$min_rows, call. = FALSE)
                }
                if (!is.null(spec$n_cols) && !is.null(dims$n_cols) &&
                    !identical(as.integer(dims$n_cols),
                               as.integer(spec$n_cols))) {
                    stop("pywork contract: output '", nm, "' has ",
                         dims$n_cols, " columns, schema requires ",
                         spec$n_cols, call. = FALSE)
                }
            }
            check_one(nm, spec$id_file %||% mout$id_file,
                      mout$subset_ok %||% spec$subset_ok)
        }
    } else {
        for (i in seq_along(mouts)) {
            out <- mouts[[i]]
            check_one(out$name %||% paste0("output", i),
                      out$id_file, out$subset_ok)
        }
    }

    # Schema-level spatial checks
    if (!is.null(schema)) {
        if (!is.null(schema$spatial)) {
            if (is.null(manifest$spatial)) {
                stop("pywork contract: schema declares spatial but manifest has none",
                     call. = FALSE)
            }
            sp_m <- manifest$spatial
            if (!identical(sp_m$unit, schema$spatial$unit)) {
                stop("pywork contract: spatial unit mismatch - schema '",
                     schema$spatial$unit, "' vs manifest '", sp_m$unit,
                     "'", call. = FALSE)
            }
            if (!identical(sp_m$coord_system, schema$spatial$coord_system)) {
                stop("pywork contract: coord_system mismatch - schema '",
                     schema$spatial$coord_system, "' vs manifest '",
                     sp_m$coord_system, "'", call. = FALSE)
            }
        } else {
            # "forbidden for non-spatial ones": if the schema declares no
            # spatial block, the manifest must not carry one either.
            if (!is.null(manifest$spatial)) {
                stop("pywork contract: manifest declares spatial but ",
                     "schema has none", call. = FALSE)
            }
        }
    }
    invisible(TRUE)
}

# NULL-coalescing helper (avoids importing rlang for one op)
`%||%` <- function(a, b) if (is.null(a)) b else a
