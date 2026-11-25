"""Builds baseline.sql from schema-dump.sql (pg_dump of O House's live database).

    python build-baseline.py            (from this folder)

What it changes in the dump, and why:
  * drops psql-only lines (\\restrict ...): the Supabase SQL Editor can't run them;
  * drops "CREATE SCHEMA public": every Supabase project already has it;
  * drops default-privilege lines FOR ROLE supabase_admin: the postgres user isn't
    allowed to set them, and Supabase sets them on every new project anyway;
  * drops the legacy follow-up "actions" and template-claim objects (QA LEGACY-02):
    nothing in the current API, portal or app uses them;
  * adds the pgcrypto extension in front, and after the schema: the private evidence
    bucket, plus the migration history so `supabase db push` knows the database
    already has every migration in ../migrations.

It prints every block it drops, so the result can be checked by eye.
Re-run it whenever schema-dump.sql is refreshed (dump-schema.ps1).
"""

import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
DUMP = HERE / "schema-dump.sql"
OUT = HERE / "baseline.sql"
MIGRATIONS = HERE.parent / "migrations"

LEGACY_TABLES = ("actions", "action_events", "template_claims")
LEGACY_FUNCTIONS = (
    "can_act_on_action",
    "reopen_action",
    "resolve_action",
    "set_action_status",
    "template_claimed_by_caller",
    "template_claims_stamp_window",
)

BUCKET_LIMIT_BYTES = 5 * 1024 * 1024  # a 5 MB photo is the largest upload (video <= 1 MB)

legacy_ref = re.compile(
    r"\bpublic\.(?:%s)\b|\b(?:%s)\s*\("
    % ("|".join(LEGACY_TABLES), "|".join(LEGACY_FUNCTIONS))
)
legacy_name = re.compile(
    r"^(?:(?:TABLE|FUNCTION|SEQUENCE)\s+)?(?:%s)\b"
    % "|".join(LEGACY_TABLES + LEGACY_FUNCTIONS)
)
header = re.compile(r"^-- Name: (.*); Type: ([A-Z ]+); Schema: ")


def split_blocks(lines):
    """pg_dump writes each object as '--', '-- Name: ...; Type: ...', '--', then SQL."""
    starts = [
        i - 1
        for i, line in enumerate(lines)
        if header.match(line) and i > 0 and lines[i - 1].strip() == "--"
    ]
    preamble = lines[: starts[0]] if starts else lines
    blocks = []
    for n, start in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(lines)
        blocks.append(lines[start:end])
    return preamble, blocks


def block_is_legacy(block):
    m = header.match(block[1])
    name = m.group(1)
    if legacy_name.match(name):
        return True
    body = "".join(l for l in block[3:] if not l.lstrip().startswith("--"))
    return bool(legacy_ref.search(body))


def main():
    if not DUMP.exists():
        sys.exit(f"Missing {DUMP.name}: run dump-schema.ps1 first.")
    lines = DUMP.read_text(encoding="utf-8").splitlines(keepends=True)
    preamble, blocks = split_blocks(lines)

    kept, dropped = [], []
    for block in blocks:
        name, kind = header.match(block[1]).groups()
        if kind == "SCHEMA" and name == "public":
            dropped.append(f"{kind}: {name} (already exists)")
            continue
        if block_is_legacy(block):
            dropped.append(f"{kind}: {name}")
            continue
        body = [
            l
            for l in block
            if not l.startswith("\\")
            and not l.startswith("ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin")
        ]
        kept.append("".join(body))

    preamble = "".join(l for l in preamble if not l.startswith("\\"))

    versions = sorted(
        (p.stem.split("_", 1)[0], p.stem.split("_", 1)[1] if "_" in p.stem else "")
        for p in MIGRATIONS.glob("*.sql")
    )
    history = ",\n".join(f"  ('{v}', '{n}')" for v, n in versions)

    out = []
    out.append(
        "-- =====================================================================\n"
        "-- baseline.sql: the whole structure of a club database, in one file.\n"
        "--\n"
        "-- Made by build-baseline.py from schema-dump.sql (a pg_dump of O House's\n"
        "-- live database). Don't edit it by hand: refresh the dump and rebuild.\n"
        "--\n"
        "-- Run ONCE on a brand-new, empty Supabase project (SQL Editor -> paste ->\n"
        "-- Run), then seed.sql, then club-setup.sql. See README.md.\n"
        "--\n"
        "-- Never re-run it on a database that is in use, and never use it to make a\n"
        "-- change: a change is a new file in supabase/migrations, applied to every\n"
        "-- club. (Re-running an old full schema once silently undid security fixes.)\n"
        f"-- Includes every migration up to {versions[-1][0]} ({versions[-1][1]}).\n"
        "-- =====================================================================\n\n"
        "create extension if not exists pgcrypto with schema extensions;\n"
        'create extension if not exists "uuid-ossp" with schema extensions;\n\n'
    )
    out.append(preamble)
    out.extend(kept)
    out.append(
        "\n-- =====================================================================\n"
        "-- After the schema: the evidence bucket and the migration history.\n"
        "-- =====================================================================\n\n"
        "-- Private bucket for photos, videos and signatures. Only the API reads and\n"
        "-- writes it, with signed links; no client storage policies on purpose.\n"
        "insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)\n"
        f"values ('checklist-media', 'checklist-media', false, {BUCKET_LIMIT_BYTES},\n"
        "        array['image/jpeg', 'image/png', 'video/mp4'])\n"
        "on conflict (id) do update\n"
        "  set public = false,\n"
        "      file_size_limit = excluded.file_size_limit,\n"
        "      allowed_mime_types = excluded.allowed_mime_types;\n\n"
        "-- Tell the Supabase CLI this database already has every migration, so a\n"
        "-- later `supabase db push` only runs the new ones.\n"
        "create schema if not exists supabase_migrations;\n"
        "create table if not exists supabase_migrations.schema_migrations (\n"
        "  version text primary key,\n"
        "  statements text[],\n"
        "  name text\n"
        ");\n"
        "insert into supabase_migrations.schema_migrations (version, name) values\n"
        f"{history}\n"
        "on conflict (version) do nothing;\n\n"
        "notify pgrst, 'reload schema';\n"
    )
    OUT.write_text("".join(out), encoding="utf-8", newline="\n")

    print(f"Wrote {OUT.name}: kept {len(kept)} blocks, dropped {len(dropped)}.")
    for d in dropped:
        print("  dropped", d)
    print(f"Migration history: {len(versions)} versions, last {versions[-1][0]}.")


if __name__ == "__main__":
    main()
