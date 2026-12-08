# Model card: BillingPatternAnomalyModel, version 1

Status: **candidate** (saved 2026-12-07). Not used by the app. It becomes
*active* only after this card and the top-25 review are accepted, and it
reaches claims only in [ML Phase 3](../ML_PLAN.md#phase-3-scores-in-the-engine).
The `ml_model_versions` row records the same facts in machine form.

## What it does

It ranks each Medicaid billing provider by how unusual its **billing pattern**
over one year is compared with its peers: providers with the same NPPES
specialty, of the same kind (person or organisation), in the same state, or
nationwide when a state has fewer than 30. It gives each provider a score and
the reasons behind it, such as "paid 5.6 times what peers are paid for the
same codes".

## Intended use

- **Evidence for a business analyst (BA), never a decision.** A high score
  says a provider's billing is worth a look. It is not a finding of fraud or
  wrongdoing, and the wording must stay "unusual billing pattern".
- Planned use: when a claim is evaluated, the rules engine combines the
  billing provider's score with the rule results (Phase 3), and the claim page
  shows it with its reasons (Phase 4).
- **Not for:** judging an individual claim (it knows nothing about the claim
  itself), judging a provider with no score (*not assessed* is not low risk),
  or any use outside the development environment while it rests on real,
  named providers.

## Data

| | |
|---|---|
| Training data | HHS *Medicaid Provider Spending*, release 2026-02-09, calendar year **2023** (2024 is preliminary). SHA-256 in the version record. |
| Provider details | `nppes_providers` (taxonomy, person or organisation, state, enumeration date) |
| Checked against, never trained on | OIG LEIE (`leie_exclusions`), December 2026 list |
| Second year, for the stability check | 2022, same release |

The spending data has one row per billing provider, servicing provider,
procedure code and month: patients, claim lines and the amount Medicaid
**paid** (not charged). HHS leaves out every row with fewer than 12 patients.

## Who is scored

Of 359,578 billing providers in 2023, **275,545 are assessed** (98.1% of the
money). The rest are *not assessed*, each with its reason: fewer than 100
claim lines or 3 months of billing, nothing paid, fewer than 30 peers, no
specialty in NPPES, an invalid NPI, or not in NPPES. 2,370 peer groups.

## Inputs

Seven features per provider, each turned into a distance from its peer group
("how many peer spreads above the peer median"), counting only the direction
that deserves a look:

| Input | Meaning |
|---|---|
| size | the larger of patients and distinct procedure codes (counted once: they measure the same thing) |
| lines_per_patient | claim lines per patient |
| paid_vs_peers | money paid / what the peer median price per line would have paid for the same codes |
| peak_month_ratio | busiest month's claim lines / a typical month's |
| top_code_share | share of claim lines in the provider's top code |
| tenure_years | years since the NPI was issued; compared by rank and capped, so being new can add to a score but never lead it |

Choices made from the data, in development: prices are compared only on codes
whose peer median is at least $1 a line (many codes are paid $0 or cents); a
minimum spread stops tiny differences looking large where peers pile up on one
value; people and organisations are separate peer groups; the share of
top-level office visits (99205/99215) is not used, because HHS's suppression
of small rows makes most providers show none.

## Method

A single Isolation Forest (scikit-learn 1.9.1, 300 trees, fixed seed
20261207): it isolates providers whose combination of inputs is rare. The
score shown is `ml_score`, the provider's rank from 0 to 1 among assessed
providers. **It is not a probability.** Reasons are the inputs 3 or more peer
spreads from the median, largest first; a provider can rank high with none
(a combination of moderately unusual inputs). The same data always gives the
same model.

## Evaluation (2023)

Compared with a simple, fully explainable baseline: each feature's percentile
within the peer group.

| Check | Model | Baseline |
|---|---|---|
| Providers excluded on the LEIE after 2023 (102, NPI recorded): AUC, 95% range | **0.62** (0.56–0.67) | 0.58 (0.53–0.64) |
| … billing-related exclusions only (64) | 0.63 (0.55–0.70) | 0.59 (0.52–0.66) |
| Same check on 2022 (135 excluded after 2022) | 0.64 (0.59–0.69) | 0.59 (0.54–0.64) |
| Of 2022's top 1%, in 2023's top 1% again | **42%** | 32% |
| … in 2023's top 5% again | 73% | 60% |

- AUC is the chance that a provider excluded later outranks one never
  excluded (0.5 = chance). Neither score ever saw the LEIE. The model is ahead
  in every comparison, but the ranges overlap: the evidence is suggestive, not
  conclusive. Exclusions are few, arrive years late, and many are not about
  billing.
- The model is stable: 2022's model ranks 2023's providers almost exactly as
  2023's does (rank correlation 0.996).
- It finds what the baseline misses: 21% of its top 1% are not in the
  baseline's top 5%, and the providers only the model puts in its top 1%
  repeat the next year more often than those only the baseline does (35% vs
  25%).
- One of its top 25 on 2023 data was excluded on 2024-11-20 for a
  program-related conviction. One case is an anecdote, not evidence.

## Known limits

- **It leans towards organisations.** They are 70% of assessed providers and
  85% of its top 1%; 24 of its top 25 are organisations. They vary more than
  individuals, so this may be real rather than a flaw.
- **Very small providers can rank high:** 346 of the top 1% were paid under
  $10,000 in the year, where a handful of claims makes extreme ratios.
- **Scores are a year old or more.** They describe 2023 billing, and change
  only when the model is retrained on a new HHS release. It cannot see a
  provider whose billing changed recently.
- **Many providers are not assessed:** new ones, small ones, those missing
  from the HHS data, and those with too few peers.
- **Paid, not charged.** The data shows what Medicaid paid, so a provider
  billing high but paid normally looks normal.
- **Specialty is NPPES's primary taxonomy**, which can be out of date or too
  broad (for example, general clinics).
- Peer groups are shown as taxonomy codes; specialty names are not loaded.

## Review status

| Item | Status |
|---|---|
| Top-25 review (local report `ml_service/data/reports/evaluation-2023.md`, names providers) | **Not yet done** |
| This card accepted | Not yet |
| Marked `active` | No (after both of the above, and only for Phase 3) |

## Reproducing it

In `ml_service/`: `uv run claims-ml-features --year 2023`, then
`claims-ml-baseline`, `claims-ml-anomaly` and, with 2022 built the same way,
`claims-ml-evaluate --year 2023`; `claims-ml-save-version --version 1` saved
it. The version record (`ml_model_versions`, and
`ml_service/artifacts/billing-pattern-anomaly-v1.json`) holds the input files'
SHA-256 hashes, the library versions and every setting.
