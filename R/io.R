# Format-neutral IO helpers for adapter authors (no downstream semantics).

#' Write a sparse/dense matrix as a standard mtx directory
#'
#' Writes `<path>/matrix.mtx` (rows = features, columns = barcodes) plus
#' `features.tsv` and `barcodes.tsv`. This layout is understood natively by
#' scipy (`mmread`), CellPhoneDB (`_read_mtx`), 10x tools and many other
#' Python methods, and avoids anndata version coupling between R's
#' `zellkonverter` and the target Python environment.
#'
#' @param mat A matrix or `Matrix::sparseMatrix` with features in rows and
#'   barcodes/cells in columns.
#' @param path Destination directory (created if missing).
#' @param features Character vector of feature names (default `rownames(mat)`).
#' @param barcodes Character vector of barcode/cell names (default `colnames(mat)`).
#' @return Invisibly, `path`.
#' @export
pywork_write_mtx <- function(mat, path, features = rownames(mat),
                             barcodes = colnames(mat)) {
    if (!requireNamespace("Matrix", quietly = TRUE)) {
        stop("pywork_write_mtx requires the 'Matrix' package", call. = FALSE)
    }
    if (is.null(dim(mat)) || length(features) != nrow(mat) ||
        length(barcodes) != ncol(mat)) {
        stop("pywork_write_mtx: dimensions of mat/features/barcodes inconsistent",
             call. = FALSE)
    }
    if (anyDuplicated(features) || anyDuplicated(barcodes)) {
        stop("pywork_write_mtx: duplicate feature or barcode names",
             call. = FALSE)
    }
    dir.create(path, recursive = TRUE, showWarnings = FALSE)
    if (!inherits(mat, "sparseMatrix")) {
        mat <- Matrix::Matrix(mat, sparse = TRUE)
    }
    Matrix::writeMM(mat, file.path(path, "matrix.mtx"))
    writeLines(as.character(features), file.path(path, "features.tsv"))
    writeLines(as.character(barcodes), file.path(path, "barcodes.tsv"))
    invisible(path)
}
