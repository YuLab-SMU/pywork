# Slurm backend: tested with fake sbatch/squeue/scancel executables so the
# wrapper script, jobid parsing, liveness and cancellation paths are exercised
# without a cluster.

.make_fake_slurm <- function(root) {
    bin <- file.path(root, "bin")
    dir.create(bin, recursive = TRUE, showWarnings = FALSE)
    state <- file.path(root, "state")
    dir.create(state, showWarnings = FALSE)
    sbatch <- file.path(bin, "sbatch")
    squeue <- file.path(bin, "squeue")
    scancel <- file.path(bin, "scancel")
    writeLines(c("#!/bin/sh",
                 "echo 424242",
                 "echo sbatch-called >> \"$PYWORK_FAKE_STATE/args\""), sbatch)
    writeLines(c("#!/bin/sh",
                 "if [ -f \"$PYWORK_FAKE_STATE/cancelled\" ]; then exit 1; fi",
                 "if [ -f \"$PYWORK_FAKE_STATE/running\" ]; then echo RUNNING; else echo COMPLETED; fi"), squeue)
    writeLines(c("#!/bin/sh",
                 "touch \"$PYWORK_FAKE_STATE/cancelled\""), scancel)
    Sys.chmod(c(sbatch, squeue, scancel), "0755")
    list(bin = bin, state = state)
}

test_that("pywork_backends lists local and slurm", {
    expect_setequal(pywork_backends(), c("local", "slurm"))
    expect_error(pywork::: .pywork_backend_validate(list(name = "bogus")),
                 "unknown backend")
    expect_error(pywork::: .pywork_backend_validate("bogus"), "unknown backend")
})

test_that("slurm backend writes a wrapper, records jobid and tracks liveness", {
    skip_on_cran()
    skip_on_os("windows")  # fake sbatch/squeue are POSIX shell scripts
    fake <- .make_fake_slurm(tempfile("fake-slurm-"))
    old_path <- Sys.getenv("PATH")
    old_state <- Sys.getenv("PYWORK_FAKE_STATE")
    Sys.setenv(PATH = paste(fake$bin, old_path, sep = .Platform$path.sep),
               PYWORK_FAKE_STATE = fake$state)
    on.exit(Sys.setenv(PATH = old_path, PYWORK_FAKE_STATE = old_state), add = TRUE)

    d <- tempfile("slurm-job-")
    dir.create(file.path(d, "logs"), recursive = TRUE)
    spec <- pywork::: .pywork_backend_validate(
        list(name = "slurm", sbatch_args = c("--partition=gpu", "--time=1:00")))
    cmd <- c("/shared/venv/bin/python3",
             system.file("python", "pywork", "launcher.py", package = "pywork"),
             "adapter.py")
    out_f <- file.path(d, "logs", "stdout.log")
    err_f <- file.path(d, "logs", "stderr.log")
    started <- pywork::: .pywork_backend_submit(
        spec, cmd, d, out_f, err_f, detach = TRUE)

    expect_true(is.null(started$proc))
    expect_true(is.na(started$pid))
    expect_identical(started$backend_info$name, "slurm")
    expect_identical(started$backend_info$jobid, "424242")
    expect_identical(readLines(file.path(d, "logs", "slurm_jobid")), "424242")
    sh <- readLines(file.path(d, "logs", "slurm_job.sh"))
    expect_true(any(grepl("exec '/shared/venv/bin/python3'", sh, fixed = TRUE)))
    expect_true(any(grepl("cd '", sh, fixed = TRUE)))
    expect_true(any(grepl("> '", sh, fixed = TRUE)))
    expect_true(file.exists(file.path(fake$state, "args")))  # sbatch was called
    expect_identical(started$backend_info$sbatch_args,
                     c("--partition=gpu", "--time=1:00"))

    js <- list(backend = started$backend_info)
    ref <- list(dir = d, pid = NA_integer_)
    writeLines("x", file.path(fake$state, "running"))
    expect_true(pywork::: .pywork_backend_alive(ref, js))
    unlink(file.path(fake$state, "running"))
    expect_false(pywork::: .pywork_backend_alive(ref, js))

    pywork::: .pywork_backend_cancel(ref, js, "TERM")
    expect_true(file.exists(file.path(fake$state, "cancelled")))
})

test_that("slurm backend is refused when sbatch is absent", {
    skip_on_os("windows")
    fake <- .make_fake_slurm(tempfile("fake-slurm-none-"))
    old_path <- Sys.getenv("PATH")
    Sys.setenv(PATH = fake$bin)
    on.exit(Sys.setenv(PATH = old_path), add = TRUE)
    # There IS an sbatch here; remove it to exercise the guard.
    unlink(file.path(fake$bin, "sbatch"))
    expect_error(pywork::: .pywork_backend_validate(list(name = "slurm")),
                 "needs 'sbatch'")
})

test_that("attached slurm ref reconciles and cancels through the backend", {
    skip_on_cran()
    skip_on_os("windows")
    fake <- .make_fake_slurm(tempfile("fake-slurm-ref-"))
    old_path <- Sys.getenv("PATH")
    old_state <- Sys.getenv("PYWORK_FAKE_STATE")
    Sys.setenv(PATH = paste(fake$bin, old_path, sep = .Platform$path.sep),
               PYWORK_FAKE_STATE = fake$state)
    on.exit(Sys.setenv(PATH = old_path, PYWORK_FAKE_STATE = old_state), add = TRUE)

    d <- tempfile("slurm-ref-")
    dir.create(file.path(d, "logs"), recursive = TRUE)
    pywork:::.pywork_write_json(file.path(d, "job.json"), list(
        job_id = basename(d), status = "running", pid = NA_integer_,
        backend = list(name = "slurm", jobid = "424242")))
    writeLines("x", file.path(fake$state, "running"))
    ref <- pywork_attach(d)
    expect_identical(ref$status, "running")
    expect_identical(pywork_status(ref), "running")

    st <- pywork_cancel(ref, grace = 0.2)
    expect_identical(st, "cancelled")
    js <- pywork:::.pywork_read_json(file.path(d, "job.json"))
    expect_identical(js$status, "cancelled")
})

test_that("slurm liveness never probes the local pid space", {
    skip_on_cran()
    skip_on_os("windows")
    fake <- .make_fake_slurm(tempfile("fake-slurm-pid-"))
    old_path <- Sys.getenv("PATH")
    old_state <- Sys.getenv("PYWORK_FAKE_STATE")
    Sys.setenv(PATH = paste(fake$bin, old_path, sep = .Platform$path.sep),
               PYWORK_FAKE_STATE = fake$state)
    on.exit(Sys.setenv(PATH = old_path, PYWORK_FAKE_STATE = old_state), add = TRUE)

    d <- tempfile("slurm-pid-"); dir.create(file.path(d, "logs"), recursive = TRUE)
    # the compute node's child.pid collides with this R process
    writeLines(as.character(Sys.getpid()), file.path(d, "logs", "child.pid"))
    js <- list(backend = list(name = "slurm", jobid = "424242"))
    ref <- list(dir = d, pid = NA_integer_)

    # no squeue, no exit_code: cannot prove the job finished -> conservatively alive
    unlink(file.path(fake$bin, "squeue"))
    expect_true(pywork:::.pywork_backend_alive(ref, js))
    writeLines("0", file.path(d, "logs", "exit_code"))
    expect_false(pywork:::.pywork_backend_alive(ref, js))

    # squeue exists but reports nothing (job gone): not alive, despite the
    # colliding live local child.pid
    writeLines(c("#!/bin/sh", "exit 1"), file.path(fake$bin, "squeue"))
    Sys.chmod(file.path(fake$bin, "squeue"), "0755")
    unlink(file.path(d, "logs", "exit_code"))
    expect_false(pywork:::.pywork_backend_alive(ref, js))
})
