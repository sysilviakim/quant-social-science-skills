---
name: polite-webscraping
description: >-
  Polite, resumable, auditable web scraping. Use this whenever the user wants to
  scrape, crawl, harvest, or pull data off a website — including softer phrasings
  like "get the data from this page", "parse the tables on this site", "pull the
  numbers off their archive", or simply pasting a URL and asking what's in it.
  Covers robots.txt compliance and crawl-delay, pre-flight URL checks, structure
  reconnaissance before any bulk fetch, a pilot-then-confirm gate, the
  fetch-once/parse-locally split, checkpointed resumable runs, failure logging,
  and provenance stamping. Use it even for a single page — the robots.txt check
  and raw archiving matter at any scale. Bundles a reusable R module so the
  fetch layer is copied, not rewritten.
---

# Polite web scraping

Scraping goes wrong in two directions. It can be rude to the server — hammering
an endpoint, ignoring the site's stated wishes, showing up anonymously. And it
can be untrustworthy as research — data whose origin, date, and completeness
nobody can reconstruct six months later.

This skill is a procedure that fixes both. The through-line: **every request is
deliberate, every failure is visible, and every output can be traced back to a
specific byte sequence fetched at a specific time.**

## The one structural decision

**Fetching and parsing are separate scripts. The parser reads only local
files.**

If you take nothing else from this skill, take this. Parsing is where the
iteration happens — a selector is wrong, a column is misaligned, an edge case
appears in cycle 7. If parsing and fetching live in the same script, each of
those iterations costs another round of requests to someone else's server, and
the data can shift underneath you mid-debug. Split them and the parser can run a
hundred times at zero cost to the host, against a byte-identical input.

Save the response body verbatim. Not the parsed result, not a cleaned version —
the raw bytes, so a future reader can re-derive everything you derived.

## Procedure

### 1. robots.txt, before anything else

Fetch `https://<host>/robots.txt`. Parse the group for your user-agent, falling
back to `User-agent: *`. Report to the user:

- the **Crawl-delay**, and
- the **disallowed paths** (count, and the list if it's short)

Then **assert in code** that the target path is not disallowed, and abort if it
is. An assertion rather than a glance, because the check has to survive the
site changing its mind between runs.

Read the rules carefully rather than pattern-matching on scary-looking prefixes.
Many sites disallow only the query-string form of a path (`/data/foo/?*`), which
leaves the plain page fetchable. Say which specific rule you checked against.

Archive the robots.txt alongside the data. It's part of the provenance: it
records what permission looked like on the day you scraped.

Re-fetch robots.txt on every run, even a resumed one. Permission is a live fact,
not a cached one. If the Crawl-delay has changed since the constant in your
code, warn loudly rather than silently using the stale value.

robots.txt is not the only constraint. If the site has Terms of Service that
speak to automated access, or an official API or bulk download, say so — an API
is almost always the better answer, and the user may not know it exists.

### 2. Pre-flight every seed URL

Before planning anything around a URL, check that it resolves. A single request
per seed URL, reporting the status code.

This catches the most common and most embarrassing failure: a URL that 404s
because of a typo, a moved page, or a missing hyphen. Finding that out in the
first thirty seconds is free. Finding it out after you've written a plan around
the page's imagined structure is not.

### 3. Reconnaissance before enumeration

Do not assume the site's shape from how the user described it. Look at the
actual document and report what's really there.

The specific trap: **things that look like navigation often aren't.** A year
"dropdown", a tabbed interface, an accordion, a "load more" control — these are
frequently client-side widgets over content that is *already fully present in
one static document*. Enumerating them as separate URLs produces a queue of
pages that don't exist.

So before building a fetch queue, count what you're actually dealing with:
how many documents, at what URLs, with what content in each. Then report the
real enumeration and its count, and get confirmation before a bulk run. If the
answer turns out to be "it's one page", say so plainly — that's a finding, not a
failure, and it saves the user a scrape they didn't need.

### 4. Pilot, then stop

Fetch `min(3, N)` documents. Parse them. Report:

- **success rate** — how many parsed, out of how many attempted
- **one fully parsed example** — actual extracted values, not a description
- **every failure**, with its URL and error

Then stop and wait for confirmation before scaling to the full run.

When N is 1, the pilot *is* the entire fetch. Don't pretend otherwise or
manufacture a second phase: fetch it, parse it, report, and stop before the
tidying and analysis stages. The gate still has value — it's the user's chance
to catch a wrong page or a misread structure before work is built on top of it.

### 5. Fetch politely

- **Wait out the crawl-delay between requests.** Track the time of the last
  request and sleep the remainder, rather than sleeping a fixed amount — that
  way local processing time counts toward the delay instead of being added to
  it.
- **One request at a time.** No concurrency. If the site publishes a
  Crawl-delay, parallel requests violate it by definition.
- **Identify yourself.** A User-Agent naming the tool, its version, and a
  contact address. The contact is the part that matters: it's what lets an
  administrator email you instead of blocking you.
- **Retry only transient failures** (429, 5xx, timeouts), with backoff of at
  least the crawl-delay. A 404 is not transient; retrying it is just noise.

### 6. Never skip a failure silently

Every failed request gets logged with a timestamp, the URL, and the error, to a
file that survives the run. The function returns a null/empty result and the
caller records the failure in the checkpoint too.

A run that quietly drops 3 of 50 URLs looks exactly like a run that fetched all
50. That gap becomes a silent hole in the analysis. Make the failure loud: log
it, count it in the summary, and exit non-zero so a scheduled run is noticed.

### 7. Checkpoint for resumability

Keep a checkpoint file recording, for each URL: local filename, HTTP status,
byte count, SHA-256, fetch timestamp, scrape date, and script version. Before
fetching, consult it and skip URLs already recorded as successful.

Two rules that are easy to miss and both matter:

- **A checkpoint row is only trusted if the file it names still exists.** If
  someone deleted the download, the URL is not done, whatever the checkpoint
  says.
- **Failures are checkpointed too**, marked as failures, so a resumed run
  retries them rather than treating them as complete.

Verify resumability by actually re-running: the second run should log skips and
issue zero requests for content already held.

### 8. Stamp provenance on everything

Every output — raw file, tidy dataset, figure caption — carries:

- the **source URL**
- the **scrape date**
- the **script version** (a constant you bump when parsing logic changes)
- the **SHA-256** of the raw input it derives from

Data changing underneath a script is the single most common reason a
replication stops reproducing. The checksum is what turns "the numbers moved"
from a mystery into a one-line diagnosis.

### 9. Re-scraping and staleness

On a re-run of a URL already held, send a conditional request
(`If-Modified-Since` or `If-None-Match` from the stored timestamp/ETag). A 304
means your copy is current and costs the host almost nothing.

When content has genuinely changed, keep both copies — date-stamp the filename
rather than overwriting. The old bytes are what let you explain why last
quarter's figure differed.

## Bundled code

`scripts/polite_fetch.R` is a working R module implementing sections 1 and 5–8:
crawl-delay-aware fetching, robots.txt parsing and assertion, failure logging,
and the checkpoint layer. Source it and supply a URL queue; don't rewrite it.

Read it before adapting — it is short, and the comments explain the non-obvious
choices (why request time is tracked rather than slept blindly, why checkpoint
rows are validated against the filesystem).

`scripts/test_polite_fetch.R` checks it offline against an inline robots.txt
fixture. Run it after any edit:

```
Rscript scripts/test_polite_fetch.R
```

Worth the thirty seconds. It already caught a case where `?` was treated as a
regex quantifier, so a rule meant to block only query-string URLs was blocking
the plain page as well — the kind of bug that silently narrows a scrape and
looks like the site said no.

The same structure ports directly to Python: `requests.Session` with a
`User-Agent` header, `urllib.robotparser` for section 1, a CSV checkpoint, and
`time.monotonic()` for the delay. The procedure is what matters; the language
is not.

## Layout and code style

Default project layout, which keeps raw and derived data unambiguously
separate:

```
data/raw/     verbatim responses, robots.txt, _checkpoint.csv,
              _fetch_errors.log, _manifest.csv
data/tidy/    parsed and harmonized datasets
R/ or src/    01_fetch → 02_parse → 03_tidy → 04_figure
fig/  tab/    outputs
```

Numbered scripts make the dependency order legible and enforce the
fetch/parse split at the filesystem level.

If the project or user has code conventions — a rules file, a house style, a
`utilities.R` — those govern how this code is written. This skill specifies the
*procedure*; it does not override the user's style standards. Check for them
before writing.

## Reporting back

When you report a scrape, lead with the facts the user needs to judge whether
to trust it:

1. **robots.txt findings** — crawl-delay, disallowed paths, and the explicit
   statement that the target path is or isn't among them
2. **What was actually fetched** — how many URLs, how many succeeded, where the
   raw files live
3. **Parse success rate**, with one real parsed example
4. **Every failure**, by URL — never a silent omission
5. **Anything that contradicted the request** — a 404'd URL, a dropdown that
   wasn't, a page count different from what was expected

Point 5 is the one most often skipped and most often important. If the user's
description of the site turned out to be wrong, that is a finding they need,
not an awkwardness to smooth over.
