# Cross-platform helpers: pid liveness/signalling via ps, env layout
# detection (POSIX bin/ and Windows Scripts/).

test_that("pid liveness and signalling work through ps", {
    skip_on_cran()
    skip_if_not(requireNamespace("ps", quietly = TRUE), "ps not installed")
    expect_true(pywork:::.pywork_pid_alive(Sys.getpid()))
    expect_false(pywork:::.pywork_pid_alive(999999L))
    expect_false(pywork:::.pywork_pid_alive(NA_integer_))

    py <- Sys.which("python3")
    if (!nzchar(py)) py <- Sys.which("python")
    skip_if_not(nzchar(py), "no python")
    proc <- processx::process$new(py, c("-c", "import time; time.sleep(60)"))
    on.exit(try(proc$kill(), silent = TRUE), add = TRUE)
    pid <- proc$get_pid()
    expect_true(pywork:::.pywork_pid_alive(pid))
    pywork:::.pywork_signal(pid, "KILL")
    for (i in 1:50) {
        if (!pywork:::.pywork_pid_alive(pid)) break
        Sys.sleep(0.1)
    }
    expect_false(pywork:::.pywork_pid_alive(pid))
})

test_that("env python layout detection handles POSIX and Windows venvs", {
    skip_on_cran()
    # POSIX layout
    d1 <- tempfile("env-posix")
    dir.create(file.path(d1, "bin"), recursive = TRUE)
    file.create(file.path(d1, "bin", "python3"))
    expect_identical(pywork:::.pywork_env_python(d1),
                     file.path(d1, "bin", "python3"))
    expect_identical(normalizePath(dirname(pywork_python(d1)), winslash = "/"),
                     normalizePath(file.path(d1, "bin"), winslash = "/"))

    # Windows layout: <env>/Scripts/python.exe
    d2 <- tempfile("env-win")
    dir.create(file.path(d2, "Scripts"), recursive = TRUE)
    file.create(file.path(d2, "Scripts", "python.exe"))
    expect_identical(pywork:::.pywork_env_python(d2),
                     file.path(d2, "Scripts", "python.exe"))
    expect_identical(basename(pywork_python(d2)), "python.exe")
    expect_identical(normalizePath(dirname(pywork_python(d2)), winslash = "/"),
                     normalizePath(file.path(d2, "Scripts"), winslash = "/"))

    # env dir without any python is an error, not a mis-resolved directory
    d3 <- tempfile("env-empty"); dir.create(d3)
    expect_error(pywork_python(d3), "Cannot resolve python")
})

test_that("pywork roots live in the application data directory, not home", {
    skip_on_cran()
    old <- options(pywork.home = NULL, pywork.job_root = NULL,
                   pywork.env_root = NULL, pywork.input_store = NULL)
    on.exit(options(old), add = TRUE)
    norm <- function(p) normalizePath(p, winslash = "/", mustWork = FALSE)
    home <- norm(pywork_home())
    expect_false(dirname(home) == norm(path.expand("~")))
    expect_identical(norm(dirname(pywork_job_root())), home)
    expect_identical(norm(dirname(pywork_env_root())), home)
    expect_identical(norm(dirname(pywork_input_store())), home)
    expect_true(dir.exists(pywork_job_root()))
})
