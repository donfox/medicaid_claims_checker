# Medicaid Claims Checker Web App

Phoenix LiveView application: the user interface, and behind it claim ingestion, the database, scheduling, rule management and batch evaluation. It calls the rules engine to check claims against the rules.

## Where the code is

This is a standard Phoenix project: Phoenix creates the same folders in every project, which is why some names repeat the project name. You don't need to know Phoenix to find your way around.

| Folder | What it holds |
|---|---|
| `lib/` | The application code (two folders, below) |
| `test/` | The automated tests (`mix test`); same folders as `lib/` |
| `priv/` | What the running app needs that isn't code: database setup (`repo/migrations/`), the starting business rules (`repo/seeds.exs`), files the site serves (`static/`) |
| `config/` | Settings: `config.exs` for all environments, `dev.exs`, `test.exs`, `prod.exs`, and `runtime.exs` (read when the app starts, e.g. from environment variables) |
| `assets/` | The browser side: CSS and JavaScript |
| `deps/`, `_build/` | Downloaded libraries and compiled output. Not in git; never edited by hand |

All test data (claim files, rule files, expected results) is outside this folder, in [`../test_data/`](../test_data/README.md).

### The two folders in `lib/`

| Folder | Holds | Examples |
|---|---|---|
| `lib/medicaid_claims_checker/` | **What the app does.** Reading claims, checking providers, calling the rules engine, the database. No web pages. | `x12/` reads X12 files, `claims/` evaluates and stores claims, `nppes/` checks NPIs, `leie/` loads the OIG exclusion list, `ingestion/` fetches files on a schedule |
| `lib/medicaid_claims_checker_web/` | **The web pages and URLs** people use to reach it | `live/fetch_source_live/` is the upload page (`/`), `live/rule_live/` the Rules page (`/rules`), `router.ex` maps each URL to its page |

The web folder calls the other folder, never the reverse (the one exception is `application.ex`, which starts the web server). That's why the same processing serves an upload, a scheduled fetch and `test_data/tools/verify.exs`, which has no web page at all. [How a Batch of Claims Is Processed](#how-a-batch-of-claims-is-processed) below charts that path, with the file for each step.

Inside `lib/medicaid_claims_checker/`, a file and a folder with the same name go together: `claims.ex` is the entry point the rest of the app calls, and `claims/` holds the pieces behind it.

### Tests mirror the code

The tests for a file under `lib/` are always in the matching place under `test/`:

```
lib/medicaid_claims_checker/x12/claim_splitter.ex
test/medicaid_claims_checker/x12/claim_splitter_test.exs
```

Two folders under `test/` have no match in `lib/`:

- `test/use_cases/`: the end-to-end tests of the 60 use cases, one file per group. They need the engine, so a plain `mix test` skips them; `scripts/test.sh` from the repository root runs them.
- `test/support/`: setup shared by the tests: `conn_case.ex` (tests of pages), `data_case.ex` (tests that use the database), `use_case_case.ex` (the use-case tests), `test_data.ex` (paths into `../test_data/`), and `fixtures/`, which despite the name is code that creates test users, not data.

## How a Batch of Claims Is Processed

From files arriving to results on the upload page. GitHub draws the chart
below; in VS Code, the markdown preview needs the *Markdown Preview Mermaid
Support* extension. What the rules engine does with the claims is charted in
[rules_engine/README.md](../rules_engine/README.md#how-the-engine-checks-a-batch-of-claims).

```mermaid
flowchart TD
    UP(["A user uploads files<br/>on the upload page<br/>.json · .x12 · .edi · .zip"])
    SCH(["A fetch schedule fires<br/>files fetched from an SFTP,<br/>HTTP or local source"])

    subgraph S1["①&nbsp;Read&nbsp;the&nbsp;files&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;"]
        KIND{"What kind of file?"}
        ZIP["Unzip and sort<br/>the files inside"]
        X12["Split the X12 into claims,<br/>turn each claim into JSON"]
        JSON["Read the claim or<br/>list of claims"]
    end

    subgraph S2["②&nbsp;Store&nbsp;the&nbsp;batch&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;"]
        DUP{"Any claims not<br/>seen before?<br/>duplicates are refused"}
        SAVE["Save the batch and its claims<br/>each claim marked <i>translated</i>"]
        Q["Queue a background job<br/>the page doesn't wait"]
    end

    subgraph S3["③&nbsp;Evaluate&nbsp;the&nbsp;batch&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;"]
        SIZE{"At most<br/>15,000 claims?"}
        RULES{"Any active rules?"}
        NPPES["Check each claim's provider NPIs<br/>against the NPPES registry"]
        SEND["Send the rule text and claims<br/>200 claims per request"]
        ENG[["Rules engine<br/>see rules_engine/README.md"]]
        OK{"A report back<br/>for every claim?"}
        STORE["For each claim: add any NPPES rejection,<br/>add the weighted score, save the report,<br/>mark the claim <i>evaluated</i>"]
    end

    DONE(["Batch <b>completed</b><br/>Jobs History updates live:<br/>risk level, matched rules,<br/>rules not checked"])
    NONE["Batch completed<br/>without evaluation"]
    FAIL["Batch <b>failed</b><br/>the reason is shown<br/>on the upload page"]

    UP --> KIND
    SCH --> KIND
    KIND -- ".zip" --> ZIP --> KIND
    KIND -- ".x12 / .edi" --> X12
    KIND -- ".json" --> JSON
    X12 --> DUP
    JSON --> DUP
    DUP -- yes --> SAVE --> Q --> SIZE
    DUP -- "no: all duplicates" --> FAIL
    SIZE -- yes --> RULES
    SIZE -- no --> FAIL
    RULES -- yes --> NPPES --> SEND --> ENG --> OK
    RULES -- no --> NONE
    OK -- yes --> STORE --> DONE
    OK -- "no, or the engine<br/>refused the request" --> FAIL

    classDef err fill:#fde8e8,stroke:#b42318,color:#7a1a12
    classDef good fill:#e7f4ea,stroke:#1e7b34,color:#14532d
    classDef muted fill:#eef0f3,stroke:#6b7280,color:#374151
    classDef io fill:#e8eefc,stroke:#1d4ed8,color:#1e3a8a
    classDef engine fill:#f3e8ff,stroke:#7e22ce,color:#4c1d95
    class FAIL err
    class DONE good
    class NONE muted
    class UP,SCH io
    class ENG engine
    style S1 fill:#f6f7f9,stroke:#9aa3af,color:#1f2937
    style S2 fill:#f6f7f9,stroke:#9aa3af,color:#1f2937
    style S3 fill:#f6f7f9,stroke:#9aa3af,color:#1f2937
    classDef default fill:#eef2ff,stroke:#6366f1,color:#1e1b4b
    linkStyle default stroke:#6b7280,stroke-width:1.5px
```

| Step | Where the code is (under `lib/medicaid_claims_checker/` unless shown) |
|---|---|
| Files arrive | Upload: the `"process_manual_upload"` event (the Process Files button), handled in `lib/medicaid_claims_checker_web/live/fetch_source_live/index.ex`. Schedule: `ingestion/fetch_runner.ex`, run by `scheduler.ex`, fetching through `ingestion/remote_fetcher.ex` |
| ① Read the files | `x12/file_claims.ex` reads each X12 file, for uploads and fetches alike: `x12/claim_splitter.ex` splits it into claims; `x12/converter.ex` (with `parser.ex`, `segment_mapper.ex`) turns each into JSON; `claims/json_claim.ex` reads `.json` files |
| ② Store the batch | `Claims.ingest_batch` in `claims.ex`: one database transaction that refuses duplicate claims, saves the rest and queues the job |
| ③ Evaluate the batch | `workers/batch_evaluation_worker.ex` runs `Evaluator.evaluate_batch` in `claims/evaluator.ex`, which builds each request with `claims/payload_builder.ex` and sends it through `claims/engine_client.ex` |
| Results | `Evaluator` announces *completed* or *failed*; the upload page is listening and refreshes Jobs History |

A claim whose provider fails the NPPES check is still sent to the engine. The
NPPES rejection is added to its report afterwards, so the report shows the
rule results as well.

## Features

- Scheduled X12 file ingestion from configured SFTP, HTTP or local sources, with cron or interval-based schedules (managed by administrators)
- Manual file upload with in-process X12/EDI-to-JSON translation (supports `.json`, `.x12`, `.edi`, `.zip`)
  - Every file holds one or more claims. A `.json` file holds one claim (an object with `claim_id`, or the X12 converter's output with a `claim` object) or a list of them (`[...]` or `{"claims": [...]}`); claims from a multi-claim file are listed as `<file>_<claim_id>.json`, as split X12 claims are. Files with no claim, and list entries that are not claims, are refused and named in the upload message
- NPPES provider database with configurable auto-refresh (weekly by default)
- OIG exclusion list (LEIE) with monthly auto-refresh, on the Admin page
- Exclusion check (`ExcludedProvider`): a claim whose provider NPI was on the LEIE on the date of service gets a rejection in its report, like the NPPES check; it matches by NPI only
- Possible exclusion (`PossibleExcludedProvider`): a provider who is the only NPPES individual with the name and state of an LEIE entry that has no NPI gets a review request (High risk), never a rejection; the finding lists the entry's date of birth and address for a BA to check
- NPPES check: a claim whose provider NPI isn't in the registry, or wasn't active on the date of service, gets a rejection in its report alongside the rule results
- Business rule catalogue with type-based management (Default Rules, BA Rules, ML Models)
- In-browser DSL editor with real-time syntax validation and redundancy detection
- Batch evaluation history with per-claim risk level, matched rule details, and rules not checked because of missing data
- Risk-level display (CriticalRisk, HighRisk, LowRisk); HighRisk and CriticalRisk claims are flagged for BA review

## Pages

Every page needs a log-in except log-in, registration and set-password.

| Route | Handled by | Purpose |
|---|---|---|
| `/` | `FetchSourceLive.Index` | Fetch source and schedule management, NPPES config and refresh, manual file upload, Jobs History |
| `/rules` | `RuleLive.Index` | DSL editor, rule evaluation, redundancy checking |
| `/admin` | `AdminLive` | User accounts (admins only) |
| `/users/log-in` | `UserSessionController` | Log in by email or username |
| `/users/register` | `UserRegistrationController` | Create an account, while registration is open (only when logged out) |
| `/users/settings` | `UserSettingsController` | Change your own name, username, email or password, and log out your other sessions |
| `/users/set-password/:token` | `UserPasswordSetupController` | The one-time password link an admin gives a user (see [docs/ADMIN_GUIDE.md](../docs/ADMIN_GUIDE.md)) |

Development-only route: `/dev/dashboard` (Phoenix LiveDashboard, the system monitor), for logged-in admins only. The app sends no email.

## API Endpoints

| Route | Purpose |
|---|---|
| `GET /api/health` | Liveness check; no authentication |
| `GET /api/fetch-config` | Return active fetch source configuration (JSON). Needs `Authorization: Bearer $RULE_ENGINE_SECRET` |

## Database Tables

See [docs/DATABASE_ERD.md](../docs/DATABASE_ERD.md): every table, its columns and how they relate.

## Backend Integration

The app calls the rules engine with Req, through `lib/medicaid_claims_checker/claims/engine_client.ex`, at `RULE_ENGINE_URL` (default `http://localhost:8080`; see [docs/CONFIGURATION.md](../docs/CONFIGURATION.md)).

| Endpoint | Method | Purpose |
|---|---|---|
| `/api/parse-rule` | POST | Validate DSL syntax without execution |
| `/api/batch-evaluate` | POST | Evaluate claims against active rules (chunked at 200 claims/request) |
| `/api/check-redundancy` | POST | Detect overlap between a candidate rule and existing rules |

Batch-evaluation requests (the rule text and the claims) are built by `Claims.PayloadBuilder` (`lib/medicaid_claims_checker/claims/payload_builder.ex`).

## Setup

Prerequisites: Elixir >= 1.15, PostgreSQL.

```bash
cd web_app
mix setup        # deps.get, ecto.create, ecto.migrate, seeds, assets
```

Seed data loads 42 catalogue entries (24 Default Rules, 8 BA Rules, 10 ML Models; 9 of the Default Rules and all ML Models are "Not connected") and the DSL text for 20 of them in `business_rules`, all active. The header of `priv/repo/seeds.exs` explains what re-running the seeds overwrites.

## Running

From the repository root:

```bash
scripts/start.sh --frontend       # port 4000, background
scripts/start.sh --frontend -f    # port 4000, foreground
```

Or directly:

```bash
cd web_app
mix phx.server              # http://localhost:4000
```

Health check: `GET http://localhost:4000/api/health`

## Related docs

Shared docs in [docs/](../docs/) that cover the web app:

- [ARCHITECTURE.md](../docs/ARCHITECTURE.md): how the web app fits with the rules engine, and the request flow between them
- [ADMIN_GUIDE.md](../docs/ADMIN_GUIDE.md): the first admin, user accounts and password links
- [SYNTAX_GUIDE.md](../docs/SYNTAX_GUIDE.md): the rule language BAs write on the Rules page
- [DATABASE_ERD.md](../docs/DATABASE_ERD.md): every table the web app creates, and how they relate
- [CONFIGURATION.md](../docs/CONFIGURATION.md): every setting, the web app's included
- [TESTING.md](../docs/TESTING.md): running the web app's tests with the rest of the system's, and the use cases the tests in `test/use_cases/` cover

## License

Proprietary — All rights reserved.

No permission is granted to use, copy, modify, or distribute this software without prior written consent from the copyright owner.

See the repository root LICENSE file for full terms.
