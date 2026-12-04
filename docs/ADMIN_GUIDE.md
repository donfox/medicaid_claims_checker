# Admin Guide

Managing user accounts. Everything here happens on the **Admin** page
(`/admin`), which only admins can open: they see an **Admin** link in the top
menu, and anyone else who opens the address is sent back to the home page.
The app sends no email; every step is done on this page.

## The first admin

`scripts/setup.sh` runs the database seeds. When the database has **no admin at
all**, they create one and print its email and password:

- Email `admin@example.com` and username `admin`, unless `SEED_ADMIN_EMAIL`
  and `SEED_ADMIN_USERNAME` say otherwise.
- In development and tests the password is `AdminPassword123!`, so a fresh
  local setup can log in straight away. Anywhere else it is
  `SEED_ADMIN_PASSWORD`, or, if that is unset, a random password printed once.

Once any admin exists the seeds create nothing, so removing the seeded
account's admin role or deactivating it is permanent. A good first step is to
register your own account (open registration for it, see below), make it an
admin, then remove the seeded account's admin role or deactivate it.

## Registration

The **User Registration** switch, at the top of **Users** just above the
table of accounts, decides whether new people can create accounts at
`/users/register`. The text beside it says what the current setting means.

- **Open**: anyone who can reach the app can register. They choose their own
  password and are logged in straight away.
- **Closed**: the registration page sends visitors to the log-in page with
  "Registration is currently closed."

A new database starts **closed**. Registering is the only way to get an
account (this page cannot create one), so to add people: open registration,
let them register, then close it again. While it is open, anyone who can reach
the app can make an account.

Changing the default did not touch databases already in use: they keep the
setting their admins chose.

New accounts are ordinary users. Only an admin can make another admin.

In development, a **System** section has **Open system monitor**: Phoenix
LiveDashboard at `/dev/dashboard` (memory, processes, request and database
timings, logs), for admins only. It opens in the same tab and has none of the
app's navigation; use **← Back to Admin** at the end of its top menu to return.
It does not exist in a production release.

## Random audit sample

**Claim review → Random audit sample** sets the share of clean claims (no
rule triggered) sent to the review queue anyway, so BAs can see what the
rules miss. Each clean claim gets one random draw when its batch is
evaluated. The default is 1%; enter a percentage from 0 to 100 (up to two
decimals) and press **Save**. 0% stops the sample; claims already picked stay
in the queue until a BA decides on them. Each change is written to the Audit
Log with the old and new values. See
[CLAIM_REVIEW.md](CLAIM_REVIEW.md#random-audit-sample).

## The Users table

Every account, oldest first, with its name, email, the date it joined, and
badges:

- **Active** or **Inactive**
- **No password**, for accounts that cannot log in yet (see below)
- **Admin** or **User**

The buttons on each row:

| Button | What it does |
|---|---|
| **Deactivate** / **Activate** | An inactive user cannot use the app. Deactivating ends all their log-in sessions at once: pages they have open are disconnected and they land on the log-in page. The account is kept; **Activate** restores access (they log in again). |
| **Make admin** / **Remove admin** | Gives or takes away access to this page and to managing fetch sources. The change applies at once, including on pages the user already has open. |
| **Create password link** | A one-time link for the user to set a new password. See below. |

You cannot deactivate your own account or change your own admin role, so the
app cannot be left without an admin by accident.

## Password links

Two kinds of user need one:

- **Accounts with no password.** Accounts made before the app had password
  registration have no password and cannot log in; their row shows **No
  password**.
- **Users who have forgotten their password.**

When either tries to log in, the log-in page says: "Invalid email or
password. If you don't have a password yet, or have forgotten it, ask an
administrator."

To let them in:

1. Click **Create password link** on their row. The account must be active.
2. A link appears at the top of the page. Copy it and give it to the user in
   any way you like: a message, a chat, in person.
3. They open it, choose a password (at least 12 characters, entered twice) and
   are logged in. The account is confirmed, the **No password** badge goes,
   and any other place they were logged in is logged out.

The link works **once** and **expires after 3 days**. It also stops working if
the user's email or password changes first. If it expires, create another;
creating a new link does not cancel an older one that is still unused.

Anyone holding the link can set that account's password, so give it only to
the user it is for.

## What users do themselves

On **Settings** (`/users/settings`), each user can change their email or their
password. The page asks them to log in again if their last log-in was more
than 20 minutes ago. An email change takes effect at once; a password change
logs out their other sessions.

## Limits to know about

- **No self-service reset.** A user who forgets their password needs an admin
  to create a link; the app sends no email.
- **No deleting accounts.** Accounts can be deactivated but not deleted.
