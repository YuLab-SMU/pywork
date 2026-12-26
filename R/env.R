# ---- pywork-managed python environments (uv) -------------------------------

#' Root directory for pywork-managed environments
#'
#' @return character(1) path (created if missing). Override with
#'   `options(pywork.env_root = ...)` or `PYWORK_ENVS` env var.
#' @export
pywork_env_root <- function() {
    root <- getOption("pywork.env_root",
                      Sys.getenv("PYWORK_ENVS", unset = "~/pywork/envs"))
    root <- path.expand(root)
    dir.create(root, recursive = TRUE, showWarnings = FALSE)
    root
}

#' List pywork-managed environments
#'
#' @return Named character vector: env name -> env dir.
#' @export
pywork_env_list <- function() {
    root <- pywork_env_root()
    dirs <- list.dirs(root, recursive = FALSE, full.names = TRUE)
    ok <- dirs[file.exists(file.path(dirs, "pywork-env.json")) |
               vapply(dirs, function(d) !is.null(.pywork_env_python(d)),
                      logical(1))]
    setNames(ok, basename(ok))
}

# system2() takes "NAME=value" strings, unlike processx$new(env=) which
# takes a named vector. Clearing LD_LIBRARY_PATH prevents venv pythons from
# resolving the system libpython instead of their own.
.pywork_env_assign <- function(v) paste0(names(v), "=", v)

# Run uv, capturing output when needed.
.pywork_uv_run <- function(uv, args, quiet = FALSE, capture = FALSE) {
    clean <- .pywork_env_assign(.pywork_clean_env(NULL))
    if (capture) {
        out <- suppressWarnings(system2(uv, args, env = clean, stdout = TRUE,
                                        stderr = if (quiet) FALSE else TRUE))
        attr(out, "status")
        list(status = attr(out, "status") %||% 0L, stdout = as.character(out))
    } else if (quiet) {
        list(status = system2(uv, args, env = clean,
                              stdout = FALSE, stderr = FALSE),
             stdout = character())
    } else {
        list(status = system2(uv, args, env = clean), stdout = character())
    }
}

# Exact versions of installed packages (pip freeze format).
.pywork_freeze <- function(py, uv = Sys.which("uv"), quiet = TRUE) {
    .pywork_uv_run(uv, c("pip", "freeze", "--python", py),
                   quiet = quiet, capture = TRUE)$stdout
}

# Python version of an env's interpreter (major.minor.patch).
.pywork_py_version <- function(py) {
    out <- tryCatch(system2(py, c("-c",
        shQuote("import sys; print('.'.join(map(str, sys.version_info[:3])))")),
        env = .pywork_env_assign(.pywork_clean_env(.pywork_envdir(py))),
        stdout = TRUE, stderr = FALSE), error = function(e) character())
    if (length(out)) trimws(out[1]) else NA_character_
}

#' Export exact package versions from an environment as a lock file
#'
#' Uses `uv pip freeze` to write a pip-requirements-compatible lock file
#' (`pywork-env.lock`) with exact `==` pins, plus comment metadata recording
#' the Python version and platform. The lock can be shipped inside a method
#' package (`inst/env/<method>.lock`) and passed to [pywork_env_create()] to
#' recreate the same environment reproducibly.
#'
#' @param env Environment spec accepted by [pywork_python()] (name, env dir,
#'   or python path).
#' @param path Output lock file path. Default: `pywork-env.lock` in the env
#'   directory.
#' @param quiet Suppress uv output.
#' @return Invisibly, the path to the lock file.
#' @export
pywork_env_lock <- function(env, path = NULL, quiet = TRUE) {
    uv <- Sys.which("uv")
    if (!nzchar(uv)) {
        stop("pywork_env_lock needs uv on PATH", call. = FALSE)
    }
    py <- pywork_python(env)
    lines <- .pywork_freeze(py, uv, quiet = quiet)
    # A bare venv with no third-party packages legitimately freezes to empty.
    lines <- as.character(lines)
    out <- path %||% {
        d <- .pywork_envdir(env)
        if (is.null(d)) stop("pywork_env_lock: cannot infer a default lock path",
                             call. = FALSE)
        file.path(d, "pywork-env.lock")
    }
    header <- c(
        "# pywork env lock",
        paste0("# python=", .pywork_py_version(py)),
        paste0("# platform=", R.version$platform),
        paste0("# created=", format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
    writeLines(c(header, lines), out)
    invisible(out)
}

#' Verify that key Python modules actually import in an environment
#'
#' `pip install` succeeding is not evidence an environment works: compiled
#' extensions often fail at import time (missing shared libraries, wrong
#' torch/CUDA build). This runs the env's interpreter with cleaned library
#' variables and tries `importlib.import_module()` on each module, exactly
#' as a pywork job would see it.
#'
#' @param env Environment spec accepted by [pywork_python()].
#' @param modules Character vector of importable module names.
#' @param clean If TRUE (default), clear `LD_LIBRARY_PATH`/`PYTHONHOME`/
#'   `PYTHONPATH` via [pywork_python()] environment sanitation before import.
#' @return List with `ok` (logical), `failed` (character vector of module
#'   names that failed), and `message` (first import error, or "").
#' @export
pywork_env_verify <- function(env, modules = character(), clean = TRUE) {
    py <- pywork_python(env)
    mods <- as.character(modules)
    code <- paste0(
        "import importlib, json, sys\n",
        "failed = []\n", "msg = ''\n",
        "for m in ", jsonlite::toJSON(mods, auto_unbox = FALSE), ":\n",
        "    try:\n",
        "        importlib.import_module(m)\n",
        "    except Exception as e:\n",
        "        failed.append(m)\n",
        "        if not msg: msg = f'{m}: {type(e).__name__}: {e}'\n",
        "print(json.dumps({'ok': not failed, 'failed': failed, 'message': msg}))")
    envvars <- if (clean) .pywork_clean_env(.pywork_envdir(env)) else NULL
    res <- tryCatch(
        processx::run(py, c("-c", code), env = envvars,
                      error_on_status = FALSE),
        error = function(e) NULL)
    if (is.null(res) || res$status != 0L) {
        return(list(ok = FALSE, failed = mods,
                    message = if (is.null(res)) "interpreter failed"
                              else trimws(paste(res$stderr, collapse = "\n"))))
    }
    parsed <- tryCatch(jsonlite::fromJSON(trimws(res$stdout)),
                       error = function(e) NULL)
    if (is.null(parsed)) {
        return(list(ok = FALSE, failed = mods, message = "cannot parse import check"))
    }
    list(ok = isTRUE(parsed$ok), failed = as.character(parsed$failed),
         message = parsed$message %||% "")
}

#' Create a Python environment with uv
#'
#' Builds a venv under `pywork_env_root()` and installs packages either from
#' `packages` (version specifiers allowed) or from an exact `lock` file
#' produced by [pywork_env_lock()] / shipped by a method package. Optionally
#' verifies that `verify` modules import before declaring success.
#'
#' @param name Environment name (directory under env root).
#' @param packages Character vector of pip requirements (e.g.
#'   `c("anndata", "scanpy")`, version specifiers allowed). Mutually exclusive
#'   with `lock`.
#' @param python Python version spec for uv (e.g. `"3.12"`) or a path to an
#'   existing interpreter. Passed to `uv venv --python`; ignored when
#'   recreating an env whose `pywork-env.json` pins an interpreter path.
#' @param path Optional explicit env directory (overrides `name` location).
#' @param quiet Suppress uv output.
#' @param lock Path to a requirements/lock file, or a character vector of
#'   exact requirement lines. When given, `packages` must be empty.
#' @param verify Character vector of Python module names checked by
#'   [pywork_env_verify()] after installation; a failed import stops with an
#'   error instead of leaving a seemingly built but broken environment.
#' @return The env directory path, invisibly.
#' @export
pywork_env_create <- function(name, packages = character(),
                              python = "3.12", path = NULL,
                              quiet = FALSE, lock = NULL,
                              verify = character()) {
    uv <- Sys.which("uv")
    if (!nzchar(uv)) {
        stop("pywork_env_create needs uv on PATH (https://docs.astral.sh/uv/)",
             call. = FALSE)
    }
    if (!is.null(lock) && length(packages)) {
        stop("pywork_env_create: 'lock' and 'packages' are mutually exclusive",
             call. = FALSE)
    }
    dir <- if (!is.null(path)) path else file.path(pywork_env_root(), name)
    spec_file <- file.path(dir, "pywork-env.json")
    old <- if (file.exists(spec_file)) .pywork_read_json(spec_file) else NULL
    reqs <- if (!is.null(lock)) {
        if (length(lock) == 1L && file.exists(lock)) {
            readLines(lock, warn = FALSE)
        } else as.character(lock)
    } else NULL
    reqs <- grep("^\\s*#", reqs, invert = TRUE, value = TRUE)
    reqs <- trimws(reqs[grepl("\\S", reqs)])

    if (dir.exists(file.path(dir, "pyvenv.cfg")) &&
        length(reqs) == 0 && length(packages) == 0 &&
        !(length(verify) && is.null(old$verified_modules))) {
        message("env already exists: ", dir)
        return(invisible(dir))
    }
    dir.create(dir, recursive = TRUE, showWarnings = FALSE)

    py_spec <- if (!is.null(old$python) && file.exists(as.character(old$python)))
        as.character(old$python) else python
    rc <- .pywork_uv_run(uv, c("venv", "--python", py_spec, dir),
                         quiet = quiet)$status
    if (rc != 0) stop("uv venv failed for '", name, "'", call. = FALSE)

    py <- .pywork_env_python(dir)
    if (is.null(py)) {
        stop("uv venv did not produce a python executable in '", dir, "'",
             call. = FALSE)
    }
    install_args <- if (length(reqs)) {
        # Materialise exact requirements inside the env for provenance.
        lock_path <- file.path(dir, "pywork-env.lock")
        writeLines(reqs, lock_path)
        c("pip", "install", "--python", py, "--requirements", lock_path)
    } else if (length(packages)) {
        c("pip", "install", "--python", py, packages)
    } else NULL
    if (!is.null(install_args)) {
        rc <- .pywork_uv_run(uv, install_args, quiet = quiet)$status
        if (rc != 0) stop("uv pip install failed for '", name, "'", call. = FALSE)
    }

    vres <- if (length(verify)) pywork_env_verify(dir, verify) else NULL
    if (!is.null(vres) && !vres$ok) {
        stop("pywork_env_create: import verification failed for '", name,
             "' (", paste(vres$failed, collapse = ", "), "): ",
             vres$message, call. = FALSE)
    }

    spec <- list(name = name, python = py_spec,
                 python_version = .pywork_py_version(py),
                 platform = R.version$platform,
                 packages = as.list(packages),
                 lock = if (length(reqs)) "pywork-env.lock" else NULL,
                 lock_sha256 = if (length(reqs))
                     unname(digest::digest(file = file.path(dir, "pywork-env.lock"),
                                           algo = "sha256")) else NULL,
                 verified_modules = as.list(verify),
                 created = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                 uv = system2(uv, c("--version"), stdout = TRUE))
    tmp <- paste0(spec_file, ".tmp")
    jsonlite::write_json(spec, tmp, auto_unbox = TRUE, pretty = TRUE, null = "null")
    file.rename(tmp, spec_file)
    invisible(dir)
}
