# Seed data: the rule catalogue, the rule DSL text, the NPPES refresh
# settings row and a first admin user.
#
# How it runs
#   `mix ecto.setup` (and `mix ecto.reset`) runs this file, and so does
#   ../scripts/setup.sh. To run it by hand: `mix run priv/repo/seeds.exs`.
#
# Two tables, joined by `name`
#   rule_catalogue  - one row per rule the app knows about: its type
#                     ("Default Rule", "BA Rule", "ML Model"), status and
#                     UI flags. This is what the Rules page lists.
#   business_rules  - the DSL text the rules engine runs. Only rules with
#                     logic in the DSL have a row here (Default Rules and
#                     BA Rules). ML Models have no row.
#   At claim-check time Evaluator.gather_rules_text/0 joins the active
#   business_rules text and sends it to the engine.
#
# Running it again
#   Every insert is an upsert keyed on `name`, so re-running is safe and
#   adds no duplicates. It does overwrite these columns with the values below:
#     rule_catalogue: description, status
#     business_rules: rule_text, active
#   That undoes any status toggles or BA Rule edits made in the UI for
#   seeded rules. Rules created in the UI (names not in this file) are left
#   alone. The other catalogue flags (editable, removable, redundant,
#   db_access) are written only when a row is first inserted.
#
# What gets seeded (41 catalogue entries, 20 DSL rules)
#   Default Rules  23  can't be edited or removed in the UI. 13 always on;
#                      10 "Not connected": they need data not loaded yet
#                      (see docs/ML_PLAN.md, Default Rule candidates)
#   BA Rules        8  written by business analysts; editable
#   ML Models      10  "Not connected": no scoring service exists yet
#                      (the list and build order are in docs/ML_PLAN.md)
#
# To add a rule: give it a catalogue entry, plus a business_rules row with
# the same `name` if its logic is in the DSL.

alias MedicaidClaimsChecker.Repo
alias MedicaidClaimsChecker.Claims.BusinessRule
alias MedicaidClaimsChecker.Claims.RuleCatalogue
alias MedicaidClaimsChecker.Nppes.RefreshConfig

now = DateTime.utc_now() |> DateTime.truncate(:second)

# --- Rules removed or renamed ---
# Upserts never delete, so rows under these old names are removed here.
#   ExtremeAmounts (2026-11-20): redundant. Any claim over $1,000,000 also
#     matches ExcessiveTotalCharges (over $750,000), with the same verdict.
#   TaxonomyMismatchNewProvider (2026-11-20): renamed
#     MissingTaxonomyNewProvider; it checks for a missing taxonomy, not a
#     mismatch. A database with the old name has its rows renamed first, so
#     they keep their ids; the upserts below then set the text and status
#     as for every seeded rule.
import Ecto.Query, only: [from: 2]

for {old, new} <- [{"TaxonomyMismatchNewProvider", "MissingTaxonomyNewProvider"}],
    schema <- [RuleCatalogue, BusinessRule] do
  unless Repo.exists?(from r in schema, where: r.name == ^new) do
    Repo.update_all(from(r in schema, where: r.name == ^old), set: [name: new])
  end
end

for name <- ["ExtremeAmounts", "TaxonomyMismatchNewProvider"],
    schema <- [RuleCatalogue, BusinessRule] do
  Repo.delete_all(from r in schema, where: r.name == ^name)
end

# NPPES providers are not seeded: test claims use real NPIs from the NPPES
# registry the app imports (Nppes.Importer / Settings → NPPES refresh).

# --- BA Rules: DSL text (business_rules) ---
# The first BA Rule. Its catalogue entry is in ba_catalogue_entries below.
# (HighValueReview and InpatientMismatch, written with X12 loop paths, were
# deleted on 2026-11-16; they are in the Git history.)

rules = [
  %{
    name: "WeekendOfficeVisit",
    rule_text:
      """
      RULE weekend_office_visit
      DESCRIPTION \"Office visit on weekend with elevated amount\"
      WHEN financial.claim_amount > 500
           AND claim_details.facility_type_code IS NULL
           AND EXISTS line IN service_lines
               WHERE is_weekend(line.date_of_service) AND line.place_of_service = \"11\"
      THEN REQUIRE_REVIEW \"Weekend office visit requires verification\"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  BusinessRule,
  rules,
  on_conflict: {:replace, [:rule_text, :active, :updated_at]},
  conflict_target: [:name]
)

# --- Default Rules: catalogue entries (rule_catalogue) ---
# The UI can't edit or remove them. The DSL text for most of them is in
# default_business_rules further down. Two have no DSL text:
#   DuplicateClaims      not implemented yet, so "Not connected". It would
#                        need a database query (db_access: true), which the
#                        DSL can't do, so it is listed but never checks a
#                        claim.
#   NPPESProviderLookup  done in Elixir before the engine is called
#                        (Claims.validate_claim_providers, run from
#                        Evaluator), because it reads the NPPES table.

default_catalogue_entries = [
  %{
    name: "ImpossibleDates",
    description: "Rejects claims where any service line is dated before 1900",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "DuplicateClaims",
    description:
      "Detects duplicate claim submissions within 30 days for the same member and provider, including near-duplicates (same date and procedure, different amount)",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "MissingRequiredFields",
    description: "Ensures all mandatory X12 837 fields are present in the claim payload",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "InvalidProviderNPI",
    description: "Validates that the billing provider NPI is a 10-digit Luhn-valid number",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "NPPESProviderLookup",
    description:
      "Validates provider NPI exists in the NPPES national registry and was active on the date of service",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  RuleCatalogue,
  default_catalogue_entries,
  on_conflict: {:replace, [:description, :status, :updated_at]},
  conflict_target: [:name]
)

# --- BA Rules: catalogue entry for the first BA Rule ---
# The one row in `rules` at the top of the file.

ba_catalogue_entries = [
  %{
    name: "WeekendOfficeVisit",
    description: "Office visit on weekend with elevated amount requires verification",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  RuleCatalogue,
  ba_catalogue_entries,
  on_conflict: {:replace, [:description, :status, :updated_at]},
  conflict_target: [:name]
)

# --- Default Rules: more catalogue entries ---
# Catalogue entries only. The logic of each one is DSL text in
# default_business_rules just below, not code in the rules engine.

new_default_rules = [
  %{
    name: "FutureServiceDate",
    description: "Rejects claims where any service line's date of service has not yet occurred",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "InvalidNPIFormat",
    description: "Rejects claims where the billing provider NPI is not exactly 10 digits",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "MissingDiagnosisCodes",
    description: "Rejects claims that contain no diagnosis codes",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ExcessiveTotalCharges",
    description: "Flags claims with total charges exceeding $750,000 as potential fraud",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "PatientAgeOutOfRange",
    description: "Rejects claims where the patient age is negative or exceeds 130 years",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "InvalidServiceLine",
    description:
      "Sends a claim for review when a service line has a negative charge or no positive units",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ServiceEndBeforeStart",
    description: "Rejects claims where a service line's end date is before its start date",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "StatementEndBeforeStart",
    description: "Rejects institutional claims whose statement period ends before it starts",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ClaimTotalMismatch",
    description: "Rejects claims whose total charge does not equal the sum of their service line charges",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  # Not connected until their data is loaded: CMS tables, member
  # claim history, a query over a provider's claims, or a state setting. They have no DSL text yet.
  %{
    name: "UnitsOfServiceLimit",
    description:
      "Flags service lines whose units exceed the CMS limit for the procedure code (MUE); needs the CMS MUE table",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "UnbundledProcedurePair",
    description:
      "Flags procedure code pairs on one claim that CMS says must not be billed separately (NCCI edits); needs the CMS NCCI table",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "PlaceOfServiceMismatch",
    description:
      "Flags procedure codes billed at a place of service not valid for them; needs a CMS place-of-service table",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  # Done in Elixir before the engine is called (Claims.check_excluded_providers,
  # run from Evaluator), because it reads the leie_exclusions table.
  %{
    name: "ExcludedProvider",
    description:
      "Rejects claims whose provider NPI was on the OIG exclusion list (LEIE) on the date of service; matches by NPI only, which most LEIE entries lack",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  # Done in Elixir too (Claims.check_possible_excluded_providers): LEIE entries
  # without an NPI, matched by name and state to one NPPES individual
  # (Leie.Importer.match_names). It only asks for review.
  %{
    name: "PossibleExcludedProvider",
    description:
      "Flags for review claims whose provider NPI is the only NPPES individual with the name and state of an LEIE entry that has no NPI; a possible match, not confirmed",
    entry_type: "Default Rule",
    status: "Active",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "DoctorShopping",
    description:
      "Flags a member with prescriptions from many prescribers within 90 days; needs member claim history (patient data)",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "CardSharing",
    description:
      "Flags one member ID served in distant places on the same day; needs member claim history (patient data)",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "AgeSexProcedureMismatch",
    description:
      "Flags procedure or diagnosis codes that don't fit the patient's age or sex, such as a pregnancy code for a male patient; needs the CMS age and sex edit tables",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ImpossibleDay",
    description:
      "Flags a provider billing more than 24 hours of time-based services on one day, across all their claims; needs a query over the provider's claims",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "TimelyFiling",
    description:
      "Flags claims received after the state's filing deadline counted from the date of service; needs the state's deadline as a setting",
    entry_type: "Default Rule",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  RuleCatalogue,
  new_default_rules,
  on_conflict: {:replace, [:description, :status, :updated_at]},
  conflict_target: [:name]
)

# --- Default Rules: DSL text (business_rules) ---
# The logic for 12 of the 24 Default Rules; NPPESProviderLookup and
# DuplicateClaims are covered in the note on default_catalogue_entries,
# ExcludedProvider and PossibleExcludedProvider are done in Elixir, and the
# eight Not connected rules in
# new_default_rules have no DSL text yet. The engine gets this text together with
# the BA Rules' text (Evaluator.gather_rules_text/0).

default_business_rules = [
  %{
    name: "ImpossibleDates",
    rule_text:
      """
      RULE impossible_dates
      "Rejects claims where any service line is dated before 1900 (future dates are FutureServiceDate)"
      WHEN EXISTS line IN service_lines WHERE is_date_before(line.date_of_service, "1900-01-01")
      THEN REJECT "Impossible service date detected";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "MissingRequiredFields",
    rule_text:
      """
      RULE missing_required_fields
      "Ensures all mandatory fields are present in the claim payload"
      WHEN claim_id IS NULL
        OR provider.npi IS NULL
        OR patient.date_of_birth IS NULL
        OR financial.claim_amount IS NULL
      THEN REJECT "Missing required claim field";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "InvalidProviderNPI",
    rule_text:
      """
      RULE invalid_provider_npi
      "Validates that the billing provider NPI passes Luhn-10 checksum"
      WHEN provider.npi IS NOT NULL
        AND NOT is_valid_npi(provider.npi)
      THEN REJECT "Provider NPI fails Luhn-10 validation";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "FutureServiceDate",
    rule_text:
      """
      RULE future_service_date
      "Rejects claims where any service line's date of service has not yet occurred"
      WHEN EXISTS line IN service_lines WHERE is_future_date(line.date_of_service)
      THEN REJECT "Service date is in the future";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "InvalidNPIFormat",
    rule_text:
      """
      RULE invalid_npi_format
      "Rejects claims where the billing provider NPI is not exactly 10 digits"
      WHEN provider.npi IS NOT NULL
        AND NOT is_npi_format(provider.npi)
      THEN REJECT "Provider NPI is not a valid 10-digit number";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "MissingDiagnosisCodes",
    rule_text:
      """
      RULE missing_diagnosis_codes
      "Rejects claims that contain no diagnosis codes"
      WHEN COUNT(diagnosis_codes) = 0
      THEN REJECT "No diagnosis codes present on claim";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ExcessiveTotalCharges",
    rule_text:
      """
      RULE excessive_total_charges
      "Flags claims with total charges exceeding $750,000 as potential fraud"
      WHEN claim_totals.total_charges > 750000
      THEN FLAG_FRAUD "Total charges exceed $750K threshold";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "PatientAgeOutOfRange",
    rule_text:
      """
      RULE patient_age_out_of_range
      "Rejects claims where the patient age is negative or exceeds 130 years"
      WHEN patient.date_of_birth IS NOT NULL
        AND NOT is_age_valid(patient.date_of_birth, 0, 130)
      THEN REJECT "Patient age is out of valid range (0-130)";
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    # Units may be left out (an 837D sends SV3-06 only for a count over 1),
    # so they are checked only when present. A charge that is missing or
    # isn't a number, or units that aren't a number, leave this rule "not
    # checked", so such a claim is never called clean either.
    name: "InvalidServiceLine",
    rule_text:
      """
      RULE invalid_service_line
      DESCRIPTION "Service line with a negative charge or no positive units"
      WHEN EXISTS line IN service_lines
           WHERE line.charge_amount < 0 OR (line.units IS NOT NULL AND line.units <= 0)
      THEN REQUIRE_REVIEW "Service line charge or units are invalid"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    # A single-day line has no end date; the IS NOT NULL keeps such a line
    # from leaving the rule "not checked".
    name: "ServiceEndBeforeStart",
    rule_text:
      """
      RULE service_end_before_start
      DESCRIPTION "Service line ends before it starts"
      WHEN EXISTS line IN service_lines
           WHERE line.date_of_service_end IS NOT NULL
             AND is_date_before(line.date_of_service_end, line.date_of_service)
      THEN REJECT "Service line end date is before its start date"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    # Only 837I claims carry a statement period; on others the IS NOT NULL
    # is false and the rule doesn't match.
    name: "StatementEndBeforeStart",
    rule_text:
      """
      RULE statement_end_before_start
      DESCRIPTION "Statement period ends before it starts (837I)"
      WHEN claim_details.statement_to_date IS NOT NULL
           AND is_date_before(claim_details.statement_to_date, claim_details.statement_from_date)
      THEN REJECT "Statement end date is before the start date"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    # claim_totals.service_line_total is added to every claim just before
    # evaluation (Claims.PayloadBuilder), adding the line charges in exact
    # decimal. It is empty when a line's charge is missing or not a number,
    # which leaves this rule "not checked". > and < compare numbers; = and
    # != between two fields would compare their text ("220" vs "220.00").
    name: "ClaimTotalMismatch",
    rule_text:
      """
      RULE claim_total_mismatch
      DESCRIPTION "Claim total does not equal the sum of its line charges"
      WHEN financial.claim_amount > claim_totals.service_line_total
        OR financial.claim_amount < claim_totals.service_line_total
      THEN REJECT "Claim total does not equal the sum of its service line charges"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  BusinessRule,
  default_business_rules,
  on_conflict: {:replace, [:rule_text, :active, :updated_at]},
  conflict_target: [:name]
)

# --- ML Models: catalogue entries only (no business_rules rows) ---
# No ML scoring service exists yet, so these are "Not connected": shown in the
# catalogue, never run on claims.

ml_model_entries = [
  %{
    name: "BillingPatternAnomalyModel",
    description:
      "Detects statistically unusual billing sequences relative to provider peer group",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ProviderBehaviorRiskModel",
    description:
      "Scores provider fraud likelihood using tenure, claim volume, and amount patterns",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "DiagnosisProcedureConsistencyModel",
    description:
      "Flags diagnosis and procedure code pairs that rarely occur together in the claims this app has checked",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "UpcodingModel",
    description:
      "Compares a provider's mix of office and emergency-room visit levels (E/M codes) with peers of the same specialty and state",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "BillingSurgeModel",
    description:
      "Detects sudden jumps in a provider's billing, including new providers that bill heavily soon after enrolling",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ProviderNetworkModel",
    description:
      "Finds clusters of linked providers (billing and servicing pairs, shared addresses or officials) and their closeness to excluded providers",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ClaimAmountAnomalyModel",
    description:
      "Flags claims whose amounts are far from similar claims for the same procedure, specialty and state",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "ModifierUsageModel",
    description:
      "Compares a provider's use of billing modifiers such as 25 and 59 with peers",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "AnalystOutcomeModel",
    description:
      "Learns from analyst decisions which flagged claims are usually confirmed, to order the review queue",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "RuleEffectivenessModel",
    description:
      "Learns from analyst decisions which Default and BA Rules lead to confirmed findings, and suggests better limits",
    entry_type: "ML Model",
    status: "Not connected",
    editable: false,
    removable: false,
    redundant: false,
    db_access: true,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  RuleCatalogue,
  ml_model_entries,
  on_conflict: {:replace, [:description, :status, :updated_at]},
  conflict_target: [:name]
)

# --- BA Rules: more DSL text (business_rules) ---
# Their catalogue entries are in new_ba_catalogue_entries just below.

new_ba_rules = [
  %{
    name: "HighValueClaim",
    rule_text:
      """
      RULE high_value_claim
      DESCRIPTION "Claims exceeding $50,000 require manual review before payment"
      WHEN financial.claim_amount > 50000
      THEN REQUIRE_REVIEW "Claim exceeds high-value threshold — manual approval required"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "UnauthorizedProcedure",
    rule_text:
      """
      RULE unauthorized_procedure
      DESCRIPTION "High-value claim submitted without a valid authorization number"
      WHEN authorization.authorization_number IS NULL
           AND financial.claim_amount > 5000
      THEN REJECT "High-value claim lacks required authorization"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "NewProviderLargeSubmission",
    rule_text:
      """
      RULE new_provider_large_submission
      DESCRIPTION "Large claim from a provider credentialed less than 90 days ago"
      WHEN provider.tenure_days < 90
           AND financial.claim_amount > 10000
      THEN REQUIRE_REVIEW "Large submission from newly credentialed provider"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "SuspiciouslyLowCharge",
    rule_text:
      """
      RULE suspicious_low_charge
      DESCRIPTION "Charge below $5 may indicate billing manipulation or data error"
      WHEN financial.claim_amount < 5
      THEN FLAG_FRAUD "Suspiciously low charge — possible billing manipulation"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "HighComplexityERVisit",
    rule_text:
      """
      RULE high_complexity_er_visit
      DESCRIPTION "High-complexity ER visit (99285) with elevated charges requires clinical review"
      WHEN financial.claim_amount > 10000
           AND EXISTS line IN service_lines
             WHERE line.procedure_code IS NOT NULL AND line.procedure_code = "99285"
      THEN REQUIRE_REVIEW "High-complexity ER — clinical validation required"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  BusinessRule,
  new_ba_rules,
  on_conflict: {:replace, [:rule_text, :active, :updated_at]},
  conflict_target: [:name]
)

# --- BA Rules: catalogue entries for new_ba_rules above ---

new_ba_catalogue_entries = [
  %{
    name: "HighValueClaim",
    description: "Flag claims exceeding $50,000 for mandatory manual review before payment",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "UnauthorizedProcedure",
    description: "Reject high-value claims ($5k+) that have no authorization number on file",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "NewProviderLargeSubmission",
    description:
      "Review large submissions ($10k+) from providers credentialed fewer than 90 days",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "SuspiciouslyLowCharge",
    description: "Flag claims billed under $5 as potential billing manipulation or data error",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "HighComplexityERVisit",
    description:
      "Require clinical review for high-complexity ER visits (99285) exceeding $10,000",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  RuleCatalogue,
  new_ba_catalogue_entries,
  on_conflict: {:replace, [:description, :status, :updated_at]},
  conflict_target: [:name]
)

# --- BA Rules: provider taxonomy checks ---
# DSL text first, then the matching catalogue entries. They read the
# billing provider's taxonomy code (837 loop 2000A, PRV segment).

taxonomy_ba_rules = [
  %{
    name: "MissingProviderTaxonomy",
    rule_text:
      """
      RULE missing_provider_taxonomy
      DESCRIPTION "Flag claims missing provider taxonomy code for specialty verification"
      WHEN billing_provider.taxonomy IS NULL
           AND financial.claim_amount > 1000
      THEN REQUIRE_REVIEW "Provider taxonomy code missing — cannot validate specialty"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "MissingTaxonomyNewProvider",
    rule_text:
      """
      RULE missing_taxonomy_new_provider
      DESCRIPTION "New provider with missing taxonomy on high-value claim is high risk"
      WHEN billing_provider.taxonomy IS NULL
           AND provider.tenure_days < 90
           AND financial.claim_amount > 5000
      THEN FLAG_FRAUD "New provider with no taxonomy code submitting high-value claim"
      END
      """
      |> String.trim(),
    active: true,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  BusinessRule,
  taxonomy_ba_rules,
  on_conflict: {:replace, [:rule_text, :active, :updated_at]},
  conflict_target: [:name]
)

taxonomy_ba_catalogue_entries = [
  %{
    name: "MissingProviderTaxonomy",
    description:
      "Flag claims over $1,000 that are missing the provider taxonomy code from PRV segment",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  },
  %{
    name: "MissingTaxonomyNewProvider",
    description:
      "Flag new providers (<90 days) submitting $5k+ claims without taxonomy as potential fraud",
    entry_type: "BA Rule",
    status: "Active",
    editable: true,
    removable: true,
    redundant: false,
    db_access: false,
    inserted_at: now,
    updated_at: now
  }
]

Repo.insert_all(
  RuleCatalogue,
  taxonomy_ba_catalogue_entries,
  on_conflict: {:replace, [:description, :status, :updated_at]},
  conflict_target: [:name]
)

# --- NPPES refresh settings ---
# Creates the single settings row (weekly auto-refresh by default) if it
# doesn't exist. An existing row, and any changes made in Settings, are kept.
RefreshConfig.get_or_create()

# --- First admin user ---
# Created only while the database has no admin, so it never comes back once
# real admins exist. SEED_ADMIN_EMAIL and SEED_ADMIN_USERNAME choose the
# account. Development and tests use a known password; anywhere else it comes
# from SEED_ADMIN_PASSWORD, or a random one is printed once.
alias MedicaidClaimsChecker.Accounts

unless Enum.any?(Accounts.list_users(), & &1.is_admin) do
  dev_or_test? = Code.ensure_loaded?(Mix) and Mix.env() in [:dev, :test]
  email = System.get_env("SEED_ADMIN_EMAIL") || "admin@example.com"
  username = System.get_env("SEED_ADMIN_USERNAME") || "admin"

  password =
    System.get_env("SEED_ADMIN_PASSWORD") ||
      if(dev_or_test?,
        do: "AdminPassword123!",
        else: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      )

  case Accounts.register_admin(%{
         email: email,
         password: password,
         username: username,
         first_name: "Admin",
         last_name: "User"
       }) do
    {:ok, _} ->
      IO.puts("Admin user created: #{email} / #{password}")

    {:error, changeset} ->
      IO.puts(
        "No admin created: #{inspect(changeset.errors)}. " <>
          "Set SEED_ADMIN_EMAIL and SEED_ADMIN_USERNAME to unused values, or make an existing user an admin."
      )
  end
end
