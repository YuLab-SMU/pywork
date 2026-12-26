# High-level pipeline API: pywork_run / failure_reason / readers.

test_that("pywork_run happy path returns collect result", {
    skip_on_cran()
    jd <- tempfile("pywork-run-")
    dir.create(file.path(jd, "inputs"), recursive = TRUE, showWarnings = FALSE)
    writeLines(c("c1", "c2", "c3"), file.path(jd, "inputs", "cell_ids.txt"))
    script <- file.path(jd, "mock_job.py")
    writeLines(c(
        "import gzip, json, sys",
        "from pathlib import Path",
        "wd = Path.cwd()",
        "ids = (wd/'inputs'/'cell_ids.txt').read_text().split()",
        "with gzip.open(wd/'artifacts'/'latent.csv.gz','wt') as f:",
        "    f.write('v1,v2\\n')",
        "    for i,c in enumerate(ids): f.write(f'{c},{i},{i*2}\\n')",
        "(wd/'artifacts'/'latent.ids').write_text('\\n'.join(ids))",
        "m = {'job_id': wd.name, 'adapter': 'mock', 'adapter_version': '0',",
        "     'python': 'x', 'packages': {}, 'device': 'cpu',",
        "     'params': {}, 'inputs': {}, 'spatial': None,",
        "     'outputs': [{'name': 'latent', 'path': 'artifacts/latent.csv.gz',",
        "                  'id_file': 'latent.ids',",
        "                  'subset_ok': False, 'dims': {'n_rows': len(ids), 'n_cols': 2}}],",
        "     'timings': {}}",
        "(wd/'manifest.json').write_text(json.dumps(m))"), script)

    schema <- pywork_schema(spatial = NULL,
                            outputs = list(latent = list(id_file = "latent.ids")))
    res <- pywork_run(script, args = character(), env = Sys.which("python3"),
                      schema = schema, input_ids = c("c1", "c2", "c3"),
                      jobdir = jd)
    expect_true(file.exists(res$artifacts$latent))
    m <- pywork_read_matrix(res$artifacts$latent, ids = c("c3", "c1", "c2"))
    expect_equal(rownames(m), c("c3", "c1", "c2"))
    expect_equal(m["c3", "v1"], 2)
})

test_that("pywork_run surfaces failure reason on bad exit", {
    skip_on_cran()
    jd <- tempfile("pywork-fail-")
    script <- tempfile(fileext = ".py")
    writeLines(c("import sys", "print('boom-detail', file=sys.stderr)",
                 "sys.exit(3)"), script)
    err <- tryCatch(
        pywork_run(script, env = Sys.which("python3"), jobdir = jd),
        error = function(e) conditionMessage(e))
    expect_match(err, "boom-detail")
    expect_match(err, "exit 3|status: failed")
})

test_that("pywork_read_table handles sep and named id_col", {
    skip_on_cran()
    f <- tempfile(fileext = ".txt")
    writeLines(c("id_cp_interaction\tgene_a\tA|B",
                 "CPI-001\tHGF\t0.1",
                 "CPI-002\tMET\t0.2"), f)
    df <- pywork_read_table(f, sep = "\t", id_col = "id_cp_interaction")
    expect_equal(rownames(df), c("CPI-001", "CPI-002"))
    expect_equal(colnames(df), c("gene_a", "A|B"))
    # id_col = NULL keeps every column
    df2 <- pywork_read_table(f, sep = "\t", id_col = NULL)
    expect_true("id_cp_interaction" %in% colnames(df2))
})

test_that("pywork python helpers are importable inside jobs", {
    skip_on_cran()
    jd <- tempfile("pywork-helpers-")
    dir.create(file.path(jd, "artifacts"), recursive = TRUE,
               showWarnings = FALSE)
    script <- tempfile(fileext = ".py")
    writeLines(c(
        "from pywork.cli import base_parser",
        "from pywork.manifest import write_manifest",
        "ap = base_parser('helper test')",
        "a = ap.parse_args()",
        "open('artifacts/o.txt', 'w').write('x')",
        "write_manifest(a.manifest, adapter='helper-test',",
        "               outputs=[{'name': 'o', 'path': 'artifacts/o.txt',",
        "                         'kind': 'table'}])"), script)
    res <- pywork_run(script, env = Sys.which("python3"), jobdir = jd,
                      timeout = 60)
    m <- jsonlite::read_json(file.path(jd, "manifest.json"),
                             simplifyVector = TRUE)
    expect_equal(m$adapter, "helper-test")
})

test_that("write_manifest refuses a declared output that is not on disk", {
    skip_on_cran()
    jd <- tempfile("pywork-helper-neg-")
    dir.create(file.path(jd, "artifacts"), recursive = TRUE,
               showWarnings = FALSE)
    script <- tempfile(fileext = ".py")
    writeLines(c(
        "from pywork.cli import base_parser",
        "from pywork.manifest import write_manifest",
        "a = base_parser('helper neg').parse_args()",
        "write_manifest(a.manifest, adapter='neg',",
        "               outputs=[{'name': 'o', 'path': 'artifacts/missing.txt',",
        "                         'kind': 'table'}])"), script)
    err <- tryCatch(pywork_run(script, env = Sys.which("python3"),
                               jobdir = jd, timeout = 60),
                    error = function(e) conditionMessage(e))
    expect_match(err, "declared output missing")
})

test_that("pywork_read_table rejects extra and missing rows and id_col NULL", {
    skip_on_cran()
    f <- tempfile(fileext = ".csv")
    writeLines(c("v1,v2", "c1,1,2", "c2,3,4", "c3,5,6"), f)
    expect_error(pywork_read_table(f, ids = c("c1", "c2")),
                 "not in the requested set")
    expect_error(pywork_read_table(f, ids = c("c1", "c2", "c4")),
                 "missing")
    expect_error(pywork_read_table(f, ids = c("c1", "c2"), id_col = NULL),
                 "id_col = NULL")
})

test_that("pywork_failure_reason works on job dir", {
    skip_on_cran()
    jd <- tempfile("pywork-reason-")
    dir.create(file.path(jd, "logs"), recursive = TRUE)
    writeLines(c("line1", "the-error"), file.path(jd, "logs", "stderr.log"))
    jsonlite::write_json(list(job_id = "x", status = "failed", exit_code = 1),
                         file.path(jd, "job.json"), auto_unbox = TRUE)
    r <- pywork_failure_reason(jd)
    expect_match(r, "failed")
    expect_match(r, "the-error")
})
