# Mock-adapter negative tests: the contract must REJECT bad outputs, not
# just accept good ones. Each case builds a minimal fake jobdir + manifest.

.mock_jobdir <- function(ids_in = c("c1", "c2", "c3"),
                         ids_out = ids_in,
                         manifest_extra = list(),
                         drop_ids = FALSE,
                         subset_ok = FALSE,
                         spatial_manifest = NULL,
                         artifact_exists = TRUE) {
    jobdir <- tempfile("pywork-mock"); dir.create(jobdir, recursive = TRUE)
    dir.create(file.path(jobdir, "inputs"), showWarnings = FALSE)
    dir.create(file.path(jobdir, "artifacts"), showWarnings = FALSE)
    writeLines(ids_in, file.path(jobdir, "inputs", "cell_ids.txt"))
    if (!drop_ids) {
        writeLines(ids_out, file.path(jobdir, "artifacts", "latent.ids"))
    }
    if (artifact_exists) {
        writeLines("v\nc1,1\nc2,2\nc3,3", file.path(jobdir, "artifacts", "latent.csv"))
    }
    manifest <- c(list(
        job_id = "mock", adapter = "mock", python = "3.12",
        outputs = list(list(name = "latent",
                            path = "artifacts/latent.csv",
                            id_file = if (drop_ids) NULL else "latent.ids",
                            subset_ok = subset_ok))),
        manifest_extra)
    if (!is.null(spatial_manifest)) manifest$spatial <- spatial_manifest
    jsonlite::write_json(manifest, file.path(jobdir, "manifest.json"),
                         auto_unbox = TRUE)
    list(jobdir = jobdir,
         manifest = jsonlite::read_json(file.path(jobdir, "manifest.json"),
                                        simplifyVector = TRUE))
}

.base_schema <- function(spatial = NULL) {
    pywork_schema(outputs = list(latent = list(id_file = "latent.ids")),
                  spatial = spatial)
}

test_that("duplicate output IDs are rejected", {
    m <- .mock_jobdir(ids_out = c("c1", "c1", "c3"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "duplicate IDs")
})

test_that("unknown output IDs are rejected", {
    m <- .mock_jobdir(ids_out = c("c1", "c2", "cX"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "not in input")
})

test_that("missing input IDs are rejected unless subset_ok", {
    m <- .mock_jobdir(ids_out = c("c1", "c2"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "missing")
    # same manifest but subset declared -> passes
    m2 <- .mock_jobdir(ids_out = c("c1", "c2"), subset_ok = TRUE)
    expect_true(pywork_validate_manifest(m2$manifest, m2$jobdir,
                                         schema = .base_schema()))
})

test_that("missing .ids file is rejected", {
    m <- .mock_jobdir(drop_ids = TRUE)
    # manifest says id_file NULL but schema requires latent.ids -> schema check
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "not produced|id_file|missing|required")
})

test_that("spatial unit mismatch is rejected", {
    sp <- pywork_spatial(unit = "um", coord_system = "tissue")
    m <- .mock_jobdir(spatial_manifest = list(unit = "px",
                                              coord_system = "tissue"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema(sp)),
                 "unit mismatch")
})

test_that("spatial coord_system mismatch is rejected", {
    sp <- pywork_spatial(unit = "um", coord_system = "tissue")
    m <- .mock_jobdir(spatial_manifest = list(unit = "um",
                                              coord_system = "pixel"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema(sp)),
                 "coord_system mismatch")
})

test_that("schema-required output absent from manifest is rejected", {
    schema <- pywork_schema(outputs = list(
        latent = list(id_file = "latent.ids"),
        graph  = list(id_file = NULL)))
    m <- .mock_jobdir()  # manifest only has latent
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = schema),
                 "not produced")
})

test_that("missing artifact file is rejected", {
    m <- .mock_jobdir(artifact_exists = FALSE)
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "artifact missing")
})

test_that("manifest spatial block is rejected when schema has none", {
    m <- .mock_jobdir(spatial_manifest = list(unit = "um",
                                              coord_system = "tissue"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "spatial")
})

test_that("id_file declared but input IDs unavailable is rejected", {
    m <- .mock_jobdir()
    unlink(file.path(m$jobdir, "inputs", "cell_ids.txt"))
    expect_error(pywork_validate_manifest(m$manifest, m$jobdir,
                                          schema = .base_schema()),
                 "no input IDs")
})

test_that("schema min_rows and n_cols are enforced when dims reported", {
    jd <- tempfile("pywork-dims"); dir.create(file.path(jd, "artifacts"),
                                              recursive = TRUE)
    dir.create(file.path(jd, "inputs"))
    writeLines(c("c1", "c2"), file.path(jd, "inputs", "cell_ids.txt"))
    writeLines(c("c1", "c2"), file.path(jd, "artifacts", "o.ids"))
    writeLines("x", file.path(jd, "artifacts", "o.csv"))
    manifest <- list(job_id = "d", adapter = "m", python = "3",
                     outputs = list(list(
                         name = "o", path = "artifacts/o.csv",
                         id_file = "o.ids",
                         dims = list(n_rows = 2, n_cols = 3))))
    ok <- pywork_schema(outputs = list(o = list(
        id_file = "o.ids", min_rows = 2, n_cols = 3)))
    expect_true(pywork_validate_manifest(manifest, jd, schema = ok))
    bad_rows <- pywork_schema(outputs = list(o = list(
        id_file = "o.ids", min_rows = 5)))
    expect_error(pywork_validate_manifest(manifest, jd, schema = bad_rows),
                 "at least 5")
    bad_cols <- pywork_schema(outputs = list(o = list(
        id_file = "o.ids", n_cols = 4)))
    expect_error(pywork_validate_manifest(manifest, jd, schema = bad_cols),
                 "columns")
})
