# Medicaid Claims Checker Architecture

How the two services fit together, what the engine's API offers, and how claims flow through the system.

## System Summary

The platform has two runtime services:

- **Web app** (Phoenix LiveView) on port `4000`  
  Handles the user interface, persistence, batch workflow, scheduling, and orchestration.
- **Rules engine** (Haskell) on port `8080`  
  Parses rules, evaluates claims, and returns deterministic rule results: recommendations for a business analyst (BA), who decides.

In normal operation, the web app sends rule text plus claim payloads to the rules engine over HTTP using JSON.

## Design Choices

- **Rule logic is pure; state lives in the web app.** The engine's parser and
  evaluator are pure functions of the rule text, the claim and today's date:
  no database, no files, no network. Side effects (HTTP, the clock, the ML
  call) stay at the engine's edges, in `app/` and `Claims.Pipeline`. The web
  app owns everything with state: the database, uploads, schedules, users and
  the pages. Each side can be tested on its own, and the same rules and claim
  always give the same result. The [engine README](../rules_engine/README.md#a-worked-example)
  traces one rule and one claim through it.
- **X12 files are read inside the web app.** Until May 2026 the app sent X12
  files to X12Translator, a separate portfolio project, which converted them
  and posted the JSON back through a webhook. Since then the web app reads X12 itself
  (`X12.ClaimSplitter`, `X12.Converter`, `X12.SegmentMapper`), so the claims
  checker runs on its own, like the other projects in the portfolio (see the
  root [README](../README.md#portfolio-context)). The engine never sees X12:
  it checks JSON only.
- **Separate services, not microservices** (decided 2026-11-29). The system is
  two services in different languages, each built and tested on its own and
  talking only over HTTP and JSON, plus Python code that trains the ML Models
  offline (decided 2026-12-07: Python only trains; the engine evaluates every
  claim, its ML part included, from scores the web app looks up). "Polyglot"
  describes it; "microservices" does not yet, because the services share one
  database (the web app owns every table, and Python training writes its
  `ml_*` tables there) and are started and
  released together by `scripts/start.sh`. The term would fit once each
  service is deployed on its own and owns its data, or reaches the database
  only through another service's API.

## Engine API and Modules

The engine's endpoints are listed in
[rules_engine/README.md](../rules_engine/README.md#api-endpoints), and its
modules in the same file's [Module Overview](../rules_engine/README.md#module-overview).
The web app calls only `/api/parse-rule`, `/api/batch-evaluate` and
`/api/check-redundancy`; `/api/evaluate`, the one claim path that calls the ML
scorer, is used only by direct API calls and tests.

## Engine Call Structure

Every request passes the rate limit, then the shared-secret check, before
`Routes` sends it to its handler. Boxes are modules; arrows are calls.

```mermaid
flowchart TD
    Main["Main<br/>startup, worker pool, TLS"] --> RL["Middleware.rateLimitMiddleware"]
    RL --> Auth["Middleware.authMiddleware"]
    Auth --> App["Routes.app"]

    App --> Health["/api/health<br/>handleHealth"]
    App --> Eval["/api/evaluate<br/>handleEvaluate"]
    App --> Batch["/api/batch-evaluate<br/>handleBatchEvaluate"]
    App --> Parse["/api/parse-rule<br/>handleParseRule"]
    App --> Redund["/api/check-redundancy<br/>handleCheckRedundancy"]

    Eval --> PE["Pipeline.processEvaluation"]
    PE --> Load["Parser.loadRules"]
    PE --> EC["Pipeline.evaluateClaim<br/>30 s limit per claim"]
    PE --> Sel["Pipeline.selectMlResult"]
    PE --> Comb["PolicyCombiner.buildCombinedEnvelope"]
    Sel --> Score["MLClient.scoreClaimWithMl<br/>or the stand-in score"]

    Batch --> Load
    Batch -->|"each claim, in parallel on the worker pool"| EC
    EC --> ESJ["Evaluator.evaluateSimpleJson"]
    ESJ --> ERS["Evaluator.evaluateRuleSimple<br/>each rule"]

    Parse --> PR["Parser.parseRules"]
    Redund --> PR
    Redund --> CR["RedundancyChecker.checkRedundancy"]
```

Which module uses which. Every arrow points down a layer, with no cycles:

```
Main → ListenConfig, Middleware, Routes
Routes → Pipeline, Parser, RedundancyChecker
Pipeline → Evaluator, Parser, MLClient, PolicyCombiner, Syntax
PolicyCombiner → MLClient, Syntax
Evaluator, Parser, RedundancyChecker → Syntax
Syntax, MLClient, ListenConfig, Middleware → nothing in the engine
```

## Primary Flows

### 1. Rule Evaluation

1. A client posts `rulesText` and one or more claim payloads to `/api/evaluate` or `/api/batch-evaluate`.
2. The engine parses the rules, evaluates predicates and actions, and computes the overall decision and risk.
3. The engine returns a structured JSON response for the UI and downstream handling.

### 2. Scheduled X12 Ingestion Pipeline

1. A Quantum scheduler triggers a `FetchRunner` job when a `fetch_schedules` entry is due.
2. `RemoteFetcher` downloads files from the configured `fetch_sources` URI using SFTP, HTTP(S) or a local directory. Zips are unpacked (refused if they would unpack to more than 100 MB).
3. `X12.FileClaims` reads each X12 file: `ClaimSplitter` splits it into transaction sets and claims, and `Converter` plus `SegmentMapper` translate each claim into semantic JSON. Manual uploads use the same module, so a file is read the same way however it arrives.
4. `Claims.ingest_batch/1` writes one `batches` row and one `edi_files` row per claim in a single transaction. A file or claim already submitted is refused and recorded in `batches.duplicates`; a fetched file that can't be read is recorded in `batches.rejected_files`. Manual uploads take the same path.
5. After a successful ingest, an Oban job (`Workers.BatchEvaluationWorker`) runs `Evaluator.evaluate_batch/1`.

### 3. Batch Evaluation with NPPES Pre-validation

1. `Evaluator` collects the text of every active rule (Default and BA Rules) and the translated `edi_files` for the batch.
2. Before rule evaluation, `Claims.validate_claim_providers/1` checks each claim's provider NPI against `nppes_providers`. Each provider check done here runs unless its Default Rule (`NPPESProviderLookup`, `ExcludedProvider`) is switched off on the Business Rules page.
3. An NPI that fails the check (not in the registry, deactivated, not yet issued, or dropped from the registry on the service date) generates an `NPPESProviderLookup` rejection finding. `Claims.check_excluded_providers/1` also checks the same NPIs against `leie_exclusions`; an NPI excluded on a service date generates an `ExcludedProvider` rejection finding. `Claims.check_possible_excluded_providers/1` checks them against the LEIE entries matched to an NPI by name only (`matched_npi`); a possible match generates a `PossibleExcludedProvider` review request (High risk, never a rejection). The claim is still sent to the engine.
4. Claims are chunked into groups of `200` and sent to the rules engine's `/api/batch-evaluate` endpoint sequentially with `Enum.reduce_while`.
5. These provider findings are merged into each result from the rules engine. A rejection forces `overallRisk` to `CriticalRisk`; a review request raises it to at least `HighRisk`.
6. Results are written back to `edi_files` with status `evaluated`. A claim the engine returned an error for instead of a report (such as a 30-second timeout) gets status `not_assessed` and the error message: its rules were not checked, so it is never shown or counted as clean. The batch status is updated to `completed` or `failed`.
7. Phoenix PubSub broadcasts `batch_completed` or `batch_failed` to the LiveView UI.

### 4. NPPES Data Refresh

1. `Nppes.RefreshWorker` starts on application boot after a 10-second initial delay.
2. On each tick, it reads `nppes_refresh_config` and checks whether `interval_seconds` have elapsed since `last_refresh_at`.
3. The default refresh interval is `604800` seconds, or 7 days.
4. If a refresh is due, `Importer.download_and_import/2` runs under `Task.Supervisor` asynchronously.
5. Progress and completion status are broadcast through PubSub and persisted to `nppes_refresh_config`.
6. Refresh can also be started manually or cancelled through the `RefreshWorker` public API.

### 5. LEIE Data Refresh

1. `Leie.RefreshWorker` works like the NPPES worker, starting 20 seconds after boot and reading `leie_refresh_config` (default interval 30 days; OIG replaces the list monthly at the same URL).
2. `Leie.Importer.download_and_import/2` downloads OIG's full `UPDATED.csv` (about 84,000 rows, 11 MB) and imports it in one transaction, so the table never holds half a file. There is no cancel or progress count; the import takes seconds.
3. Rows are keyed by a hash of all their fields (the file has no ID). Rows OIG no longer lists get `removed_on` and are kept, because a reinstated provider was still excluded on earlier service dates.
4. A file with fewer than 10,000 usable rows is refused, so a truncated or wrong download cannot mark the whole list removed.
5. Still in the same transaction, `Importer.match_names/0` gives each entry without an NPI a `matched_npi`: the NPI of the only NPPES individual with the same first and last name in the same state (an index on `nppes_providers` makes this take seconds). Matches are recomputed on every import. The November 2026 list gets 5,494.
6. `mix leie.import [path]` runs the same import by hand.

## Current Constraints

These are active design and implementation constraints, not future goals:

- DSL rules are the deterministic policy source of truth.
- Rules always run against the claim as JSON: X12 files are converted first. The app uses only `/api/batch-evaluate`, so the ML path (`/api/evaluate`) is never used by the app.
- `/api/batch-evaluate` reparses rules on every request; there is no rule cache.
- Batch evaluation uses a hardcoded chunk size of `200` claims per rules engine request, and a batch may hold at most 15,000 claims.
- The engine accepts 1,000 requests a minute per client IP by default (`ENGINE_RATE_LIMIT`). All of the web app's requests share one address; a rate-limited (429) chunk is sent again after the engine's `Retry-After` time, up to three times, before the batch fails.
- NPPES data is refreshed on an interval, so claims evaluated between refreshes use the most recently imported snapshot.
- Without a TLS certificate the engine listens on loopback only; serving it to another host requires HTTPS (see `rules_engine/README.md`, "Listening and TLS").

## Known Gaps Before Production

Open items not covered elsewhere, most of them found in the April 2026 code
reviews.
Items already planned are elsewhere: the logging and audit plan in
[CLAIM_REVIEW.md](CLAIM_REVIEW.md#logging-and-audit), and the [ML path's open issues](ML_PLAN.md#engine-issues-on-the-ml-path).

- **Most of the exclusion list can only be matched by name, and loosely.**
  The `ExcludedProvider` rule rejects a claim whose provider NPI was on the
  OIG exclusion list (LEIE) on the date of service. An excluded provider
  usually keeps an active NPI, so without it the NPPES check passes their
  claims: of the 8,844 NPIs on the November 2026 list, 7,891 are still
  active in NPPES. But only 11% of LEIE entries carry an NPI. For the rest,
  `PossibleExcludedProvider` flags for review a provider who is the only
  NPPES individual with an entry's name and state (5,494 entries). That is
  a guess: NPPES has no date of birth to rule out a namesake. Tested on
  entries that do have an NPI, such a match was right 97% of the time; for
  entries without one it will be lower, because most excluded people never
  had an NPI. An entry whose name matches several individuals (3,989), or
  none, is not checked. Exclusions lifted before the first import are
  unknown, because OIG's full file lists only current ones.
- **Anyone logged in can review claims.** The app has users and admins but
  no BA role, so every active user can open claim pages, reveal member
  details, record decisions and sign off referrals. Each of these is in the
  audit log, and a referral needs a second user, but production should limit
  them to BAs.
- **Claim data is not encrypted at rest.** `edi_files` holds claims with
  patient details in plain form, and `claim_reviews` notes may mention
  members; only fetch-source credentials are encrypted
  (with `CLOAK_KEY`). Production needs database or disk encryption.
- **No CI and no container setup.** Tests run locally through the scripts in
  `scripts/`; nothing runs them on each push, and there is no Dockerfile for
  setting up the services elsewhere.
- **The rule language has no string escapes.** A string cannot contain a
  double quote (see [String values](SYNTAX_GUIDE.md#string-values)).
- **`fetch_source_live/index.ex` is large** (1,165 lines). It handles
  sources, schedules, uploads and Jobs History in one LiveView; splitting it
  into components would make it easier to find one's way around.

## Concurrency Model

- **Engine:** the claims in one `/api/batch-evaluate` request are evaluated in
  parallel, on a worker pool with one slot per CPU core (the server runs with
  `+RTS -N`). Rules within a claim run one after another. Each claim has a
  30-second time limit.
- **Web app:** batch evaluations run as Oban jobs in the `batch_evaluation`
  queue, whose concurrency matches the engine's worker pool, so the web app never
  sends more concurrent batch requests than the engine can serve, and is at
  most ten, so full batches stay within the engine's rate limit. Within one
  batch the 200-claim chunks are sent one after another.

The system may accept large volumes of work, but the work in active
execution stays bounded by the worker pool.

## Related Documents

- [SYNTAX_GUIDE.md](SYNTAX_GUIDE.md): writing business rules
- [DATABASE_ERD.md](DATABASE_ERD.md): the database tables
- [TESTING.md](TESTING.md): running the tests, and the use cases they cover
