# pywork v2: single-source contract + generic runner.

.make_matrix_inputs <- function() {
    root <- tempfile("pwv2-"); dir.create(file.path(root, "inputs"), recursive = TRUE)
    ids <- paste0("cell", 1:4)
    write.csv(data.frame(cell = ids, g1 = c(1, 2, 3, 4), g2 = c(5, 6, 7, 8)),
              file.path(root, "inputs", "data.csv"), row.names = FALSE, quote = FALSE)
    list(root = root, ids = ids)
}

.write_adapter <- function(body) {
    p <- tempfile("adapter-", fileext = ".py")
    writeLines(c("import csv", "from pathlib import Path", "", "def run(job):",
                 paste0("    ", body)), p)
    p
}

test_that("v2 matrix contract runs end-to-end with input ID checking", {
    skip_on_cran()
    skip_if_not(pywork:::pywork_python(NULL) != "", "no python")
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz",
                                              ids = "input", min_rows = 1, n_cols = 2)),
        params = list(scale = 2), input_ids = x$ids,
        adapter = "example-matrix", root = x$root)
    res <- pywork_run_contract(ct, jobdir = x$root)
    expect_identical(res$job$status, "succeeded")
    expect_identical(res$manifest$contract_version, 2L)
    expect_identical(pywork:::.pywork_manifest_outputs(res$manifest)[[1]]$id_check, "input")
    lat <- pywork::pywork_read_matrix(res$artifacts$latent, ids = x$ids)
    expect_equal(unname(lat[, 1]), c(2, 4, 6, 8))
    expect_equal(unname(lat[, 2]), c(10, 12, 14, 16))
    # contract.json is written once and holds the expected inputs/params
    js <- pywork:::.pywork_read_json(file.path(x$root, "contract.json"))
    expect_identical(js$contract_version, 2L)
    expect_equal(js$params$scale, 2)
})

test_that("v2 passthrough contract supports named TSV id_col and promote", {
    skip_on_cran()
    root <- tempfile("pwv2-pt-"); dir.create(file.path(root, "inputs"), recursive = TRUE)
    write.csv(data.frame(interaction = c("L1_R1", "L2_R2"), pvalue = c(0.01, 0.02)),
              file.path(root, "inputs", "counts.csv"), row.names = FALSE, quote = FALSE)
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "passthrough_job.py", package = "pywork"), ":run"),
        inputs = list(counts = "inputs/counts.csv"),
        outputs = list(results = pywork_output("artifacts/results.tsv",
                                               format = "tsv", ids = "self",
                                               id_col = "id_interaction",
                                               min_rows = 1)),
        adapter = "example-passthrough", root = root)
    res <- pywork_run_contract(ct, jobdir = root)
    expect_identical(res$job$status, "succeeded")
    expect_identical(pywork:::.pywork_manifest_outputs(res$manifest)[[1]]$id_check, "self")
    tab <- pywork::pywork_read_table(res$artifacts$results, sep = "\t",
                                     id_col = "id_interaction")
    expect_identical(rownames(tab), c("L1_R1", "L2_R2"))
})

test_that("v2 rejects tampered inputs (sha256) and bad contract versions", {
    skip_on_cran()
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz", ids = "input")),
        input_ids = x$ids, root = x$root)
    pywork_contract_write(ct, x$root)
    # Submit, then tamper with the jobdir input before the runner reads it
    # (replace the file, so the read-only hard link to the store is untouched)
    h <- pywork_submit_contract(ct, jobdir = x$root)
    inp <- file.path(x$root, "inputs", "data.csv")
    unlink(inp, force = TRUE)
    writeLines(c("cell1,99,99", "cell2,99,99", "cell3,99,99", "cell4,99,99"),
               inp)
    expect_identical(pywork_wait(h), "failed")
    expect_match(paste(readLines(file.path(x$root, "logs", "stderr.log")),
                       collapse = "\n"), "sha256 mismatch")
    # Unsupported contract version is refused by the runner directly
    cf <- file.path(x$root, "contract.json")
    js <- pywork:::.pywork_read_json(cf); js$contract_version <- 99L
    pywork:::.pywork_write_json(cf, js, null = "null")
    runner <- system.file("python", "pywork", "runner.py", package = "pywork")
    env <- pywork:::.pywork_clean_env(NULL)
    env["PYTHONPATH"] <- pywork_python_lib()
    err <- processx::run(pywork_python(NULL),
                         c(runner, "--contract", "contract.json"),
                         wd = x$root, env = env, error_on_status = FALSE)
    expect_match(err$stderr, "contract_version = 2")
})

test_that("v2 runner rejects incorrect output IDs and dims violations", {
    skip_on_cran()
    x <- .make_matrix_inputs()
    bad_ids <- .write_adapter(paste0(
        'with open(job.inputs["data"]) as f: rows = list(csv.reader(f))[1:]',
        '\n    return {"latent": ([[float(v) for v in r[1:]] for r in rows],',
        ' ["wrong" + r[0] for r in rows])}'))
    ct <- pywork_contract(
        entry = paste0(bad_ids, ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz", ids = "input")),
        input_ids = x$ids, root = x$root)
    expect_error(pywork_run_contract(ct, jobdir = x$root), "still running after|ended 'failed'")
    expect_match(paste(readLines(file.path(x$root, "logs", "stderr.log")), collapse = "\n"),
                 "returned IDs differ from input IDs")

    x2 <- .make_matrix_inputs()
    ct2 <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz",
                                              ids = "input", min_rows = 10)),
        input_ids = x2$ids, root = x2$root)
    expect_error(pywork_run_contract(ct2, jobdir = x2$root), "ended 'failed'")
    expect_match(paste(readLines(file.path(x2$root, "logs", "stderr.log")), collapse = "\n"),
                 "contract requires >= 10")
})

test_that("v2 R-side validation independently re-reads output IDs", {
    skip_on_cran()
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz", ids = "input")),
        input_ids = x$ids, root = x$root)
    res <- pywork_run_contract(ct, jobdir = x$root)
    # Corrupt one row ID in the artifact *after* the runner wrote manifest.json
    out <- res$artifacts$latent
    con_in <- gzfile(out, "rt")
    lines <- readLines(con_in, warn = FALSE)
    close(con_in)
    lines[2] <- sub("^cell1", "cellX", lines[2])
    con <- gzfile(out, "wt"); writeLines(lines, con); close(con)
    expect_error(pywork::pywork_collect(res$jobdir),
                 "row IDs differ from input IDs")
})

test_that("v2 contract constructors validate their arguments", {
    expect_error(pywork_output("artifacts/x.csv", ids = "bogus"))
    expect_error(pywork_output("artifacts/x.csv", format = "xlsx"))
    expect_error(pywork_output("artifacts/meta.json", format = "json",
                               min_rows = 1), "min_rows/n_cols")
    expect_error(pywork_output("artifacts/meta.json", format = "json",
                               n_cols = 2), "min_rows/n_cols")
    expect_error(pywork_contract(entry = "", inputs = list(), outputs = list()))
    expect_error(pywork_contract(entry = "a.py:run", inputs = list(a = "no-such-file"),
                                 outputs = list(o = "artifacts/o.csv")))
    expect_identical(pywork_output("artifacts/x.tsv.gz")$format, "tsv")
    expect_identical(pywork_output("artifacts/x.csv.gz")$format, "csv")
})

test_that("v2 directory inputs use composite SHA-256 and detect tampering", {
    skip_on_cran()
    x <- .make_matrix_inputs()
    d <- file.path(x$root, "inputs", "mtx")
    dir.create(d, recursive = TRUE)
    writeLines(c("%%MatrixMarket matrix coordinate real general", "2 2 2",
                 "1 1 1", "2 2 2"), file.path(d, "matrix.mtx"))
    writeLines(c("g1", "g2"), file.path(d, "features.tsv"))
    script <- tempfile("dir-adapter-", fileext = ".py")
    writeLines(c("def run(job):",
                 "    from pathlib import Path",
                 "    p = Path('artifacts/out.csv')",
                 "    p.parent.mkdir(exist_ok=True)",
                 "    p.write_text('V1,V2\\n1,2\\n')",
                 "    return {'out': p}"), script)
    ct <- pywork_contract(
        entry = paste0(script, ":run"),
        inputs = list(counts = "inputs/mtx"),
        outputs = list(out = pywork_output("artifacts/out.csv", min_rows = 1)),
        adapter = "dir-input", root = x$root)
    res <- pywork_run_contract(ct, jobdir = x$root)
    expect_identical(res$job$status, "succeeded")
    expect_true(nzchar(res$manifest$inputs$counts$sha256))

    # Build a second contract on the original files, then tamper before submit
    x2 <- .make_matrix_inputs()
    d2 <- file.path(x2$root, "inputs", "mtx")
    dir.create(d2, recursive = TRUE)
    file.copy(list.files(d, full.names = TRUE), d2)
    line <- readLines(file.path(d2, "features.tsv"))
    ct2 <- pywork_contract(
        entry = paste0(script, ":run"),
        inputs = list(counts = "inputs/mtx"),
        outputs = list(out = pywork_output("artifacts/out.csv", min_rows = 1)),
        adapter = "dir-input", root = x2$root)
    h2 <- pywork_submit_contract(ct2, jobdir = x2$root)
    f2 <- file.path(d2, "features.tsv")
    unlink(f2, force = TRUE)
    writeLines(c(line[1], "G2_TAMPERED"), f2)
    expect_identical(pywork_wait(h2), "failed")
    expect_match(paste(readLines(file.path(x2$root, "logs", "stderr.log")),
                       collapse = "\n"), "sha256 mismatch")
})

test_that("v2 parquet output roundtrips between Python and R with ID checks", {
    skip_on_cran()
    skip_if_not(requireNamespace("arrow", quietly = TRUE), "arrow not installed")
    has_pa <- function(p) file.exists(p) &&
        system2(p, c("-c", shQuote("import pyarrow")),
                stdout = FALSE, stderr = FALSE) == 0L
    py_cand <- Sys.getenv("PYWORK_TEST_PARQUET_PY", unset = "")
    if (!nzchar(py_cand) || !has_pa(py_cand)) {
        py_cand <- ""
        for (d in list.files(path.expand("~/.cache/R/sclet/envs"),
                             full.names = TRUE)) {
            p <- file.path(d, "bin", "python3")
            if (has_pa(p)) { py_cand <- p; break }
        }
    }
    skip_if(!nzchar(py_cand), "no python with pyarrow available")
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.parquet",
                                              ids = "input", min_rows = 1, n_cols = 2)),
        params = list(scale = 3), input_ids = x$ids,
        adapter = "example-parquet", root = x$root)
    res <- pywork_run_contract(ct, env = py_cand, jobdir = x$root)
    expect_identical(res$job$status, "succeeded")
    expect_identical(pywork:::.pywork_manifest_outputs(res$manifest)[[1]]$format,
                     "parquet")
    lat <- pywork::pywork_read_matrix(res$artifacts$latent, ids = x$ids)
    expect_identical(rownames(lat), x$ids)
    expect_equal(unname(lat[, 1]), c(3, 6, 9, 12))
    # Tamper with one ID in the parquet artifact -> R-side validator rejects
    df <- as.data.frame(arrow::read_parquet(res$artifacts$latent))
    df$id[2] <- "cellX"
    arrow::write_parquet(df, res$artifacts$latent)
    expect_error(pywork::pywork_collect(res$jobdir), "row IDs differ from input IDs")
})

test_that("v2 input_cols ID contract validates column IDs and supports orient", {
    skip_on_cran()
    has_pa <- function(p) file.exists(p) &&
        system2(p, c("-c", shQuote("import pyarrow")),
                stdout = FALSE, stderr = FALSE) == 0L
    py_cand <- Sys.getenv("PYWORK_TEST_PARQUET_PY", unset = "")
    if (!nzchar(py_cand) || !has_pa(py_cand)) {
        py_cand <- ""
        for (d in list.files(path.expand("~/.cache/R/sclet/envs"),
                             full.names = TRUE)) {
            p <- file.path(d, "bin", "python3")
            if (has_pa(p)) { py_cand <- p; break }
        }
    }
    skip_if(!nzchar(py_cand), "no python with pyarrow available")
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "colwise_job.py",
                                   package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(auc = pywork_output("artifacts/auc.parquet",
                                           ids = "input_cols",
                                           min_rows = 1, n_cols = 4)),
        params = list(scale = 2), input_ids = x$ids,
        adapter = "example-colwise", root = x$root)
    res <- pywork_run_contract(ct, env = py_cand, jobdir = x$root)
    expect_identical(res$job$status, "succeeded")
    expect_identical(pywork:::.pywork_manifest_outputs(res$manifest)[[1]]$id_check,
                     "input_cols")
    auc <- pywork::pywork_read_matrix(res$artifacts$auc,
                                      ids = x$ids, orient = "columns")
    expect_identical(rownames(auc), x$ids)
    expect_identical(colnames(auc), c("reg1", "reg2"))
    expect_equal(unname(auc[, 1]), c(2, 4, 6, 8))
    # Tamper with a column ID -> R-side validator rejects
    df <- as.data.frame(arrow::read_parquet(res$artifacts$auc))
    names(df)[2] <- "cellX"
    arrow::write_parquet(df, res$artifacts$auc)
    expect_error(pywork::pywork_collect(res$jobdir),
                 "column IDs differ from input IDs")
})

test_that("v2 resume_from materialises opaque checkpoints into new job", {
    skip_on_cran()
    has_pa <- function(p) file.exists(p) &&
        system2(p, c("-c", shQuote("import pyarrow")),
                stdout = FALSE, stderr = FALSE) == 0L
    py_cand <- Sys.getenv("PYWORK_TEST_PARQUET_PY", unset = "")
    if (!nzchar(py_cand) || !has_pa(py_cand)) {
        py_cand <- ""
        for (d in list.files(path.expand("~/.cache/R/sclet/envs"),
                             full.names = TRUE)) {
            p <- file.path(d, "bin", "python3")
            if (has_pa(p)) { py_cand <- p; break }
        }
    }
    skip_if(!nzchar(py_cand), "no python with pyarrow available")
    x <- .make_matrix_inputs()
    entry <- paste0(system.file("examples", "colwise_job.py",
                                package = "pywork"), ":run")
    ct1 <- pywork_contract(
        entry = entry, inputs = list(data = "inputs/data.csv"),
        outputs = list(auc = pywork_output("artifacts/auc.parquet",
                                           ids = "input_cols")),
        params = list(scale = 10), input_ids = x$ids,
        adapter = "example-resume", root = x$root)
    r1 <- pywork_run_contract(ct1, env = py_cand, jobdir = x$root)
    expect_equal(unname(pywork::pywork_read_matrix(
        r1$artifacts$auc, ids = x$ids, orient = "columns")[, 1]),
        c(10, 20, 30, 40))

    # Second job resumes from r1's checkpoints (scale=10) despite scale=2
    x2 <- .make_matrix_inputs()
    ct2 <- pywork_contract(
        entry = entry, inputs = list(data = "inputs/data.csv"),
        outputs = list(auc = pywork_output("artifacts/auc.parquet",
                                           ids = "input_cols")),
        params = list(scale = 2), input_ids = x2$ids,
        resume_from = r1$jobdir, adapter = "example-resume", root = x2$root)
    r2 <- pywork_run_contract(ct2, env = py_cand, jobdir = x2$root)
    expect_identical(r2$manifest$resume_from,
                     normalizePath(r1$jobdir, winslash = "/"))
    expect_true(file.exists(file.path(x2$root, "checkpoints", "step1.txt")))
    expect_equal(unname(pywork::pywork_read_matrix(
        r2$artifacts$auc, ids = x2$ids, orient = "columns")[, 1]),
        c(10, 20, 30, 40))
})

test_that("v2 env_verify gates execution and records environment fingerprint", {
    skip_on_cran()
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz", ids = "input")),
        input_ids = x$ids, env_verify = c("json", "csv"), root = x$root)
    res <- pywork_run_contract(ct, jobdir = x$root)
    expect_identical(res$job$status, "succeeded")
    expect_true(all(c("json", "csv") %in% names(res$manifest$env$modules)))
    expect_true(nzchar(res$manifest$env$python))

    # A missing module fails immediately with a clear message
    x2 <- .make_matrix_inputs()
    ct2 <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz", ids = "input")),
        input_ids = x2$ids, env_verify = "no_such_module_xyz_999", root = x2$root)
    expect_error(pywork_run_contract(ct2, jobdir = x2$root), "ended 'failed'")
    expect_match(paste(readLines(file.path(x2$root, "logs", "stderr.log")),
                       collapse = "\n"), "env_verify.*no_such_module_xyz_999")
})

test_that("v2 supports fire-and-forget submit + attach + collect", {
    skip_on_cran()
    x <- .make_matrix_inputs()
    ct <- pywork_contract(
        entry = paste0(system.file("examples", "matrix_job.py", package = "pywork"), ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(latent = pywork_output("artifacts/latent.csv.gz",
                                              ids = "input", min_rows = 1)),
        input_ids = x$ids, root = x$root)
    h <- pywork_submit_contract(ct, jobdir = x$root)
    expect_identical(pywork_wait(h), "succeeded")
    ref <- pywork_attach(h$dir)
    expect_identical(ref$status, "succeeded")
    res <- pywork_collect(ref)
    expect_identical(res$job$status, "succeeded")
    expect_true(file.exists(res$artifacts$latent))
})

test_that("v2 supports mixed formats: JSON metadata + parquet input-keyed matrix", {
    skip_on_cran()
    skip_if_not(requireNamespace("arrow", quietly = TRUE), "arrow not installed")
    py_cand <- Sys.getenv("PYWORK_TEST_PARQUET_PY", unset = "")
    if (!nzchar(py_cand) || system2(py_cand, c("-c", shQuote("import pyarrow")),
                                    stdout = FALSE, stderr = FALSE) != 0L) {
        py_cand <- ""
        for (d in list.files(path.expand("~/.cache/R/sclet/envs"),
                             full.names = TRUE)) {
            p <- file.path(d, "bin", "python3")
            if (file.exists(p) && system2(p, c("-c", shQuote("import pyarrow")),
                                          stdout = FALSE, stderr = FALSE) == 0L) {
                py_cand <- p; break
            }
        }
    }
    skip_if(!nzchar(py_cand), "no python with pyarrow available")
    x <- .make_matrix_inputs()
    a <- tempfile("mixed-", fileext = ".py")
    writeLines(c(
        "import pandas as pd",
        "def run(job):",
        "    return {",
        "        'labels': ['A', 'B', 'A', 'B'],",
        "        'latent': pd.DataFrame([[1.0, 2.0]] * 4,",
        "                               columns=['d1', 'd2'],",
        "                               index=list(job.input_ids))",
        "    }"), a)
    ct <- pywork_contract(
        entry = paste0(a, ":run"),
        inputs = list(data = "inputs/data.csv"),
        outputs = list(
            labels = pywork_output("artifacts/labels.json", format = "json"),
            latent = pywork_output("artifacts/latent.parquet",
                                   ids = "input", min_rows = 1, n_cols = 2)),
        input_ids = x$ids, adapter = "example-mixed", root = x$root)
    res <- pywork_run_contract(ct, env = py_cand, jobdir = x$root)
    expect_identical(res$job$status, "succeeded")
    expect_identical(pywork_read_json_artifact(res$artifacts$labels),
                     c("A", "B", "A", "B"))
    expect_equal(dim(pywork_read_matrix(res$artifacts$latent, ids = x$ids)),
                 c(4L, 2L))
    expect_error(pywork_output("artifacts/x.json", ids = "input"),
                 "cannot declare an ID contract")
})

test_that("v2 rejects undeclared manifest outputs and escaping artifact paths", {
    skip_on_cran()
    jd <- tempfile("pwv2-esc-"); dir.create(file.path(jd, "artifacts"),
                                           recursive = TRUE)
    writeLines(c("id,v1", "c1,1", "c2,2"), file.path(jd, "artifacts", "out.csv"))
    writeLines("secret", file.path(dirname(jd), "outside.csv"))
    ct <- list(contract_version = 2L,
               outputs = list(out = list(path = "artifacts/out.csv",
                                         format = "csv", ids = NULL)),
               input_ids_path = NULL, input_ids_count = NULL,
               env_verify = list(), spatial = NULL)
    man <- list(contract_version = 2L,
                outputs = list(list(name = "out", path = "artifacts/out.csv",
                                    format = "csv", id_check = NULL)))
    expect_true(pywork:::.pywork_validate_v2(man, jd, ct))
    man_extra <- man
    man_extra$outputs[[2]] <- list(name = "evil", path = "artifacts/out.csv",
                                   format = "csv", id_check = NULL)
    expect_error(pywork:::.pywork_validate_v2(man_extra, jd, ct),
                 "undeclared output")
    man_esc <- man
    man_esc$outputs[[1]]$path <- "../outside.csv"
    ct_esc <- ct
    ct_esc$outputs$out$path <- "../outside.csv"
    expect_error(pywork:::.pywork_validate_v2(man_esc, jd, ct_esc),
                 "escapes the job directory")
    man_esc2 <- man
    man_esc2$outputs[[1]]$path <- "../nope.csv"
    ct_esc2 <- ct
    ct_esc2$outputs$out$path <- "../nope.csv"
    expect_error(pywork:::.pywork_validate_v2(man_esc2, jd, ct_esc2),
                 "escapes the job directory")
})

test_that("output descriptors are re-validated and id_col is checked", {
    skip_on_cran()
    root <- tempfile("pwv2-desc-"); dir.create(file.path(root, "inputs"),
                                               recursive = TRUE)
    writeLines("x", file.path(root, "inputs", "x.txt"))
    bad <- list(path = "a.json", format = "json", ids = "input")
    class(bad) <- "pywork_output_desc"
    expect_error(pywork_contract(entry = "mod:run",
                                 inputs = list(d = "inputs/x.txt"),
                                 outputs = list(o = bad), root = root),
                 "cannot declare an ID contract")
    expect_error(pywork_output("x.csv", ids = "input", id_col = 0),
                 "positive integer")
    expect_error(pywork_output("x.csv", ids = "input", id_col = -1),
                 "positive integer")
    expect_error(pywork_output("x.csv", ids = "input", id_col = 1.5),
                 "positive integer")
    expect_error(pywork_contract(entry = "mod:run",
                                 inputs = list(d = "inputs/x.txt"),
                                 outputs = list(o = pywork_output("a.csv")),
                                 spatial = list(unit = "um"),
                                 root = root),
                 "pywork_spatial")
})

test_that("quoted delimited fields are parsed as one ID", {
    skip_on_cran()
    tf <- tempfile(fileext = ".csv")
    writeLines(c("id,v1,v2", "\"x,y\",1,2", "z,3,4"), tf)
    expect_identical(pywork:::.pywork_read_id_col(tf, "csv", "id"),
                     c("x,y", "z"))
    expect_identical(pywork:::.pywork_file_dims(tf, "csv", "id", "input"),
                     c(2L, 2L))
    tf2 <- tempfile(fileext = ".csv")
    writeLines(c("feature,\"cell,1\",cell2", "g1,1,2"), tf2)
    expect_identical(pywork:::.pywork_read_col_ids(tf2, "csv"),
                     c("cell,1", "cell2"))
})

test_that("checkpoint copy preserves empty subdirectories", {
    skip_on_cran()
    prior <- tempfile("prior-"); dir.create(file.path(prior, "empty"),
                                            recursive = TRUE)
    writeLines("ckpt", file.path(prior, "model.pt"))
    jd <- tempfile("pwv2-cp-"); dir.create(file.path(jd, "inputs"),
                                           recursive = TRUE)
    writeLines("data", file.path(jd, "inputs", "data.txt"))
    ct <- pywork_contract(entry = "mod:run",
                          inputs = list(d = "inputs/data.txt"),
                          outputs = list(o = pywork_output("a.csv")),
                          resume_from = prior, root = jd)
    pywork_contract_write(ct, jd)
    expect_true(file.exists(file.path(jd, "checkpoints", "model.pt")))
    expect_true(dir.exists(file.path(jd, "checkpoints", "empty")))
})

test_that("input_ids_path must exist under the job dir at write time", {
    skip_on_cran()
    root <- tempfile("pwv2-ids-"); dir.create(file.path(root, "inputs"),
                                              recursive = TRUE)
    writeLines("x", file.path(root, "inputs", "x.txt"))
    writeLines(c("a", "b"), file.path(root, "ids.txt"))
    ct <- pywork_contract(entry = "mod:run",
                          inputs = list(d = "inputs/x.txt"),
                          outputs = list(o = pywork_output("a.csv")),
                          input_ids_path = "ids.txt", root = root)
    jd <- tempfile("pwv2-idsjob-"); dir.create(file.path(jd, "inputs"),
                                               recursive = TRUE)
    expect_error(pywork_contract_write(ct, jd),
                 "input_ids_path 'ids.txt' not found under jobdir")
})
