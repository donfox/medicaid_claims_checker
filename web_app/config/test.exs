import Config

# Only in tests, remove the complexity from the password hashing algorithm
config :bcrypt_elixir, :log_rounds, 1

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :medicaid_claims_checker, MedicaidClaimsCheckerWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "OUSZpXgWfdVui+SaauV/FdI48KGr0dWpD1UoDeYvVEWp2F50ScwJFUZNs2q4a9w0",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Retry a rate-limited (429) engine call at once instead of after Retry-After.
config :medicaid_claims_checker, :engine_rate_limit_wait_ms, 0

# No random audit sample unless a test sets a percentage: a random pick would
# make other tests' queues unpredictable (MedicaidClaimsChecker.Reviews).
config :medicaid_claims_checker, :audit_sample_default_percent, 0

config :medicaid_claims_checker, MedicaidClaimsChecker.Vault,
  ciphers: [
    default:
      {Cloak.Ciphers.AES.GCM,
       tag: "AES.GCM.V1", key: Base.decode64!("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")}
  ]

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Configure database for tests
config :medicaid_claims_checker, MedicaidClaimsChecker.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "medicaid_claims_checker_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

# Skip async evaluation in tests — evaluation is tested directly via Evaluator
config :medicaid_claims_checker, skip_async_evaluation: true

# Scheduled work reads the database outside the test sandbox: a crash-looping
# ConfigPoller could take down the application supervisor (and the Repo)
# mid-suite, and the NPPES timer could start a real download.
config :medicaid_claims_checker, :config_poller, enabled: false
config :medicaid_claims_checker, MedicaidClaimsChecker.Nppes.RefreshWorker, scheduled: false
config :medicaid_claims_checker, MedicaidClaimsChecker.Leie.RefreshWorker, scheduled: false

config :medicaid_claims_checker, Oban, testing: :inline

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Compile the development-only routes (the LiveDashboard) so tests can
# check they are for admins only.
config :medicaid_claims_checker, dev_routes: true
