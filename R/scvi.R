#' Run scVI integration via pywork
#'
#' R-object-in / R-object-out adapter: a SingleCellExperiment with a counts
#' assay and a batch column goes in; the `scVI` reducedDim comes back. The
#' Python side is `inst/adapters/scvi_job.py` in this package — users never
#' touch it.
#'
#' @param sce SingleCellExperiment with `counts` assay and `batch` in colData.
#' @param batch colData column name carrying batch labels.
#' @param features Feature names to use; default `VariableFeatures` if set,
#'   else all features.
#' @param env Environment spec for [pywork_python()] — e.g. `"sclet_gpu_env"`
#'   for CUDA or `"sclet_scvi_env"` for CPU. Required: pywork does not guess
#'   a Python environment.
#' @param epochs scVI max_epochs. `NULL` (default) omits the argument so
#'   scvi-tools applies its own heuristic — identical to sclet's basilisk
#'   `RunIntegration()` path, which is what makes the two engines comparable.
#' @param device `"cpu"` or `"cuda"`; passed to lightning accelerator.
#'   Device selection is explicit — no silent fallback.
#' @param seed Integer seed for `pytorch_lightning::seed_everything`.
#' @param name Name for the reducedDim (default `"scVI"`).
#' @param wait If TRUE (default), block until the job finishes. If FALSE,
#'   return the job handle for later `pywork_wait()`/`pywork_collect()`.
#' @param schema Optional `pywork_schema` override; default built here.
#' @param ... Passed to [pywork_submit()] (e.g. `params`).
#'
#' @return `sce` with `reducedDim(name)` filled, invisibly carrying the job
#'   manifest as attribute `"pywork_job"`. If `wait = FALSE`, returns the
#'   `pywork_job` handle instead.
#' @export
pywork_run_scvi <- function(sce, batch, features = NULL,
                            env = NULL, epochs = NULL, device = c("cpu", "cuda"),
                            seed = 1L, name = "scVI", wait = TRUE,
                            schema = NULL, ...) {
    device <- match.arg(device)
    if (!requireNamespace("SummarizedExperiment", quietly = TRUE)) {
        stop("pywork_run_scvi needs SummarizedExperiment", call. = FALSE)
    }
    if (!"counts" %in% SummarizedExperiment::assayNames(sce)) {
        stop("assay 'counts' required", call. = FALSE)
    }
    if (!batch %in% colnames(SummarizedExperiment::colData(sce))) {
        stop("batch column '", batch, "' not in colData", call. = FALSE)
    }
    if (is.null(features)) {
        v <- SummarizedExperiment::rowData(sce)$var.features
        if (!is.null(v) && length(v)) features <- v else features <- rownames(sce)
    }
    features <- intersect(features, rownames(sce))
    if (!length(features)) stop("no features left after subsetting", call. = FALSE)

    batch_vec <- as.character(SummarizedExperiment::colData(sce)[[batch]])

    # Strip colData/rowData/metadata except batch — avoids h5py type errors
    # (same recipe as sclet's RunIntegration).
    sce_sub <- sce[features, , drop = FALSE]
    SummarizedExperiment::assays(sce_sub) <-
        SummarizedExperiment::assays(sce_sub)["counts"]
    # Assigning a bare DataFrame drops dimnames; keep them explicitly.
    cell_cn <- colnames(sce_sub); feat_rn <- rownames(sce_sub)
    SummarizedExperiment::colData(sce_sub) <-
        S4Vectors::DataFrame(batch = batch_vec,
                              row.names = cell_cn)
    SummarizedExperiment::rowData(sce_sub) <-
        SummarizedExperiment::rowData(sce_sub)[, 0, drop = FALSE]
    S4Vectors::metadata(sce_sub) <- list()
    colnames(sce_sub) <- cell_cn; rownames(sce_sub) <- feat_rn

    cell_ids <- colnames(sce_sub)
    feat_ids <- rownames(sce_sub)
    if (anyDuplicated(cell_ids)) stop("duplicate cell IDs in sce", call. = FALSE)
    if (anyDuplicated(feat_ids)) stop("duplicate feature IDs in sce", call. = FALSE)

    if (is.null(env)) {
        env <- if (identical(device, "cuda")) "sclet_gpu_env" else "sclet_scvi_env"
    }

    jobdir <- file.path(pywork_job_root(),
                        paste0("scvi-", format(Sys.time(), "%Y%m%d-%H%M%S")))
    dir.create(file.path(jobdir, "inputs"), recursive = TRUE, showWarnings = FALSE)
    dir.create(file.path(jobdir, "artifacts"), recursive = TRUE, showWarnings = FALSE)
    dir.create(file.path(jobdir, "logs"), recursive = TRUE, showWarnings = FALSE)

    if (!requireNamespace("zellkonverter", quietly = TRUE)) {
        stop("pywork_run_scvi needs zellkonverter to write h5ad", call. = FALSE)
    }
    h5ad <- file.path(jobdir, "inputs", "data.h5ad")
    zellkonverter::writeH5AD(sce_sub, h5ad)
    writeLines(cell_ids, file.path(jobdir, "inputs", "cell_ids.txt"))
    writeLines(feat_ids, file.path(jobdir, "inputs", "var_names.txt"))

    script <- system.file("adapters", "scvi_job.py", package = "pywork",
                          mustWork = TRUE)
    args <- c("--data", "inputs/data.h5ad",
              "--out", "artifacts/latent.csv.gz",
              "--ids", "artifacts/latent.ids",
              "--manifest", "manifest.json",
              "--device", device,
              "--seed", as.character(seed))
    if (!is.null(epochs)) args <- c(args, "--epochs", as.character(epochs))

    job <- pywork_submit(script, args = args, env = env,
                         params = list(adapter = "scvi", epochs = epochs %||% "heuristic",
                                       device = device, seed = seed,
                                       batch = batch, n_features = length(features)),
                         jobdir = jobdir, ...)

    if (!wait) return(job)
    status <- pywork_wait(job)
    if (!identical(status, "succeeded")) {
        stop("pywork scVI job '", status, "'; see ",
             file.path(job$dir, "logs"), call. = FALSE)
    }

    if (is.null(schema)) {
        schema <- pywork_schema(
            input_layer = "counts",
            feature_id  = "index",
            matrix      = "cells_x_features",
            id_column   = "cell_id",
            spatial     = NULL,
            outputs = list(latent = list(kind = "reduced_dim",
                                         id_file = "latent.ids")))
    }
    res <- pywork_collect(job, schema = schema, input_ids = cell_ids)

    lat_df <- utils::read.csv(gzfile(res$artifacts$latent),
                              row.names = 1, check.names = FALSE)
    # csv is cells x latent_dims with cell IDs as row names; reorder to the
    # SCE's cell order (validator already enforced set equality).
    latent <- as.matrix(lat_df[cell_ids, , drop = FALSE])
    colnames(latent) <- paste0(name, "_", seq_len(ncol(latent)))
    rownames(latent) <- cell_ids

    SingleCellExperiment::reducedDim(sce, name) <- latent
    attr(sce, "pywork_job") <- res$manifest
    sce
}
