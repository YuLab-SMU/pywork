# pywork_job_gc: retention policy, light/full modes, dry run.

.mk_gc_root <- function() {
    root <- file.path(tempfile("pywork-gc-"), "jobs")
    dir.create(root, recursive = TRUE)
    make <- function(id, age_days, status = "succeeded", pid = 999999L) {
        d <- file.path(root, id)
        dir.create(file.path(d, "inputs"), recursive = TRUE, showWarnings = FALSE)
        dir.create(file.path(d, "artifacts"), recursive = TRUE, showWarnings = FALSE)
        dir.create(file.path(d, "logs"), recursive = TRUE, showWarnings = FALSE)
        writeLines("data", file.path(d, "inputs", "cell_ids.txt"))
        writeLines("result", file.path(d, "artifacts", "out.csv"))
        writeLines("log", file.path(d, "logs", "stdout.log"))
        writeLines("{}", file.path(d, "manifest.json"))
        writeLines("{}", file.path(d, "contract.json"))
        ts <- format(Sys.time() - age_days * 86400, "%Y-%m-%dT%H:%M:%S%z")
        pywork:::.pywork_write_json(file.path(d, "job.json"),
            list(job_id = id, status = status, pid = as.integer(pid),
                 submitted_at = ts))
        d
    }
    list(root = root, make = make, restore = function() invisible(NULL))
}

test_that("pywork_job_gc respects keep_last, age, running and failed jobs", {
    skip_on_cran()
    g <- .mk_gc_root(); on.exit(g$restore(), add = TRUE)
    g$make("old-succ", 40)
    g$make("old-fail", 41, status = "failed")
    g$make("old-run", 42, status = "running", pid = Sys.getpid())
    g$make("new-succ-1", 1)
    g$make("new-succ-2", 2)
    dir.create(file.path(g$root, "not-a-job"))

    sel <- pywork_job_gc(root = g$root, dry_run = TRUE,
                         keep_last = 2, max_age_days = 30)
    expect_identical(sel$id, "old-succ")
    expect_identical(sel$mode, "light")
    expect_true(dir.exists(file.path(g$root, "old-succ")))
    # keep_failed = FALSE includes the failed job
    sel2 <- pywork_job_gc(root = g$root, dry_run = TRUE, keep_last = 2,
                          max_age_days = 30, keep_failed = FALSE)
    expect_setequal(sel2$id, c("old-succ", "old-fail"))
    # empty root
    expect_identical(nrow(pywork_job_gc(file.path(g$root, "not-a-job"), dry_run = TRUE)), 0L)
})

test_that("pywork_job_gc light mode keeps audit files and shared store", {
    skip_on_cran()
    g <- .mk_gc_root(); on.exit(g$restore(), add = TRUE)
    store <- tempfile("gc-store-"); dir.create(store)
    old_store <- options(pywork.input_store = store)
    on.exit(options(old_store), add = TRUE)
    src <- tempfile("gc-src"); writeLines("shared", src)
    sp <- pywork_input_commit(src)

    d <- g$make("old-light", 60)
    pywork_input_link(src, file.path(d, "inputs", "cell_ids.txt"))
    sel <- pywork_job_gc(root = g$root, dry_run = FALSE, keep_last = 0,
                         max_age_days = 30, mode = "light")
    expect_identical(sel$id, "old-light")
    expect_false(dir.exists(file.path(d, "inputs")))
    expect_false(dir.exists(file.path(d, "artifacts")))
    expect_true(file.exists(file.path(d, "manifest.json")))
    expect_true(file.exists(file.path(d, "contract.json")))
    expect_true(file.exists(file.path(d, "logs", "stdout.log")))
    expect_true(file.exists(file.path(d, "job.json")))
    js <- pywork:::.pywork_read_json(file.path(d, "job.json"))
    expect_true(isTRUE(js$gc_light))
    expect_true(file.exists(sp))  # shared store untouched
})

test_that("pywork_job_gc full mode deletes old job directories", {
    skip_on_cran()
    g <- .mk_gc_root(); on.exit(g$restore(), add = TRUE)
    g$make("old-full", 60)
    g$make("fresh", 1)
    sel <- pywork_job_gc(root = g$root, dry_run = FALSE, keep_last = 0,
                         max_age_days = 30, mode = "full")
    expect_identical(sel$id, "old-full")
    expect_false(dir.exists(file.path(g$root, "old-full")))
    expect_true(dir.exists(file.path(g$root, "fresh")))
})

test_that("pywork_job_gc returns an empty result when nothing is selected", {
    skip_on_cran()
    g <- .mk_gc_root()
    g$make("fresh", 0)
    empty <- pywork_job_gc(root = g$root, dry_run = TRUE)
    expect_identical(nrow(empty), 0L)
    expect_true("mode" %in% names(empty))
})

test_that("job gc/delete tolerate a string \"NA\" pid (Slurm jobs)", {
    skip_on_cran()
    g <- .mk_gc_root()
    d <- g$make("slurm-old", 60, status = "succeeded", pid = NA_integer_)
    # pywork_submit() writes pid = NA_integer_ for Slurm, which auto_unbox
    # serialises as the string "NA".
    js <- pywork:::.pywork_read_json(file.path(d, "job.json"))
    expect_identical(js$pid, "NA")
    sel <- pywork_job_gc(root = g$root, keep_last = 0, max_age_days = 30,
                         dry_run = TRUE)
    expect_identical(sel$id, "slurm-old")
    pywork_job_delete(d)
    expect_false(dir.exists(d))
})

test_that("deleting a Slurm job never kills a colliding local pid", {
    skip_on_cran()
    skip_on_os("windows")
    root <- tempfile("pywork-slurm-del-"); dir.create(root)
    d <- file.path(root, "slurm-del"); dir.create(file.path(d, "logs"),
                                                  recursive = TRUE)
    pywork:::.pywork_write_json(file.path(d, "job.json"),
        list(job_id = "slurm-del", status = "running", pid = NA_integer_,
             backend = list(name = "slurm", jobid = "424242")))
    # the compute node's child.pid happens to collide with this R process
    writeLines(as.character(Sys.getpid()), file.path(d, "logs", "child.pid"))
    # force = TRUE must not signal the local pid that shares the number
    expect_silent(pywork_job_delete(d, force = TRUE))
    expect_false(dir.exists(d))
    expect_true(Sys.getpid() > 0L)
})
