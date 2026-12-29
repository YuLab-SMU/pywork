# Job runtime tests: needs any python3 on PATH (env = NULL).

skip_if_not(Sys.which("python3") != "" || Sys.which("python") != "",
            "no python on PATH")

# A minimal contract-following script: writes manifest + one csv artifact + ids.
write_fixture_script <- function() {
    f <- tempfile(fileext = ".py")
    writeLines(c(
        'import json, sys, time',
        'from pathlib import Path',
        'wd = Path.cwd()',
        'out = wd / "artifacts" / "result.csv"',
        'out.parent.mkdir(parents=True, exist_ok=True)',
        'ids = (wd / "inputs" / "cell_ids.txt").read_text().split()',
        'out.write_text("v\\n" + "\\n".join(f"{i},{n}" for n, i in enumerate(ids)))',
        '(wd / "artifacts" / "result.ids").write_text("\\n".join(ids) + "\\n")',
        'manifest = {"job_id": wd.name, "adapter": "fixture", "python": sys.version.split()[0],',
        '            "outputs": [{"name": "result", "path": "artifacts/result.csv",',
        '                        "id_file": "result.ids", "subset_ok": False}]}',
        '(wd / "manifest.json").write_text(json.dumps(manifest))',
        'print("done")'), f)
    f
}

test_that("submit -> wait -> collect roundtrip", {
    script <- write_fixture_script()
    jobdir <- tempfile("pywork-job")
    dir.create(file.path(jobdir, "inputs"), recursive = TRUE)
    dir.create(file.path(jobdir, "artifacts"), recursive = TRUE)
    writeLines(c("a", "b", "c"), file.path(jobdir, "inputs", "cell_ids.txt"))

    job <- pywork_submit(script, env = NULL, jobdir = jobdir,
                         params = list(test = TRUE))
    expect_s3_class(job, "pywork_job")
    st <- pywork_wait(job, timeout = 60)
    expect_identical(st, "succeeded")

    res <- pywork_collect(job, input_ids = c("a", "b", "c"))
    expect_true(file.exists(res$artifacts$result))
    expect_identical(res$manifest$adapter, "fixture")
})

test_that("exit-0-without-manifest is not success", {
    f <- tempfile(fileext = ".py")
    writeLines('import sys; sys.exit(0)', f)
    jobdir <- tempfile("pywork-liar")
    job <- pywork_submit(f, env = NULL, jobdir = jobdir)
    st <- pywork_wait(job, timeout = 60)
    expect_identical(st, "failed")
    expect_identical(pywork_status(job), "failed")
    expect_identical(pywork_status(pywork_attach(jobdir)), "failed")
    expect_error(pywork_collect(job), "not 'succeeded'")
})

test_that("cancel stops a running job cleanly", {
    f <- tempfile(fileext = ".py")
    writeLines(c('import time', 'for i in range(120):', '    time.sleep(1)',
                 '    print(i, flush=True)'), f)
    job <- pywork_submit(f, env = NULL)
    Sys.sleep(2)  # let it start
    st <- pywork_status(job)
    expect_true(st %in% c("running", "submitted"))
    res <- pywork_cancel(job, grace = 5)
    expect_identical(res, "cancelled")
    expect_false(job$proc$is_alive())
})

test_that("launcher records exit code and child pid", {
    skip_on_cran()
    old <- options(pywork.job_root = tempfile("pywork-root"))
    on.exit(options(old), add = TRUE)
    f <- tempfile(fileext = ".py")
    writeLines(c("import sys", "sys.exit(3)"), f)
    jobdir <- pywork_jobdir("rc")
    job <- pywork_submit(f, env = NULL, jobdir = jobdir)
    st <- pywork_wait(job, timeout = 60)
    expect_identical(st, "failed")
    expect_identical(readLines(file.path(jobdir, "logs", "exit_code"), 1), "3")
    expect_true(file.exists(file.path(jobdir, "logs", "child.pid")))
    js <- jsonlite::read_json(file.path(jobdir, "job.json"),
                              simplifyVector = TRUE)
    expect_identical(as.integer(js$exit_code), 3L)
})

test_that("pywork_jobdir name is the job id and attach(id) works", {
    skip_on_cran()
    old <- options(pywork.job_root = tempfile("pywork-root"))
    on.exit(options(old), add = TRUE)
    script <- write_fixture_script()
    jobdir <- pywork_jobdir("test")
    expect_true(all(dir.exists(file.path(jobdir,
                                         c("inputs", "artifacts", "logs")))))
    writeLines(c("a", "b", "c"), file.path(jobdir, "inputs", "cell_ids.txt"))
    job <- pywork_submit(script, env = NULL, jobdir = jobdir)
    expect_identical(job$id, basename(jobdir))
    expect_identical(pywork_wait(job, timeout = 60), "succeeded")
    ref <- pywork_attach(job$id)
    expect_identical(ref$dir, normalizePath(jobdir))
    expect_identical(pywork_status(ref), "succeeded")
})

test_that("submitting into a finished jobdir is rejected", {
    skip_on_cran()
    old <- options(pywork.job_root = tempfile("pywork-root"))
    on.exit(options(old), add = TRUE)
    script <- write_fixture_script()
    jobdir <- pywork_jobdir("reuse")
    writeLines(c("a", "b", "c"), file.path(jobdir, "inputs", "cell_ids.txt"))
    job <- pywork_submit(script, env = NULL, jobdir = jobdir)
    expect_identical(pywork_wait(job, timeout = 60), "succeeded")
    expect_true(file.exists(file.path(jobdir, "manifest.json")))
    expect_error(pywork_submit(script, env = NULL, jobdir = jobdir),
                 "manifest.json")
})
