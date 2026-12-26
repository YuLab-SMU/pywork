# Engine parity: pywork vs sclet basilisk RunIntegration(engine="scVI").
# Opt-in only: needs sclet (source or installed>=engine param), sclet.backends,
# a scvi-capable env, and PYWORK_PARITY=1. Not part of the default suite —
# two scVI trainings per run.

skip_if_not(identical(Sys.getenv("PYWORK_PARITY"), "1"),
            "set PYWORK_PARITY=1 to run engine parity")
skip_on_cran()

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
skip_if_not(has_scvi_env(), "no sclet scvi env")

test_that("pywork engine matches basilisk engine within method noise", {
    # sclet must expose engine= (source checkout or >= the version carrying it)
    skip_if_not("engine" %in% names(formals(sclet::RunIntegration)),
                "installed sclet lacks engine= param")
    suppressMessages({
        library(SummarizedExperiment); library(scuttle); library(Matrix)
        library(SingleCellExperiment)
    })
    set.seed(0)
    ncells <- 300L; nfeat <- 300L
    counts <- rsparsematrix(nfeat, ncells, density = 0.10)
    counts@x <- as.numeric(rpois(length(counts@x), 0.5) + 1L)
    sce <- SingleCellExperiment(list(counts = counts))
    rownames(sce) <- paste0("g", seq_len(nfeat))
    colnames(sce) <- paste0("c", seq_len(ncells))
    colData(sce)$batch <- rep(c("b1", "b2"), length.out = ncells)
    features <- rownames(sce)

    # run on CPU explicitly so both engines share the accelerator
    sce_b <- sclet::RunIntegration(sce, method = "scVI", batch = "batch",
                                   features = features, seed = 1L,
                                   device = "cpu", epochs = 3L,
                                   engine = "basilisk")
    sce_p <- sclet::RunIntegration(sce, method = "scVI", batch = "batch",
                                   features = features, seed = 1L,
                                   device = "cpu", epochs = 3L,
                                   engine = "pywork")
    lat_b <- reducedDim(sce_b, "scVI"); lat_p <- reducedDim(sce_p, "scVI")
    expect_identical(rownames(lat_b), rownames(lat_p))
    expect_identical(colnames(lat_b), colnames(lat_p))

    # Distribution-free metrics; acceptance = cross-engine delta is in the
    # same range as same-engine rerun noise (scvi-tools is not bit-reproducible;
    # see sclet-runs/pywork-parity/PARITY-REPORT.md).
    nn_cos <- function(A, B) {
        sapply(seq_len(nrow(A)), function(i) {
            cb <- A[i, ]; num <- drop(B %*% cb)
            den <- sqrt(rowSums(B^2)) * sqrt(sum(cb^2))
            max(num / den)
        })
    }
    expect_gt(mean(nn_cos(lat_b, lat_p)), 0.85)
    # state records carry the engine
    rec <- sclet:::sclet_get_state_record(sce_p, "integration", "scvi")
    expect_identical(rec$params$engine, "pywork")
})
