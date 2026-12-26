# env_create() needs uv; skip cleanly otherwise.
uv <- Sys.which("uv")
skip_if_not(nzchar(uv), "uv not on PATH")
skip_on_cran()

test_that("pywork_env_create builds a uv venv resolvable by pywork_python", {
    # use the system python3 to avoid uv downloading a managed interpreter
    py <- Sys.which("python3")
    if (!nzchar(py)) py <- Sys.which("python")
    skip_if(!nzchar(py), "no python3 for uv venv base")

    old <- options(pywork.env_root = tempfile("pywork-envs"))
    on.exit(options(old), add = TRUE)

    d <- pywork_env_create("pw-test", packages = character(),
                           python = py, quiet = TRUE)
    expect_true(file.exists(file.path(d, "bin", "python3")) ||
                file.exists(file.path(d, "bin", "python")))
    expect_true(file.exists(file.path(d, "pywork-env.json")))

    # named resolution through pywork_python
    expect_true(nzchar(pywork_python("pw-test")))
    expect_true("pw-test" %in% names(pywork_env_list()))
})
