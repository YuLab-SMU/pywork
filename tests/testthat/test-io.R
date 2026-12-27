test_that("pywork_write_mtx writes a scipy-compatible mtx directory", {
    skip_on_cran()
    m <- matrix(c(1, 0, 2, 3, 4, 0), nrow = 2,
                dimnames = list(c("g1", "g2"), c("c1", "c2", "c3")))
    d <- tempfile("mtx-")
    pywork_write_mtx(m, d)
    expect_true(file.exists(file.path(d, "matrix.mtx")))
    expect_identical(readLines(file.path(d, "features.tsv")), c("g1", "g2"))
    expect_identical(readLines(file.path(d, "barcodes.tsv")), c("c1", "c2", "c3"))
    expect_true(grepl("^%%MatrixMarket", readLines(file.path(d, "matrix.mtx"), n = 1)))
    expect_error(pywork_write_mtx(m, d, features = c("g1", "g1")), "duplicate")
    expect_error(pywork_write_mtx(m, d, barcodes = "c1"), "inconsistent")
})
