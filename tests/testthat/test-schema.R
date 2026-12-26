test_that("schema constructors produce typed objects", {
    s <- pywork_schema(input_layer = "counts", feature_id = "symbol",
                       matrix = "cells_x_features", id_column = "cell_id",
                       spatial = NULL,
                       outputs = list(latent = list(kind = "reduced_dim",
                                                    id_file = "latent.ids")))
    expect_s3_class(s, "pywork_schema")
    expect_identical(s$input_layer, "counts")
    expect_identical(s$matrix, "cells_x_features")

    sp <- pywork_spatial(unit = "um", coord_system = "tissue",
                         spot_id_column = "spot_id")
    expect_s3_class(sp, "pywork_spatial")
    expect_identical(sp$unit, "um")

    expect_error(pywork_spatial(unit = "furlong"), "arg")
})

test_that("validate_manifest accepts a well-formed job", {
    jobdir <- tempfile("pywork-good"); dir.create(jobdir, recursive = TRUE)
    dir.create(file.path(jobdir, "inputs"), showWarnings = FALSE)
    dir.create(file.path(jobdir, "artifacts"), showWarnings = FALSE)
    writeLines(c("c1", "c2", "c3"), file.path(jobdir, "inputs", "cell_ids.txt"))
    writeLines(c("c1", "c2", "c3"), file.path(jobdir, "artifacts", "latent.ids"))
    writeLines("v1,v2\nc1,0.1\nc2,0.2\nc3,0.3", file.path(jobdir, "artifacts", "latent.csv"))

    manifest <- list(
        job_id = "t1", adapter = "mock", python = "3.12",
        outputs = list(list(name = "latent",
                            path = "artifacts/latent.csv",
                            kind = "reduced_dim",
                            id_file = "latent.ids",
                            subset_ok = FALSE))
    )
    jsonlite::write_json(manifest, file.path(jobdir, "manifest.json"),
                         auto_unbox = TRUE)

    schema <- pywork_schema(outputs = list(latent = list(kind = "reduced_dim",
                                                         id_file = "latent.ids")))
    expect_true(pywork_validate_manifest(
        jsonlite::read_json(file.path(jobdir, "manifest.json"),
                            simplifyVector = TRUE),
        jobdir, schema = schema))
})
