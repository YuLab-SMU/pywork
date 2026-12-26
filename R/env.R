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

#' Create a Python environment with uv
#'
#' Builds a venv under `pywork_env_root()` and installs `packages` with
#' `uv pip`. The result is a plain env directory usable as `env` in
#' [pywork_submit()] / adapters. uv must be on PATH (`Sys.which("uv")`).
#'
#' @param name Environment name (directory under env root).
#' @param packages Character vector of pip requirements (e.g.
#'   `c("anndata", "scanpy")`, version specifiers allowed).
#' @param python Python version spec for uv (e.g. `"3.12"`) or a path to an
#'   existing interpreter. Passed to `uv venv --python`.
#' @param path Optional explicit env directory (overrides `name` location).
#' @param quiet Suppress uv output.
#' @return The env directory path, invisibly.
#' @export
pywork_env_create <- function(name, packages = character(),
                              python = "3.12", path = NULL,
                              quiet = FALSE) {
    uv <- Sys.which("uv")
    if (!nzchar(uv)) {
        stop("pywork_env_create needs uv on PATH (https://docs.astral.sh/uv/)",
             call. = FALSE)
    }
    dir <- if (!is.null(path)) path else file.path(pywork_env_root(), name)
    if (dir.exists(file.path(dir, "pyvenv.cfg")) && length(packages) == 0) {
        message("env already exists: ", dir)
        return(invisible(dir))
    }
    dir.create(dir, recursive = TRUE, showWarnings = FALSE)

    run <- function(...) {
        args <- c(...)
        if (quiet) {
            system2(uv, args, stdout = FALSE, stderr = FALSE)
        } else {
            system2(uv, args)
        }
    }

    rc <- run("venv", "--python", python, dir)
    if (rc != 0) stop("uv venv failed for '", name, "'", call. = FALSE)

    py <- .pywork_env_python(dir)
    if (is.null(py)) {
        stop("uv venv did not produce a python executable in '", dir, "'",
             call. = FALSE)
    }
    if (length(packages)) {
        rc <- run("pip", "install", "--python", py, packages)
        if (rc != 0) {
            stop("uv pip install failed for '", name, "'", call. = FALSE)
        }
    }

    spec <- list(name = name, python = python,
                 packages = as.list(packages),
                 created = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                 uv = system2(uv, c("--version"), stdout = TRUE))
    spec_file <- file.path(dir, "pywork-env.json")
    tmp <- paste0(spec_file, ".tmp")
    jsonlite::write_json(spec, tmp, auto_unbox = TRUE, pretty = TRUE)
    file.rename(tmp, spec_file)
    invisible(dir)
}
