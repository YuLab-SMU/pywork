# pywork_jobs() listing and pywork_job_delete().

skip_if_not(Sys.which("python3") != "" || Sys.which("python") != "",
            "no python on PATH")

write_quick_job <- function() {
    f <- tempfile(fileext = ".py")
    writeLines(c(
        'import json, sys',
        'from pathlib import Path',
        'wd = Path.cwd()',
        '(wd / "artifacts" / "o.csv").write_text("v\\nc1,1\\n")',
        'manifest = {"job_id": wd.name, "adapter": "quick",',
        '            "python": sys.version.split()[0],',
        '            "outputs": [{"name": "o", "path": "artifacts/o.csv"}]}',
        '(wd / "manifest.json").write_text(json.dumps(manifest))'), f)
    f
}

test_that("pywork_jobs lists jobs and pywork_job_delete removes them", {
    skip_on_cran()
    old <- options(pywork.job_root = tempfile("pywork-root"))
    on.exit(options(old), add = TRUE)
    script <- write_quick_job()
    jd <- pywork_jobdir("a")
    writeLines("c1", file.path(jd, "inputs", "cell_ids.txt"))
    job <- pywork_submit(script, env = NULL, jobdir = jd)
    expect_identical(pywork_wait(job, timeout = 60), "succeeded")

    jobs <- pywork_jobs()
    expect_true(is.data.frame(jobs))
    expect_identical(nrow(jobs), 1L)
    expect_identical(jobs$id[1], job$id)
    expect_identical(jobs$status[1], "succeeded")
    expect_identical(jobs$adapter[1], "quick")

    pywork_job_delete(job$id)
    expect_false(dir.exists(jd))
    expect_identical(nrow(pywork_jobs()), 0L)
})

test_that("pywork_job_delete refuses non-job dirs and running jobs", {
    skip_on_cran()
    old <- options(pywork.job_root = tempfile("pywork-root"))
    on.exit(options(old), add = TRUE)
    nd <- tempfile("not-a-job"); dir.create(nd)
    expect_error(pywork_job_delete(nd), "not a pywork job")

    f <- tempfile(fileext = ".py")
    writeLines(c("import time", "time.sleep(60)"), f)
    jd <- pywork_jobdir("sleep")
    job <- pywork_submit(f, env = NULL, jobdir = jd)
    Sys.sleep(1)
    expect_error(pywork_job_delete(job$id), "still running")
    expect_true(dir.exists(jd))
    pywork_job_delete(job$id, force = TRUE)
    expect_false(dir.exists(jd))
})
