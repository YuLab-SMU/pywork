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
    cpid <- pywork:::.pywork_child_pid(ref$dir)
    if (!is.null(cpid)) expect_false(pywork:::.pywork_pid_alive(cpid))
})

test_that("attach reconcile uses recorded exit code over manifest presence", {
    d <- tempfile("pywork-att3"); dir.create(d, recursive = TRUE)
    dir.create(file.path(d, "logs"), showWarnings = FALSE)
    jsonlite::write_json(list(job_id = "t3", status = "running", pid = 999999),
                         file.path(d, "job.json"), auto_unbox = TRUE)
    writeLines("{}", file.path(d, "manifest.json"))
    writeLines("1", file.path(d, "logs", "exit_code"))
    ref <- pywork_attach(d)
    expect_identical(pywork_status(ref), "failed")
    js <- jsonlite::read_json(file.path(d, "job.json"), simplifyVector = TRUE)
    expect_identical(as.integer(js$exit_code), 1L)

    # exit code 0 + manifest -> succeeded
    d2 <- tempfile("pywork-att4"); dir.create(d2, recursive = TRUE)
    dir.create(file.path(d2, "logs"), showWarnings = FALSE)
    jsonlite::write_json(list(job_id = "t4", status = "running", pid = 999999),
                         file.path(d2, "job.json"), auto_unbox = TRUE)
    writeLines("{}", file.path(d2, "manifest.json"))
    writeLines("0", file.path(d2, "logs", "exit_code"))
    expect_identical(pywork_status(pywork_attach(d2)), "succeeded")
})

test_that("attach treats a live child pid as running even if launcher pid is gone", {
    d <- tempfile("pywork-att5"); dir.create(d, recursive = TRUE)
    dir.create(file.path(d, "logs"), showWarnings = FALSE)
    jsonlite::write_json(list(job_id = "t5", status = "running", pid = 999999),
                         file.path(d, "job.json"), auto_unbox = TRUE)
    writeLines(as.character(Sys.getpid()), file.path(d, "logs", "child.pid"))
    expect_identical(pywork_status(pywork_attach(d)), "running")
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
    script <- tempfile(fileext = ".py")
    writeLines(c(
        'import time',
        'from pathlib import Path',
        'time.sleep(1)',
        'Path("manifest.json").write_text("{}")'
    ), script)
    job <- pywork_submit(script, env = NULL, detach = FALSE)
    js <- jsonlite::read_json(file.path(job$dir, "job.json"),
                              simplifyVector = TRUE)
    expect_false(isTRUE(js$detach))
    expect_identical(pywork_wait(job, timeout = 30), "succeeded")
    expect_identical(pywork_status(job), "succeeded")
})

test_that("status()/collect() on a character job dir reconcile like attach()", {
    d <- tempfile("pywork-rec-"); dir.create(d, recursive = TRUE)
    dir.create(file.path(d, "logs"), showWarnings = FALSE)
    jsonlite::write_json(list(job_id = "rec1", status = "running", pid = 999999),
                         file.path(d, "job.json"), auto_unbox = TRUE)
    expect_identical(pywork_status(d), "failed")

    d2 <- tempfile("pywork-rec2-"); dir.create(d2, recursive = TRUE)
    dir.create(file.path(d2, "logs"), showWarnings = FALSE)
    jsonlite::write_json(list(job_id = "rec2", status = "running", pid = 999999),
                         file.path(d2, "job.json"), auto_unbox = TRUE)
    writeLines("{}", file.path(d2, "manifest.json"))
    writeLines("0", file.path(d2, "logs", "exit_code"))
    expect_identical(pywork_status(d2), "succeeded")
    # collect() reconciles before the status gate: it must not fail with
    # "is 'running', not 'succeeded'"
    expect_error(pywork_collect(d2), "manifest missing required field 'job_id'")
})
