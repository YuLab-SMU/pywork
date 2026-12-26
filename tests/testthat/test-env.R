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
    expect_false(is.null(pywork:::.pywork_env_python(d)))
    expect_true(file.exists(file.path(d, "pywork-env.json")))

    # named resolution through pywork_python
    expect_true(nzchar(pywork_python("pw-test")))
    expect_true("pw-test" %in% names(pywork_env_list()))

    # env dir resolution must keep the venv's own python path: normalizePath
    # on the symlink would resolve to the base interpreter and lose the venv
    resolved <- pywork_python("pw-test")
    expect_true(startsWith(normalizePath(dirname(resolved), winslash = "/"),
                           normalizePath(d, winslash = "/")))
    expect_identical(pywork_python(d), resolved)
    prefix <- system2(resolved, c("-c", shQuote("import sys; print(sys.prefix)")),
                      stdout = TRUE)
    expect_identical(normalizePath(prefix, winslash = "/"),
                     normalizePath(d, winslash = "/"))
    # a bare python path is accepted too
    expect_identical(pywork_python(resolved), resolved)
})

test_that("env lock roundtrip recreates exact pins and verify checks imports", {
    py <- Sys.which("python3")
    skip_if(!nzchar(py), "no python3")
    old <- options(pywork.env_root = tempfile("pywork-envs-lock"))
    on.exit(options(old), add = TRUE)

    # Build an env with one tiny pure-python package, export its exact pins.
    base_dir <- pywork_env_create("pw-base", packages = "six",
                                  python = py, quiet = TRUE)
    lf <- pywork_env_lock(base_dir, quiet = TRUE)
    expect_true(file.exists(lf))
    expect_true(any(grepl("six==", readLines(lf, warn = FALSE))))
    expect_true(grepl("# python=", readLines(lf, warn = FALSE)[2]))

    # Recreate from that lock (header comments ignored) + import check.
    d2 <- pywork_env_create("pw-clone", lock = lf, python = py,
                            verify = c("sys", "json", "six"), quiet = TRUE)
    expect_true(file.exists(file.path(d2, "pywork-env.json")))
    expect_true(file.exists(file.path(d2, "pywork-env.lock")))
    meta <- pywork:::.pywork_read_json(file.path(d2, "pywork-env.json"))
    expect_identical(meta$lock, "pywork-env.lock")
    expect_identical(as.character(meta$verified_modules), c("sys", "json", "six"))
    expect_true(nzchar(meta$python_version))

    # verify() reports failures rather than crashing
    bad <- pywork_env_verify(d2, c("json", "no_such_module_xyz_999"))
    expect_false(bad$ok)
    expect_identical(bad$failed, "no_such_module_xyz_999")
    expect_true(grepl("no_such_module_xyz_999", bad$message))
    good <- pywork_env_verify(d2, c("sys", "json"))
    expect_true(good$ok)
    expect_length(good$failed, 0)

    # lock and packages are mutually exclusive
    expect_error(pywork_env_create("pw-bad", lock = lf, packages = "six"))
})
