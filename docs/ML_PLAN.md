# ML Plan: trained models

Status: **in progress** (written 2026-11-07; status updated 2026-12-08). [Phase 1](#phase-1-data-in-place) is done: the HHS spending file is downloaded, the exclusion list (`leie_exclusions`) is loaded monthly, and the coverage report was reviewed. [Phase 2](#phase-2-billingpatternanomalymodel) is under way: the provider features (step 1), the percentile baseline (step 2), the Isolation Forest (step 3) and the evaluation report (step 4) are built, version 1 is saved as a candidate with its model card (step 6), your top-25 review of it is done (2026-12-08), and step 5 (iterating on the features) has had two rounds, the second from that review; two more fixes are planned before a version is proposed for acceptance. Phases 3–5 have not started, so no ML Model is connected and the app does not use ML yet. BA claim review is a separate feature, built, described in [CLAIM_REVIEW.md](CLAIM_REVIEW.md). Each phase below ends with a review, and the next one starts only when it is approved.

Edition 2's rule applies throughout: **a model score is evidence for a business analyst (BA), never a decision.**

## Why trained models first

The catalogue lists ten ML Models (see [The ML Models](#the-ml-models) below), all marked *Not connected* because none is trained and connected yet. They describe classic machine learning: functions whose limits and weights are learned from data, then frozen and versioned. A large language model (LLM) can't do that, because it sees one claim at a time and has never seen our data. So the plan builds trained models. No LLM scores or judges claims; an LLM is optional and limited to helping BAs (see [The optional LLM step](#the-optional-llm-step)).

| Catalogue entry | Approach | In this plan |
|---|---|---|
| BillingPatternAnomalyModel | Unsupervised: compare each provider with peers of the same specialty and state | **Phase 2**, the first model |
| ProviderBehaviorRiskModel | Supervised: learn which billing patterns came before a provider's exclusion | **Phase 5** |
| DiagnosisProcedureConsistencyModel | Association statistics on the claims this app has checked: no public data pairs diagnoses with procedures | Later, once real claims accumulate. CMS coverage tables become a Default Rule instead. |

## The ML Models

Ten ML Models make a fairly complete set (agreed 2026-11-20). Checks that follow fixed published tables or simple thresholds are Default Rules instead (see [Default Rule candidates](#default-rule-candidates)). Several smaller ideas are merged into one model as its features.

**Data:** *Public* = HHS spending, LEIE and NPPES, available now. *Claims* = claims this app has checked, once enough real ones accumulate. *Decisions* = BA decisions stored in the app.

| # | ML Model | ML technique | Data | Covers |
|---|---|---|---|---|
| 1 | BillingPatternAnomalyModel | Unsupervised anomaly detection (Isolation Forest) | Public | Unusual on many measures at once; procedure mix, code concentration and payment outliers are its features |
| 2 | UpcodingModel | Peer-distribution comparison | Public | Share of the highest office and emergency-room visit (E/M) levels, e.g. 99205/99215 and 99285 |
| 3 | BillingSurgeModel | Time series, change-point detection | Public | Sudden jumps, new providers billing heavily soon after enrolling ("bust-out"), forecast vs. actual |
| 4 | ProviderBehaviorRiskModel | Supervised classification (gradient-boosted trees) | Public, LEIE as labels | Patterns that came before an exclusion |
| 5 | ProviderNetworkModel | Graph analysis | Public | Billing and servicing links, shared addresses or officials, closeness to excluded providers |
| 6 | ClaimAmountAnomalyModel | Unsupervised, claim level | Claims | A claim far from similar claims (procedure, specialty, state) |
| 7 | DiagnosisProcedureConsistencyModel | Association statistics | Claims | Diagnosis and procedure pairs that rarely occur together |
| 8 | ModifierUsageModel | Peer-distribution comparison | Claims | Use of modifiers such as 25 and 59 compared with peers |
| 9 | AnalystOutcomeModel | Supervised, learns from feedback | Claims, Decisions | Which flagged claims BAs usually confirm; orders the review queue |
| 10 | RuleEffectivenessModel | Supervised, threshold tuning | Claims, Decisions | Which Default and BA Rules lead to confirmed findings; suggests better limits |

**Build order:** models 1–5 use public data and can be built first (1 in Phase 2, 4 in Phase 5; 2, 3 and 5 follow the same steps as Phase 2). Models 6–8 wait for real claims, and 9–10 for enough BA decisions.

**Possible only with a decision to use patient data (PHI):** SharedPatientNetworkModel (providers with unusual patient overlap) and MemberUtilizationModel (a member's use far above members with similar diagnoses). They are not in the catalogue.

**Related rules, not duplicates:** `HighComplexityERVisit` (UpcodingModel), `NewProviderLargeSubmission` (BillingSurgeModel) and `ExcessiveTotalCharges` / `HighValueClaim` / `SuspiciouslyLowCharge` (ClaimAmountAnomalyModel) use a fixed limit someone chose; the ML Model learns its limit per peer group. Both are kept.

### Default Rule candidates

These came up as ML ideas but follow fixed published tables or simple thresholds, so they need no training. Since 2026-11-20 they are in the catalogue as Default Rules with status *Not connected*: listed, never run, until their data is loaded and their logic written. Near-duplicates widened `DuplicateClaims` instead of adding a rule. The last three rows were added the same day, from a review of what the rules and models together would miss (see [Limits of the whole system](#limits-of-the-whole-system)).

| Check | As a Default Rule | Catalogue entry |
|---|---|---|
| Units of service | CMS MUE limits per procedure code | `UnitsOfServiceLimit` |
| Unbundling | CMS NCCI code-pair edits | `UnbundledProcedurePair` |
| Place of service | CMS place-of-service validity per code | `PlaceOfServiceMismatch` |
| Near-duplicate claims | Same provider, member, date and code, with a different amount | `DuplicateClaims` (widened) |
| Excluded provider | Billing or servicing NPI on the LEIE table. **Connected 2026-12-02**, by NPI; entries without an NPI matched by name and state for review only | `ExcludedProvider`, `PossibleExcludedProvider` |
| Doctor shopping | At least N prescribers in 90 days (needs patient data) | `DoctorShopping` |
| Card sharing | One member ID served in distant places on the same day (needs patient data) | `CardSharing` |
| Age and sex vs. procedure | CMS age and sex edits, e.g. a pregnancy code for a male patient | `AgeSexProcedureMismatch` |
| Impossible day | More than 24 hours of time-based services by one provider on one day, across claims | `ImpossibleDay` |
| Timely filing | Received after the state's deadline, counted from the date of service | `TimelyFiling` |

## Why Python

Decided 2026-11-20: the ML Models are trained in Python. **Revised 2026-12-07: Python is used only for training.** The rules engine evaluates every claim, its ML part included: training writes each provider's score and reasons to the database, the web app looks them up for each claim, and the engine combines them with the rule results ([Phase 3](#phase-3-scores-in-the-engine)). There is no Python scoring service; the 2026-11-20 plan had one, called by the engine through `ML_SCORER_URL`.

Python was compared with the two languages already in the app, against what these ten models need:

| Need | Python | Elixir (Nx, Scholar, Explorer, EXGBoost) | Haskell |
|---|---|---|---|
| Isolation Forest (model 1) | scikit-learn, mature | Not available; would be written by hand | Written by hand |
| Gradient boosting and calibration (models 4, 9, 10) | LightGBM or XGBoost, calibration built in | EXGBoost, younger; calibration by hand | Not available |
| Change-point detection (model 3) | `ruptures` and others | Written by hand | Written by hand |
| Graph analysis (model 5) | NetworkX | `libgraph`, basic | `fgl`, basic |
| Per-claim reasons, the `top_factors` a BA sees | SHAP, the standard method | No equivalent | No equivalent |
| Data files of several GB | Polars, DuckDB | Explorer (built on Polars) | Weak |
| ML principles shown in a familiar form | scikit-learn, as in most courses and texts | Less familiar | Unfamiliar |
| No new language or service | Adds a language, for training only (no running service since 2026-12-07) | Yes | Yes |
| An optional LLM step | Every SDK and local-model tool | Plain HTTP works | Plain HTTP works |

**The deciding reasons:** the algorithms the plan names exist in Python and are mature, and SHAP gives the per-claim reasons that Edition 2 depends on (a BA has to see why a claim scored high). Neither Elixir nor Haskell has an equivalent today. Haskell would mean writing the algorithms from scratch; Elixir was the credible alternative, keeping the app to two languages at the cost of simpler models and hand-written explanations.

**The cost** is a third language, used offline: training runs on the development Mac when a model is retrained, and nothing in Python runs while the app serves users, so `scripts/start.sh` still starts two services. It is accepted because Python is the language the developer knows best. (Until 2026-12-07 the cost was also a third running service, the scoring service.)

All the libraries above are open source, in line with the decision to avoid commercial services for now.

## Terms used

- **Feature**: one measured fact about a provider, such as services per patient.
- **Peer group**: providers with the same specialty (NPPES taxonomy, people and organisations apart) in the same state, or nationwide when a state has too few.
- **Label**: a known outcome used to train a supervised model, here "excluded on the LEIE".
- **Model card**: a short report on a model version: its data, its features, its results and its known limits.

## What is already in place

- **The engine's ML result types** (see [The Engine's Scorer Contract](#the-engines-scorer-contract)) fit a trained model well: a model ID and version, a 0–1 risk score, a confidence value and top factors (the reasons). Since 2026-12-07 they arrive with the claim instead of from an HTTP call ([Phase 3](#phase-3-scores-in-the-engine)).
- **The NPPES table** (`nppes_providers`, about 9.9 million providers) provides `taxonomy` (specialty), `state` and `enumeration_date` (the date the NPI was issued, used as provider tenure).
- **Python 3.11 and `uv`** are installed on the development Mac.

## The Engine's Scorer Contract

How the rules engine talks to an ML scorer today. Collected during the October 2026 review of the rules engine.

**Since 2026-12-07 the plan no longer uses this HTTP path:** no Python service is called, and ML scores reach the engine with each claim ([Phase 3](#phase-3-scores-in-the-engine)). The section is kept because the result types, `PolicyCombiner` and several of the issues below carry over; the list says which.

### Current state

- No Python code exists yet. All ML code is in the rules engine: `Claims.MLClient` (the HTTP client, its result types and its settings), `Claims.PolicyCombiner` (combines rule results with the ML score), and `Claims.Pipeline` (when the scorer is called, and the stub and fallback results), which the `/api/evaluate` handler in `rules_engine/app/Routes.hs` calls.
- **The app does not use ML today.** The web app calls only `/api/batch-evaluate`, which runs the rules and never contacts a scorer. Only `/api/evaluate` calls the scorer, and it is used only by direct API calls and tests.
- When `ML_SCORER_URL` is unset, `/api/evaluate` uses a built-in stub result instead of calling a scorer.

#### Configuration

| Variable | Meaning | Default |
|---|---|---|
| `ML_SCORER_URL` | Scorer endpoint. Must start with `https://`; private, loopback and metadata hosts are refused. | unset (stub is used) |
| `ML_TIMEOUT_MS` | Response timeout for the scorer call | `120` (ms) |
| `ALLOW_ML_TEST_OVERRIDE` | When `true`, a claim containing `"_mlStatus": "error"` simulates a scorer failure | unset |

#### Request the engine sends (`POST` to `ML_SCORER_URL`)

```json
{
  "contract_version": "1.0",
  "request_id": "<claim_id>",
  "claim_id": "<claim_id>",
  "claim": { "source_format": "json", "payload": { "...": "claim JSON with PII removed" } }
}
```

Before sending, the engine removes these fields from the claim JSON:

- the top-level keys `subscriber`, `patient`, `member`, `insured` and `guarantor`;
- `name`, `address`, `city`, `state`, `zip` and `phone` inside `provider`, `billing_provider`, `rendering_provider`, `referring_provider` and `attending_provider`.

#### Response the engine accepts

```json
{
  "contract_version": "1.0",
  "status": "ok",
  "model": { "model_id": "fraud_v1", "model_version": "1.0.0" },
  "scores": { "risk_score": 0.42, "confidence": 0.74 },
  "top_factors": [ { "feature": "cpt_mix_divergence", "direction": "up", "contribution": 0.12 } ]
}
```

- `contract_version` must be `"1.0"`.
- `status` is optional and defaults to `"ok"`. Any other value is treated as a scorer error.
- `model.model_id` and `model.model_version` are required.
- `scores.risk_score` is required; `scores.ml_probability` is accepted in its place. Numbers or numeric strings are both accepted.
- `scores.confidence` and `top_factors` are optional. A factor with a missing field gets a default value.

#### How the score is used

`PolicyCombiner` compares the risk score with fixed thresholds: 0.35 (low), 0.80 (high) and 0.93 (SIU). A score at or above 0.35 sends the claim to review, and higher bands send it to more senior queues. If the scorer fails, only the rule results are used.

### Which scorer comes first

The **trained ML Models** in this plan come first: fixed, versioned functions built here from public provider data. The engine's result types were designed for that kind of model (a model ID and version, a 0–1 score and top factors), so they fit well, whether the score comes from an HTTP scorer or, as planned since 2026-12-07, with the claim. One point still applies: an anomaly score is not a probability, so it has to be mapped to the bands deliberately ([Phase 3](#phase-3-scores-in-the-engine)).

No LLM will score claims (decided 2026-12-07; see [The optional LLM step](#the-optional-llm-step)), so the contract only has to serve trained models. The notes below are kept in case an LLM scorer is ever reconsidered; it would raise three points:

- **Scores are not calibrated.** An LLM can return a number, but it is not a probability, and the same claim can score differently from run to run. The fixed bands (0.35 / 0.80 / 0.93) assume a calibrated score.
- **The useful output is the explanation.** The contract has no free-text field, only `top_factors`. Under Edition 2 the LLM's reasons are the evidence a BA needs, so the contract probably needs a rationale field.
- **Categories may fit better than a score.** For example *no concern / worth a look / needs review*. `MediumRisk` is not produced by the rules (see item 6); since 2026-11-25 the engine's `RiskLevel` type no longer has it, but the web app still displays and sorts it, so "worth a look" could bring it back by adding the constructor.

### Engine issues on the ML path

Since 2026-12-07 (no Python service; scores arrive with the claim), these carry over to [Phase 3](#phase-3-scores-in-the-engine): **#3** (neutral when there is no score), **#5** (range and status checks; `confidence` unused), **#6** (recommendations, not outcomes), **#7** (missing data), **#9** (*not assessed* never looks clean) and **#11** (thresholds in reason codes). **#1, #2 and #4** concern calling a scorer over HTTP and no longer apply; **#8** applies to `/api/evaluate` only; **#10** is settled: the app stays two running services.


1. **A local Python service is refused.** `validateMlScorerUrl` requires `https://` and blocks any host containing `localhost`, so a development service at `http://localhost:8000` is rejected with only a log warning. It needs a development setting that is clearly separate from production. The same check also wrongly blocks any host starting with `fd` (for example `fd-scorer.example.com`) and does not block the `172.16.0.0/12` private range.
2. **The default timeout is too short.** 120 ms is unlikely to be enough for a Python model service, especially for the first request after it starts.
3. **The stub is not neutral.** It reports `status: "ok"`, risk 0.42 and made-up factors. Because 0.42 is above the 0.35 threshold, every claim is sent to review. It should report a status such as `"disabled"` so that only the rule results are used.
4. **Batch evaluation never calls ML.** That is the only path the app uses. Adding scoring needs a design choice: one scorer call per claim (bounded by the existing worker pool), or a batch endpoint on the Python side.
5. **The contract checks are loose.**
   - The risk score is not checked to be within 0–1.
   - `confidence` is parsed but not used in any decision.
   - The HTTP status code is not checked, so an error response with a JSON body may be accepted.
   - `mlErrorResult` throws away the error message, which makes scorer failures hard to diagnose.
6. **Decisions are worded as outcomes.**
   - A matched `REJECT` rule produces status `REJECT` in queue `"denied"`, which goes against "the system recommends, a BA decides". `PolicyCombiner` outputs should be reworded as recommendations.
   - `Evaluator` also computes its own `overallRisk` (any `FLAG_FRAUD` = `CriticalRisk`) separately from `PolicyCombiner`. Settle on a single place where a recommendation is made.
   - `overallRisk` is what the web app uses to flag claims for review today. Since the October 2026 review, a matched `REQUIRE_REVIEW` or a risk score ≥ 70 gives `HighRisk` (before, these stayed Low or Medium and were not flagged), and `MediumRisk` is no longer produced. When ML scores join the decision, an ML band should be able to raise a claim to flagged in the same way.
7. **Missing data.** Each rule result now has `resultUndecided` (the rule could not be checked because of missing or unusable data) and the report has `undecidedRules`. The app shows these rules as not checked. The Python scorer faces the same question: decide whether it is told which rules could not be checked, and how it reports a claim it cannot assess because data is missing (it should not look like a low score). Each undecided result's `resultDetails` now names the missing or unusable fields, so the scorer request could pass that list along.
8. **The evaluate endpoint and request contract.**
   - `/api/evaluate` does not apply the 512 KB `rulesText` limit that `/api/batch-evaluate` applies.
   - `request_id` and `tenant_id` are required and checked for blanks, then dropped. The scorer request uses `claim_id` as its `request_id`, so the caller's correlation ID never reaches the Python service.
   - Since 2026-11-17 (8fe4a1e), a timeout on `/api/evaluate` is answered with 503 and `"reason": "timeout"` instead of 400. `contract_version` and `context` are also required and never used.
   - Since 2026-11-18 (1fab3ef), the web app sends `/api/batch-evaluate` only `rulesText` and `claims`. When the app starts calling the scorer path, the contract fields (`contract_version`, `request_id`, `claim_id`, `tenant_id`, `context`) have to be built again; the old builder is in git before 1fab3ef.
   - **Fixed 2026-11-25:** `ML_SCORER_URL`, `ML_TIMEOUT_MS` and `ALLOW_ML_TEST_OVERRIDE` are read once at startup (`Claims.Pipeline.loadEngineConfig`) and passed to each request, so changing them needs an engine restart. A rejected URL is logged once, and the startup output says whether the scorer is on.
9. **Fixed 2026-11-17 (33e2ccb):** a timed-out claim now carries `"reason": "timeout"` and the web app stores it as *not assessed*, never clean. Keep this when scorer calls join the batch path: a scorer timeout is *not assessed*, never a low score. The original note follows.

   **A timed-out claim would look like a clean claim.** When a claim exceeds the 30 s per-claim limit, `/api/batch-evaluate` returns `{"claimIndex": i, "error": ...}` with no `report`. The web app reads the missing report as an empty one and stores the file as evaluated, which displays as `LowRisk` with no rules matched or not checked. No claim is known to have come near 30 s, so this is not fixed. A per-claim scorer call in the batch path would make timeouts more likely; if that is added, fix this first, and report a scorer timeout as not assessed, never as a low score.
10. **Settled 2026-12-07: no Python service, so the app stays two running services;** ARCHITECTURE and the README now say Python only trains. The original note: **Update the architecture wording.** The docs describe the system as two services. When the Python service is added, revise the System Summary in `docs/ARCHITECTURE.md` (and the README if it describes the layout): three services in three languages, with the Python service called by the engine through `ML_SCORER_URL`, not by the web app. Do not call it "microservices" (see [Design Choices](ARCHITECTURE.md#design-choices), decided 2026-11-29); "polyglot" fits.
11. **ML reason codes assume the default thresholds.** `PolicyCombiner.showThreshold` turns a threshold into a reason-code suffix by matching the three default values (0.35 → `0_35`, 0.80 → `0_80`, 0.93 → `0_93`); any other value becomes `custom`. Once thresholds are tuned for a trained model, codes such as `ML:risk_lt_custom` would no longer say which threshold applied. Format the actual value instead. Found in the April 2026 code review.

## Data

| Source | Contents | Purpose |
|---|---|---|
| HHS *Medicaid Provider Spending* (opendata.hhs.gov), built from T-MSIS, 2018–2024 | For each billing NPI, servicing NPI, procedure (HCPCS) code and month: patients, claims, and the amount Medicaid paid | Billing patterns |
| OIG *List of Excluded Individuals/Entities* (LEIE), oig.hhs.gov | Excluded providers with NPI (where recorded), exclusion type and date | A check for Phase 2; labels for Phase 5 |
| `nppes_providers` (already loaded) | Specialty, state, tenure | Peer groups, tenure feature |

**Limits to keep in mind:**

- The spending data reports only what Medicaid **paid**, not what providers charged, so features compare paid amounts. 2024 is marked preliminary, and quality varies by state.
- One HHS page said the dataset was temporarily unavailable, so Phase 1 starts by checking that it can be downloaded.
- The data covers **real, named providers**. Model output describes an *unusual billing pattern*. It is never worded as fraud, and it is not published outside the development environment.
- LEIE exclusions arrive years late and include non-fraud reasons, such as licensing problems. Older entries often have no NPI.
- The files run to several GB. Each file and its size is confirmed before it is downloaded, and none of them goes into git.

**Future data sources** (not in this plan; each would close a gap the rules and models cannot):

| Source | What it would catch |
|---|---|
| Member eligibility (enrolled on the date of service?) | Services billed for members not covered at the time |
| Death records | Services billed after a member or provider died |
| State Medicaid provider enrollment and license status | Providers not enrolled, or with a suspended license (the LEIE covers federal exclusions only) |
| Pharmacy claims | Most prescription-drug schemes |
| Patient-level claim history | Doctor shopping, card sharing, shared-patient networks (needs the patient-data decision) |

## Storage and database

Each source is stored where it is used. The web app owns every database table, through Ecto migrations, as with `nppes_providers`; Python reads and writes rows but never changes the schema.

The raw HHS Medicaid Provider Spending data (several GB, exact size confirmed before download) stays out of the database: files in `ml_service/data/`, converted once to Parquet. Only training reads these rows, all at once, and DuckDB or Polars does that faster than Postgres, which keeps the app's database small.

### New tables

| Table | Phase | Written by | Read by | Holds |
|---|---|---|---|---|
| `leie_exclusions` | 1 (built) | The web app's monthly importer, like the NPPES refresh (~84,000 rows, 11 MB; OIG updates it monthly) | ExcludedProvider rule; Python training | One row per OIG entry: name or business, NPI where recorded, date of birth, address, exclusion type and date, reinstatement and waiver dates, `removed_on` once OIG stops listing it, and `matched_npi` (a name-and-state match to NPPES, for entries without an NPI) |
| `ml_model_versions` | 2 | Python training | Web app | One row per trained version: model name (the catalogue name), version, data years, test results, model card link, status `candidate`, `active` or `retired` |
| `ml_provider_scores` | 3 | Python training | Web app, for each claim's billing provider | One row per provider per model version (~1 million per version): NPI, score, top reasons, peer group, or *not assessed* with the reason |
| `claim_ml_results` | 3–4 | Web app, from the engine's reply | Claim page; Python (labels) | One row per claim per model: model and version, score, band, reasons, or *not assessed* |

Python reads `nppes_providers` straight from Postgres for peer groups, so nothing is copied. For labels it will also read BA decisions from `claim_reviews`, which the claim review feature already writes ([CLAIM_REVIEW.md](CLAIM_REVIEW.md#tables)); models 9–10 depend on them.

### How the models use the database

**Training** (on the development Mac, occasionally):

1. Read the HHS Parquet files, `nppes_providers` (specialty, state, tenure) and `leie_exclusions` (labels).
2. Train and evaluate; save the model file in `ml_service/artifacts/`.
3. Write a `candidate` row to `ml_model_versions` and that version's rows to `ml_provider_scores`.
4. After the model card is reviewed, mark the version `active`. Only then does scoring use it, and the catalogue entry can move from *Not connected* to *Active*.

**Scoring** (each claim; no Python runs):

1. Before sending a batch to the engine, the web app looks up each claim's billing provider in `ml_provider_scores` for each `active` version, as it already looks up NPPES and the LEIE.
2. It sends each claim to the engine with those scores; a provider with no score goes as *not assessed*, never as low risk.
3. The engine combines the scores with the rule results and returns its recommendation; the web app stores the ML part in `claim_ml_results`.

**Retraining** reads final outcomes from `claim_reviews` together with `claim_ml_results` as labels. That is how the models learn from use: as a new, reviewed version, never automatically.

[DATABASE_ERD.md](DATABASE_ERD.md) gains each table when it is added.

## Phases

### Phase 1: data in place

- A download script for the HHS Medicaid spending file, saving into `ml_service/data/`, outside git. Python reads the LEIE from `leie_exclusions`, not from its own copy. **Built 2026-12-05:** `uv run claims-ml-download` in `ml_service/` (see its [README](../ml_service/README.md)). The dataset is available again: the 2026-02-09 release, as one 3.07 GB Parquet file (also 3.76 GB zipped CSV or 11.6 GB CSV), 2018-01 to 2024-12, with columns `BILLING_PROVIDER_NPI_NUM`, `SERVICING_PROVIDER_NPI_NUM`, `HCPCS_CODE`, `CLAIM_FROM_MONTH`, `TOTAL_PATIENTS`, `TOTAL_CLAIM_LINES`, `TOTAL_PAID`. Some provider IDs are not NPIs (for example `0000000000` or IDs starting `M`).
- The `leie_exclusions` table and its monthly importer (see [Decisions on the database](#decisions-on-the-database)). **Done 2026-12-02:** the web app loads OIG's full list monthly (Admin page, LEIE panel; `mix leie.import` by hand). The November 2026 list has 84,198 rows. Only 9,022 (11%) carry an NPI. All 8,844 distinct NPIs are in `nppes_providers`, and 7,891 of them are still active there, so the NPPES check passes their claims.
- A script that joins them to `nppes_providers` by NPI and reports coverage: how many billing providers in the spending data match NPPES, and how many LEIE entries have a usable NPI. **Built 2026-12-05:** `uv run claims-ml-coverage`; it also counts LEIE providers paid before their exclusion (Phase 5 labels).

**Done when:** you have reviewed the coverage report.

### Phase 2: BillingPatternAnomalyModel

1. **Features**, one row per provider, for example:
   - patients
   - services per patient
   - average paid per service compared with the peer-group median
   - month-to-month change in claims (a sudden jump)
   - share of the highest-level office visits (99205, 99215)
   - number of distinct procedure codes
   - the share billed in the provider's top procedure code
   - tenure

   **Built 2026-12-07:** `uv run claims-ml-features --year 2023` in `ml_service/`. A provider is a billing NPI; its peer group is its NPPES specialty in its state, or nationwide when the state has fewer than 30 assessed providers. In 2023, 278,351 of 359,578 billing providers are assessed (98.5% of the money); the rest are too small (under 100 claim lines or 3 months), paid nothing, have no specialty in NPPES or too few peers. Data limits found: HHS leaves out rows with fewer than 12 patients, so most providers show no 99205/99215 at all; and 14% of provider-and-code pairs are paid $0, so prices are compared only on codes whose peer median is at least $1 a line.
2. **Baseline:** each feature as a percentile within the peer group. This is fully explainable ("99th percentile among family practice providers in Florida").

   **Built 2026-12-07:** `uv run claims-ml-baseline --year 2023`. Each feature is read in the direction that deserves a look (high, except tenure: new). The score is the mean of a provider's two highest percentiles. Patients and distinct codes count once between them: both measure size, and counted separately they filled 61% of the top 1% with providers that were only large. Reasons are features at or above the 95th percentile; 30% of assessed providers have at least one. Specialties show as NPPES taxonomy codes; names would need the NUCC code list.
3. **Model:** an Isolation Forest (scikit-learn), one per peer group, or one with peer-relative features. Its random seed is fixed, so the same data always gives the same model.

   **Built 2026-12-07:** `uv run claims-ml-anomaly --year 2023`, one model with peer-relative inputs. Each feature is a robust z-score within the peer group (distance from the peer median in peer spreads, log scale for counts and ratios), only in the direction that deserves a look, with size counted once. Two corrections came from the real data: a minimum spread, because peers that pile up on one value (1.0 lines per patient) made tiny differences look huge; and tenure compared by rank, capped near 3, because NPPES dates pile up at 2005 and being new had led the top 1%. In 2023 its score correlates 0.83 with the baseline. 37% of its top 1% are also in the baseline's top 1%, and 20% are not in the baseline's top 5%; step 4 checks whether those are worth finding. `ml_score` is a rank from 0 to 1, not a probability.
4. **Evaluation**, written up in a report:
   - The **top 25 providers** with their top reasons, for your review. Some will turn out legitimate, such as specialty clinics or very sick patient populations. Those findings change the features.
   - **LEIE check:** excluded providers should rank higher than average, even though the model never saw them.
   - **Stability:** train on the earlier year and score the later one; repeat outliers matter most.
   - **Baseline vs model:** keep the Isolation Forest only if it finds something the percentiles miss.

   **Built 2026-12-07:** `uv run claims-ml-evaluate --year 2023` (2022 as the earlier year). The report names real providers, so it stays in `ml_service/data/reports/`, out of git. First results, for review:
   - **LEIE check:** weak but real for the model. Of 105 providers excluded after 2023 (recorded NPI), the model's AUC is 0.59 (95% range 0.53–0.64), the baseline's 0.54 (0.48–0.60); 4 are in the model's top 1% against 1.1 by chance. 2022 gives the same picture (0.60 vs 0.56, 138 providers). The ranges overlap, so the model is not clearly better here; exclusions are few, years late, and often not about billing.
   - **Stability:** 2022's model scores 2023's providers almost exactly as 2023's own model does (rank correlation 0.996). Of 2022's top 1%, 44% are in 2023's top 1% again under the model and 34% under the baseline; 78% and 64% in the top 5%.
   - **Baseline vs model:** the providers only the model puts in its top 1% repeat the next year more often than those only the baseline does (39% vs 27%), so they look like real patterns rather than noise.
   - **Top 25:** all organisations. Organisations are 70% of assessed providers but 87% of the model's top 1%. Peer groups mix individuals and organisations with the same taxonomy, so a children's hospital is compared with individual paediatricians (332 codes vs a median of 3). Several reasons are `top_level_visit_share` "100% vs 0%": most providers show no 99205/99215 because HHS leaves out rows with fewer than 12 patients, so the peer median is 0. Both are candidates for step 5.
5. **Iterate** on the features: expect a few rounds.

   **Round 1, 2026-12-07,** two fixes from the first evaluation:
   - **People and organisations are peers only of their own kind.** A peer group is now NPPES taxonomy plus person or organisation, in a state or nationwide ("207Q00000X org PA"). Before, a children's hospital was compared with individual paediatricians. Cost: 2,806 more providers in 2023 have fewer than 30 peers and are not assessed (275,545 assessed, 98.1% of the money).
   - **`top_level_visit_share` is no longer scored** (it stays in the features file). HHS leaves out rows with fewer than 12 patients, so most providers show no 99205/99215 at all, and the reason read "100% vs 0%".

   Effect on the 2023 evaluation: the LEIE check improved for both scores, the model more (AUC 0.62, range 0.56–0.67, against the baseline's 0.58; for 2022, 0.64 against 0.59), though the ranges still overlap. Stability is unchanged (rank correlation 0.996; 42% of 2022's top 1% are in it again under the model, 32% under the baseline). The top 25's reasons are now billing patterns: prices 3–14 times the peers', a busiest month 7–27 times a typical one, many lines per patient. 24 of the 25 are still organisations: organisations are 70% of assessed providers and 85% of the model's top 1% (87% before), as they vary more. Several top-25 providers are very small (a few thousand dollars a year), where a few claims make extreme shares; that is for your review of the top 25.

   **Top-25 review, 2026-12-08** (with you, provider by provider): 6 worth a business analyst's look, among them three Arizona behavioral-health providers with the same codes and billing that stops in spring 2023 (one excluded for a conviction in November 2024); 1 worth a light look; 1 legitimate if a fact checks out; 10 explained by a specialty, peer or payment-arrangement mismatch (the NPPES taxonomy does not describe what is billed, territories priced against the whole US, hospital facility fees and fixed per-visit rates); 5 by the busiest-month measure (15-minute codes counted in lines, HHS dropping small months, catch-up billing); 2 too small to matter. Four fixes followed from it: busiest month in money with enough months, a minimum size, no US-wide price for territories, and comparing like with like.

   **Round 2, 2026-12-08,** the first two of those fixes:
   - **Busiest month is measured in money, not claim lines,** and only with at least 6 active months and a median month of at least $1,000. In lines, a month with a few hundred cheap 15-minute lines looked like a surge.
   - **A provider paid less than $10,000 in the year is not assessed.** 51,233 providers in 2023 ($246.3 m) drop out: 228,361 assessed, 97.8% of the money.

   Effect on the 2023 evaluation: LEIE AUC 0.64 (range 0.58–0.69) against the baseline's 0.61; for 2022, 0.66 against 0.60. The ranges still overlap, so read it as no harm, probably a little better. Stability is unchanged (rank correlation 0.997; 45% of 2022's top 1% are in it again under the model, 34% under the baseline). The three Arizona providers rank 4, 13 and 19; the busiest-month artefacts fell to ranks 452–690. Lost: a new lab with five months of billing and a late burst (rank 54), as five months is too few for a busiest month. Still in the top 25: the mismatches, now including state agencies and tribal programs paid fixed rates. These are for the remaining fixes (territories; like with like). Version 1 is unchanged: these fixes will go into a later version.

   **Plan for fix 4, compare like with like (agreed 2026-12-08).** Peers are chosen by what a provider bills, not by its NPPES specialty, which stays in the reports. Three steps, each evaluated before the next:
   - **A. Price against the same code in the same state:** each code's price per line against every assessed provider billing that code in the state, whatever their specialty; a code needs 5 billers in the state, with no nationwide fallback, so a territory's codes are not priced (this replaces fix 3).
   - **B. Lines per patient for the code mix:** the provider's lines against what the state's typical lines per patient for each of its codes would give, so 15-minute and daily codes stop looking unusual.
   - **C. Peer groups by billing type** for size, distinct codes, top-code share and busiest month: about 20 service families from code ranges (transport, dental, lab, behavioral health, home and community services, office visits, equipment...), plus person or organisation and state; the family table is written into this plan for your check.

   Risks: if many providers in a state over-bill the same codes, the state's median rises and hides them (the Arizona cluster is the test); billing outside the registered specialty, itself a possible signal, is no longer seen (a later explicit input); the families are a judgment call; rare codes in small states go unpriced; fixed per-visit rates (community health centers, tribal programs) still differ by design. Each step must keep the providers marked worth a look near the top, the LEIE AUC at no less than 0.636 and stability near 0.99, and is counted by how many explained top-25 cases drop out. After step C: a new top-25 review, then version 2 with its model card.

   **Step A, 2026-12-08:** `paid_vs_peers` prices each code against every assessed provider billing it in the same state (5 or more), so 86% of claim lines are priced (79% before). Ten explained top-25 cases dropped out, among them the equipment supplier billing behavioral services, both Virgin Islands van companies, the tribal dental programs and the methadone clinic. But averaging over all codes hid one heavily overpriced code: the Arizona counselor bills H0004 at 12 times the Arizona median and read as 2 times, and fell to rank 67; the excluded Arizona agency to 116 (Arizona's median H0015 price is $380, against $128 elsewhere). So a second price input, **`max_code_price_ratio`**, was added: the highest price ratio among codes bringing at least 10% of the provider's money; it and `paid_vs_peers` count once, as "price". The counselor returned to rank 8, the agency to 49, but the LEIE AUC fell to 0.62 (2022: 0.65), below the agreed 0.636 though within the range; you chose to go on and judge fix 4 as a whole after step C.

   **Step B, 2026-12-08:** **`lines_vs_peers`** replaces `lines_per_patient` (kept in the file, not scored): the provider's lines against what the state's median lines per patient for each of its codes would give. LEIE AUC 0.63 (range 0.57–0.70; 2022: 0.66), about where round 2 was; stability unchanged (0.997). Dropped out: both Virgin Islands van companies, the methadone clinic, the tribal programs, the heart hospital, the county board. Still in the top 25: one Tennessee state agency, a New Jersey ambulance, a Texas endodontist, a Florida day program. Of the providers marked worth a look, the Utah lab is first, the Arizona counselor 17th, the Arizona clinic 31st; the excluded Arizona agency fell to 1,283 (still in the top 1%): its lines are normal for Arizona's billers of its codes, which leaves one strong input (case management at 23 times the Arizona price), and the forest ranks several unusual inputs above one. The top 25 is now mostly single-code price outliers not yet reviewed, mainly drug-testing labs at 11–55 times their state's price.
6. **Save version 1:** the model file, its version, the data years used, and a model card; its `ml_model_versions` row starts as `candidate`.

   **Done 2026-12-07:** the web app's migration creates `ml_model_versions` (only one `active` version per model, enforced by the database), the evaluation also writes its numbers without names (`evaluation-<year>.json`), and `uv run claims-ml-save-version --version 1` saved version 1, trained on 2023, as `candidate`: the model file `artifacts/billing-pattern-anomaly-v1.joblib` with its SHA-256, the HHS file's release and hash, every setting and the evaluation's numbers. Loaded again it reproduces all 275,545 scores exactly. Model card: [docs/models/billing-pattern-anomaly-v1.md](models/billing-pattern-anomaly-v1.md).

**Done when:** you accept the model card and the top-25 review.

### Phase 3: scores in the engine

**Decided 2026-12-07: the rules engine evaluates every claim, its ML part included; Python only trains.** This replaces the planned Python scoring service (FastAPI, called through `ML_SCORER_URL`). The app stays two running services, and `ml_service/` stays offline training code.

- **Training writes the scores.** Python writes each provider's score, top reasons and peer group, or *not assessed* with the reason, to `ml_provider_scores`, one set per model version.
- **The web app looks them up.** In the batch path (`Claims.Evaluator`), beside its NPPES and LEIE lookups, it finds each claim's billing provider in `ml_provider_scores` for each `active` version and sends the result with the claim to `/api/batch-evaluate`. The engine still never reads the database.
- **The engine decides.** It reads the scores from the request and combines them with the rule results in `PolicyCombiner`, as it combines an HTTP scorer's result today. Engine items from [the issues list](#engine-issues-on-the-ml-path), fixed first:
  - #3: no score, or no active model, is neutral: only the rule results count.
  - #9: a provider the model could not assess is *not assessed*, never clean or low.
  - #5: a score outside 0–1 or an unknown status is refused, not used.
  - #6: wording as recommendations, and one place where the recommendation is made.
  - #11: reason codes that name the actual threshold.
- **Calibration:** the engine's bands (0.35 / 0.80 / 0.93) assume probabilities. `ml_score` is a rank, not a probability, so either training maps it to those bands deliberately, or the bands become per-model settings. This is decided in this phase.
- **Database:** the `ml_provider_scores` and `claim_ml_results` tables. Python uses the web app's database login for now (see [decision 3](#decisions-on-the-database)).
- **The HTTP scorer path** (`Claims.MLClient`, `ML_SCORER_URL`, used only by `/api/evaluate`) is not needed. Whether to remove it or keep it for direct API calls is decided in this phase.
- **Models scored at claim time.** Models 1–5 and 8 describe providers, so they are scored in advance and looked up. Models 6, 7 and 9 judge the claim itself; under this decision each is either turned into a lookup table that training writes (for example, how rare a diagnosis-and-procedure pair is), or trained in Python and applied in Haskell from exported parameters. That is decided when each is built.
- **Docs:** ARCHITECTURE, the README and the rules engine README describe ML scores arriving with the claim.

**Done when:** an uploaded batch shows ML results end to end, and all test suites pass.

### Phase 4: show it in the app

- On each claim, the ML finding appears as a recommendation: band, score, top reasons, model version. A claim the model could not assess is shown as such.
- The BA's decision on a claim is stored in `claim_reviews` (built earlier, see [decision 4](#decisions-on-the-database)) with the model version that scored it. Final decisions become training labels for future retraining.
- The random audit sample, part of claim review ([CLAIM_REVIEW.md](CLAIM_REVIEW.md#random-audit-sample)), is running, so the model's misses can be measured too.
- BillingPatternAnomalyModel moves from *Not connected* to *Active* in the catalogue.

**Done when:** you have tried it in the app with test data.

### Phase 5: ProviderBehaviorRiskModel

- A supervised model (gradient-boosted trees, LightGBM) trained on Phase 2's features plus tenure, with LEIE exclusions as labels.
- Split by time (train on exclusions before a date, test on later ones), so the model is never tested on information it couldn't have had.
- Calibrate it, so a score of 0.8 means roughly an 80% rate among similar providers.
- Evaluate it by **precision in the top-ranked providers**, because BAs can review only so many claims a day. Write a model card, review it, and connect it the same way as in Phase 3.

## Guardrails (all phases)

- **Recommend, never decide.** Model output never rejects a claim.
- **Every score names its model version.** A past score can always be explained by the model as it was then.
- **No automatic learning.** Retraining is a deliberate step, with a new version and a new model card.
- **Same input, same output.** Seeds are fixed and dependency versions pinned.
- **No patient data.** The models use provider-level public data, and scores are looked up by billing NPI: no claim or patient data reaches Python.
- **Wording:** "unusual billing pattern", "worth review". Never "fraud" about a named provider.
- **Measure what is missed.** A small random share of unflagged claims is reviewed too, so misses can be estimated and labels are not limited to what the rules already catch.

## Limits of the whole system

The Default Rules, BA Rules and ML Models together do not catch every anomalous claim, and are not meant to: their job is to catch the common patterns and send BAs to the riskiest claims first (reviewed 2026-11-20).

- **Beyond claims data.** Services never provided but billed at normal codes and volumes, medical necessity, kickbacks, and stolen provider identities can look normal on a claim. They need investigators, member contact or medical-records audits (see [Out of scope](#out-of-scope)).
- **Data the app lacks.** Eligibility, death records, state enrollment, pharmacy claims and patient-level history; see *Future data sources* under [Data](#data).
- **Misses can't be seen directly.** Every label from BA decisions comes from claims that were already flagged, so models trained only on them learn to catch what the rules already catch. A **random audit sample** fixes this: BAs also review a small random share (for example 1%) of claims nothing flagged. That estimates the miss rate and gives unbiased labels, which matters most for AnalystOutcomeModel and RuleEffectivenessModel. Each such review is recorded in `claim_reviews` as *random audit*; the sample is part of claim review ([CLAIM_REVIEW.md](CLAIM_REVIEW.md#random-audit-sample)) and also measures what the rules miss.

## Where things live

Decided 2026-11-20. The Python project sits at the top level beside the other two, so the tree shows three languages. Since 2026-12-07 it is training code only: two services run (the web app and the engine, talking over HTTP), and Python reaches them only through the database tables it writes.

```
medicaid_claims_checker/
├── web_app/            Elixir: the web app (UI, database, uploads)
├── rules_engine/       Haskell: the rules engine
├── ml_service/         Python: ML training (offline; writes ml_* tables)
├── test_data/          shared test files
├── docs/               shared docs; model cards in docs/models/
└── scripts/            start, set up and test all services
```

Inside `ml_service/`, one `uv` project:

```
ml_service/
├── pyproject.toml      dependencies, pinned (uv.lock beside it)
├── README.md           how to download, train, evaluate and test
├── src/claims_ml/
│   ├── sources/        download the HHS files; read NPPES and the LEIE from Postgres
│   ├── features/       per-provider features
│   ├── models/         one module per catalogue ML Model
│   ├── training/       train, evaluate, write model cards and ml_provider_scores
│   └── llm/            the optional LLM step, if added; never imported by the code above
├── tests/
├── data/               downloaded files (out of git)
└── artifacts/          trained model files, by version (out of git)
```

- Nothing here runs alongside the app. Training runs on the development Mac when a model is retrained. (A `service/` scorer was planned until 2026-12-07.)
- `artifacts/` holds trained model files; the name keeps them apart from the model code in `src/claims_ml/models/`.
- `.gitignore` gains `ml_service/data/` and `ml_service/artifacts/`. Model cards stay in git under `docs/models/`.
- `scripts/start.sh` does not start anything here; `scripts/test.sh` may run its tests.

### The optional LLM step

**Decided 2026-12-07: an LLM is optional, and it never judges claims.** The rules, the trained models and BA review already find unusual claims, explain them and record the BA's decision. If an LLM is added later, it helps BAs beside claim review, not inside it:

- **Writing BA Rules:** a BA describes a rule in plain English, the LLM drafts it in the rule language, and the BA tests and saves it. The engine runs the rule exactly as written.
- **Looking up policy:** answering a BA's question from Medicaid manuals and CMS guidance, with links to the passages it used.

It does not score claims, judge a claim's coding (the CMS code tables are Default Rules instead), summarise a claim's findings (a template does that the same way every time) or draft review notes (a BA's own note is the record of their judgement). Both uses need only rule text or published documents, never claim or patient data.

If it is added (placement decided 2026-11-29), the LLM step lives in `ml_service/`, so it shares the feature code, database access, logging and test setup, but it is kept apart from the trained models, because the two behave differently:

| | Trained ML models | LLM step |
|---|---|---|
| Same input, same output | Yes, for a given model version | No, it can differ from run to run |
| A past result can be explained | Exactly: model version and SHAP reasons | Only from the stored prompt and reply |
| Where claim data goes | Stays on the machine | To the model's provider, unless the model runs locally |
| Score is a calibrated probability | Can be | No |

The rules that keep them apart:

1. **Separate packages.** LLM code lives only in `src/claims_ml/llm/`. `models/` and `training/` never import it, so no ML score can depend on an LLM.
2. **Separate results.** LLM output is stored apart from `claim_ml_results` and never shown as a finding on a claim. Each records its model and version, and for the LLM the prompt and reply too ([Logging and audit](CLAIM_REVIEW.md#logging-and-audit), item 5), so a BA never mistakes one for the other.
3. **Off by default.** The LLM step runs only when configured. ML scoring works the same with it switched off or failing.

With these rules the LLM step can later move to a service of its own if needed, for example to keep the code that calls an outside model, and its API key, in a separate process.

**Still open, decided if the LLM step starts:** where the model runs. A commercial LLM API conflicts with the decision to avoid commercial services for now. A model running locally avoids that, with weaker models. Neither use sends claim or patient data, so no HIPAA business associate agreement is needed either way.

## Decisions needed before Phase 1

1. ~~Is the HHS Medicaid Provider Spending data acceptable as the training data?~~ **Yes** (decided 2026-11-20).
2. ~~Is the folder layout above acceptable?~~ **Yes**, as `python_ml/` (decided 2026-11-20); renamed `ml_service/` on 2026-11-29 so the folders are named by role.
3. ~~Is the order acceptable: anomaly model first, supervised model fifth, the LLM afterwards?~~ **Yes** (decided 2026-11-20), as in [The ML Models](#the-ml-models): models 1–5 on public data, 6–8 once real claims accumulate, 9–10 once BAs have made enough decisions, the LLM step last. On 2026-12-07 the LLM step became optional and limited to helping BAs ([The optional LLM step](#the-optional-llm-step)).

## Decisions on the database

Decided 2026-12-01: each recommendation was accepted. Decision 3 was relaxed for development on 2026-12-02.

1. **Who loads the exclusion list?** The web app: an Elixir importer built like the NPPES refresh, with a monthly schedule and a status panel on the Admin page (built 2026-12-02). The ExcludedProvider rule needs the table whether or not ML runs; Python only reads it.
2. **Where do ML results go?** The separate `claim_ml_results` table, not the engine's `evaluation_report` on `edi_files`, so each model's version stays queryable for training labels and audits.
3. **What can Python access?** Changed 2026-12-02: **for now Python shares the web app's database login**, to keep development simple. That login can read every table, including claims with patient details, so Python's code reads only the tables listed here. Before real data or production, it gets the planned login of its own, which enforces the limits. That login can read `nppes_providers`, `leie_exclusions` and the outcome columns of `claim_reviews`, and write only the `ml_*` tables. It cannot read a review's note or snapshot, because a BA's free-text note may mention a member. No access to `edi_files` until models 6–8; those rows hold patient data, so that access is a separate decision made then.
4. **When is `claim_reviews` built?** It is the missing piece of Edition 2's "the system recommends, a BA decides": the app has nowhere to record a decision today. The design is in [CLAIM_REVIEW.md](CLAIM_REVIEW.md). It is built before or alongside the ML work, not left to Phase 4, after `audit_events` (see its build order).

## Out of scope

- The full, claim-level T-MSIS files and any data-use agreement.
- LLM scoring or judging of claims (decided 2026-12-07).
- Automatic retraining.
- Schemes claims data cannot show (services never provided, medical necessity, kickbacks, stolen provider identities). They belong to investigation, member verification and records audits.
- The future data sources listed under [Data](#data).
