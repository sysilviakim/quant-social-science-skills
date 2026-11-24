# polite_fetch.R -- reusable fetch layer for polite, resumable scraping.
#
# Source this, call scraper_init() once, then drive it with fetch_if_needed().
# It implements the crawl-delay, the User-Agent identification, robots.txt
# parsing and assertion, failure logging, the checkpoint, and conditional
# re-requests. The parsing of whatever you fetch is your business; this file
# deliberately knows nothing about it.
#
# Minimal usage:
#
#   source("scripts/polite_fetch.R")
#   scraper_init(
#     raw_dir        = here::here("data", "raw"),
#     contact        = "you@example.org",
#     tool_name      = "my-project-scraper",
#     script_version = "1.0.0"
#   )
#
#   robots <- fetch_robots("https://example.org")
#   assert_allowed(target_url, robots)
#   fetch_if_needed(target_url, "target_2026-01-01.html")

suppressPackageStartupMessages({
  library(httr2)
  library(dplyr)
  library(tibble)
  library(readr)
  library(stringr)
  library(cli)
  library(openssl)
})

# State lives in its own environment rather than the global one, so sourcing
# this file twice cannot resurrect a stale request timestamp.
.scraper <- new.env(parent = emptyenv())

CHECKPOINT_COLS <- c(
  "url", "local_file", "http_status", "bytes", "sha256", "etag",
  "last_modified", "fetched_at", "scrape_date", "script_version"
)

TIMESTAMP_FORMAT <- "%Y-%m-%dT%H:%M:%S%z"

#' Configure the scraper
#'
#' @param raw_dir Directory for verbatim responses and bookkeeping files.
#' @param contact Contact address advertised in the User-Agent. This is the
#'   part that lets an administrator email you rather than block you.
#' @param tool_name Short identifier for the client.
#' @param script_version Version stamped onto every checkpoint row.
#' @param crawl_delay Seconds between requests. Overwritten by
#'   [fetch_robots()] when the site declares its own.
#' @return `NULL`, invisibly.
scraper_init <- function(raw_dir,
                         contact,
                         tool_name = "polite-scraper",
                         script_version = "0.1.0",
                         crawl_delay = 10) {
  dir.create(raw_dir, recursive = TRUE, showWarnings = FALSE)

  .scraper$raw_dir <- raw_dir
  .scraper$checkpoint_file <- file.path(raw_dir, "_checkpoint.csv")
  .scraper$error_log <- file.path(raw_dir, "_fetch_errors.log")
  .scraper$manifest_file <- file.path(raw_dir, "_manifest.csv")
  .scraper$crawl_delay <- crawl_delay
  .scraper$script_version <- script_version
  .scraper$scrape_date <- Sys.Date()
  .scraper$last_request_time <- NULL
  .scraper$user_agent <- sprintf(
    "%s/%s (+contact: %s)", tool_name, script_version, contact
  )

  # Bound to a local first: cli reads a leading dot inside {} as a style name.
  user_agent <- .scraper$user_agent
  cli_alert_info("User-Agent: {user_agent}")
  invisible(NULL)
}

.require_init <- function() {
  if (is.null(.scraper$raw_dir)) {
    cli_abort("Call scraper_init() before fetching.")
  }
}

# ---------------------------------------------------------------------------
# Failure logging
# ---------------------------------------------------------------------------

#' Append a failed request to the error log
#'
#' A dropped request must never look like a request that was never made. The
#' log is what turns "50 URLs, 47 files" from a mystery into a lookup.
#'
#' @param url The URL that failed.
#' @param error A condition object or an error string.
#' @return The logged line, invisibly.
log_failure <- function(url, error) {
  detail <- if (inherits(error, "condition")) {
    conditionMessage(error)
  } else {
    as.character(error)
  }
  line <- sprintf(
    "%s\t%s\t%s",
    format(Sys.time(), TIMESTAMP_FORMAT),
    url,
    gsub("[\r\n\t]+", " ", detail)
  )
  cat(line, "\n", file = .scraper$error_log, sep = "", append = TRUE)
  cli_alert_warning("Logged failure to {.file {basename(.scraper$error_log)}}")
  invisible(line)
}

# ---------------------------------------------------------------------------
# Rate limiting
# ---------------------------------------------------------------------------

#' Block until the crawl-delay has elapsed since the last request
#'
#' Sleeps the *remainder* of the delay rather than the whole thing, so time
#' spent parsing or writing counts toward it instead of being added to it.
#'
#' @return `NULL`, invisibly.
wait_for_crawl_delay <- function() {
  last <- .scraper$last_request_time
  if (!is.null(last)) {
    elapsed <- as.numeric(difftime(Sys.time(), last, units = "secs"))
    remaining <- .scraper$crawl_delay - elapsed
    if (remaining > 0) {
      cli_alert_info("Sleeping {sprintf('%.1f', remaining)}s for Crawl-delay")
      Sys.sleep(remaining)
    }
  }
  .scraper$last_request_time <- Sys.time()
  invisible(NULL)
}

# ---------------------------------------------------------------------------
# Fetching
# ---------------------------------------------------------------------------

#' Fetch a URL politely
#'
#' Waits out the crawl-delay, identifies the client, and retries only
#' transient failures. On final failure the URL and error are logged and
#' `NULL` is returned, so the caller can count the gap rather than miss it.
#'
#' @param url URL to fetch.
#' @param headers Named character vector of extra request headers.
#' @param max_tries Attempts before giving up.
#' @return A list with `status`, `body`, `headers`, `url`; `NULL` on failure.
polite_get <- function(url, headers = NULL, max_tries = 3) {
  .require_init()
  cli_alert("GET {.url {url}}")
  wait_for_crawl_delay()

  result <- tryCatch(
    {
      req <- request(url) |>
        req_user_agent(.scraper$user_agent) |>
        req_timeout(60) |>
        # 304 is a success for our purposes, not an error to throw on.
        req_error(is_error = function(resp) resp_status(resp) >= 400) |>
        req_retry(
          max_tries = max_tries,
          backoff = function(attempt) .scraper$crawl_delay * attempt
        )
      if (!is.null(headers)) {
        req <- req_headers(req, !!!as.list(headers))
      }
      resp <- req_perform(req)

      list(
        status = resp_status(resp),
        body = if (resp_status(resp) == 304) "" else resp_body_string(resp),
        headers = resp_headers(resp),
        url = resp_url(resp)
      )
    },
    error = function(e) {
      log_failure(url, e)
      NULL
    }
  )

  if (!is.null(result)) {
    cli_alert_success("HTTP {result$status}")
  }
  result
}

#' Check that seed URLs resolve, before planning anything around them
#'
#' Cheap insurance against the most embarrassing failure mode: a URL that
#' 404s because of a typo or a moved page, discovered only after a plan has
#' been built on top of its imagined contents.
#'
#' @param urls Character vector of URLs.
#' @return A tibble of `url`, `status`, and `ok`.
preflight <- function(urls) {
  .require_init()
  cli_h2("Pre-flight ({length(urls)} URL{?s})")
  results <- lapply(urls, function(u) {
    resp <- polite_get(u)
    tibble(
      url = u,
      status = if (is.null(resp)) NA_integer_ else resp$status,
      ok = !is.null(resp) && resp$status < 400
    )
  })
  out <- bind_rows(results)
  if (any(!out$ok)) {
    cli_alert_danger("{sum(!out$ok)} URL{?s} did not resolve:")
    cli_ul(out$url[!out$ok])
  } else {
    cli_alert_success("All {nrow(out)} URL{?s} resolve")
  }
  out
}

# ---------------------------------------------------------------------------
# Checkpointing
# ---------------------------------------------------------------------------

#' Read the fetch checkpoint
#'
#' @return A tibble with `CHECKPOINT_COLS`; zero rows when none exists yet, so
#'   callers can bind and filter without a `NULL` guard.
read_checkpoint <- function() {
  .require_init()
  if (!file.exists(.scraper$checkpoint_file)) {
    empty <- rep(list(character(0)), length(CHECKPOINT_COLS))
    return(as_tibble(setNames(empty, CHECKPOINT_COLS)))
  }
  read_csv(
    .scraper$checkpoint_file,
    col_types = cols(.default = col_character())
  )
}

#' Append one row to the fetch checkpoint
#'
#' @param row Named list of `CHECKPOINT_COLS` values.
#' @return The updated checkpoint, invisibly.
append_checkpoint <- function(row) {
  updated <- bind_rows(read_checkpoint(), as_tibble(lapply(row, as.character)))
  write_csv(updated, .scraper$checkpoint_file)
  invisible(updated)
}

#' The most recent successful checkpoint row for a URL, if any
#'
#' A row is trusted only when the file it names still exists: if the download
#' was deleted, the URL is not done, whatever the checkpoint claims.
#'
#' @param url URL to look up.
#' @return A one-row tibble, or `NULL`.
completed_row <- function(url) {
  checkpoint <- read_checkpoint()
  if (nrow(checkpoint) == 0) {
    return(NULL)
  }
  hits <- checkpoint |>
    filter(.data$url == !!url, .data$http_status %in% c("200", "304")) |>
    arrange(desc(.data$fetched_at))
  if (nrow(hits) == 0) {
    return(NULL)
  }
  hit <- slice_head(hits, n = 1)
  if (!file.exists(file.path(.scraper$raw_dir, basename(hit$local_file)))) {
    return(NULL)
  }
  hit
}

#' SHA-256 of a file, as a lowercase hex string
#'
#' @param path Path to an existing file.
#' @return Length-one character vector.
sha256_file <- function(path) {
  as.character(openssl::sha256(readBin(path, "raw", file.size(path))))
}

.checkpoint_row <- function(url, dest_name, status, path = NULL, resp = NULL) {
  list(
    url = url,
    local_file = dest_name,
    http_status = status,
    bytes = if (is.null(path)) NA else file.size(path),
    sha256 = if (is.null(path)) NA else sha256_file(path),
    etag = if (is.null(resp)) NA else resp$headers[["etag"]] %||% NA,
    last_modified = if (is.null(resp)) {
      NA
    } else {
      resp$headers[["last-modified"]] %||% NA
    },
    fetched_at = format(Sys.time(), TIMESTAMP_FORMAT),
    scrape_date = as.character(.scraper$scrape_date),
    script_version = .scraper$script_version
  )
}

#' Fetch a URL unless the checkpoint says it is already held
#'
#' This is what makes a run resumable: an interrupted run re-reads the
#' checkpoint and issues no request for content already saved.
#'
#' With `revalidate = TRUE` a conditional request is sent instead of a skip.
#' A 304 confirms the local copy at almost no cost to the host; a 200 means
#' the page changed, and the new bytes land under `dest_name` — so pass a
#' date-stamped name and the old copy survives as evidence of what changed.
#'
#' @param url URL to fetch.
#' @param dest_name File name to write under the raw directory.
#' @param revalidate Send a conditional request for content already held.
#' @return A list with `fetched`, `path`, `status`; `NULL` on failure.
fetch_if_needed <- function(url, dest_name, revalidate = FALSE) {
  .require_init()
  destination <- file.path(.scraper$raw_dir, dest_name)
  held <- completed_row(url)

  if (!is.null(held) && !revalidate) {
    cli_alert_info("Skipping (checkpointed) {.url {url}}")
    return(list(
      fetched = FALSE,
      path = file.path(.scraper$raw_dir, basename(held$local_file)),
      status = 200L
    ))
  }

  headers <- NULL
  if (!is.null(held) && revalidate) {
    headers <- c(
      if (!is.na(held$etag)) c("If-None-Match" = held$etag),
      if (!is.na(held$last_modified)) {
        c("If-Modified-Since" = held$last_modified)
      }
    )
  }

  response <- polite_get(url, headers = headers)

  if (is.null(response)) {
    append_checkpoint(.checkpoint_row(url, dest_name, "FAILED"))
    return(NULL)
  }

  if (response$status == 304) {
    cli_alert_success("Not modified; local copy is current")
    existing <- file.path(.scraper$raw_dir, basename(held$local_file))
    append_checkpoint(
      .checkpoint_row(url, basename(held$local_file), "304", existing, response)
    )
    return(list(fetched = FALSE, path = existing, status = 304L))
  }

  writeBin(charToRaw(response$body), destination)
  append_checkpoint(
    .checkpoint_row(url, dest_name, response$status, destination, response)
  )
  cli_alert_success("Saved to {.file {dest_name}} ({file.size(destination)} B)")
  list(fetched = TRUE, path = destination, status = response$status)
}

#' Copy the checkpoint to a manifest file
#'
#' @return The manifest path, invisibly.
write_manifest <- function() {
  .require_init()
  write_csv(read_checkpoint(), .scraper$manifest_file)
  invisible(.scraper$manifest_file)
}

# ---------------------------------------------------------------------------
# robots.txt
# ---------------------------------------------------------------------------

#' Parse the directives that apply to one user-agent group
#'
#' @param txt Contents of a robots.txt file.
#' @param agent User-agent token whose group should be read.
#' @return A list with `agent`, `crawl_delay`, `disallow`, `allow`.
parse_robots <- function(txt, agent = "*") {
  lines <- str_trim(str_split(txt, "\r?\n")[[1]])
  lines <- lines[nzchar(lines) & !str_starts(lines, "#")]

  keys <- str_to_lower(str_trim(str_extract(lines, "^[^:]+")))
  values <- str_trim(str_replace(lines, "^[^:]+:\\s*", ""))

  in_group <- FALSE
  disallow <- character(0)
  allow <- character(0)
  crawl_delay <- NA_real_

  for (i in seq_along(lines)) {
    if (identical(keys[i], "user-agent")) {
      in_group <- identical(values[i], agent)
      next
    }
    if (!in_group || !nzchar(values[i])) {
      next
    }
    if (identical(keys[i], "disallow")) {
      disallow <- c(disallow, values[i])
    } else if (identical(keys[i], "allow")) {
      allow <- c(allow, values[i])
    } else if (identical(keys[i], "crawl-delay")) {
      crawl_delay <- suppressWarnings(as.numeric(values[i]))
    }
  }

  list(
    agent = agent, crawl_delay = crawl_delay,
    disallow = disallow, allow = allow
  )
}

#' Fetch, archive, and apply a site's robots.txt
#'
#' Adopts the declared Crawl-delay for the rest of the session, and archives
#' the file next to the data: it records what permission looked like on the
#' day of the scrape. Re-fetch this on every run, including resumed ones —
#' permission is a live fact, not a cached one.
#'
#' @param base_url Site root, e.g. "https://example.org".
#' @param agent User-agent group to read.
#' @return The parsed robots list, or `NULL` if robots.txt was unreachable.
fetch_robots <- function(base_url, agent = "*") {
  .require_init()
  cli_h2("robots.txt")
  response <- polite_get(paste0(str_remove(base_url, "/$"), "/robots.txt"))
  if (is.null(response)) {
    cli_alert_danger("robots.txt unreachable; do not scrape without it")
    return(NULL)
  }

  archive <- file.path(.scraper$raw_dir, "robots.txt")
  writeBin(charToRaw(response$body), archive)
  cli_alert_success("Archived to {.file robots.txt}")

  robots <- parse_robots(response$body, agent = agent)
  cli_alert_info("Group: User-agent: {agent}")
  cli_alert_info("Crawl-delay: {robots$crawl_delay}")
  cli_alert_info("Disallowed paths: {length(robots$disallow)}")

  if (!is.na(robots$crawl_delay)) {
    previous_delay <- .scraper$crawl_delay
    if (robots$crawl_delay != previous_delay) {
      cli_alert_warning(
        "Adopting declared Crawl-delay {robots$crawl_delay}s \\
         (was {previous_delay}s)"
      )
    }
    .scraper$crawl_delay <- robots$crawl_delay
  }
  robots
}

#' Does a robots.txt path pattern match this path?
#'
#' Handles the `*` wildcard and the `$` end-anchor. Note that a rule ending
#' in `?*` only bites on query-string URLs, which is why plain pages under an
#' apparently disallowed prefix are often fetchable.
#'
#' @param pattern A robots.txt path pattern.
#' @param path Path portion of the URL under test.
#' @return `TRUE` or `FALSE`.
robots_pattern_matches <- function(pattern, path) {
  # `?` must be escaped: robots.txt treats it as a literal, but an unescaped
  # `?` in the regex would make the preceding character optional, so a rule
  # like "/data/receipts/?*" would wrongly match "/data/receipts/" itself.
  # Only `*` and `$` carry meaning in robots.txt; everything else is literal.
  escaped <- str_replace_all(pattern, "([.+^$(){}\\[\\]|\\\\?])", "\\\\\\1")
  anchored_end <- str_ends(escaped, "\\$")
  escaped <- str_remove(escaped, "\\\\?\\$$")
  escaped <- str_replace_all(escaped, "\\*", ".*")
  str_detect(path, paste0("^", escaped, if (anchored_end) "$" else ""))
}

#' Abort unless robots.txt permits fetching a URL
#'
#' An assertion rather than a glance, so the check survives the site changing
#' its rules between runs.
#'
#' @param url URL to check.
#' @param robots Output of [fetch_robots()] or [parse_robots()].
#' @return `TRUE`, invisibly. Stops with an error if disallowed.
assert_allowed <- function(url, robots) {
  if (is.null(robots)) {
    cli_abort("No robots.txt available; refusing to scrape.")
  }
  path <- str_remove(url, "^https?://[^/]+")
  matched <- robots$disallow[vapply(
    robots$disallow, robots_pattern_matches, logical(1),
    path = path
  )]
  if (length(matched) > 0) {
    cli_abort(c(
      "robots.txt disallows this path.",
      "x" = "Path: {path}",
      "x" = "Group: User-agent: {robots$agent}",
      "i" = "Matching rule{?s}: {matched}"
    ))
  }
  cli_alert_success(
    "robots.txt permits {.path {path}} for User-agent: {robots$agent}"
  )
  invisible(TRUE)
}
