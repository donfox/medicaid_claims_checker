# User Manual

How to use Medicaid Claims Checker, page by page. It is written for business
analysts (BAs) and anyone else who uses the app day to day. Administrators
also have the [Admin Guide](ADMIN_GUIDE.md).

**The one rule behind the app: the system recommends, a BA decides.** Rules
and provider checks point at claims that may be a problem. They never pay,
deny or approve anything, and a finding is never a finding of fraud. A named
BA makes every decision.

## Contents

1. [Getting in](#1-getting-in)
2. [Finding your way around](#2-finding-your-way-around)
3. [Bringing in claims (Claims Intake)](#3-bringing-in-claims-claims-intake)
4. [Reading results (Jobs History)](#4-reading-results-jobs-history)
5. [The claim page](#5-the-claim-page)
6. [The review queue](#6-the-review-queue)
7. [Deciding on a claim](#7-deciding-on-a-claim)
8. [Reports](#8-reports)
9. [Business rules](#9-business-rules)
10. [Your account (Settings)](#10-your-account-settings)
11. [Member privacy and the audit log](#11-member-privacy-and-the-audit-log)
12. [Words used in the app](#12-words-used-in-the-app)
13. [Common questions](#13-common-questions)

## 1. Getting in

- **Getting an account.** Ask an administrator. They open registration for a
  short time; you register at the **Sign up** link with your first and last
  name, username, email and a password of at least 12 characters (entered
  twice), and are logged in.
- **Logging in.** Use your email or your username, and your password. Tick
  **stay logged in** only on your own computer.
- **Forgot your password?** The app sends no email. Ask an administrator for a
  **password link**: it works once, within 3 days, and lets you choose a new
  password.
- **Logging out.** **Log out** at the top right.

## 2. Finding your way around

The bar at the top of every page:

| Item | Goes to |
|---|---|
| **Medicaid Claims Checker** (left) | Claims Intake, the home page |
| Your name | Shows who is logged in |
| **Review queue** | Claims waiting for a BA |
| **Admin** | Administrators only |
| **Settings** | Your name, email and password |
| **Log out** | Ends your session |

The **Business Rules** button is at the top right of Claims Intake.

Times are shown in US Eastern time.

## 3. Bringing in claims (Claims Intake)

Claims come in two ways: you upload them, or a scheduled job fetches them.
Either way they become a **batch**, and each claim in it is checked.

### Uploading files

1. Drag files onto the dashed box, or click **Choose Files**.
2. Click **Process Files**.
3. A message at the top of the page says when the batch is done and how many
   claims were flagged, clean or not assessed.

Files you can upload:

- **.json**: claims in the app's JSON format, checked directly.
- **.x12** and **.edi**: X12 837 claim files, translated in the app and then
  checked.
- **.zip**: a zip of any of the above.

**Duplicates are refused.** A file already submitted is not checked again,
so the same claims are not counted twice. (In development only, a **Test
upload: allow re-submission** box lets testers send the same files again.)

### Scheduled jobs (administrators)

**Scheduled Jobs** lists places the app fetches claim files from on its own:
an SFTP server, a folder on the server, or a web address (HTTP). Only
administrators can add, edit, switch off or delete them.

- **+ New Job**: give a name, the address or path, the type, and if needed a
  username and password or key.
- Click the arrow beside a job to see and add its **run times**: a cron
  expression (for example `0 */6 * * *`, every six hours) or an interval in
  seconds.
- **Disable** pauses a job or a run time without losing its settings.

The app looks for due jobs every 60 seconds. Fetched batches appear in Jobs
History like uploads.

### The NPPES line

**NPPES provider registry** shows whether the national provider list the app
checks NPIs against is up to date. Administrators manage it on the Admin page.

## 4. Reading results (Jobs History)

**Jobs History (manual & batch)**, at the bottom of Claims Intake, lists every
batch, newest first. Click its heading to open it.

- Each batch shows how it came in (manual upload or scheduled fetch), who
  uploaded it, when, and how many claims it held. Click a batch to list its
  claims.
- Each claim is **one line**: file name, status (**FLAGGED**, **CLEAN** or
  not assessed), risk level, rules matched, weight and a short summary.
- **Click a claim's file name** to open its claim page with the full findings.
- **Filter by risk** shows only claims of one level. **Received from / to**
  limits the dates.
- **Clear display** hides the batches shown now; **Show all** brings them
  back. Clearing never deletes anything, and it does not affect the review
  queue.
- **Refresh** reloads the list.

## 5. The claim page

Open it from Jobs History (the file name) or from the review queue (the
claim). It shows one claim:

- **Header**: the claim ID, type, total charges, risk level and score, and a
  **Claim report** button.
- **Batch, received, uploaded by and file.**
- **Findings**: each rule that triggered, what it recommends (for example
  REJECT or REQUIRE_REVIEW) and why. Rules that could not be checked because
  data was missing are listed too. Findings are advice for you, not a
  decision.
- **Review**: where the review stands, the decision form, and the full review
  history.
- **Claim details**: frequency code, prior authorization, and the member as
  **sex and age only** (ages over 89 show as 90+).
- **Reveal member details**: shows names, member ID, date of birth and
  address. Use it only when the decision needs it; it is recorded.
- **Diagnosis codes** and **service lines**.
- **Show original**: the claim exactly as stored. It includes member details,
  so it is recorded like a reveal.

A claim checked before October 2026 may show only its findings; the page says
when the claim details were not kept.

## 6. The review queue

**Review queue** in the top bar lists every claim that needs a BA and has no
final decision yet, from all batches:

- claims the rules **flagged**,
- claims **not assessed** (the rules engine could not check them; these are
  never treated as clean), and
- **random audit** claims: a small random share of clean claims, so BAs can
  see what the rules miss. They show "Random audit: no rule triggered".

Highest risk comes first, then oldest.

- **Tabs**: **All**, **Assigned to me**, **Unassigned**.
- **Why** filter: flagged, not assessed or random audit.
- **Review status** filter: no decision yet, needs more information, awaiting
  sign-off, referral returned, reopening requested, reopened.
- **Take** puts your name on a claim so other BAs know you are working on it.
  **Release** gives it back. One BA per claim.
- Click a claim to open its claim page and decide.

The queue shows no member details. Below the list are the **Random audit
results** and the **Decisions report** (see [Reports](#8-reports)).

## 7. Deciding on a claim

On the claim page, under **Review**:

1. Choose an **outcome**:

   | Outcome | What it means | Closes the review? |
   |---|---|---|
   | **Problem confirmed** | The claim has a real problem | Yes |
   | **Legitimate** | The claim is fine | Yes |
   | **Needs more information** | You can't decide yet | No, it stays in the queue |
   | **Refer for investigation** | It should be investigated | Only after a second BA signs it off |

2. For each triggered rule, say whether you **agree** or **disagree** with it.
   (A random audit claim has no triggered rules, so only the outcome is
   asked.)
3. Write a **note**. It is required for *Needs more information* and *Refer
   for investigation*. Other BAs see it, so include no more member details
   than the decision needs.
4. Click **Record decision**.

Until the review is final you can change it; each change is a new entry, so
the history stays complete. If another BA recorded a decision while you had
the page open, yours is refused: reload, read theirs, then decide.

### Sign-off for a referral

A referral for investigation needs **a second BA**, because it has
consequences for a provider. The BA who made the referral cannot sign it off.

- The claim shows **Awaiting sign-off** in the queue.
- The second BA opens it and **Sign off referral** (the review becomes
  final) or **Return referral** with a note (the claim needs a new decision).

### Reopening a final review

A final review can't be changed directly.

1. Any BA can **ask to reopen** it on the claim page, with a note saying why.
2. A **second BA** approves or refuses (refusing needs a note).
3. If approved, the claim is back in the queue as **Reopened** and takes a
   new decision in the usual way. If refused, the review stays final.

## 8. Reports

| Report | Where | What it gives |
|---|---|---|
| **Claim report** | **Claim report** button on the claim page (opens a new tab) | One claim to print or save as PDF: findings, review status and history with notes, claim details, diagnosis codes and service lines. No member names, ID, date of birth or address. Print it with your browser (Cmd+P or Ctrl+P). |
| **Decisions report** | Bottom of the review queue | A CSV file of every decision and sign-off between two dates (up to a year): claim, BA, outcome, rule answers, note, and the risk and rules the BA saw. No member names or IDs. Times are UTC. |
| **Random audit results** | Bottom of the review queue | For clean claims picked for the random audit between two dates: how many were picked, still open, decided fine, and missed by the rules, with the **miss rate** and the likely range around it. Lists the missed claims, so the team can see what a new rule should catch. |

A claim counts as **missed** when its final review is *Problem confirmed*, or
a referral a second BA signed off.

## 9. Business rules

**Business Rules** (button on Claims Intake) lists every check applied to
claims, in three groups. Click a group's heading to open it.

| Group | What they are | Can you change them? |
|---|---|---|
| **BA Rules** | Rules your team writes | Yes: add, edit, activate, deactivate, remove |
| **Default Rules** | Built-in checks (required fields, NPI format, provider registry, excluded providers and more) | No; always on, unless marked **Not connected** |
| **ML Models** | Planned scoring models | No; all **Not connected** for now |

Labels you'll see: **Active**, **Inactive**, **Retired**, **Always On**, **Not
connected** (not run on claims yet), **Redundant** (another rule already
covers it), **DB Access** and **Read-only**.

### Looking at a rule

**Click a rule's name.** The **Create / Edit Rule** section opens with the
rule in it. Default rules and ML models are shown read-only. **Dismiss**
closes it.

### Adding or changing a BA rule

1. Open **Create / Edit Rule** (or click a BA rule's name to edit it).
2. Give a **Rule Name** and the **Rule Text**: one `RULE … END` block in the
   rule language. **DSL Reference** at the top right shows the syntax; the
   full guide is [SYNTAX_GUIDE.md](SYNTAX_GUIDE.md).
3. The box below says **Rule syntax is valid**, or what is wrong.
4. Click **Save Rule to Catalog** (or **Save Edits** for a rule you opened).
   If the rule repeats or overlaps an existing one, the app says so; you can
   save anyway or cancel.

Example:

```text
RULE high_value_claim
  DESCRIPTION "Claims exceeding $50,000 require manual review before payment"
WHEN
  financial.claim_amount > 50000
THEN
  REQUIRE_REVIEW "Claim exceeds high-value threshold - manual approval required"
END
```

What a rule's action does to the claim's risk level:

| Action | Risk level |
|---|---|
| `REJECT` or `FLAG_FRAUD` | Critical |
| `REQUIRE_REVIEW`, or `RISK_SCORE` of 70 or more | High |
| anything else | Low |

**Activate** / **Deactivate** switch a BA rule on or off; active rules apply
to every batch checked after that. **Remove** deletes it from the catalogue.
Changes apply only to batches checked afterwards, not to claims already
checked.

## 10. Your account (Settings)

**Settings** asks you to log in again if your last log-in was more than 20
minutes ago. There you can change:

- **Profile**: first and last name (shown at the top of every page).
- **Email address**: takes effect when you save.
- **Password**: at least 12 characters. Saving logs you out everywhere else.
- **Other sessions**: **Log out everywhere else** without changing your
  password.

## 11. Member privacy and the audit log

The app shows only the member details a task needs:

- The queue, Jobs History and reports never show member names or IDs.
- The claim page shows sex and age until you **reveal** the details.
- Reports leave out names, member ID, date of birth and address.

The app keeps an **audit log** that cannot be edited or deleted. It records,
among other things: logins and logouts, every claim page view, every reveal
and **Show original**, every decision, sign-off and reopening, queue takes and
releases, reports opened and exported, uploads, and rule changes.
Administrators can read it on the Admin page. BA notes are not copied into
the log, but they are kept with the decision and appear in reports.

## 12. Words used in the app

| Word | Meaning |
|---|---|
| **Batch** | One upload or one scheduled fetch, holding one or more claims |
| **Flagged** | At least one rule triggered, so a BA should look |
| **Clean** | No rule triggered |
| **Not assessed** | The rules engine could not check the claim; a BA must review it |
| **Risk level** | Low, High or Critical, set by the strongest rule that triggered |
| **Weight / score** | A number added up from the triggered rules |
| **Finding** | One triggered rule and its reason |
| **NPPES** | The national register of provider NPIs; providers are checked against it as of each service date |
| **LEIE** | The federal list of excluded providers; a match is flagged |
| **Random audit** | A small random share of clean claims sent to the queue to measure what the rules miss |
| **Final** | A review that is closed: Problem confirmed, Legitimate, or a signed-off referral |
| **Sign-off** | A second BA confirming a referral, or approving a reopening |

## 13. Common questions

**I clicked a claim but see no member names.** That is on purpose. Use
**Reveal member details** if your decision needs them.

**Why can't I sign off my own referral?** A referral needs two BAs. Ask a
colleague.

**The decision form is gone.** The review is final. Use **Ask to reopen** if
it needs changing.

**My upload says the files were already submitted.** The duplicate check
refused them; they were checked the first time.

**I cleared Jobs History by mistake.** Click **Show all**. Nothing was
deleted.

**A rule I added doesn't affect old claims.** Rules apply to batches checked
after the change.

**I can't see the Admin page or add a scheduled job.** Those need an
administrator account.
