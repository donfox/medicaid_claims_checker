# Database Entity Relationship Diagram

The PostgreSQL tables of the web app, as created by its migrations
(`web_app/priv/repo/migrations/`). Oban's own job tables (`oban_jobs`,
`oban_peers`) and Ecto's `schema_migrations` are left out.

## Claims and rules

```mermaid
erDiagram
    batches ||--o{ edi_files : "has many"
    batches ||--o{ submitted_files : "built from"
    rule_catalogue ||--o| business_rules : "name matches (no FK)"

    batches {
        bigint id PK
        string batch_id UK "NOT NULL"
        string batch_name "nullable"
        string source "nullable"
        integer file_count "NOT NULL"
        string status "NOT NULL, default pending"
        jsonb_array duplicates "NOT NULL, default []"
        jsonb_array rejected_files "NOT NULL, default []"
        bigint uploaded_by_id FK "nullable, users, no delete action"
        utc_datetime started_at
        utc_datetime completed_at
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    edi_files {
        bigint id PK
        bigint batch_id FK "NOT NULL, cascade delete"
        string filename "NOT NULL"
        string file_path "NOT NULL"
        jsonb json_output "translated claim, nullable"
        jsonb evaluation_report "nullable"
        string claim_fingerprint "nullable"
        string status "NOT NULL, default pending"
        text error_message "nullable"
        jsonb error_details "nullable"
        utc_datetime processed_at "nullable"
        utc_datetime audit_sampled_at "nullable, partial index"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    submitted_files {
        bigint id PK
        bigint batch_id FK "NOT NULL, cascade delete"
        string sha256 UK "NOT NULL"
        string filename "NOT NULL"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    rule_catalogue {
        bigint id PK
        string name UK "NOT NULL"
        text description "nullable"
        string entry_type "NOT NULL: Default Rule|BA Rule|ML Model"
        string status "NOT NULL, default Active: Active|Inactive|Retired|Not connected"
        boolean editable "NOT NULL, default false"
        boolean removable "NOT NULL, default false"
        boolean redundant "NOT NULL, default false"
        boolean db_access "NOT NULL, default false"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    business_rules {
        bigint id PK
        string name UK "NOT NULL"
        text rule_text "NOT NULL"
        boolean active "NOT NULL, default true"
        utc_datetime inserted_at
        utc_datetime updated_at
    }
```

## Ingestion and provider data

```mermaid
erDiagram
    fetch_sources ||--o{ fetch_schedules : "has many"
    fetch_sources ||--o{ fetched_files : "has picked up"

    fetch_sources {
        bigint id PK
        string name UK "NOT NULL"
        string uri "NOT NULL"
        string source_type "NOT NULL"
        boolean enabled "NOT NULL, default true"
        bytea credentials "encrypted, nullable"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    fetch_schedules {
        bigint id PK
        bigint fetch_source_id FK "NOT NULL, cascade delete"
        string cron_expression "nullable"
        integer interval_seconds "nullable"
        boolean enabled "NOT NULL, default true"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    fetched_files {
        bigint id PK
        bigint fetch_source_id FK "NOT NULL, cascade delete"
        string filename "NOT NULL"
        string sha256 "NOT NULL"
        utc_datetime inserted_at
    }

    nppes_providers {
        string npi PK "NOT NULL"
        integer entity_type "NOT NULL"
        string provider_name "NOT NULL"
        string credential "nullable"
        string state "nullable"
        string taxonomy "nullable"
        date enumeration_date "nullable"
        date deactivation_date "nullable"
        date reactivation_date "nullable"
        date last_update_date "nullable"
        date dropped_on "nullable"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    leie_exclusions {
        bigint id PK
        string row_key "NOT NULL, unique"
        string last_name "nullable"
        string first_name "nullable"
        string middle_name "nullable"
        string business_name "nullable"
        string general "nullable"
        string specialty "nullable"
        string upin "nullable"
        string npi "nullable, indexed"
        date dob "nullable"
        string address "nullable"
        string city "nullable"
        string state "nullable"
        string zip "nullable"
        string exclusion_type "NOT NULL"
        date exclusion_date "NOT NULL"
        date reinstatement_date "nullable"
        date waiver_date "nullable"
        string waiver_state "nullable"
        string matched_npi "nullable, indexed"
        date removed_on "nullable"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    leie_refresh_config {
        bigint id PK
        boolean auto_refresh "NOT NULL, default true"
        integer interval_seconds "NOT NULL, default 2592000"
        string download_url "NOT NULL"
        utc_datetime last_refresh_at "nullable"
        integer last_row_count "NOT NULL, default 0"
        string last_status "NOT NULL, default never"
        text last_error "nullable"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    ml_model_versions {
        bigint id PK
        string model_name "NOT NULL, catalogue name"
        integer version "NOT NULL, > 0, unique with model_name"
        string status "NOT NULL, default candidate"
        integer_array data_years "NOT NULL"
        date trained_on "NOT NULL"
        string artifact "NOT NULL"
        string artifact_sha256 "NOT NULL"
        string model_card "NOT NULL"
        jsonb settings "NOT NULL, default {}"
        jsonb results "NOT NULL, default {}"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    nppes_refresh_config {
        bigint id PK
        boolean auto_refresh "NOT NULL, default true"
        integer interval_seconds "NOT NULL, default 604800"
        string download_url "NOT NULL"
        utc_datetime last_refresh_at "nullable"
        integer last_row_count "NOT NULL, default 0"
        string last_status "NOT NULL, default never"
        text last_error "nullable"
        utc_datetime inserted_at
        utc_datetime updated_at
    }
```

## Accounts and settings

```mermaid
erDiagram
    users ||--o{ users_tokens : "has many"

    users {
        bigint id PK
        citext email UK "NOT NULL"
        citext username UK "nullable"
        string first_name "nullable"
        string last_name "nullable"
        string hashed_password "nullable"
        utc_datetime confirmed_at "nullable"
        boolean is_admin "NOT NULL, default false"
        boolean active "NOT NULL, default true"
        utc_datetime history_cleared_at "nullable"
        utc_datetime inserted_at
        utc_datetime updated_at
    }

    users_tokens {
        bigint id PK
        bigint user_id FK "NOT NULL, cascade delete"
        bytea token "NOT NULL"
        string context "NOT NULL: session|password_setup"
        string sent_to "nullable"
        utc_datetime authenticated_at "nullable"
        utc_datetime inserted_at
    }

    app_settings {
        string key PK "NOT NULL"
        boolean registration_open "NOT NULL, default false"
        decimal audit_sample_percent "nullable, 0 to 100"
        utc_datetime inserted_at
        utc_datetime updated_at
    }
```

## Claim review and audit

Built 2026-12-02/03 for BA claim review; see [CLAIM_REVIEW.md](CLAIM_REVIEW.md).

```mermaid
erDiagram
    edi_files ||--o{ claim_reviews : "reviewed in"
    edi_files ||--o| claim_assignments : "taken by a BA"
    users ||--o{ claim_reviews : "decides or signs off"
    users ||--o{ claim_assignments : "has taken"
    users ||--o{ audit_events : "did"
    users ||--o{ batches : "uploaded"
    claim_reviews ||--o| claim_reviews : "sign-off confirms"

    claim_reviews {
        bigint id PK
        bigint edi_file_id FK "NOT NULL, no delete action"
        bigint user_id FK "NOT NULL, no delete action"
        string kind "NOT NULL: decision|sign_off|reopen|reopen_sign_off"
        string outcome "NOT NULL, see notes"
        string reason "NOT NULL: flagged|not_assessed|random_audit"
        bigint confirms_review_id FK "nullable; unique for sign_off and reopen_sign_off"
        jsonb rule_opinions "NOT NULL, default {}"
        text note "nullable"
        jsonb snapshot "NOT NULL, default {}"
        utc_datetime_usec inserted_at
    }

    claim_assignments {
        bigint id PK
        bigint edi_file_id FK "NOT NULL, unique, cascade delete"
        bigint user_id FK "NOT NULL, no delete action"
        utc_datetime_usec inserted_at
    }

    audit_events {
        bigint id PK
        bigint user_id FK "nullable, no delete action"
        string action "NOT NULL"
        string target_type "nullable"
        string target_id "nullable"
        jsonb details "NOT NULL, default {}"
        string ip "nullable"
        utc_datetime_usec inserted_at
    }
```

## Relationships

Most foreign keys delete in cascade: removing the parent row removes its
children. The exceptions keep the review and audit history: a user who has
uploaded a batch, taken or reviewed a claim, or has audit rows cannot be
deleted (deactivate the account instead), and a claim with reviews cannot be
deleted, so neither can its batch.

| Parent | Child | Meaning |
|---|---|---|
| `batches` | `edi_files` | One row per claim in the batch. |
| `batches` | `submitted_files` | The files the batch was built from. |
| `fetch_sources` | `fetch_schedules` | When the source is polled (cron or interval). |
| `fetch_sources` | `fetched_files` | Files the source has already picked up. |
| `users` | `users_tokens` | Log-in sessions and password-setup links. |
| `edi_files` | `claim_assignments` | The BA who has taken the claim (cascade delete). |
| `edi_files` | `claim_reviews` | Decisions and sign-offs on the claim (no delete action). |
| `claim_reviews` | `claim_reviews` | A sign-off points to the referral it confirms or returns (no delete action). |
| `users` | `claim_reviews`, `claim_assignments`, `audit_events`, `batches` | Who decided, took the claim, did the action or uploaded the batch (no delete action). |

`rule_catalogue` and `business_rules` are linked by matching `name`, with **no
foreign key**. A catalogue entry written in the DSL has a `business_rules` row
of the same name holding its text: every BA Rule, and 12 of the 24 Default
Rules. The other twelve Default Rules have none: `NPPESProviderLookup`,
`ExcludedProvider` and `PossibleExcludedProvider` are done in Elixir before
the engine is called;
`DuplicateClaims` (ingestion refuses duplicate submissions separately) and
eight rules that need data not loaded yet
are listed with status `Not connected` and never run. ML Models have none.

## What each table holds

### Claims and rules

- **`batches`**: one row per upload or scheduled fetch: source, claim count,
  status and timestamps. `duplicates` lists each claim or file refused as
  already submitted, naming the earlier submission. `rejected_files` lists
  each fetched file (or claim split from it) that could not be read, with
  the reason. `uploaded_by_id` is the user who uploaded it; empty for a
  scheduled fetch and for batches made before 2026-12-02.
- **`edi_files`**: one row per claim. `json_output` is the translated claim as
  ingested and is never overwritten; `evaluation_report` is the engine's report
  from the latest evaluation. `claim_fingerprint` is the SHA-256 of the claim
  without its X12 envelope, used to spot the same claim in a different file.
  `status` is `translated` (stored, not yet checked; stays so when the
  batch's evaluation failed), `evaluated` or `not_assessed` (the engine could
  not check the claim, e.g. a timeout; `error_message` says why and
  `error_details.reason` holds the engine's code). The column's database
  default, `pending`, is never used. `audit_sampled_at` is when a clean
  claim was picked for the random audit sample (see
  [CLAIM_REVIEW.md](CLAIM_REVIEW.md#random-audit-sample)); empty if never.
- **`submitted_files`**: every file a batch was built from, keyed by the
  SHA-256 of its bytes (unique), so a file already received is refused.
  Files and claims in a failed batch don't count: such a file can be
  uploaded again, and its row moves to the new batch.
- **`rule_catalogue`**: the registry of every rule entry (Default Rule, BA
  Rule, ML Model) with its description, status (Active, Inactive, Retired, or
  Not connected for an ML Model not yet trained and connected) and what may be
  done with it (`editable`, `removable`). `redundant` marks a BA Rule the
  redundancy check found to duplicate or be covered by another rule;
  `db_access` marks an entry that needs a database query, which the DSL can't
  do (shown as a DB Access badge).
- **`business_rules`**: the DSL text of each rule written in the DSL (BA and
  Default Rules) and whether it is active in evaluation.

### Ingestion and provider data

- **`fetch_sources`**: where claim files are fetched from (SFTP, HTTP or
  local). `credentials` is encrypted with the app's Cloak key; `uri` is not,
  so it may name a user (`sftp://user@host/...`) but a password in it is
  refused.
- **`fetch_schedules`**: when each source is polled.
- **`fetched_files`**: files a source has already picked up, unique by
  source, name and SHA-256, so a re-fetched unchanged file is skipped; the
  same name with new content is a new file.
- **`nppes_providers`**: the imported NPPES registry used to check provider
  NPIs. `dropped_on` is the date of the first full import an NPI was missing
  from; dropped NPIs are kept so late claims can still be checked.
- **`nppes_refresh_config`**: one row: the NPPES download address, refresh
  interval (default 7 days) and the last refresh's time, status and row count.
- **`leie_exclusions`**: the OIG List of Excluded Individuals/Entities,
  providers barred from Medicaid. The file has no ID, so `row_key` is a hash
  of all of a row's fields; one business can appear once per address. `npi`
  is empty for most rows (OIG records it only for some). `removed_on` is the
  date of the first import a row was missing from; such rows are kept, since
  a reinstated provider was still excluded on earlier service dates. For a
  row with no NPI, `matched_npi` is the NPI of the only NPPES individual with
  the same name and state, recomputed on every import: a possible match only,
  used by the `PossibleExcludedProvider` rule to ask for review.
- **`leie_refresh_config`**: one row: the LEIE download address, refresh
  interval (default 30 days) and the last refresh's time, status and row count.
- **`ml_model_versions`**: one row per trained version of an ML Model
  ([ML_PLAN.md](ML_PLAN.md#storage-and-database)), written by Python training
  as `candidate`. `status` is `candidate`, `active` or `retired`, and only one
  version of a model may be `active` (a partial unique index). `artifact` is
  the model file in `ml_service/artifacts/` (out of git) with its SHA-256;
  `model_card` the card in git (`docs/models/`). `settings` holds what is
  needed to rebuild it (input files and their hashes, seed, library versions,
  every setting) and `results` the evaluation's aggregate numbers; neither
  names a provider. Nothing in the web app reads it yet.

### Accounts and settings

- **`users`**: accounts. Log-in is by email or username. `hashed_password`
  is empty for accounts made before password registration. An admin gives
  those users, and users who forget their password, a one-time password link
  (see [ADMIN_GUIDE.md](ADMIN_GUIDE.md)).
  `history_cleared_at` hides older batches from that user's Jobs History
  without deleting them.
- **`users_tokens`**: hashed tokens. `session` tokens keep a user logged in
  (14 days); `password_setup` tokens back one-time password links (3 days).
  `sent_to` records the user's email when the token was made, so a token stops
  working if the email changes.
- **`app_settings`**: app-wide settings, one row (`key` = `singleton`):
  whether registration is open (a new database starts closed, migration
  20261119120000), and `audit_sample_percent`, the random audit sample's
  percentage (empty until an admin sets one: 1% is used then).

### Claim review and audit

- **`claim_reviews`**: BA decisions and second-BA sign-offs, one row each.
  Rows are only ever added: the database refuses changes, deletions and
  truncation, so a changed decision is a new row. A `decision` has outcome
  `problem_confirmed`, `legitimate`, `needs_more_info` or
  `refer_for_investigation`; a `sign_off` has `signed_off` or `returned` and
  names the referral in `confirms_review_id` (at most one sign-off per
  referral). A `reopen` (outcome `reopen_requested`) asks to reopen a final
  review and names the row that made it final; a `reopen_sign_off`
  (`reopen_approved` or `reopen_refused`) answers it and names the request
  (at most one answer per request; a final review can be asked about again
  after a refusal). See
  [CLAIM_REVIEW.md](CLAIM_REVIEW.md#reopening-a-final-review). `rule_opinions` maps each triggered rule to agree or disagree;
  `snapshot` holds the findings the BA saw. `note` is free text and may
  mention a member.
- **`claim_assignments`**: which BA has taken a claim from the review queue,
  at most one per claim. The row is deleted when the BA releases the claim;
  the audit log keeps the history.
- **`audit_events`**: one row per recorded action (logins, admin changes,
  rule changes, uploads, claim views, reveals, decisions, reports, exports).
  `details` never holds claim or member contents, passwords or credentials;
  `ip` is the browser's address for actions that arrive as an HTTP request.
  Append-only, like `claim_reviews`. The actions are listed in
  `MedicaidClaimsChecker.Audit`.

## Notes

- Columns shown as `jsonb` hold JSON; `duplicates` is an array of JSON objects.
- `email` and `username` are case-insensitive (`citext`).
- `users_tokens` is unique on `context` and `token` together.
- Some relationships, such as catalogue entry to BA rule, are kept by the app
  rather than by database constraints.
