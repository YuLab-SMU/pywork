# Content-addressed input store: dedup, hard links, content keys, GC.

.make_store <- function() {
    d <- tempfile("pywork-store-")
    dir.create(d)
    old <- options(pywork.input_store = d)
    list(store = d, restore = function() options(old))
}

test_that("input_store commits are content-addressed and idempotent", {
    skip_on_cran()
    s <- .make_store(); on.exit(s$restore(), add = TRUE)
    a <- tempfile("inp-a"); writeLines(c("line1", "line2"), a)
    b <- tempfile("inp-b"); writeLines(c("line1", "line2"), b)
    p1 <- pywork_input_commit(a)
    p2 <- pywork_input_commit(b)
    expect_identical(p1, p2)
    expect_true(file.exists(p1))
    expect_identical(pywork_input_path(basename(p1)), p1)
    expect_null(pywork_input_path("nonexistent-key"))
    # Store files are read-only to protect shared inodes from in-place writes
    expect_false(bitwAnd(file.info(p1)$mode, 128L) != 0L)  # owner write bit
    # Different content under the same explicit key is refused
    c <- tempfile("inp-c"); writeLines("different", c)
    expect_error(pywork_input_commit(c, key = basename(p1)),
                 "already exists with different content")
})

test_that("pywork_input_link links or copies files and directories", {
    skip_on_cran()
    s <- .make_store(); on.exit(s$restore(), add = TRUE)
    src_dir <- tempfile("src-"); dir.create(file.path(src_dir, "sub"),
                                            recursive = TRUE)
    writeLines("AAA", file.path(src_dir, "sub", "a.txt"))
    writeLines("BBB", file.path(src_dir, "b.txt"))
    dst_dir <- tempfile("dst-")
    r <- pywork_input_link(src_dir, dst_dir)
    expect_true(file.exists(file.path(dst_dir, "sub", "a.txt")))
    expect_identical(readLines(file.path(dst_dir, "sub", "a.txt")), "AAA")
    expect_identical(readLines(file.path(dst_dir, "b.txt")), "BBB")
    expect_identical(r$key, basename(r$store))
    # Second job using identical content hits the same store key
    dst2 <- tempfile("dst2-")
    r2 <- pywork_input_link(src_dir, dst2)
    expect_identical(r$key, r2$key)
})

test_that("pywork_content_key distinguishes matrices and SCE/SE objects", {
    skip_on_cran()
    m1 <- matrix(c(1, 2, 3, 4), nrow = 2,
                 dimnames = list(c("g1", "g2"), c("c1", "c2")))
    m2 <- m1
    m3 <- m1; m3[1, 1] <- 99
    expect_identical(pywork_content_key(m1), pywork_content_key(m2))
    expect_false(identical(pywork_content_key(m1), pywork_content_key(m3)))
    if (requireNamespace("Matrix", quietly = TRUE)) {
        sp <- Matrix::Matrix(m1, sparse = TRUE)
        sp2 <- Matrix::Matrix(m1, sparse = TRUE)
        expect_identical(pywork_content_key(sp), pywork_content_key(sp2))
    }
    if (requireNamespace("SummarizedExperiment", quietly = TRUE)) {
        sce <- SummarizedExperiment::SummarizedExperiment(
            assays = list(counts = m1))
        expect_identical(pywork_content_key(sce), pywork_content_key(m1))
    }
})

test_that("store GC removes unreferenced entries but keeps job inputs", {
    skip_on_cran()
    s <- .make_store(); on.exit(s$restore(), add = TRUE)
    root <- tempfile("pywork-jobs-"); dir.create(root)
    old_root <- options(pywork.job_root = root)
    on.exit(options(old_root), add = TRUE)

    a <- tempfile("inp-a"); writeLines("same content", a)
    b <- tempfile("inp-b"); writeLines("orphan content", b)
    pa <- pywork_input_commit(a)
    pb <- pywork_input_commit(b)
    # One job references pa via contract.json
    jd <- pywork_jobdir("storetest")
    writeLines("same content", file.path(jd, "inputs", "cell_ids.txt"))
    pywork:::.pywork_write_json(file.path(jd, "job.json"),
                                list(job_id = basename(jd), status = "succeeded"))
    pywork:::.pywork_write_json(file.path(jd, "contract.json"),
                                list(contract_version = 2,
                                     inputs = list(x = list(
                                         sha256 = basename(pa),
                                         store = basename(pa)))))
    tab <- pywork_input_store_list()
    expect_equal(tab$n_refs[tab$key == basename(pa)], 1L)
    expect_equal(tab$n_refs[tab$key == basename(pb)], 0L)
    orphan <- pywork_input_store_gc(dry_run = TRUE)
    expect_identical(orphan, basename(pb))
    expect_true(file.exists(pb))  # dry run changed nothing
    pywork_input_store_gc(dry_run = FALSE)
    expect_false(file.exists(pb))
    expect_true(file.exists(pa))
    # Deleting the job leaves the shared store entry intact
    pywork_job_delete(jd)
    expect_true(file.exists(pa))
})

test_that("pywork_content_key normalises sparse representations", {
    skip_on_cran()
    set.seed(1)
    m <- Matrix::rsparsematrix(6, 5, density = 0.4)
    t <- suppressWarnings(methods::as(m, "TsparseMatrix"))
    c <- methods::as(m, "generalMatrix")
    expect_identical(pywork_content_key(t), pywork_content_key(c))
    expect_false(identical(pywork_content_key(t),
                           pywork_content_key(Matrix::rsparsematrix(6, 5, density = 0.4))))
})

test_that("input store list/gc counts every key of a multi-path input", {
    skip_on_cran()
    s <- .make_store(); on.exit(s$restore(), add = TRUE)
    root <- tempfile("pywork-jobs-"); dir.create(root)
    old_root <- options(pywork.job_root = root)
    on.exit(options(old_root), add = TRUE)

    a <- tempfile("inp-a"); writeLines("a", a)
    b <- tempfile("inp-b"); writeLines("b", b)
    pa <- pywork_input_commit(a)
    pb <- pywork_input_commit(b)
    jd <- pywork_jobdir("multitest")
    pywork:::.pywork_write_json(file.path(jd, "contract.json"),
        list(contract_version = 2,
             inputs = list(multi = list(
                 path = c("inputs/a.txt", "inputs/b.txt"),
                 sha256 = c(basename(pa), basename(pb)),
                 store = c(basename(pa), basename(pb))))))
    tab <- pywork_input_store_list()
    expect_equal(tab$n_refs[tab$key == basename(pa)], 1L)
    expect_equal(tab$n_refs[tab$key == basename(pb)], 1L)
    expect_identical(pywork_input_store_gc(dry_run = TRUE), character())
})
