# Claim review and audit

Status: **built 2026-12-02/04**, the random audit sample last (2026-12-04). This is a feature of the web app for business analysts (BAs) and does not depend on the ML work in [ML_PLAN.md](ML_PLAN.md), none of which has started. The two meet only later: the planned models will learn from the BA decisions recorded here.

Edition 2's rule applies: **the system recommends, a BA decides.** Today the recommendation comes from the Default Rules and BA Rules.

## Tables

All are owned by the web app (Ecto migrations). [DATABASE_ERD.md](DATABASE_ERD.md#claim-review-and-audit) lists their columns.

| Table | Built | Written by | Read by | Holds |
|---|---|---|---|---|
| `audit_events` | 2026-12-02 | Web app, on each recorded action | Audit Log panel on the Admin page | One row per action; see [Logging and audit](#logging-and-audit), item 1. Rows are added, never changed. |
| `batches.uploaded_by_id` | 2026-12-02 | Web app, on a manual upload | Jobs History | Who uploaded a batch; empty for a scheduled fetch. |
| `claim_reviews` | 2026-12-02 | Web app, when a BA decides or signs off | Claim page, review queue, reports; later, the planned ML models (training labels) | Claim, BA, outcome, agree or disagree per triggered rule, note, time, why the claim was reviewed (*flagged*, *not assessed* or *random audit*), the review a sign-off confirms, and a snapshot of the rule findings (and ML scores, once there are any) shown when deciding. Rows are added, never changed. |
| `edi_files.audit_sampled_at` | 2026-12-04 | Web app, when a batch is evaluated | Review queue, claim page, claim report | When a clean claim was picked for the random audit sample; empty if never. |
| `app_settings.audit_sample_percent` | 2026-12-04 | Admin page | Batch evaluation | The share of clean claims picked, in percent; empty means the default, 1%. |
| `claim_assignments` | 2026-12-03 | Web app, when a BA takes or releases a claim in the review queue | Review queue | Which BA has a claim: one row per claim, deleted on release (the audit log keeps the history). |

## BA claim review

Designed and accepted 2026-11-23, for Edition 2. Built 2026-12-02/04: the claim page, decisions (`claim_reviews`), the review queue, both reports and the [random audit sample](#random-audit-sample). Business analysts (BAs) are the reviewers.

**Today** a BA can find claims waiting for review in the queue (built 2026-12-03), take one, and record a decision on its claim page (built 2026-12-02), print or save a claim report for one claim, and export the decisions across claims as CSV (both built 2026-12-03). Since 2026-12-02 each batch records who uploaded it (empty for a scheduled fetch), shown as "by <email>" in Jobs History.

**Pages and reports:**

| Piece | What it does |
|---|---|
| Claim page, `/claims/:id` | **Built 2026-12-02**, with its review history. Summary, diagnosis codes, service lines, findings and "show original". The member shows only as sex and age (90+ above 89) until revealed. The claim loads only over the live connection, so each view writes one audit row. Claims evaluated before October 2026 kept only their findings, and the page says so. |
| Review queue, `/review` | **Built 2026-12-03** ("Review queue" in the top bar). Claims that are flagged or not assessed, or picked for the random audit sample, and have no final decision, across batches and unaffected by clearing Jobs History; highest risk first, then oldest. Tabs for all, assigned to me and unassigned, a *Why* filter (flagged, not assessed or random audit; added 2026-12-04) and a review-status filter. A BA takes a claim ("Take") and can give it back ("Release"); one BA per claim, kept in `claim_assignments`, and both written to the audit log. Shows no member details, so viewing it is not audited. A random-audit claim shows "Random audit: no rule triggered" and, being low risk, sorts after the flagged ones. |
| Link from Jobs History | In Jobs History on Claims Intake, each claim's file name links to its claim page, so a claim can be opened straight from its upload (built 2026-12-02; the link on the name since 2026-12-04). Since 2026-12-04 Jobs History shows one line per claim and no longer expands it: its findings, and the explanation of a claim the engine could not assess, are only on the claim page, so the two cannot disagree. Claims Intake stays the upload log; the review happens on the claim page. |
| Decision form | **Built 2026-12-02** on the claim page. Outcome, agree or disagree for each triggered rule, and a note (needed for *Needs more information*, *Refer for investigation* and a returned referral). Saved with the BA and time. A changed decision is a new row, so the history stays intact. A decision made over a review the BA hadn't seen is refused. Once the review is final (a final outcome, or a signed-off referral) the form is gone and the app refuses any new decision, so one BA cannot undo a referral a second BA signed off (fixed 2026-12-04, found in the browser check). A final review can only be changed by [reopening it](#reopening-a-final-review). Flagged, not-assessed and random-audit claims can be reviewed; other clean claims cannot. A random-audit claim has no triggered rules, so only an outcome (and a note where needed) is asked for. |
| Claim report, `/claims/:id/report` | **Built 2026-12-03**, opened from "Claim report" on the claim page. One claim, printable or saved as PDF from the browser: findings, review status and full history (BAs' notes as written), claim details, diagnosis codes and service lines. Member names, ID, date of birth and address are left out (sex and age only). Each one opened is written to the audit log, and the browser is told not to keep a copy. |
| Decisions report | **Built 2026-12-03**: "Export decisions (CSV)" on the review queue page, for a date range (Eastern days, at most 366). One row per decision or sign-off: claim, BA, outcome, rule answers, note, the referral a sign-off confirms, and the risk and rules the BA saw. Times are UTC. Member names and IDs are left out; notes are included as written, with formula-like cells neutralized. Each export is written to the audit log with its range and row count. |

**Outcomes:**

The last column is for the planned ML models ([ML_PLAN.md](ML_PLAN.md)), which will one day learn from final decisions. No model exists yet, so nothing reads it today.

| Outcome | Final? | Training label later? |
|---|---|---|
| Problem confirmed | Yes | Yes |
| Legitimate | Yes | Yes |
| Needs more information | No, the claim stays in the queue | No |
| Refer for investigation | Only after sign-off | Yes, once signed off |

**Sign-off.** Only *Refer for investigation* needs it, because it is the outcome with consequences for a provider. A second BA confirms or returns the referral, and the BA who made it cannot sign it off. The sign-off is its own row in `claim_reviews`. A referral is an outcome of review, never a finding of fraud.

**Member information** follows HIPAA's minimum-necessary rule:

- Member names and IDs are hidden by default on the claim page and in the queue.
- A "reveal" action shows them for that claim and writes who, which claim and when to the audit log.
- "Show original" displays the raw claim, which contains member details, so it counts as a reveal.
- Reports leave out member names and IDs.
- CSV exports neutralize cells that a spreadsheet would run as a formula, because notes are free text.

**Build order:** `audit_events` first (built 2026-12-02), because every piece above writes to it; then the uploader on `batches`, the claim page, and `claim_reviews` with the decision form (all built 2026-12-02); then the queue and both reports (built 2026-12-03); then the random audit sample (built 2026-12-04).

**Reopening a final review** (built 2026-12-04). A final review cannot be changed directly. Instead:

1. On the claim page, any BA can **ask to reopen** it, with a note saying why (required). The review stays final meanwhile, and the claim appears in the review queue as *Reopening requested*.
2. A **second BA**, not the one who asked, **approves** or **refuses** it (refusing needs a note). The request is shown to them with its note.
3. **Approved:** the claim is back in the queue as *Reopened* and takes a new decision under the usual rules (a new referral needs its own sign-off). The new decision closes the reopening.
4. **Refused:** the review stays final. A BA can ask again later.

Each step is its own row in `claim_reviews` (kinds `reopen` and `reopen_sign_off`; the request points at the review that made the claim final, its answer at the request) and is written to the audit log (`claim.reopen_requested`, `claim.reopen_approved`, `claim.reopen_refused`). The miss-rate report counts a claim by its final review until reopening is approved; a reopened claim is open.

## Random audit sample

**Built 2026-12-04.** Without it, BAs only see claims the rules flagged (or could not assess), so nobody can see what the rules miss. With it, a small random share of claims nothing flagged also goes to the review queue, and each review of one is recorded in `claim_reviews` as *random audit*.

- **How a claim is picked:** when a batch is evaluated, each claim that comes out clean (no rule triggered) gets one random draw, with the chance set on the Admin page. A picked claim records when, in `edi_files.audit_sampled_at`. Each claim is evaluated once, so it is drawn for once. Claims evaluated before 2026-12-04 were never drawn for. Claims the engine could not assess are already in the queue, so they are not drawn for.
- **The setting:** **Claim review → Random audit sample** on the Admin page, a percentage from 0 to 100 with up to two decimals; 1% until an admin changes it. 0% stops the sample; claims already picked stay in the queue. Each change is written to the audit log with the old and new values.
- **Reviewing:** the claim appears in the queue as "Random audit: no rule triggered". Its claim page explains why it is there; the BA decides *Legitimate* if it is fine, or *Problem confirmed* (with a note saying what) if the rules missed something. The claim report says it was picked.
- **Reading the results:** **Random audit results** on the review queue page (added 2026-12-04), for claims picked between two dates (Eastern days, last 90 by default, at most 366): how many were picked, are still open, were decided fine, and were missed by the rules. A claim is *missed* when its final review is *Problem confirmed*, or a referral for investigation a second BA signed off; *fine* when it is *Legitimate*; anything else is still open and left out of the rate. The **miss rate** is missed ÷ decided, with a 95% range (Wilson score interval), since a 1% sample gives few decided claims; under 30 decided, the page says the estimate is rough. The missed claims are listed with links, so BAs can see what a new rule should catch. It shows no member details or notes, so viewing it is not audited. The decisions report's reason column gives the same reviews row by row.
- Picking is not an action by a user, so it is not in the audit log; the claim's `audit_sampled_at` records it. Reviews of picked claims are recorded like any other, with reason *random_audit*.
- **Finding them:** the queue's *Why* filter set to *Random audit* lists only these claims (added 2026-12-04).
- **Not built:** an estimate of how many problem claims were missed in total (miss rate × clean claims evaluated), because the sample's percentage can change and claims evaluated before 2026-12-04 were never drawn for.

- **Why now:** it estimates how many problem claims the Default Rules and BA Rules miss, and shows which kinds, so rules can be added or changed.
- **Why later too:** once the ML models exist, these reviews give them labels that are not limited to what the rules already catch (see [Limits of the whole system](ML_PLAN.md#limits-of-the-whole-system)).

## Logging and audit

App-wide work, not specific to claim review or ML (reviewed 2026-11-20). Items 1, 3 and 4 of the plan below are done; 2 and 5 are open.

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
5. **Coming work needs more.** ML results must record what produced them: each score carries its model version in `claim_ml_results`. No LLM is planned; if the optional LLM step is ever added ([ML_PLAN.md](ML_PLAN.md#the-optional-llm-step)), its prompts and outputs need the same treatment.

**Planned:**

| # | Change | Where |
|---|---|---|
| 1 | **Built 2026-12-02.** An `audit_events` table: one row per action (user, action, target, details, browser address for HTTP requests, time). The database refuses changes and deletions, and a user with audit rows cannot be deleted. It records logins (and failed logins, without what was typed), logouts, registration, password and account changes, admin changes to users, registration, NPPES, LEIE and fetch sources, rule adds, edits, switches and removals, and uploads (batch and counts, never file names). Admins see the latest 50 in an Audit Log panel on the Admin page. Claim views, member-detail reveals and "show original" are recorded since the claim page (2026-12-02). BA decisions and sign-offs are recorded since `claim_reviews` (2026-12-02), without their notes; queue takes and releases, opened claim reports and decisions exports since 2026-12-03. Reviews of random-audit claims (2026-12-04) are recorded like other decisions, with their reason; changes to the sample's percentage are recorded too. `Audit` in the web app lists every action. | Web app, new table |
| 2 | One log line per engine request: path, status, duration and claim count, never claim contents. The web app sends its request ID with each call, and the engine logs it. | Engine and web app |
| 3 | **Done 2026-11-29.** Keep log history: rotate the previous run's logs into `logs/previous/` instead of overwriting them. | `scripts/start.sh` |
| 4 | **Done 2026-11-29.** Keep the development debug level, and note in the README that `logs/` holds session tokens and claim IDs and must not be shared. | README |
| 5 | Not started: ML scores reach claims in ML Phase 3. Python training logs each run (model, version, data years, results); `claim_ml_results` records the model version behind every score on a claim. If the optional LLM step is ever added, it records each prompt, model and output with the BA Rule it concerned; it never sees claims. | `ml_service/` |
