# ML Plan: trained models before the LLM scorer

Status: **proposal, not started** (written 2026-11-07). Nothing here has been downloaded, built or changed yet. Each phase below ends with a review, and the next one starts only when it is approved.

Edition 2's rule applies throughout: **a model score is evidence for a business analyst (BA), never a decision.**

## Why trained models first

The catalogue lists ten ML Models (see [The ML Models](#the-ml-models) below), all marked *Not connected* because no scoring service exists. They describe classic machine learning: functions whose limits and weights are learned from data, then frozen and versioned. A large language model (LLM) can't do that, because it sees one claim at a time and has never seen our data. So the plan is to build trained models first and add the LLM afterwards for the work it suits, which is judging a single claim's coding.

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

Decided 2026-11-20. Training and the scoring service are written in Python; the rules engine calls the service through `ML_SCORER_URL` as it does now, and the web app stays as it is.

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
| No new language or service | Adds both | Yes | Yes |
| The later LLM step | Every SDK and local-model tool | Plain HTTP works | Plain HTTP works |

**The deciding reasons:** the algorithms the plan names exist in Python and are mature, and SHAP gives the per-claim reasons that Edition 2 depends on (a BA has to see why a claim scored high). Neither Elixir nor Haskell has an equivalent today. Haskell would mean writing the algorithms from scratch; Elixir was the credible alternative, keeping the app to two languages at the cost of simpler models and hand-written explanations.

**The cost** is a third service to start, test and run (`scripts/start.sh` and the test scripts start it too). It is accepted because the same service will host the later LLM step (kept apart inside it; see [The LLM step in the same service](#the-llm-step-in-the-same-service)), and because Python is the language the developer knows best.

All the libraries above are open source, in line with the decision to avoid commercial services for now.

## Terms used

- **Feature**: one measured fact about a provider, such as services per patient.
- **Peer group**: providers with the same specialty (NPPES taxonomy) in the same state.
- **Label**: a known outcome used to train a supervised model, here "excluded on the LEIE".
- **Model card**: a short report on a model version: its data, its features, its results and its known limits.

## What is already in place

- **The engine's scorer contract** (see [The Engine's Scorer Contract](#the-engines-scorer-contract)) fits a trained model well. It carries a model ID and version, a 0–1 risk score, a confidence value and top factors (the reasons).
- **The NPPES table** (`nppes_providers`, about 9.9 million providers) provides `taxonomy` (specialty), `state` and `enumeration_date` (the date the NPI was issued, used as provider tenure).
- **Python 3.11 and `uv`** are installed on the development Mac.

## The Engine's Scorer Contract

How the rules engine talks to an ML scorer today, and the engine issues to settle before the Python service is built. Collected during the October 2026 review of the rules engine.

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

The first scorer will serve the **trained ML Models** in this plan: fixed, versioned functions built here from public provider data. The current contract was designed for that kind of model (a model ID and version, a 0–1 score and top factors), so it fits them well. One point still applies: an anomaly score is not a probability, so it has to be mapped to the bands deliberately ([Phase 3](#phase-3-scoring-service-and-engine-wiring)).

Calling an outside LLM through an API is a **separate, later step**. It also depends on the decision to avoid commercial services for now. When it comes, the contract raises three points:

- **Scores are not calibrated.** An LLM can return a number, but it is not a probability, and the same claim can score differently from run to run. The fixed bands (0.35 / 0.80 / 0.93) assume a calibrated score.
- **The useful output is the explanation.** The contract has no free-text field, only `top_factors`. Under Edition 2 the LLM's reasons are the evidence a BA needs, so the contract probably needs a rationale field.
- **Categories may fit better than a score.** For example *no concern / worth a look / needs review*. `MediumRisk` is not produced by the rules (see item 6); since 2026-11-25 the engine's `RiskLevel` type no longer has it, but the web app still displays and sorts it, so "worth a look" could bring it back by adding the constructor.

### Issues to resolve before building the Python service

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
7. **Missing data.** Each rule result now has `resultUndecided` (the rule could not be checked because of missing or unusable data) and the report has `undecidedRules`. The app shows these rules as not checked. The LLM scorer will face the same question: decide whether it is told which rules could not be checked, and how it reports a claim it cannot assess because data is missing (it should not look like a low score). Each undecided result's `resultDetails` now names the missing or unusable fields, so the scorer request could pass that list along.
8. **The evaluate endpoint and request contract.**
   - `/api/evaluate` does not apply the 512 KB `rulesText` limit that `/api/batch-evaluate` applies.
   - `request_id` and `tenant_id` are required and checked for blanks, then dropped. The scorer request uses `claim_id` as its `request_id`, so the caller's correlation ID never reaches the Python service.
   - Since 2026-11-17 (8fe4a1e), a timeout on `/api/evaluate` is answered with 503 and `"reason": "timeout"` instead of 400. `contract_version` and `context` are also required and never used.
   - Since 2026-11-18 (1fab3ef), the web app sends `/api/batch-evaluate` only `rulesText` and `claims`. When the app starts calling the scorer path, the contract fields (`contract_version`, `request_id`, `claim_id`, `tenant_id`, `context`) have to be built again; the old builder is in git before 1fab3ef.
   - **Fixed 2026-11-25:** `ML_SCORER_URL`, `ML_TIMEOUT_MS` and `ALLOW_ML_TEST_OVERRIDE` are read once at startup (`Claims.Pipeline.loadEngineConfig`) and passed to each request, so changing them needs an engine restart. A rejected URL is logged once, and the startup output says whether the scorer is on.
9. **Fixed 2026-11-17 (33e2ccb):** a timed-out claim now carries `"reason": "timeout"` and the web app stores it as *not assessed*, never clean. Keep this when scorer calls join the batch path: a scorer timeout is *not assessed*, never a low score. The original note follows.

   **A timed-out claim would look like a clean claim.** When a claim exceeds the 30 s per-claim limit, `/api/batch-evaluate` returns `{"claimIndex": i, "error": ...}` with no `report`. The web app reads the missing report as an empty one and stores the file as evaluated, which displays as `LowRisk` with no rules matched or not checked. No claim is known to have come near 30 s, so this is not fixed. A per-claim scorer call in the batch path would make timeouts more likely; if that is added, fix this first, and report a scorer timeout as not assessed, never as a low score.
10. **Update the architecture wording.** The docs describe the system as two services. When the Python service is added, revise the System Summary in `docs/ARCHITECTURE.md` (and the README if it describes the layout): three services in three languages, with the Python service called by the engine through `ML_SCORER_URL`, not by the web app. Do not call it "microservices" (see [Design Choices](ARCHITECTURE.md#design-choices), decided 2026-11-29); "polyglot" fits.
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

Each source is stored where it is used. The web app owns every database table, through Ecto migrations, as with `nppes_providers`; Python reads and writes rows but never changes the schema. One existing table changes: `batches` gains the user who uploaded it (see [BA claim review](#ba-claim-review)).

The raw HHS Medicaid Provider Spending data (several GB, exact size confirmed before download) stays out of the database: files in `ml_service/data/`, converted once to Parquet. Only training reads these rows, all at once, and DuckDB or Polars does that faster than Postgres, which keeps the app's database small.

### New tables

| Table | Phase | Written by | Read by | Holds |
|---|---|---|---|---|
| `leie_exclusions` | 1 (built) | The web app's monthly importer, like the NPPES refresh (~84,000 rows, 11 MB; OIG updates it monthly) | ExcludedProvider rule; Python training | One row per OIG entry: name or business, NPI where recorded, date of birth, address, exclusion type and date, reinstatement and waiver dates, `removed_on` once OIG stops listing it, and `matched_npi` (a name-and-state match to NPPES, for entries without an NPI) |
| `ml_model_versions` | 2 | Python training | Scoring service; web app | One row per trained version: model name (the catalogue name), version, data years, test results, model card link, status `candidate`, `active` or `retired` |
| `ml_provider_scores` | 3 | Python training | Scoring service | One row per provider per model version (~1 million per version): NPI, score, top reasons, peer group, or *not assessed* with the reason |
| `claim_ml_results` | 3–4 | Web app, from the engine's reply | Claim page; Python (labels) | One row per claim per model: model and version, score, band, reasons, or *not assessed* |
| `claim_reviews` | **Built 2026-12-02** | Web app, when a BA decides or signs off | Claim page, review queue, reports; Python (labels for models 9–10) | Claim, BA, outcome, agree or disagree per triggered rule, note, time, why the claim was reviewed (*flagged*, *not assessed* or *random audit*), the review a sign-off confirms, and a snapshot of the rule findings and ML scores shown when deciding. Rows are added, never changed. |
| `claim_assignments` | **Built 2026-12-03** | Web app, when a BA takes or releases a claim in the review queue | Review queue | Which BA has a claim: one row per claim, deleted on release (the audit log keeps the history). |

Python reads `nppes_providers` straight from Postgres for peer groups, so nothing is copied.

### How the models use the database

**Training** (on the development Mac, occasionally):

1. Read the HHS Parquet files, `nppes_providers` (specialty, state, tenure) and `leie_exclusions` (labels).
2. Train and evaluate; save the model file in `ml_service/artifacts/`.
3. Write a `candidate` row to `ml_model_versions` and that version's rows to `ml_provider_scores`.
4. After the model card is reviewed, mark the version `active`. Only then does scoring use it, and the catalogue entry can move from *Not connected* to *Active*.

**Scoring** (each claim):

1. The web app sends the claims to the engine; the engine calls the Python service.
2. The service looks up the billing provider in `ml_provider_scores` for each active version (models 1–5), and computes claim-level models (6–8) from the claim itself.
3. The result returns through the engine to the web app, which stores it in `claim_ml_results`. A provider not in the data is stored as *not assessed*, never as low risk.

**Retraining** reads final outcomes from `claim_reviews` together with `claim_ml_results` as labels. That is how the models learn from use: as a new, reviewed version, never automatically.

[DATABASE_ERD.md](DATABASE_ERD.md) gains each table when it is added.

## Phases

### Phase 1: data in place

- A download script for the HHS Medicaid spending file, saving into `ml_service/data/`, outside git. Python reads the LEIE from `leie_exclusions`, not from its own copy.
- The `leie_exclusions` table and its monthly importer (see [Decisions on the database](#decisions-on-the-database)). **Done 2026-12-02:** the web app loads OIG's full list monthly (Admin page, LEIE panel; `mix leie.import` by hand). The November 2026 list has 84,198 rows. Only 9,022 (11%) carry an NPI. All 8,844 distinct NPIs are in `nppes_providers`, and 7,891 of them are still active there, so the NPPES check passes their claims.
- A script that joins them to `nppes_providers` by NPI and reports coverage: how many billing providers in the spending data match NPPES, and how many LEIE entries have a usable NPI.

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
2. **Baseline:** each feature as a percentile within the peer group. This is fully explainable ("99th percentile among family practice providers in Florida").
3. **Model:** an Isolation Forest (scikit-learn), one per peer group, or one with peer-relative features. Its random seed is fixed, so the same data always gives the same model.
4. **Evaluation**, written up in a report:
   - The **top 25 providers** with their top reasons, for your review. Some will turn out legitimate, such as specialty clinics or very sick patient populations. Those findings change the features.
   - **LEIE check:** excluded providers should rank higher than average, even though the model never saw them.
   - **Stability:** train on the earlier year and score the later one; repeat outliers matter most.
   - **Baseline vs model:** keep the Isolation Forest only if it finds something the percentiles miss.
5. **Iterate** on the features: expect a few rounds.
6. **Save version 1:** the model file, its version, the data years used, and a model card; its `ml_model_versions` row starts as `candidate`.

**Done when:** you accept the model card and the top-25 review.

### Phase 3: scoring service and engine wiring

- **A Python service** (FastAPI) that implements the existing scorer contract. For each claim it looks up the billing provider's precomputed score, adds any claim-level checks, and returns the score with the model ID, version and top factors. Providers not in the spending data are reported as *not assessed*, never as low risk.
- **Engine items** from [the issues list](#issues-to-resolve-before-building-the-python-service), fixed first:
  - #1: allow a local development scorer, with a setting clearly separate from production.
  - #2: a realistic timeout.
  - #3: a neutral stub when no scorer is set.
  - #4: call the scorer from the batch path the app actually uses.
  - #9: report a timed-out claim as not assessed, never as clean.
  - #5: stricter contract checks.
  - #11: reason codes that name the actual threshold.
- **Calibration:** the engine's bands (0.35 / 0.80 / 0.93) assume probabilities. An anomaly score isn't a probability, so either the service maps it to those bands deliberately, or the bands become per-model settings. This is decided in this phase.
- **Database:** the `ml_provider_scores` and `claim_ml_results` tables. Python uses the web app's database login for now (see [decision 3](#decisions-on-the-database)).
- **Docs:** update ARCHITECTURE (three services) per item #10.

**Done when:** an uploaded batch shows ML results end to end, and all test suites pass.

### Phase 4: show it in the app

- On each claim, the ML finding appears as a recommendation: band, score, top reasons, model version. A claim the model could not assess is shown as such.
- The BA's decision on a claim is stored in `claim_reviews` (built earlier, see [decision 4](#decisions-on-the-database)) with the model version that scored it. Final decisions become training labels for future retraining.
- The random audit sample starts (see [Limits of the whole system](#limits-of-the-whole-system)).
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
- **No patient data.** The models use provider-level public data. The engine already strips patient and provider personal fields before calling the scorer.
- **Wording:** "unusual billing pattern", "worth review". Never "fraud" about a named provider.
- **Measure what is missed.** A small random share of unflagged claims is reviewed too, so misses can be estimated and labels are not limited to what the rules already catch.

## Limits of the whole system

The Default Rules, BA Rules and ML Models together do not catch every anomalous claim, and are not meant to: their job is to catch the common patterns and send BAs to the riskiest claims first (reviewed 2026-11-20).

- **Beyond claims data.** Services never provided but billed at normal codes and volumes, medical necessity, kickbacks, and stolen provider identities can look normal on a claim. They need investigators, member contact or medical-records audits (see [Out of scope](#out-of-scope)).
- **Data the app lacks.** Eligibility, death records, state enrollment, pharmacy claims and patient-level history; see *Future data sources* under [Data](#data).
- **Misses can't be seen directly.** Every label from BA decisions comes from claims that were already flagged, so models trained only on them learn to catch what the rules already catch. A **random audit sample** fixes this: BAs also review a small random share (for example 1%) of claims nothing flagged. That estimates the miss rate and gives unbiased labels, which matters most for AnalystOutcomeModel and RuleEffectivenessModel. Each such review is recorded in `claim_reviews` as *random audit*.

## Where things live

Decided 2026-11-20. The Python service sits at the top level beside the other two, so the tree shows three services in three languages. Each is built and tested on its own, and they talk only over HTTP.

```
medicaid_claims_checker/
├── web_app/            Elixir: the web app (UI, database, uploads)
├── rules_engine/       Haskell: the rules engine
├── ml_service/         Python: ML training and the scoring service
├── test_data/          shared test files
├── docs/               shared docs; model cards in docs/models/
└── scripts/            start, set up and test all services
```

Inside `ml_service/`, one `uv` project with two parts that share the feature code, so training and scoring always compute features the same way:

```
ml_service/
├── pyproject.toml      dependencies, pinned (uv.lock beside it)
├── README.md           how to train, run the service and test
├── src/claims_ml/
│   ├── data/           download the HHS files; read NPPES and the LEIE from Postgres
│   ├── features/       per-provider and per-claim features (shared)
│   ├── models/         one module per catalogue ML Model
│   ├── training/       train, evaluate, write model cards and ml_provider_scores
│   ├── service/        FastAPI scorer implementing the engine's v1.0 contract
│   └── llm/            the later LLM step; never imported by the code above
├── tests/
├── data/               downloaded files (out of git)
└── artifacts/          trained model files, by version (out of git)
```

- Only `service/` runs alongside the app. Training runs on the development Mac when a model is retrained.
- `artifacts/` holds trained model files; the name keeps them apart from the model code in `src/claims_ml/models/`.
- `.gitignore` gains `ml_service/data/` and `ml_service/artifacts/`. Model cards stay in git under `docs/models/`.
- When the service is added, `scripts/start.sh` and `scripts/test.sh` start it too, and ARCHITECTURE and the README describe three services ([issue 10](#issues-to-resolve-before-building-the-python-service)).

### The LLM step in the same service

Decided 2026-11-29. The LLM step lives in `ml_service/`, so it shares the feature code, database access, logging and test setup, but it is kept apart from the trained models, because the two behave differently:

| | Trained ML models | LLM step |
|---|---|---|
| Same input, same output | Yes, for a given model version | No, it can differ from run to run |
| A past result can be explained | Exactly: model version and SHAP reasons | Only from the stored prompt and reply |
| Where claim data goes | Stays on the machine | To the model's provider, unless the model runs locally |
| Score is a calibrated probability | Can be | No |

The rules that keep them apart:

1. **Separate packages.** LLM code lives only in `src/claims_ml/llm/`. `models/`, `training/` and the scoring path in `service/` never import it, so no ML score can depend on an LLM.
2. **Separate results.** An LLM opinion is stored apart from `claim_ml_results` and shown as a different kind of finding from an ML score. Each records its model and version, and for the LLM the prompt and reply too ([Logging and audit](#logging-and-audit), item 5), so a BA never mistakes one for the other.
3. **Off by default.** The LLM step runs only when configured. ML scoring works the same with it switched off or failing.

With these rules the LLM step can later move to its own service if needed, for example to keep the code that sends claim data outside the machine, and its API key, in a separate process.

**Still open, decided when the LLM step starts:** where the model runs. A commercial LLM API conflicts with the decision to avoid commercial services for now, and sending claims to it means sending patient details to a third party, which needs a HIPAA business associate agreement. A model running locally avoids both, with weaker models.

## Decisions needed before Phase 1

1. ~~Is the HHS Medicaid Provider Spending data acceptable as the training data?~~ **Yes** (decided 2026-11-20).
2. ~~Is the folder layout above acceptable?~~ **Yes**, as `python_ml/` (decided 2026-11-20); renamed `ml_service/` on 2026-11-29 so the folders are named by role.
3. ~~Is the order acceptable: anomaly model first, supervised model fifth, the LLM afterwards?~~ **Yes** (decided 2026-11-20), as in [The ML Models](#the-ml-models): models 1–5 on public data, 6–8 once real claims accumulate, 9–10 once BAs have made enough decisions, the LLM step last.

## Decisions on the database

Decided 2026-12-01: each recommendation was accepted. Decision 3 was relaxed for development on 2026-12-02.

1. **Who loads the exclusion list?** The web app: an Elixir importer built like the NPPES refresh, with a monthly schedule and a status panel on the Admin page (built 2026-12-02). The ExcludedProvider rule needs the table whether or not ML runs; Python only reads it.
2. **Where do ML results go?** The separate `claim_ml_results` table, not the engine's `evaluation_report` on `edi_files`, so each model's version stays queryable for training labels and audits.
3. **What can Python access?** Changed 2026-12-02: **for now Python shares the web app's database login**, to keep development simple. That login can read every table, including claims with patient details, so Python's code reads only the tables listed here. Before real data or production, it gets the planned login of its own, which enforces the limits. That login can read `nppes_providers`, `leie_exclusions` and the outcome columns of `claim_reviews`, and write only the `ml_*` tables. It cannot read a review's note or snapshot, because a BA's free-text note may mention a member. No access to `edi_files` until models 6–8; those rows hold patient data, so that access is a separate decision made then.
4. **When is `claim_reviews` built?** It is the missing piece of Edition 2's "the system recommends, a BA decides": the app has nowhere to record a decision today. The design is in [BA claim review](#ba-claim-review). It is built before or alongside the ML work, not left to Phase 4, after `audit_events` (see its build order).

## BA claim review

Designed and accepted 2026-11-23, for Edition 2. Built 2026-12-02/03: the claim page, decisions (`claim_reviews`), the review queue and both reports. Still to come: the random audit sample. Business analysts (BAs) are the reviewers.

**Today** a BA can find claims waiting for review in the queue (built 2026-12-03), take one, and record a decision on its claim page (built 2026-12-02), print or save a claim report for one claim, and export the decisions across claims as CSV (both built 2026-12-03). Since 2026-12-02 each batch records who uploaded it (empty for a scheduled fetch), shown as "by <email>" in Jobs History.

**Pages and reports:**

| Piece | What it does |
|---|---|
| Claim page, `/claims/:id` | **Built 2026-12-02**, with its review history. Summary, diagnosis codes, service lines, findings and "show original". The member shows only as sex and age (90+ above 89) until revealed. The claim loads only over the live connection, so each view writes one audit row. Claims evaluated before October 2026 kept only their findings, and the page says so. |
| Review queue, `/review` | **Built 2026-12-03** ("Review queue" in the top bar). Claims that are flagged or not assessed and have no final decision, across batches and unaffected by clearing Jobs History; highest risk first, then oldest. Tabs for all, assigned to me and unassigned, and a review-status filter. A BA takes a claim ("Take") and can give it back ("Release"); one BA per claim, kept in `claim_assignments`, and both written to the audit log. Shows no member details, so viewing it is not audited. The random audit sample is not built yet, so clean claims are not listed. |
| Link from Jobs History | Each claim row in Jobs History on Claims Intake links to its claim page, so a flagged claim can be opened straight from its upload. The review itself happens on the claim page; Claims Intake stays the upload log. (Added 2026-11-29; built 2026-12-02 as an "Open claim page" button in the expanded claim.) |
| Decision form | **Built 2026-12-02** on the claim page. Outcome, agree or disagree for each triggered rule, and a note (needed for *Needs more information*, *Refer for investigation* and a returned referral). Saved with the BA and time. A changed decision is a new row, so the history stays intact. A decision made over a review the BA hadn't seen is refused. For now only flagged and not-assessed claims can be reviewed; clean claims wait for the random audit sample. |
| Claim report, `/claims/:id/report` | **Built 2026-12-03**, opened from "Claim report" on the claim page. One claim, printable or saved as PDF from the browser: findings, review status and full history (BAs' notes as written), claim details, diagnosis codes and service lines. Member names, ID, date of birth and address are left out (sex and age only). Each one opened is written to the audit log, and the browser is told not to keep a copy. |
| Decisions report | **Built 2026-12-03**: "Export decisions (CSV)" on the review queue page, for a date range (Eastern days, at most 366). One row per decision or sign-off: claim, BA, outcome, rule answers, note, the referral a sign-off confirms, and the risk and rules the BA saw. Times are UTC. Member names and IDs are left out; notes are included as written, with formula-like cells neutralized. Each export is written to the audit log with its range and row count. |

**Outcomes:**

| Outcome | Final? | Training label? |
|---|---|---|
| Problem confirmed | Yes | Yes |
| Legitimate | Yes | Yes |
| Needs more information | No, the claim stays in the queue | No |
| Refer for investigation | Only after sign-off | Yes, once signed off |

**Sign-off.** Only *Refer for investigation* needs it, because it is the outcome with consequences for a provider. A second BA confirms or returns the referral, and the BA who made it cannot sign it off. The sign-off is its own row in `claim_reviews`. A referral is an outcome of review, never a finding of fraud (see [Guardrails](#guardrails-all-phases)).

**Member information** follows HIPAA's minimum-necessary rule:

- Member names and IDs are hidden by default on the claim page and in the queue.
- A "reveal" action shows them for that claim and writes who, which claim and when to the audit log.
- "Show original" displays the raw claim, which contains member details, so it counts as a reveal.
- Reports leave out member names and IDs.
- CSV exports neutralize cells that a spreadsheet would run as a formula, because notes are free text.

**Build order:** `audit_events` first (built 2026-12-02), because every piece above writes to it; then the uploader on `batches`, the claim page, and `claim_reviews` with the decision form (all built 2026-12-02); then the queue and both reports (built 2026-12-03).

## Logging and audit

App-wide work, not specific to ML, recorded here because it should be in place before the ML results and BA decisions are (reviewed 2026-11-20). Open; to be scheduled.

**Today:**

- **The web app** uses Elixir's standard logger: plain-text lines, with the time and level in development and also the request ID in production; debug level in development, info in production. About 75 log calls, mostly file fetching, the NPPES import and batch-evaluation failures. Passwords and CSRF tokens are masked.
- **The engine** logs only its startup lines and two ML warnings: no line per request, and no errors, timeouts, refused requests or rate-limit hits.
- **`scripts/start.sh`** writes `logs/backend.log` and `logs/frontend.log` (out of git). Since 2026-11-29 it first moves the previous run's logs to `logs/previous/`, keeping the last five of each.
- **The database** already keeps a durable record of processing: `batches` (status, duplicates refused, files rejected), each claim's status and error in `edi_files`, the NPPES refresh's last status, and the background-job table.

**Gaps, most important first:**

1. **No audit trail.** (Partly done 2026-12-02, see item 1 below.) Nothing recorded who logged in, who viewed which claim, who edited or switched off a rule, or what an admin changed. HIPAA's Security Rule requires audit controls that record access to systems holding patient data.
2. **The engine is silent,** and no request ID links a web app log line to the engine call it made.
3. **The development log holds sensitive values.** At debug level the web app logs each LiveView session, including the login session token, and duplicate notices name claim IDs and files. Production's info level leaves out the session lines.
4. **No search.** Logs are plain text. (History: done 2026-11-29, see item 3 below.)
5. **Coming work needs more.** The scoring service and the LLM step must record what they produced: ML scores carry model versions in `claim_ml_results`; LLM prompts and outputs need the same treatment.

**Planned:**

| # | Change | Where |
|---|---|---|
| 1 | **Built 2026-12-02.** An `audit_events` table: one row per action (user, action, target, details, browser address for HTTP requests, time). The database refuses changes and deletions, and a user with audit rows cannot be deleted. It records logins (and failed logins, without what was typed), logouts, registration, password and account changes, admin changes to users, registration, NPPES, LEIE and fetch sources, rule adds, edits, switches and removals, and uploads (batch and counts, never file names). Admins see the latest 50 in an Audit Log panel on the Admin page. Claim views, member-detail reveals and "show original" are recorded since the claim page (2026-12-02). BA decisions and sign-offs are recorded since `claim_reviews` (2026-12-02), without their notes. Still to come, as each piece is built: report exports and random-audit reviews. `Audit` in the web app lists every action. | Web app, new table |
| 2 | One log line per engine request: path, status, duration and claim count, never claim contents. The web app sends its request ID with each call, and the engine logs it. | Engine and web app |
| 3 | **Done 2026-11-29.** Keep log history: rotate the previous run's logs into `logs/previous/` instead of overwriting them. | `scripts/start.sh` |
| 4 | **Done 2026-11-29.** Keep the development debug level, and note in the README that `logs/` holds session tokens and claim IDs and must not be shared. | README |
| 5 | The Python service logs one line per scoring request (model versions used, duration, no claim contents); the LLM step records each prompt, model and output with the claim or rule it concerned. | `ml_service/`, later the LLM step |

## Out of scope

- The full, claim-level T-MSIS files and any data-use agreement.
- The LLM scorer (it follows this plan).
- Automatic retraining.
- Schemes claims data cannot show (services never provided, medical necessity, kickbacks, stolen provider identities). They belong to investigation, member verification and records audits.
- The future data sources listed under [Data](#data).
