# test_polite_fetch.R -- self-contained checks for polite_fetch.R.
#
# No network access; uses an inline robots.txt fixture and a temp directory.
# Run after any edit to polite_fetch.R:
#
#   Rscript scripts/test_polite_fetch.R
#
# These are cheap and they earn their keep: the `?`-escaping case below is a
# real bug this file caught, where a rule meant to block only query-string
# URLs was blocking the plain page too.

local({
  args <- commandArgs(trailingOnly = FALSE)
  file_arg <- sub("^--file=", "", args[grep("^--file=", args)])
  here_dir <- if (length(file_arg)) {
    dirname(normalizePath(file_arg[1]))
  } else {
    getwd()
  }
  source(file.path(here_dir, "polite_fetch.R"))
})

ROBOTS_FIXTURE <- "
# comment line, ignored
User-agent: friendlybot
Crawl-delay: 2
Allow: /
Disallow: /private/

User-agent: *
Crawl-delay: 10
Disallow: /data/receipts/?*
Disallow: /search/?*
Disallow: /admin/
Sitemap: https://example.org/sitemap.xml
"

tmp <- file.path(tempdir(), "polite-fetch-tests")
unlink(tmp, recursive = TRUE)

scraper_init(
  raw_dir = tmp, contact = "test@example.org",
  tool_name = "polite-fetch-tests", script_version = "0.0.1",
  crawl_delay = 0
)

# --- robots parsing: the right group, and only that group ------------------

robots <- parse_robots(ROBOTS_FIXTURE, agent = "*")
stopifnot(
  "crawl-delay read from the * group" = robots$crawl_delay == 10,
  "three disallow rules" = length(robots$disallow) == 3,
  "other agents' rules not merged in" = !("/private/" %in% robots$disallow),
  "sitemap not mistaken for a rule" = !any(grepl("sitemap", robots$disallow))
)

other <- parse_robots(ROBOTS_FIXTURE, agent = "friendlybot")
stopifnot(
  "named group is read independently" = other$crawl_delay == 2,
  "named group keeps its own rules" = identical(other$disallow, "/private/")
)
cat("parse_robots            OK\n")

# --- pattern matching ------------------------------------------------------

stopifnot(
  "?* matches a query string" =
    robots_pattern_matches("/data/receipts/?*", "/data/receipts/?page=2"),
  "?* does NOT match the plain page" =
    !robots_pattern_matches("/data/receipts/?*", "/data/receipts/"),
  "* spans path segments" =
    robots_pattern_matches("/foo/*", "/foo/bar/baz"),
  "$ anchors the end" =
    robots_pattern_matches("/exact$", "/exact"),
  "$ rejects a longer path" =
    !robots_pattern_matches("/exact$", "/exact/more"),
  "prefix rules match descendants" =
    robots_pattern_matches("/admin/", "/admin/users"),
  "unrelated paths do not match" =
    !robots_pattern_matches("/admin/", "/public/admin")
)
cat("robots_pattern_matches  OK\n")

# --- assertion -------------------------------------------------------------

stopifnot("permitted path passes" =
  isTRUE(assert_allowed("https://example.org/data/receipts/", robots)))

aborted <- tryCatch(
  {
    assert_allowed("https://example.org/search/?q=x", robots)
    FALSE
  },
  error = function(e) TRUE
)
stopifnot("disallowed path aborts" = aborted)

no_robots <- tryCatch(
  {
    assert_allowed("https://example.org/", NULL)
    FALSE
  },
  error = function(e) TRUE
)
stopifnot("missing robots.txt aborts" = no_robots)
cat("assert_allowed          OK\n")

# --- checkpoint ------------------------------------------------------------

stopifnot("empty checkpoint still has its columns" =
  identical(names(read_checkpoint()), CHECKPOINT_COLS))

page <- file.path(tmp, "page_2026-01-01.html")
writeLines("<html><body>hi</body></html>", page)
append_checkpoint(list(
  url = "https://example.org/page", local_file = "page_2026-01-01.html",
  http_status = "200", bytes = file.size(page), sha256 = sha256_file(page),
  etag = NA, last_modified = NA,
  fetched_at = format(Sys.time(), TIMESTAMP_FORMAT),
  scrape_date = "2026-01-01", script_version = "0.0.1"
))
stopifnot(
  "a saved URL is recognised as complete" =
    !is.null(completed_row("https://example.org/page")),
  "an unseen URL is not complete" =
    is.null(completed_row("https://example.org/other"))
)

unlink(page)
stopifnot("a deleted file invalidates its checkpoint row" =
  is.null(completed_row("https://example.org/page")))
cat("checkpoint              OK\n")

# --- failure logging -------------------------------------------------------

log_failure("https://example.org/missing", "HTTP 404 Not Found.")
logged <- readLines(file.path(tmp, "_fetch_errors.log"), warn = FALSE)
stopifnot(
  "failure line written" = length(logged) == 1,
  "URL recorded" = grepl("example.org/missing", logged),
  "error recorded" = grepl("404", logged)
)
cat("log_failure             OK\n")

write_manifest()
stopifnot("manifest written" = file.exists(file.path(tmp, "_manifest.csv")))
cat("write_manifest          OK\n")

unlink(tmp, recursive = TRUE)
cat("\nAll checks passed.\n")
