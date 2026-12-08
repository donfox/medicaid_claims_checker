# Configuration

Every setting the app reads, where it is read, and its default. Settings are
environment variables unless noted. For local development none of them need
setting: `scripts/start.sh` and the development config supply working defaults.

## Shared by both services

| Variable | Default | What it does |
|---|---|---|
| `RULE_ENGINE_SECRET` | `dev-secret-change-in-production` in development (set by `scripts/start.sh` and `config/runtime.exs`) | The shared secret the web app sends to the engine as a Bearer token. Both services must have the same value. The engine refuses every request except `/api/health` when it is unset; the web app will not start in production without it. |

## Rules engine

All read once, at startup, by `rules_engine/app/Main.hs` (the ML settings
through `loadEngineConfig` in `src/Claims/Pipeline.hs`). Restart the engine
after changing any of them.

| Variable | Default | What it does |
|---|---|---|
| `ENGINE_HOST` | `127.0.0.1` | Address to listen on. Without TLS only a loopback address is allowed. |
| `ENGINE_PORT` | `8080` | Port to listen on. |
| `RULE_ENGINE_TLS_CERT`, `RULE_ENGINE_TLS_KEY` | unset | Certificate and key files. With both set the engine serves HTTPS and may listen on any address. See [rules_engine/README.md](../rules_engine/README.md#listening-and-tls); `rules_engine/gen-dev-tls.sh` makes a development certificate. |
| `ENGINE_RATE_LIMIT` | `1000` | Most requests one client IP may make per 60 seconds; `/api/health` is not counted. All of the web app's requests come from one address; 1000 covers ten 15,000-claim batches at once. When the limit is reached, the web app waits the engine's `Retry-After` time and sends the chunk again, up to three times. `scripts/test.sh` raises it for its own engine. |
| `ML_SCORER_URL` | unset | An external ML scorer that `/api/evaluate` calls (not part of the ML plan since 2026-12-07; see below). Unset, a fixed stand-in score is used. Must be `https://`; private and cloud-metadata addresses are refused. |
| `ML_TIMEOUT_MS` | `120` | How long to wait for the scorer, in milliseconds. Too short for a real model service; raise it when one is added. |
| `ALLOW_ML_TEST_OVERRIDE` | unset | When `true`, a claim containing `"_mlStatus": "error"` skips the scorer as if it had failed. For tests only. |

The web app uses only `/api/batch-evaluate`, which never calls the ML scorer, so the
ML settings do not affect the app today. The ML plan does not use them either: since
2026-12-07 ML scores are trained in Python, looked up by the web app and sent to the
engine with each claim ([ML_PLAN Phase 3](ML_PLAN.md#phase-3-scores-in-the-engine)).

## Web app

Read by `web_app/config/runtime.exs` unless noted.

### Always

| Variable | Default | What it does |
|---|---|---|
| `RULE_ENGINE_URL` | `http://localhost:8080` | Where the engine is: scheme, host and port only (a trailing `/` is allowed). Use `https://` when the engine serves TLS. The web app will not start with a plain `http://` URL to a host other than `localhost`, `127.0.0.1` or `::1`, or with a username, password, path, query or fragment in the URL. It logs the engine's address at startup. |
| `RULE_ENGINE_CA_CERT` | unset | CA certificate file that signed the engine's certificate. When set, the web app accepts only certificates signed by this CA, not the public ones. Recommended in production; see [Encryption in production](#encryption-in-production). |
| `SFTP_HOST`, `SFTP_USERNAME`, `SFTP_PASSWORD`, `SFTP_PORT` | unset; port `22` | Default SFTP connection for fetch sources. A source's own address and saved credentials take priority. |
| `PORT` | `4000` | Port the web app listens on (development and production). |
| `SEED_ADMIN_EMAIL`, `SEED_ADMIN_USERNAME` | `admin@example.com`, `admin` | The account the database seeds create when no admin exists. |
| `SEED_ADMIN_PASSWORD` | `AdminPassword123!` in development and tests; otherwise a random password, printed once | Its password. See [ADMIN_GUIDE.md](ADMIN_GUIDE.md#the-first-admin). |

### Production only

The web app will not start in production without the first three.

| Variable | Default | What it does |
|---|---|---|
| `DATABASE_URL` | none (required) | The database, as `ecto://USER:PASS@HOST/DATABASE`. |
| `SECRET_KEY_BASE` | none (required) | Signs and encrypts cookies. Make one with `mix phx.gen.secret`. |
| `CLOAK_KEY` | none (required) | Key that encrypts saved fetch-source credentials, base64 of 32 random bytes. Changing it makes saved credentials unreadable. |
| `PHX_HOST` | `example.com` | Public host name used in generated links. |
| `PHX_SERVER` | unset | Set to start the web server in a release. |
| `POOL_SIZE` | `10` | Database connections. |
| `ECTO_IPV6` | unset | `true` or `1` to reach the database over IPv6. |
| `DNS_CLUSTER_QUERY` | unset | DNS name for clustering several app nodes. |

### Settings in the config files

These are not environment variables; they live in `web_app/config/`.

| Setting | Where | What it does |
|---|---|---|
| `allow_test_resubmission: true` | `dev.exs` | Shows the "Test upload: allow re-submission" checkbox on Manual Upload. Development only. |
| Cloak development key | `dev.exs`, `test.exs` | A fixed, all-zero key so development and tests work without `CLOAK_KEY`. Never use it in production. |
| Oban `batch_evaluation` queue | `config.exs` | One concurrent batch evaluation per CPU core, matching the engine's worker pool, and at most ten, so that full batches stay within the engine's rate limit (`ENGINE_RATE_LIMIT`). |
| `:remote_fetcher` | `config.exs` | Scheduled fetches: download timeout (60 s), largest file (`max_file_size_bytes`, 100 MB), largest unpacked zip (`max_unzipped_bytes`, 100 MB; uploads too) and the file extensions read (`.x12`, `.edi`, `.txt`). |
| `:config_poller` | `config.exs` | Re-reads the fetch sources and schedules every 60 seconds and updates the scheduled fetch jobs. |

### Encryption in production

Web app to engine is covered above: plain HTTP only on the same machine, HTTPS otherwise. When the engine runs on its own host, also firewall its port so only the web app's host can reach it; the engine checks the shared secret but keeps no list of allowed clients.

The web app sends the engine full claims, patient details included, and the shared secret. It checks the form of `RULE_ENGINE_URL` but cannot tell a wrong `https://` host from the right one, so a mistaken value would send that data elsewhere. To guard against this, give the engine a certificate from an internal CA and set `RULE_ENGINE_CA_CERT` to that CA. The web app then trusts only that CA, so a connection to any other host fails before anything is sent. With `RULE_ENGINE_CA_CERT` unset, any server with a publicly trusted certificate is accepted. The startup log line `Rules engine: ...` shows the address in use and which of the two applies.

Two other connections are left to the deployment:

- **Browser to web app.** In production the web app redirects to HTTPS and sends HSTS (`force_ssl` in `config/prod.exs`), and builds `https://` links, but it listens on plain HTTP on `PORT` and holds no certificate. Put a TLS-terminating reverse proxy or load balancer in front of it, and do not expose `PORT` directly.
- **Web app to the database.** No TLS is configured for the database connection. That is fine when Postgres runs on the same machine. If it runs on another host, turn on TLS for the Repo (`ssl:` options in `config/runtime.exs`) and on the database server.

## Scripts

| Script | Options | Notes |
|---|---|---|
| `scripts/setup.sh` | none | Builds the engine, installs the web app's dependencies, creates, migrates and seeds the database. Safe to run again. |
| `scripts/start.sh` | `--install`, `--backend`, `--frontend`, `--foreground` (`-f`) | Starts both services, or one. Frees ports 4000 and 8080 first. Logs go to `logs/`. |
| `scripts/test.sh` | use-case IDs, such as `R5 N7` | Starts its own engine on `TEST_ENGINE_PORT` (default `8092`) and runs the frontend use-case tests. |
