# Application data directory for pywork, following the platform's user
# directory conventions (yulab.utils::user_dir), instead of creating a
# top-level "pywork" folder directly in the home directory.
# (internal; no roxygen block)
.pywork_app_dir <- function(which = c("data", "cache", "config")) {
    which <- match.arg(which)
    yulab.utils::user_dir("pywork", which = which)
}

#' Home directory for pywork's files
#'
#' Job directories, managed environments and the content-addressed input
#' store all live under this application directory (data by default), not
#' directly in the user's home. Override with `options(pywork.home = ...)`
#' or the `PYWORK_HOME` environment variable.
#'
#' @return character(1) path (created if missing).
#' @export
pywork_home <- function() {
    root <- getOption("pywork.home",
        Sys.getenv("PYWORK_HOME", unset = .pywork_app_dir("data")))
    root <- normalizePath(path.expand(root), winslash = "/", mustWork = FALSE)
    dir.create(root, recursive = TRUE, showWarnings = FALSE)
    root
}

#' Job root directory
#'
#' All pywork jobs live under one directory so they survive the R session:
#' a detached job keeps running after R exits or is killed, and a later
#' session reconnects with [pywork_attach()]. Defaults to `<pywork_home()>/jobs`;
#' override with `options(pywork.job_root = ...)`.
#'
#' @return character(1) path to the jobs root (created if missing).
#' @export
pywork_job_root <- function() {
    root <- getOption("pywork.job_root", file.path(pywork_home(), "jobs"))
    root <- path.expand(root)
    dir.create(root, recursive = TRUE, showWarnings = FALSE)
    root
}

#' Create a fresh job directory
#'
#' Adapters that write inputs before [pywork_submit()] should allocate the
#' job directory here: the unique name (prefix + timestamp + random suffix)
#' becomes the job id, so [pywork_attach()] can find the job by id later.
#' The directory name is unique even when several jobs start in the same
#' second or from several R sessions.
#'
#' @param prefix Short method name used as directory prefix (e.g. "scvi").
#' @param parent Parent directory; default [pywork_job_root()].
#' @return Path of the new job directory (with `inputs/`, `artifacts/`,
#'   `logs/` created), character(1).
#' @export
pywork_jobdir <- function(prefix = "job", parent = pywork_job_root()) {
    repeat {
        dir <- file.path(parent, paste0(prefix, "-", .pywork_new_job_id()))
        if (!file.exists(dir)) break
    }
    for (d in c("inputs", "artifacts", "logs")) {
        dir.create(file.path(dir, d), recursive = TRUE, showWarnings = FALSE)
    }
    dir
}

# In-session registry: job_id -> list(processx handle, jobdir, started).
.pywork_jobs <- new.env(parent = emptyenv())

.pywork_new_job_id <- function() {
    paste0(format(Sys.time(), "%Y%m%d-%H%M%S"), "-",
           paste(sample(letters, 4, replace = TRUE), collapse = ""))
}

# Atomic JSON write: temp file + rename so readers never see half a file.
.pywork_write_json <- function(path, x, ...) {
    tmp <- paste0(path, ".tmp")
    jsonlite::write_json(x, tmp, auto_unbox = TRUE, digits = NA, ...)
    file.rename(tmp, path)
    invisible(path)
}

.pywork_read_json <- function(path) {
    if (!file.exists(path)) return(NULL)
    tryCatch(jsonlite::read_json(path, simplifyVector = TRUE),
             error = function(e) NULL)
}

#' Directory of pywork's python helper package
#'
#' The directory containing the `pywork` python package (`pywork.cli`,
#' `pywork.manifest`, the job launcher) that pywork puts on PYTHONPATH for
#' every job. Use it to run an adapter script standalone for debugging:
#' `PYTHONPATH=$(Rscript -e 'cat(pywork::pywork_python_lib())') python adapter.py ...`
#'
#' @return character(1) path (empty string if not installed).
#' @export
pywork_python_lib <- function() {
    system.file("python", package = "pywork")
}

# pywork's own python helpers (inst/python) - injected into every job's
# PYTHONPATH so adapter scripts can `import pywork.manifest` /
# `import pywork.cli` with zero setup.
.pywork_pythonpath <- function() {
    d <- pywork_python_lib()
    if (nzchar(d) && dir.exists(d)) d else NULL
}

# Named env vector for processx: clears interpreter-confusing vars and pins
# torch/triton caches inside the environment (returned in the named form
# processx requires). PYTHONPATH is cleared of user values but repopulated
# with pywork's helper dir.
.pywork_clean_env <- function(envdir = NULL) {
    cache <- if (is.null(envdir) || !nzchar(envdir)) {
        NULL
    } else {
        file.path(envdir, ".cache")
    }
    vars <- c("LD_LIBRARY_PATH", "PYTHONHOME", "PYTHONPATH")
    out <- setNames(rep("", length(vars)), vars)
    out["PYTHONPATH"] <- .pywork_pythonpath() %||% ""
    if (!is.null(cache)) {
        for (v in c("TORCHINDUCTOR_CACHE_DIR", "TRITON_CACHE_DIR",
                    "TORCH_HOME", "XDG_CACHE_HOME")) {
            out[v] <- cache
        }
    }
    out
}

# Absolute path without resolving a final symlink: a venv's bin/python3 is
# usually a symlink to the base interpreter, and venv detection relies on
# the executable path staying inside the venv. normalizePath() on the
# executable would follow the symlink and lose the venv's site-packages.
.pywork_python_exe <- function(p) {
    file.path(normalizePath(dirname(p), mustWork = FALSE), basename(p))
}

# Candidate python executables inside an env directory: POSIX venv/conda
# layout (<env>/bin/python3) and Windows venv layout (<env>/Scripts/python.exe).
.pywork_env_python <- function(dir) {
    cands <- c(file.path(dir, "bin", "python3"),
               file.path(dir, "bin", "python"),
               file.path(dir, "Scripts", "python.exe"),
               file.path(dir, "Scripts", "python3.exe"))
    for (p in cands) if (file.exists(p)) return(p)
    NULL
}

#' Resolve an environment spec to a python executable
#'
#' Accepts a full path to a python binary, an env directory with a
#' `bin/python3` (POSIX venv/conda) or `Scripts/python.exe` (Windows venv)
#' layout, or the name of a pywork-managed env created by
#' [pywork_env_create()]. `NULL` uses the `python3`/`python` on PATH.
#' Downstream packages with their own env naming resolve the name to a
#' python path in their adapter before calling pywork.
#'
#' @param env Environment spec (path, env directory, pywork env name, or
#'   NULL).
#' @return character(1) path to the python executable.
#' @export
pywork_python <- function(env) {
    if (is.null(env) || !nzchar(env)) {
        py <- Sys.which("python3")
        if (!nzchar(py)) py <- Sys.which("python")
        if (!nzchar(py)) stop("No python3 found on PATH and env is NULL")
        return(py)
    }
    # Already a python executable? (a regular file, not a directory)
    if (file.exists(env) && !dir.exists(env) &&
        grepl("python", basename(env))) {
        return(.pywork_python_exe(env))
    }
    cand <- .pywork_env_python(env)
    if (!is.null(cand)) return(.pywork_python_exe(cand))
    # pywork-managed env (created by pywork_env_create)
    cand <- .pywork_env_python(file.path(pywork_env_root(), env))
    if (!is.null(cand)) return(.pywork_python_exe(cand))
    # Maybe env itself is a python path
    if (file.exists(env) && !dir.exists(env)) return(.pywork_python_exe(env))
    stop("Cannot resolve python for env '", env, "'", call. = FALSE)
}

# Parent dir of the env (for cache placement); NULL for bare interpreters.
.pywork_envdir <- function(env) {
    py <- tryCatch(pywork_python(env), error = function(e) NULL)
    if (is.null(py) || !nzchar(py)) return(NULL)
    # <envdir>/bin/python3 or <envdir>/Scripts/python.exe -> <envdir>
    d <- dirname(dirname(py))
    has_bin <- dir.exists(file.path(d, "bin")) ||
        dir.exists(file.path(d, "Scripts"))
    if (has_bin &&
        (file.exists(file.path(d, "pyvenv.cfg")) ||
         dir.exists(file.path(d, "conda-meta")))) d else NULL
}
