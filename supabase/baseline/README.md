# Setting up a new club database

Everything a new club's Supabase project needs, in three SQL files and one script. Follow the steps in
order. A club takes about an hour, most of it in the Supabase and Railway dashboards.

| File | What it is | Edit it? |
|---|---|---|
| `baseline.sql` | The whole database structure: every table, function, security policy, trigger, the evidence bucket. Made from O House's live database. | **No.** Rebuild it (see the end) |
| `seed.sql` | The starting rows: the 32 permissions, the default roles (Admin, Manager, Inspector, Cleaner), the app's force-update row. | Yes, for clubs created after the edit |
| `club-setup.sql` | Per club, made by `new-club-kit.mjs`: the club's gateway keys, the first Admin, the Data API gate on. | No: generated |
| `new-club-kit.mjs` | Makes one club's secrets and its `club-setup.sql`, outside the repo. `--keys-only` for a database that already exists (O House). | |
| `dump-schema.ps1`, `build-baseline.py` | Refresh `baseline.sql` from the live database. | |
| `../migrate-clubs.ps1`, `../clubs.json` | Run new migrations on every club's database (see "Changing something later"). | `clubs.json`: add each club |

## The one rule

`baseline.sql` is for **creating** a database, never for **changing** one. Once a club's database is in use:

- don't run `baseline.sql` on it again;
- a change is a **new file in `supabase/migrations`**, run on **every** club's database.

Running an old full schema over a live database once silently undid O House's security fixes.

## What the club gives us first

1. **Supabase:** a project in **West EU (Ireland), `eu-west-1`**, the same region as O House and the
   Railway servers. We're invited to the organisation as **Owner** or **Administrator**. The database
   password goes in a password manager, never in a chat.
2. **Railway:** an account on the **Hobby** plan (a card on file), with us invited to it.
3. Later, not needed on day one: **Firebase** (push notifications) and **Microsoft 365** (report emails):
   see `o-house-api/README.md` → Keys.

## Steps

### 1. Prepare the empty project (Supabase dashboard)

- **Authentication → Sign In / Providers:** turn **Allow new users to sign up** off and **anonymous
  sign-ins** off. Our API does sign-in; Supabase Auth isn't used, so nobody should be able to make an
  account there.
- Leave everything else at its defaults.

### 2. Create the structure

**SQL Editor → New query →** paste all of `baseline.sql` → **Run**. It should end with "Success. No rows
returned". Then a new query with `seed.sql` → **Run**.

If either one stops with an error on a brand-new project, don't fix it by hand: tell the developer, then
delete and recreate the project (or use Database → Settings → reset) and start again.

### 3. Make the club's kit (on this PC)

From `o-house-api`:

```powershell
node supabase/baseline/new-club-kit.mjs kode --admin-name "Full Name" --admin-login 01012345678
```

`--admin-login` is the club's first Admin: an Egyptian mobile or an email. The kit goes to
`%USERPROFILE%\o-house-club-kits\<club>\`, outside every repo:

- `club-setup.sql`: for step 5
- `db-signing-key.json`: for step 4
- `railway-values.txt`: for step 6
- `first-admin.txt`: the first Admin's sign-in and temporary password

### 4. Import the signing key (Supabase dashboard)

**Project Settings → JWT Keys → create a standby key → import an existing private key** → paste the
contents of `db-signing-key.json` (`ES256`). Leave it as **standby**: never "rotate to current". Without it,
every query from the API is refused with 401.

### 5. Club setup (SQL Editor)

Paste `club-setup.sql` → **Run**. The last line should show `profiles = 1` and `gateway_keys = 2`. This also
switches on the **Data API gate**: from now on, only this club's API and portal can reach the database.

### 6. Fill in Railway

1. **Project Settings → API Keys:** copy the **Project URL** (Data API page) and the **publishable** key,
   and **create a secret key** named `o-house-api`. Put the three into the `FILL` fields of `CLUBS` in
   `railway-values.txt`.
2. In the club's Railway project: two services from GitHub, **o-house-api** and **o-house-admin**. Paste each
   service's block into its **Variables → Raw Editor**. Set the API to **2 replicas**. Give the portal the
   club's domain.
3. The API's log should show the club at boot. The portal opens on the club's own address.

### 7. Check it end to end

1. Sign in to the portal as the first Admin (`first-admin.txt`).
2. Add a department, a place with two questions, and one staff member.
3. Install the club's app on a phone, sign in as that person, open the checklist, answer, sign and submit.
4. In the portal, approve it, and check the report shows it.

### 8. Clean up

Hand `first-admin.txt` to the club's Admin in person or through a password manager. Save the kit folder in
the company password manager (the keys are needed again only to rebuild a server). Then delete the folder
from this PC. Add the club's database to `supabase/clubs.json` (its session pooler address, without the
password), so `migrate-clubs.ps1` includes it from now on.

## A club whose database already exists (O House)

O House keeps its database and its people (moved into the club's own Supabase organisation with
Supabase's project transfer, if needed). Only its Railway is new, so it needs new keys, not a new database:

1. `node supabase/baseline/new-club-kit.mjs ohouse --keys-only`: new gateway keys and a new sign-in key, no
   first Admin.
2. SQL Editor: run its `club-setup.sql` (adds the two new keys; the gate is already on).
3. `railway-values.txt`: fill the Supabase fields, and copy the **existing** `dbSigningKey` from the current
   Railway's `CLUBS` entry: it's already imported in this project, so nothing new to import. (Add
   `--new-db-key` only if you want a fresh one; then import it as in step 4.)
4. Steps 6–7 as for a new club. Once the new Railway works and the old one is off, delete the old
   deployments' rows from `private.gateway_keys` (the file shows how).

## Changing something later

- **A new feature or fix:** a new migration in `supabase/migrations` (named with the version the database
  records). Every migration must work on every club: add first, remove later (expand / contract). Then,
  **before pushing the code** (one push deploys all three clubs), from `o-house-api` in PowerShell:

  ```powershell
  .\supabase\migrate-clubs.ps1          # what each club is missing; changes nothing
  .\supabase\migrate-clubs.ps1 -Apply   # run them, club by club; asks each club's database password
  ```

  It stops at the first error (the clubs after it untouched), and refuses to start if a database has a
  migration this folder doesn't. Only then push the code.
- **The legacy tables** (`actions`, `action_events`, `template_claims` and their functions) are left out of
  `baseline.sql`; only O House's database still has them. The migration that drops them there must use
  `drop … if exists`, so it also runs cleanly on the new clubs.
- **New defaults** (a role's permissions, a new permission key): change `seed.sql` for future clubs **and**
  write a migration for the clubs that exist.

## Refreshing baseline.sql

When enough migrations have piled up that a new club would run many of them, refresh the baseline from O
House's live database:

1. Right-click `dump-schema.ps1` → **Run with PowerShell** (asks for O House's database password; needs
   pg_dump 17 in `C:\Users\JosephMarzouk\pgsql\bin`). It writes `schema-dump.sql`: structure only, no data.
2. `python -I build-baseline.py` writes `baseline.sql` and lists everything it left out. It also records the
   migration history, so `supabase db push` later runs only newer migrations.

Made on 23 Nov 2026 from O House (Postgres 17.6), through migration `20261119121123_choice_and_categories`.

**Brought up to date 27 Nov 2026, through `20261127075639_pilot_tickets_nov`** (platform access, soft deletes,
delete users, evidence retention: `private.media_purge_log`, `private.job_runs`, the bucket limit 5 MB, the
`users.delete` permission, granted only to the locked Admin role). Not from the live database: the old
baseline and `seed.sql` were loaded on a scratch Postgres 17, the new migration applied, and
`schema-dump.sql` taken from that (same `pg_dump` flags, then `build-baseline.py`). The new baseline plus
`seed.sql` ran clean on a fresh database, and its structure matched the migrated one line for line.
`seed.sql` now has 32 permissions (`users.delete` added). Run the next refresh from the live database as
above.

**Evidence retention on a new club:** the API deletes photos and videos of finished checklists after 90 days
only when its `RETENTION` variable is `on` (off when unset, `dry-run` only lists). Leave it off until the club
has agreed; see `o-house-api/README.md` and `railway.env.template`.

**Tested 23 Nov** on a scratch Postgres 17 with the Supabase pieces the schema uses (`auth.uid()`, the
four roles, `storage.buckets`, pgcrypto): `baseline.sql`, `seed.sql` and a generated `club-setup.sql` ran
without an error; every column, function, policy, index, constraint, trigger, view and grant matched O
House's live database (apart from the legacy objects above); an Admin and a cleaner got the right
permissions and row-level security; the gate let the club's key through and refused a wrong or missing
one. Not yet tested: running in the real SQL Editor (as Supabase's non-superuser `postgres`) and signing in
through the API. Step 7 on the first real club covers both; if the SQL Editor refuses a line, tell the
developer rather than editing `baseline.sql` by hand.
