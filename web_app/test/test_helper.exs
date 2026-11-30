# :integration and :use_case tests need the rules engine running; see
# test/use_cases/ and scripts/test.sh at the repo root.
ExUnit.start(exclude: [:integration, :use_case])
Ecto.Adapters.SQL.Sandbox.mode(MedicaidClaimsChecker.Repo, :manual)
