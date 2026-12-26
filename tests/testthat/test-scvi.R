# scVI adapter end-to-end. Requires a sclet python env with scvi+scanpy;
# skips cleanly everywhere else.

has_scvi_env <- function() {
    ok <- FALSE
    if (requireNamespace("sclet", quietly = TRUE)) {
        for (e in c("sclet_gpu_env", "sclet_scvi_env")) {
            p <- tryCatch(sclet:::sclet_env_python_path(e, create = FALSE),
                          error = function(e) NULL)
            if (!is.null(p) && file.exists(p)) { ok <- TRUE; break }
        }
    }
    ok
}
skip_if_not(has_scvi_env(), "no sclet scvi env available")
skip_on_cran()

test_that("pywork_run_scvi returns SCE with scVI reducedDim", {
    suppressMessages({
        library(SummarizedExperiment); library(scuttle); library(Matrix)
        library(SingleCellExperiment)
    })
    set.seed(0)
    ncells <- 400L; nfeat <- 300L
    counts <- rsparsematrix(nfeat, ncells, density = 0.08)
    counts@x <- as.numeric(rpois(length(counts@x), 0.5) + 1L)
    sce <- SingleCellExperiment(list(counts = counts))
    colData(sce)$batch <- rep(c("b1", "b2"), length.out = ncells)
    rownames(sce) <- paste0("g", seq_len(nfeat))
    colnames(sce) <- paste0("c", seq_len(ncells))

    env <- if (has_scvi_env()) {
        # prefer GPU env if visible, else scvi env
        gpu <- tryCatch(sclet:::sclet_env_python_path("sclet_gpu_env",
                                                      create = FALSE),
                        error = function(e) NULL)
        if (!is.null(gpu)) "sclet_gpu_env" else "sclet_scvi_env"
    }

    res <- pywork_run_scvi(sce, batch = "batch", env = env,
                           epochs = 3L, device = "cpu", seed = 1L)
    expect_true("scVI" %in% reducedDimNames(res))
    rd <- reducedDim(res, "scVI")
    expect_equal(dim(rd), c(ncells, 10L))
    expect_false(any(is.na(rd)))
    expect_true("pywork_job" %in% names(attributes(res)))
    # manifest provenance recorded
    expect_identical(attr(res, "pywork_job")$adapter, "scvi")
})
