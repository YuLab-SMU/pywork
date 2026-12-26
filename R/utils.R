#' Job root directory
#'
#' All pywork jobs live under one directory so they survive the R session
#' (in-session jobs today; cross-session attach is planned). Override with
#' `options(pywork.job_root = ...)` or the `PYWORK_HOME` environment variable.
#'
#' @return character(1) path to the jobs root (created if missing).
#' @export
pywork_job_root <- function() {
    root <- getOption("pywork.job_root",
                      Sys.getenv("PYWORK_HOME", unset = "~/pywork"))
    root <- path.expand(root)
    jobs <- file.path(root, "jobs")
    dir.create(jobs, recursive = TRUE, showWarnings = FALSE)
    jobs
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

# pywork's own python helpers (inst/python) — injected into every job's
# PYTHONPATH so adapter scripts can `import pywork.manifest` /
# `import pywork.cli` with zero setup.
.pywork_pythonpath <- function() {
    d <- system.file("python", package = "pywork")
    if (nzchar(d) && dir.exists(d)) d else NULL
}

# Named env vector for processx: clears interpreter-confusing vars and pins
# torch/triton caches inside the environment (mirrors sclet_env_clean_vars
# but returns the named form processx requires). PYTHONPATH is cleared of
# user values but repopulated with pywork's helper dir.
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

# Resolve an environment spec to a python executable.
# Accepts: full path to a python binary, a directory containing bin/python3
# (basilisk/venv/conda layout), or a named sclet environment (via
# sclet:::sclet_env_python_path when sclet is installed).
pywork_python <- function(env) {
    if (is.null(env) || !nzchar(env)) {
        py <- Sys.which("python3")
        if (!nzchar(py)) py <- Sys.which("python")
        if (!nzchar(py)) stop("No python3 found on PATH and env is NULL")
        return(py)
    }
    # Already a python executable?
    if (file.exists(env) && (grepl("python", basename(env)) ||
                             all(grepl("^[0-9.]+$", readLines(env, 1))))) {
        return(normalizePath(env))
    }
    cand <- file.path(env, "bin", "python3")
    if (file.exists(cand)) return(normalizePath(cand))
    cand <- file.path(env, "bin", "python")
    if (file.exists(cand)) return(normalizePath(cand))
    # Named sclet environment
    if (requireNamespace("sclet", quietly = TRUE)) {
        tryCatch({
            return(sclet:::sclet_env_python_path(env, create = FALSE))
        }, error = function(e) NULL)
    }
    # pywork-managed env (created by pywork_env_create)
    pyw <- file.path(pywork_env_root(), env, "bin", "python3")
    if (file.exists(pyw)) return(normalizePath(pyw))
    # Maybe env itself is a python path
    if (file.exists(env)) return(normalizePath(env))
    stop("Cannot resolve python for env '", env, "'", call. = FALSE)
}

# Parent dir of the env (for cache placement); NULL for bare interpreters.
.pywork_envdir <- function(env) {
    py <- tryCatch(pywork_python(env), error = function(e) NULL)
    if (is.null(py) || !nzchar(py)) return(NULL)
    # <envdir>/bin/python3 -> <envdir>
    d <- dirname(dirname(py))
    if (dir.exists(file.path(d, "bin")) &&
        file.exists(file.path(d, "pyvenv.cfg")) ||
        dir.exists(file.path(d, "conda-meta"))) d else NULL
}
