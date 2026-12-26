# P1: attach() reconnect + detach semantics + env_create().

skip_if_not(Sys.which("python3") != "" || Sys.which("python") != "",
            "no python on PATH")

write_sleeper <- function(secs = 30) {
    f <- tempfile(fileext = ".py")
    writeLines(c('import time', sprintf('time.sleep(%d)', secs),
                 'print("slept", flush=True)'), f)
    f
}

test_that("detach=TRUE job survives and attach() reconnects", {
    script <- write_sleeper(30)
    job <- pywork_submit(script, env = NULL, detach = TRUE)
    Sys.sleep(1.5)
    expect_true(pywork_status(job) %in% c("running", "submitted"))

    # simulate a "new session": attach by job id (fresh object, no handle)
    ref <- pywork_attach(job$id)
    expect_s3_class(ref, "pywork_job_ref")
    expect_identical(ref$dir, job$dir)
    expect_identical(pywork_status(ref), "running")

    # ref can cancel via pid signal
    res <- pywork_cancel(ref, grace = 5)
    expect_identical(res, "cancelled")
    expect_false(pywork:::.pywork_pid_alive(ref$pid))
})

test_that("attach() reconciles dead pid: manifest -> succeeded, none -> failed", {
    # fake finished job with manifest
    d1 <- tempfile("pywork-att1"); dir.create(d1, recursive = TRUE)
    dir.create(file.path(d1, "logs"), showWarnings = FALSE)
    writeLines(c("job_id", "t1", "status", "running", "pid", "999999"),
               file.path(d1, "job.json"))  # placeholder; rewrite properly below
    jsonlite::write_json(list(job_id = "t1", status = "running",
                              pid = 999999, submitted_at = "x"),
                         file.path(d1, "job.json"), auto_unbox = TRUE)
    writeLines("{}", file.path(d1, "manifest.json"))
    ref1 <- pywork_attach(d1)
    expect_identical(pywork_status(ref1), "succeeded")
    expect_true(ref1$reconciled)

    # fake failed job (dead pid, no manifest)
    d2 <- tempfile("pywork-att2"); dir.create(d2, recursive = TRUE)
    jsonlite::write_json(list(job_id = "t2", status = "running",
                              pid = 999999, submitted_at = "x"),
                         file.path(d2, "job.json"), auto_unbox = TRUE)
    ref2 <- pywork_attach(d2)
    expect_identical(pywork_status(ref2), "failed")
})

test_that("detach=FALSE records cleanup semantics in job.json", {
    script <- write_sleeper(5)
    job <- pywork_submit(script, env = NULL, detach = FALSE)
    js <- jsonlite::read_json(file.path(job$dir, "job.json"),
                              simplifyVector = TRUE)
    expect_false(isTRUE(js$detach))
    pywork_wait(job, timeout = 30)
    expect_identical(pywork_status(job), "succeeded")
})
