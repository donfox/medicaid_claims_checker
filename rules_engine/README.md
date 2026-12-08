# Medicaid Claims Checker Rules Engine

Rules engine, in Haskell. It parses claim-checking rules written in a domain-specific language (DSL) and evaluates them against JSON claims. Its results are recommendations for a business analyst (BA), who decides.

## Features

- Domain-Specific Language (DSL) for claim-checking rules
- Parser for business-analyst-friendly syntax
- Predicate evaluator for rule matching against JSON claim documents
- HTTP API server for rule parsing, evaluation, and redundancy checks
- Support for complex predicates (AND, OR, NOT, EXISTS, FORALL, COUNT, BETWEEN)
- Named quantifier variables for nested quantifier correlation (`EXISTS x IN path WHERE ...`)
- Domain predicates (`claim.has_diagnosis`, `claim.has_procedure`)
- Text predicates: `CONTAINS` and `MATCHES` (POSIX regex via regex-tdfa — linear time, invalid patterns rejected at parse time)
- Parser checked by QuickCheck round-trip properties against a test-only pretty-printer
- Redundancy detection across rule sets: exact duplicate, subsumption (one rule covers another with the same action), shadowed (the same, but a different action: a conflict) and condition overlap

## Module Overview

| Module | Purpose |
|---|---|
| `Claims.Syntax` | AST types for rules, predicates, actions, field references, and evaluation results |
| `Claims.Parser` | Parsec-based DSL parser |
| `Claims.Evaluator` | Evaluate rules against generic JSON claim payloads, and summarise them in a report |
| `Claims.PolicyCombiner` | Merge DSL results with ML scoring into a combined policy envelope |
| `Claims.RedundancyChecker` | Detect redundant rules: exact duplicates, condition overlap, and subsumption |
| `Claims.MLClient` | HTTP client for an external ML scorer (used only by `/api/evaluate`), its result types and its settings. The ML plan no longer calls a scorer: scores will arrive with each claim ([ML_PLAN Phase 3](../docs/ML_PLAN.md#phase-3-scores-in-the-engine)) |
| `Claims.Pipeline` | One claim evaluation end to end: rules, timeout, ML score, combined decision; and the evaluation request type |
| `Claims.ListenConfig` | Which host, port and TLS files the server uses, from the environment |

The server itself is in `app/`:

| Module | Purpose |
|---|---|
| `Main` | Startup: settings, worker pool, TLS |
| `Middleware` | Rate limit and shared-secret auth, applied to every request |
| `Routes` | HTTP routing and the request handlers |

Tests mirror this layout: `test/Claims/<Module>Spec.hs` tests `src/Claims/<Module>.hs`. The others in `test/`: `ParserProps.hs` (QuickCheck round-trip properties of the parser), `Claims/Pretty.hs` (the test-only printer they use), `BusinessRulesSpec.hs` (the business rules against sample claims), and `AppSpec.hs` (the HTTP layer in `app/`: auth, rate limit and routing, run on WAI requests without a server; the test suite compiles `app/` for it). `Spec.hs` runs them all. `test/fixtures/` holds two rule files the parser tests read: every rule in `valid_rules.dsl` must parse, and every rule in `faulty_rules.dsl` must be rejected.

## Building

Run from the `rules_engine` directory:

```bash
stack build
```

From repository root, equivalent:

```bash
stack --stack-yaml rules_engine/stack.yaml build
```

## Testing

Run from the `rules_engine` directory:

```bash
stack test
```

These tests build their inputs in the tests themselves, plus the two rule
files in `test/fixtures/`, so they need no database, web app or network.

The shared test files in `../test_data` reach the engine through the
end-to-end tests, which send every test claim to a real engine:

- `../scripts/test.sh` starts its own engine on a spare port and uploads each
  file through the app.
- `mix run --no-start ../test_data/tools/verify.exs`, run from `web_app`,
  sends the same files to the engine at `RULE_ENGINE_URL` (by default the one
  `scripts/start.sh` runs on port 8080).

## Running

Run from the `rules_engine` directory:

```bash
stack run
```

From repository root, equivalent:

```bash
stack --stack-yaml rules_engine/stack.yaml run
```

The server starts on `http://127.0.0.1:8080`. Every request except
`/api/health` needs `Authorization: Bearer $RULE_ENGINE_SECRET`.
`/api/health` is left open, and not rate-limited, on purpose so monitoring
can reach it without the secret. It answers only `{"status":"healthy"}`,
which tells a caller no more than the `401` any other request gets: that
the engine is running. Responses carry no `Server` header, so they do not
name the web server or its version.

### Listening and TLS

| Variable | Default | Meaning |
|---|---|---|
| `ENGINE_HOST` | `127.0.0.1` | Address to listen on |
| `ENGINE_PORT` | `8080` | Port to listen on |
| `RULE_ENGINE_TLS_CERT`, `RULE_ENGINE_TLS_KEY` | unset | Certificate and key files; when both are set the engine serves HTTPS |

Without a certificate the engine serves plain HTTP and only on a loopback
address (`127.0.0.1`, `localhost`, `::1`). Setting `ENGINE_HOST` to anything
else without the two TLS variables stops the server at startup, so the shared
secret and claim data never cross a network in cleartext.

When the web app and the engine run on the same machine, nothing needs setting.
When they run on different machines:

1. On the engine host, set `ENGINE_HOST=0.0.0.0` (or the interface address)
   and the two TLS variables.
2. On the web app's host, set `RULE_ENGINE_URL=https://<engine-host>:8080`
   and `RULE_ENGINE_CA_CERT` to the CA file that signed the engine's
   certificate. Use a certificate from an internal CA: with
   `RULE_ENGINE_CA_CERT` set, the web app trusts only that CA, so a mistaken
   `RULE_ENGINE_URL` fails at connection instead of sending claims to another
   host. A certificate from a public CA also works without
   `RULE_ENGINE_CA_CERT`, but then any host with a public certificate is
   accepted (see [docs/CONFIGURATION.md](../docs/CONFIGURATION.md#encryption-in-production)).
3. Firewall the engine's port so only the web app's host can reach it. The
   engine has no list of allowed clients of its own: once it listens on a
   network address, any machine that can reach the port can try the shared
   secret, limited only by the per-address rate limit.

### Other settings

| Variable | Default | Meaning |
|---|---|---|
| `RULE_ENGINE_SECRET` | unset | Shared secret the web app sends as a Bearer token. When unset, every request except `/api/health` is refused |
| `ENGINE_RATE_LIMIT` | `1000` | Most requests one address may make in 60 seconds, from 1 to 10,000,000. `scripts/test.sh` raises it for its own engine |
| `ML_SCORER_URL` | unset | An external ML scorer, used only by `/api/evaluate` (not part of the ML plan since 2026-12-07). It must start with `https://` and may not name a private, loopback or cloud-metadata address. When unset or refused, the engine uses a neutral stand-in score |
| `ML_TIMEOUT_MS` | `120` | Milliseconds to wait for that scorer |
| `ALLOW_ML_TEST_OVERRIDE` | unset | For tests only: `true` lets a claim's `_mlStatus: "error"` field simulate a scoring failure |

`gen-dev-tls.sh [host ...]` writes a development CA (`priv/tls/ca.pem`, for
`RULE_ENGINE_CA_CERT`) and an engine certificate signed by it (`cert.pem`,
`key.pem`) covering `localhost`, `127.0.0.1` and any hosts given. The web app
rejects a lone self-signed certificate even when told to trust it, so use a
CA-signed one.

## API Endpoints

| Endpoint | Method | Description |
|---|---|---|
| `/api/health` | GET | Health check |
| `/api/parse-rule` | POST | Parse DSL rule text and return AST |
| `/api/evaluate` | POST | Evaluate rules against a JSON claim payload |
| `/api/batch-evaluate` | POST | Evaluate one ruleset against many claim payloads |
| `/api/check-redundancy` | POST | Compare a new rule with existing rules for duplicates, overlap and conflicts |

## Risk Scoring

The web app's claim page (`/claims/:id`, opened from Jobs History or the review queue) shows, per evaluated claim, the number of rules triggered, a weighted score (computed by the web app from the matched actions), the overall risk level, the triggered rules, and any rules that could not be checked.

### Overall risk level

A classification derived from the *actions* of the matched rules, not just their count. The `determineRiskLevel` function in `Evaluator.hs` computes it, looking inside composite actions:

| Level | Condition |
|---|---|
| CriticalRisk | Any matched rule has `REJECT` or `FLAG_FRAUD` |
| HighRisk | Any matched rule has `REQUIRE_REVIEW`, or a `RISK_SCORE` of 70 or more |
| LowRisk | Anything else |

The app counts HighRisk and CriticalRisk claims as flagged for BA review. The engine has no `MediumRisk` level; the app still displays one found in an older stored report. A claim can trigger several rules and remain LowRisk if none of them asks for review or scores 70 or more.

### Rules not checked

A rule whose condition depends on missing or unusable data does not match. Its result has `resultUndecided: true` and its `resultDetails` names the fields that were missing or unusable, the report's `undecidedRules` counts such rules, and the app lists them as not checked instead of calling the claim clean. See [Missing data](../docs/SYNTAX_GUIDE.md#missing-data) in the Syntax Guide.

### A claim that times out is not assessed

Each claim has a 30-second limit. When a claim exceeds it, `/api/batch-evaluate` returns `{"claimIndex": i, "error": "evaluation timed out after 30 s", "reason": "timeout"}` for that claim, with no `report`. The rest of the batch is unaffected. `reason` is a short code for programs; `error` is the message for people. The web app stores such a claim with status `not_assessed` and the message, and never as clean: Jobs History shows it as NOT ASSESSED with the reason, counts it separately, and says a BA must review it. A provider (NPPES) rejection on the same claim is still shown. Any per-claim `error` is treated the same way, with or without a `reason`.

### Known limitation: the engine keeps working after the web app stops waiting

The web app waits up to 120 seconds for each chunk of 200 claims. If it gives up, the engine does not notice: it finishes evaluating that chunk anyway, and the result is thrown away. In the worst case, 200 claims each running into the 30-second limit on 10 workers, that is about 10 minutes of engine time spent on nothing. No real claim has come near the limit, so this is not fixed. If slow claims ever appear, stop a batch's remaining work when its connection closes.

## How the Engine Checks a Batch of Claims

What happens to one `POST /api/batch-evaluate` request from the web app. GitHub
draws the chart below; in VS Code, the markdown preview needs the
*Markdown Preview Mermaid Support* extension.

```mermaid
flowchart TD
    IN(["The web app sends<br/><b>POST /api/batch-evaluate</b><br/>rule text + up to 500 claims"])

    subgraph S1["①&nbsp;Check&nbsp;the&nbsp;request&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;"]
        RL{"Under the rate limit?<br/>1,000 requests a minute<br/>per address"}
        AU{"Correct shared secret?<br/>RULE_ENGINE_SECRET"}
        SZ{"Valid JSON, at most<br/>10 MB, 500 claims and<br/>512 KB of rule text?"}
    end

    subgraph S2["②&nbsp;Parse&nbsp;the&nbsp;rules&nbsp;once&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;"]
        PR{"Every rule valid?<br/>at most 200 rules"}
        AST["A list of rules, each with<br/>name · LET values ·<br/>WHEN condition · THEN action"]
    end

    subgraph S3["③&nbsp;Check&nbsp;every&nbsp;claim&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;"]
        CL["Take a claim<br/>one claim per CPU core at a time<br/>30-second limit per claim"]
        RU["Take the next rule<br/>look up its LET values,<br/>then work out its WHEN condition<br/>against the claim's JSON"]
        TV{"The condition is…"}
        YES["<b>Yes</b> — matched<br/>record the THEN action"]
        NO["<b>No</b> — not matched"]
        UNK["<b>Unknown</b> — not checked<br/>record which data was missing"]
        MORE{"More rules?"}
        RK["Set the claim's risk level<br/><b>Critical</b>: any REJECT or FLAG_FRAUD<br/><b>High</b>: any REQUIRE_REVIEW or score ≥ 70<br/><b>Low</b>: anything else"]
    end

    OUT(["Send back one report per claim<br/>each rule's result · counts ·<br/>risk level · summary line<br/>or an error, e.g. timed out"])

    E429["429 Too Many Requests"]
    E401["401 Unauthorized"]
    E400["400 Bad Request<br/>with the reason"]

    IN --> RL
    RL -- yes --> AU
    RL -- no --> E429
    AU -- yes --> SZ
    AU -- no --> E401
    SZ -- yes --> PR
    SZ -- no --> E400
    PR -- yes --> AST
    PR -- "no: the whole<br/>request fails" --> E400
    AST --> CL --> RU --> TV
    TV --> YES
    TV --> NO
    TV --> UNK
    YES --> MORE
    NO --> MORE
    UNK --> MORE
    MORE -- yes --> RU
    MORE -- no --> RK
    RK -- "every claim done" --> OUT

    classDef err fill:#fde8e8,stroke:#b42318,color:#7a1a12
    classDef good fill:#e7f4ea,stroke:#1e7b34,color:#14532d
    classDef unk fill:#fff6db,stroke:#a15c00,color:#6b3d00
    classDef io fill:#e8eefc,stroke:#1d4ed8,color:#1e3a8a
    class E429,E401,E400 err
    class YES good
    class UNK unk
    class IN,OUT io
    style S1 fill:#f6f7f9,stroke:#9aa3af,color:#1f2937
    style S2 fill:#f6f7f9,stroke:#9aa3af,color:#1f2937
    style S3 fill:#f6f7f9,stroke:#9aa3af,color:#1f2937
    classDef default fill:#eef2ff,stroke:#6366f1,color:#1e1b4b
    linkStyle default stroke:#6b7280,stroke-width:1.5px
```

| Step | Where the code is |
|---|---|
| ① Check the request | `app/Middleware.hs` (rate limit, shared secret), then in `app/Routes.hs`: `withJsonBody` (10 MB body limit, valid JSON, shared by every endpoint) and `handleBatchEvaluate` (500 claims, 512 KB of rule text) |
| ② Parse the rules once | `loadRules` in `src/Claims/Parser.hs`, building the types in `src/Claims/Syntax.hs` |
| ③ Check every claim | `evaluateClaim` (the 30-second limit) in `src/Claims/Pipeline.hs`; `evaluateSimpleJson`, `evaluateRuleSimple`, `evaluateWithEnv` and `determineRiskLevel` in `src/Claims/Evaluator.hs` |

The rules are parsed on every request and run directly against the claim
JSON; no Haskell code is generated. A claim that runs past 30 seconds gets an
error entry instead of a report, and the rest of the batch carries on.

**Unknown** is what keeps missing data from rejecting a claim by accident: a
rule fires only on a definite Yes. `Unknown AND No` is No and
`Unknown OR Yes` is Yes, as in SQL. See [Rules not checked](#rules-not-checked)
above.

The batch path does not use the ML score. `PolicyCombiner` and `MLClient`
run only for the single-claim `/api/evaluate`.

## A Worked Example

One rule and one claim, traced through the engine. The JSON below is real
output from `/api/parse-rule` and `/api/batch-evaluate`.

The rule:

```
RULE HighAmount "Claim over $10,000"
WHEN claim.amount > 10000
THEN FLAG_FRAUD "Unusually large amount";
```

**1. Parse.** `Claims.Parser.parseRules` turns the text into a list of
`Rule` values, or a `ParseError` (its type is `Either ParseError [Rule]`).
After this step the text is no longer used; the engine works on the tree.
`/api/parse-rule` returns that tree as JSON:

```json
{
  "ruleName": "HighAmount",
  "ruleDescription": "Claim over $10,000",
  "ruleBindings": [],
  "ruleCondition": {
    "tag": "Compare",
    "contents": ["GT", ["claim", "amount"], {"tag": "NumberValue", "contents": 10000}]
  },
  "ruleAction": {"tag": "FlagFraud", "contents": "Unusually large amount"}
}
```

`Compare GT ["claim","amount"] (NumberValue 10000)` is one node of the
`Predicate` type in `Claims.Syntax`. A rule with `AND`, `OR` or `NOT` gives a
tree of such nodes, for example `And (Compare …) (Not (IsNull …))`.

**2. Evaluate.** For the claim `{"claim": {"amount": 15000}}`,
`Claims.Pipeline.evaluateClaim` runs `Claims.Evaluator.evaluateSimpleJson`
under the 30-second limit. It checks every rule; there is no stop at the
first match. For each rule, `evaluateWithEnv` walks the condition tree:

- `lookupNumber` follows the path `claim` → `amount` in the claim and finds
  15000. A missing or non-numeric value would give `Unknown`, naming the
  field, instead of a number.
- `applyOp GT` compares 15000 with 10000: `Yes`.
- A `Yes` means the rule matched, so its action is recorded in a
  `RuleResult`.

**3. Report.** `determineRiskLevel` reads the matched actions:
`FLAG_FRAUD` gives `CriticalRisk` (see [Overall risk level](#overall-risk-level)).
`generateSummary` writes the summary line. The reply:

```json
{
  "batchResults": [
    {
      "claimIndex": 0,
      "report": {
        "results": [
          {
            "resultRuleName": "HighAmount",
            "resultMatched": true,
            "resultUndecided": false,
            "resultAction": {"tag": "FlagFraud'", "contents": "Unusually large amount"},
            "resultDetails": "Rule matched: Claim over $10,000"
          }
        ],
        "totalRules": 1,
        "matchedRules": 1,
        "undecidedRules": 0,
        "overallRisk": "CriticalRisk",
        "summary": "Evaluated 1 rules, 1 matched. Overall risk: CriticalRisk"
      }
    }
  ],
  "totalClaims": 1
}
```

The same `Action` is tagged `FlagFraud` in the parsed rule but `FlagFraud'`,
with a prime, in results. The prime is added when a result is written as JSON,
a leftover from when results used a separate copy of the type. Stored reports
and the web app rely on the primed tags, so they must not change.

## Haskell Terms Used in the Code

For readers who know another language better:

| Term | What it is | Where it appears |
|---|---|---|
| `data … = A \| B` | A type with a fixed set of cases (an algebraic data type) | `Predicate`, `Action`, `RiskLevel` in `Syntax.hs` and `Evaluator.hs` |
| Recursive type | A type whose cases contain itself, giving a tree | `Predicate`: `And Predicate Predicate`, `Not Predicate` |
| `case … of`, `\case` | Pattern matching: one branch per case, and the compiler warns about a missing one | `evaluateWithEnv`; routing in `Routes.hs` uses the short form `\case` |
| `Maybe a` | A value that may be absent: `Just x` or `Nothing` | Field lookups, optional settings |
| `Either e a` | Success (`Right a`) or failure (`Left e`) | `parseRules`, request decoding |
| Record syntax | A type with named fields, like a struct | `Rule`, `RuleResult`, `EvaluationReport` |
| `IO` | Marks code that has side effects (network, clock, files) | `Routes.hs`, `Pipeline.hs`, `MLClient.hs` |
| Pure function | No `IO`: same input, same output, nothing else touched | The parser and evaluator |
| Lazy evaluation | Values are computed only when needed | Why `evaluateClaimWithin` forces the report inside the time limit |

The parser and evaluator have no `IO` at all: they are pure functions of the
rule text, the claim and today's date. Side effects stay in `app/` and
`Pipeline.hs`. That is why most of the tests need no server or network.

## Related docs

Shared docs in [docs/](../docs/) that cover the engine:

- [ARCHITECTURE.md](../docs/ARCHITECTURE.md): how the engine fits with the web app, and the request flow between them
- [SYNTAX_GUIDE.md](../docs/SYNTAX_GUIDE.md): the rule language the engine parses and runs
- [CONFIGURATION.md](../docs/CONFIGURATION.md): every setting, the engine's included, and TLS between the services
- [ML_PLAN.md](../docs/ML_PLAN.md#the-engines-scorer-contract): the contract the engine uses to call an ML scorer, and how ML scores will reach the engine with each claim instead (Phase 3)
- [TESTING.md](../docs/TESTING.md): running the engine's tests with the rest of the system's

## License

Proprietary — All rights reserved.

No permission is granted to use, copy, modify, or distribute this software without prior written consent from the copyright owner.

See the repository root LICENSE file for full terms.
