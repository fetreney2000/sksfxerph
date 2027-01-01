"""Execute AND verify db/schema.sql against a real PostgreSQL.

Why this exists: `db/validate.py` proves the SQL *parses*; only execution
proves it *resolves*. Two rounds of static validation still shipped a schema
that Supabase rejected at runtime (`type "member_role" does not exist`), so
this is now the authoritative gate.

Covers three layers:

  1. DDL execution - statement by statement, with the source line number of
     any failure (Supabase stops at the first error; here we see all of them).
  2. Object inventory - tables/enums/policies/functions/indexes actually exist
     with the expected names and, for enums, the expected *values* (a value
     that silently became 'erph.school' passes parsing but breaks the app).
  3. Behavioural smoke tests - inserts through the real tables, the
     completeness function, the review-state trigger, and the authorization
     guards (a NULL actor must be refused, not silently allowed).

    python scripts/run_schema.py

ERPH_DSN runs against an existing database instead of the throwaway cluster
that `pgserver` starts for us (no Docker needed).
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import sys
import tempfile
import uuid

# A Windows console defaults to cp1252, which cannot encode the arrows this
# script prints. The resulting UnicodeEncodeError is caught by the behaviour
# tests and reported as a bogus "[FAIL] insert chain", so force UTF-8 output.
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

ROOT = pathlib.Path(__file__).resolve().parent.parent
SQL_FILE = ROOT / "db" / "schema.sql"

STUBS = """
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
grant usage on schema public to anon, authenticated, service_role;

create schema if not exists storage;
create table if not exists storage.buckets (
  id text primary key, name text not null, public boolean default false
);
create table if not exists storage.objects (
  id uuid primary key default gen_random_uuid(),
  bucket_id text references storage.buckets(id),
  name text, owner uuid
);
create or replace function storage.foldername(name text)
returns text[] language sql immutable as $$ select string_to_array(name, '/') $$;
"""

# pgserver's bundled PostgreSQL ships without contrib, so pg_trgm (and the one
# index that uses gin_trgm_ops) cannot be created locally. Supabase provides
# both, so these are skipped here and reported as environment-limited rather
# than counted as schema errors.
ENV_LIMITED = ["pg_trgm", "gin_trgm_ops"]


def split_statements(sql: str):
    """Split on semicolons, ignoring those inside strings, $$ bodies and comments.

    Block comments matter as much as line comments: `--` ends at the newline,
    but `/* … */` can span lines and carry an apostrophe - a doc comment
    saying "the school's directory" would open a phantom string, swallow the
    next dozen statements into one, and report the first `create type` after it
    as a syntax error. That is not a hypothetical: migration 015's comment
    broke the runner that validates migrations 001–014.
    """
    stmts, start, i = [], 0, 0
    in_dollar = in_line_comment = in_block_comment = in_str = False
    while i < len(sql):
        ch = sql[i]
        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
            i += 1
            continue
        if in_block_comment:
            if sql.startswith("*/", i):
                in_block_comment = False
                i += 2
                continue
            i += 1
            continue
        if in_dollar:
            if sql.startswith("$$", i):
                in_dollar = False
                i += 2
                continue
            i += 1
            continue
        if in_str:
            if ch == "'":
                if sql.startswith("''", i):
                    i += 2
                    continue
                in_str = False
            i += 1
            continue
        if sql.startswith("$$", i):
            in_dollar = True
            i += 2
            continue
        if sql.startswith("--", i):
            in_line_comment = True
            i += 2
            continue
        if sql.startswith("/*", i):
            in_block_comment = True
            i += 2
            continue
        if ch == "'":
            in_str = True
            i += 1
            continue
        if ch == ";":
            stmts.append((start, sql[start : i + 1]))
            start = i + 1
        i += 1
    tail = sql[start:]
    if tail.strip():
        stmts.append((start, tail))
    return stmts


class Runner:
    def __init__(self, conn):
        self.conn = conn

    def q(self, sql: str, params=None):
        with self.conn.cursor() as cur:
            if params is None:
                # No parameters → execute verbatim. Passing an empty tuple
                # would still make psycopg parse the SQL for `%s` placeholders,
                # which chokes on legitimate SQL like `like 'scrypt$%'`.
                cur.execute(sql)
            else:
                cur.execute(sql, params)
            if cur.description:
                return cur.fetchall()
            return []

    def one(self, sql: str, params=None):
        rows = self.q(sql, params)
        return rows[0] if rows else None


def connect():
    dsn = os.environ.get("ERPH_DSN")
    if dsn:
        print(f"target: {dsn.split('@')[-1]}")
        return psycopg.connect(dsn)

    import pgserver

    datadir = os.path.join(tempfile.gettempdir(), "erph_pg")
    pathlib.Path(datadir).mkdir(parents=True, exist_ok=True)
    server = pgserver.get_server(datadir)
    print(f"local postgres: {server.get_uri()}")
    # keep the server alive for the duration of this process
    global _SERVER
    _SERVER = server
    return psycopg.connect(server.get_uri())


import psycopg  # noqa: E402  (needed before connect() in the DSN branch)

_SERVER = None


def main() -> int:
    errors = 0
    env_limited = 0

    conn = connect()
    conn.autocommit = False
    r = Runner(conn)

    # ── fresh slate ────────────────────────────────────────────────────────
    with conn.cursor() as cur:
        cur.execute("drop schema if exists erph cascade")
    conn.commit()
    r.q(STUBS)

    # ── which extensions does this server actually have? ───────────────────
    available = {row[0] for row in r.q("select name from pg_available_extensions")}

    sql = SQL_FILE.read_text(encoding="utf-8")
    stmts = split_statements(sql)
    print(f"{len(stmts)} statements · pg_trgm available: {'pg_trgm' in available}\n")

    # ── layer 1: execute every statement ───────────────────────────────────
    for offset, text in stmts:
        stripped = text.strip()
        if not stripped or all(
            ln.strip().startswith("--") or not ln.strip() for ln in text.split("\n")
        ):
            continue

        if "pg_trgm" in text and "pg_trgm" not in available:
            env_limited += 1
            continue
        if "gin_trgm_ops" in text and "pg_trgm" not in available:
            env_limited += 1
            continue

        line_no = sql[:offset].count("\n") + 1
        try:
            with conn.cursor() as cur:
                cur.execute(text)
        except Exception as e:  # noqa: BLE001
            errors += 1
            first = next(
                (
                    ln.strip()
                    for ln in text.split("\n")
                    if ln.strip() and not ln.strip().startswith("--")
                ),
                "",
            )
            print(f"DDL ERROR at line {line_no}: {str(e).splitlines()[0][:200]}")
            print(f"        {first[:140]}")
            conn.rollback()

    if env_limited:
        print(
            f"  (skipped {env_limited} statement(s) needing pg_trgm - "
            "unavailable in this server; Supabase provides it)"
        )

    if errors:
        print(f"\nRESULT: {errors} DDL error(s)")
        conn.close()
        return 1

    # ── layer 2: object inventory ──────────────────────────────────────────
    checks: list[tuple[str, bool, str]] = []

    def check(label, cond, detail=""):
        checks.append((label, bool(cond), detail))

    n_tables = r.one(
        "select count(*) from information_schema.tables where table_schema='erph' and table_type='BASE TABLE'"
    )[0]
    check("20 tables in erph", n_tables == 20, f"found {n_tables}")

    # policies live in TWO schemas: erph.* (tables) and storage.objects (buckets)
    n_policies = r.one("select count(*) from pg_policies where schemaname='erph'")[0]
    n_storage = r.one("select count(*) from pg_policies where schemaname='storage'")[0]
    check("28 policies on erph tables", n_policies == 28, f"found {n_policies}")
    check(
        "3 policies on storage.objects",
        n_storage == 3,
        f"found {n_storage} (only the ones this file creates)",
    )

    n_funcs = r.one(
        """select count(*) from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'erph' and p.proname not in ('foldername')"""
    )[0]
    # Bump when adding a function - this count is a guard against one being
    # lost, not a formality. 012 added `jawatan_for` and `admin_set_jawatan`;
    # 015 added `admin_set_profile` and `admin_edit_subject`; 019 added
    # `admin_set_calendar_week` and `admin_clear_calendar_week`; 020 added
    # `classes_in_school` and `teaches_classes`.
    check("50 functions in erph", n_funcs == 50, f"found {n_funcs}")

    # NOTE: group into lists - a dict keyed by type name would keep only the
    # last label of each enum, which silently "passed" one value as three.
    rows = r.q(
        """select t.typname, e.enumlabel
           from pg_type t
           join pg_enum e on e.enumtypid = t.oid
           join pg_namespace n on n.oid = t.typnamespace
           where n.nspname = 'erph'
           order by t.typname, e.enumsortorder"""
    )
    enums: dict[str, list[str]] = {}
    for name, label in rows:
        enums.setdefault(name, []).append(label)

    check("6 enum types", len(enums) == 6, f"found {sorted(enums)}")
    tv = enums.get("template_visibility", [])
    check(
        "template_visibility values = private/school/system",
        tv == ["private", "school", "system"],
        f"got {tv}",
    )
    roles = enums.get("member_role", [])
    check(
        "member_role values intact",
        roles == ["guru_biasa", "gpk", "guru_besar", "pentadbir", "system"],
        f"got {roles}",
    )
    offices = enums.get("jawatan", [])
    check(
        "jawatan values = the five offices on the cover sheet",
        offices
        == ["guru_biasa", "pk_pentadbiran", "pk_hem", "pk_kokum", "guru_besar"],
        f"got {offices}",
    )

    # the exact class of bug this runner was written for:
    role_type = r.one(
        """select u.data_type || ' (' || u.udt_name || ')'
           from information_schema.columns u
           where u.table_schema='erph' and u.table_name='user' and u.column_name='role'"""
    )
    check(
        "erph.user.role is erph.member_role",
        role_type and role_type[0].endswith("(member_role)"),
        f"got {role_type[0] if role_type else None}",
    )

    slot = r.one(
        """select data_type from information_schema.columns
           where table_schema='erph' and table_name='rph_document' and column_name='slot_time'"""
    )
    check("erph.rph_document.slot_time exists", slot is not None, "missing")

    idx = r.one(
        "select count(*) from pg_indexes where schemaname='erph' and indexname='rph_document_uniq'"
    )[0]
    check("rph_document_uniq index", idx == 1, f"found {idx}")

    # revoke must actually have removed privileges from the API roles
    priv = r.one(
        """select count(*) from information_schema.role_table_grants
           where table_schema='erph' and table_name='user'
             and grantee in ('anon','authenticated')"""
    )[0]
    check("erph.user revoked from anon/authenticated", priv == 0, f"{priv} grants remain")

    # The one column grant on erph.user: a signed-in teacher may correct their
    # own name and address, and nothing else on their own row. `role` is the
    # one that matters - the route guards read `erph.user.role`, so a teacher
    # who could write it could make themselves an Administrator.
    for column, expected in (("full_name", True), ("email", True), ("role", False)):
        allowed = r.one(
            "select has_column_privilege('authenticated', 'erph.user', %s, 'UPDATE')",
            (column,),
        )[0]
        checks.append(
            (
                f"erph.user.{column} writable by authenticated: {expected}",
                allowed is expected,
                str(allowed),
            )
        )

    print("\nobject inventory:")
    for label, ok, detail in checks:
        print(f"  [{'OK ' if ok else 'FAIL'}] {label}" + (f" - {detail}" if not ok else ""))
        errors += 0 if ok else 1

    # ── layer 3: behavioural smoke tests ───────────────────────────────────
    print("\nbehaviour:")
    try:
        r.q(
            """
            insert into erph.school (kod_sekolah, nama, level) values ('SKTEST','Sekolah Ujian','rendah');
            insert into erph.subject (code, nama, curriculum) values ('MAT','Matematik','KSSR');
            insert into erph.user (username, password_hash, full_name, role)
            values ('uji', 'scrypt$x', 'Guru Ujian', 'guru_biasa');
            insert into erph.school_member (school_id, user_id, role)
            select s.id, u.id, 'guru_biasa' from erph.school s, erph.user u where s.kod_sekolah='SKTEST';
            insert into erph.school_setting (school_id) select id from erph.school where kod_sekolah='SKTEST';
            insert into erph.class (school_id, nama, tahun, session)
            select id, '5 Ujian', 5, '2026/2027' from erph.school where kod_sekolah='SKTEST';
            insert into erph.rph_document (school_id, owner_id, class_ids, subject_code, session, week_no, plan_date, payload)
            select s.id, u.id, array[c.id], 'MAT', '2026/2027', 1, '2026-10-05',
                   -- A *complete* payload: the review RPCs now refuse to
                   -- approve a plan that is missing sections, so the fixture
                   -- has to be one that could honestly be approved. The
                   -- incomplete case is its own assertion below.
                   jsonb_build_object(
                     'payload_version', 2,
                     'standard_kandungan', 'Standard Kandungan',
                     'standard_pembelajaran', 'Standard Pembelajaran',
                     'objektif', 'Objektif',
                     'kriteria_kejayaan', 'Kriteria Kejayaan',
                     'aktiviti', jsonb_build_array(jsonb_build_object('nama', 'Aktiviti Satu')),
                     'refleksi', 'Refleksi')
            from erph.school s, erph.user u, erph.class c
            where s.kod_sekolah='SKTEST' and c.nama='5 Ujian';
            """
        )
        conn.commit()
        print("  [OK ] insert school → user → member → class → rph_document")
    except Exception as e:  # noqa: BLE001
        conn.rollback()
        print(f"  [FAIL] insert chain: {str(e).splitlines()[0][:160]}")
        errors += 1

    # completeness: an empty payload must score 0, a full one 100,
    # and Bimbingan Dan Kaunseling needs no DSKP fields
    try:
        empty = r.one("select erph.rph_completeness('{}'::jsonb)")[0]
        full = r.one(
            """select erph.rph_completeness(jsonb_build_object(
                 'standard_kandungan','x','standard_pembelajaran','y','objektif','z',
                 'kriteria_kejayaan','k',
                 'aktiviti', jsonb_build_array(jsonb_build_object('nama','a')),
                 'refleksi','r'))"""
        )[0]
        bk = r.one(
            """select erph.rph_completeness(jsonb_build_object(
                 'aktiviti', jsonb_build_array(jsonb_build_object('nama','a')),
                 'refleksi','r'), 'BKAUNSELING')"""
        )[0]
        ok = empty == 0 and full == 100 and bk == 100
        print(
            f"  [{'OK ' if ok else 'FAIL'}] rph_completeness 0 -> 100, BK no-DSKP 100 "
            f"(got {empty} -> {full}, {bk})"
        )
        errors += 0 if ok else 1
    except Exception as e:  # noqa: BLE001
        print(f"  [FAIL] rph_completeness: {str(e).splitlines()[0][:160]}")
        errors += 1

    # the guard trigger must refuse a direct status change
    try:
        r.q(
            """update erph.rph_document set status = 'approved'
               where school_id = (select id from erph.school where kod_sekolah='SKTEST')"""
        )
        conn.commit()
        print("  [FAIL] guard_review_fields allowed a direct status change")
        errors += 1
    except Exception:  # noqa: BLE001
        conn.rollback()
        print("  [OK ] guard_review_fields blocks direct status change")

    # authorization: with no actor resolvable (plain SQL, no JWT, no header),
    # submit_rph must refuse - this is the NULL-actor bypass regression test.
    try:
        r.q(
            """select erph.submit_rph(
                 (select id from erph.rph_document
                  where school_id = (select id from erph.school where kod_sekolah='SKTEST')),
                 false)"""
        )
        conn.commit()
        print("  [FAIL] submit_rph accepted a NULL actor (authorization bypass)")
        errors += 1
    except Exception as e:  # noqa: BLE001
        conn.rollback()
        msg = str(e).splitlines()[0]
        if "Belum log masuk" in msg or "Tidak dibenarkan" in msg:
            print(f"  [OK ] submit_rph refuses a NULL actor ({msg.split(':')[0].strip()})")
        else:
            print(f"  [FAIL] submit_rph raised the wrong error: {msg[:140]}")
            errors += 1

    # actor() with no request context must resolve to NULL (fail closed)
    try:
        actor = r.one("select erph.actor()")[0]
        ok = actor is None
        print(f"  [{'OK ' if ok else 'FAIL'}] erph.actor() is NULL without a request (got {actor})")
        errors += 0 if ok else 1
    except Exception as e:  # noqa: BLE001
        print(f"  [FAIL] erph.actor(): {str(e).splitlines()[0][:160]}")
        errors += 1

    # ── two-stage chain: Guru Biasa → GPK semak → Guru Besar lulus ────────
    # Each rung may only move a plan out of the stage it owns, so this asserts
    # the refusals as well as the happy path. `actor()` is fed through
    # `request.jwt.claims` - the unprivileged path it trusts.
    # Resolved once to the row's **id**, not to a subquery on `kod_sekolah`.
    # The school-identity test below deliberately changes that code - which is
    # the whole point of the feature - and everything after it has to keep
    # finding this same row: the restore, the policy checks, and the DELETE
    # that reaps the fixture. Keying on a value the test is allowed to move is
    # how a single failed assertion turned into leaked fixtures and three
    # unrelated seed failures.
    fixture_school_id = r.one("select id from erph.school where kod_sekolah='SKTEST'")[0]
    SK = f"'{fixture_school_id}'"
    # Pinned to the first week, not to "the only document": the fixture creates
    # more than one (an incomplete plan, for the approval rule below), and a
    # scalar subquery over two rows raises "more than one row returned" - an
    # error that has nothing to do with the rule under test.
    DOC = f"(select id from erph.rph_document where school_id = {SK} and week_no = 1)"

    def act_as(username: str) -> None:
        r.q(
            "select set_config('request.jwt.claims', "
            f"(select json_build_object('sub', id)::text from erph.user "
            f" where username = '{username}'), false)"
        )
        conn.commit()

    def refused(sql: str) -> str:
        try:
            r.q(sql)
            conn.commit()
            return ""
        except Exception as e:  # noqa: BLE001
            conn.rollback()
            return str(e).splitlines()[0]

    def read_as_authenticated(sql: str):
        """Row count a browser would actually see.

        This connection owns the tables and owners bypass RLS entirely, so a
        plain SELECT here proves nothing but our own privilege - the same
        mistake that made the pentadbir-profile check vacuous. `SET ROLE` is
        reverted by ROLLBACK but *not* by COMMIT, so it is reset explicitly.
        """
        try:
            r.q("set role authenticated")
            value = r.q(sql)[0][0]
            conn.commit()
            return value
        except Exception as e:  # noqa: BLE001
            conn.rollback()
            return f"denied: {str(e).splitlines()[0][:60]}"
        finally:
            r.q("reset role")
            conn.commit()

    try:
        r.q(
            f"""
            insert into erph.user (username, password_hash, full_name, role)
            values ('gpk.uji', 'scrypt$x', 'GPK Ujian', 'gpk'),
                   ('gb.uji',  'scrypt$x', 'GB Ujian',  'guru_besar');
            insert into erph.school_member (school_id, user_id, role)
            select s.id, u.id, u.role from erph.school s, erph.user u
            where s.kod_sekolah = 'SKTEST'
              and u.username in ('gpk.uji', 'gb.uji');
            """
        )
        conn.commit()

        act_as("uji")
        r.q(f"select erph.submit_rph({DOC}, true)")
        conn.commit()

        stage: list[tuple[str, bool]] = []

        # ── a GPK must first *have* teachers assigned to them ───────────────
        # Scope is checked before the signature or the state machine, so the
        # first thing a GPK without any teachers meets is a refusal - not a
        # glimpse of a plan they are not allowed to open.
        act_as("gpk.uji")
        msg = refused(f"select erph.sahkan_rph({DOC})")
        stage.append(("GPK with no assignment is out of scope", "penyeliaan" in msg))
        visible = read_as_authenticated(
            f"select count(*) from erph.rph_document where id = {DOC}"
        )
        stage.append(("…and cannot even read it through RLS", visible == 0, str(visible)))

        # Stand in for erph.admin_set_supervisor, which is tested below against
        # its own pentadbir gate. This bypasses it on purpose: the block under
        # test is *scope*, not the admin RPC that writes the assignment.
        r.q(
            f"""
            update erph.school_member
               set supervisor_id = (select id from erph.user where username = 'gpk.uji')
             where user_id = (select id from erph.user where username = 'uji')
               and school_id = {SK};
            """
        )
        conn.commit()
        act_as("gpk.uji")
        visible = read_as_authenticated(
            f"select count(*) from erph.rph_document where id = {DOC}"
        )
        stage.append(("after assignment the same GPK can read it", visible == 1, str(visible)))
        scoped = r.one(
            f"select erph.may_supervise(school_id, owner_id) from erph.rph_document where id = {DOC}"
        )[0]
        stage.append(("…and may_supervise says so", scoped is True))

        reviewer_name = r.one(
            f"""
            select u.username
              from erph.reviewers_for({SK}, (select id from erph.user where username='uji')) r
              join erph.user u on u.id = r.user_id
            """
        )[0]
        stage.append(
            ("the assigned GPK is the reviewer notified", reviewer_name == "gpk.uji", reviewer_name)
        )

        # A Guru Besar needs no assignment at all.
        act_as("gb.uji")
        scoped = r.one(
            f"select erph.may_supervise(school_id, owner_id) from erph.rph_document where id = {DOC}"
        )[0]
        stage.append(("Guru Besar is in scope without an assignment", scoped is True))

        # Reporting uses the same predicate, so a GPK's table is their own
        # teachers - not the whole school. `uji` is supervised by gpk.uji, and
        # gpk.uji counts as supervising themselves.
        #
        # `1::smallint`: an unadorned literal is `integer`, and int4→int2 is an
        # assignment cast, so the call would not resolve at all - it fails with
        # "function does not exist" rather than anything that names the problem.
        act_as("gpk.uji")
        seen = [row[0] for row in r.q(f"select full_name from erph.pantau_teachers({SK}, '2026/2027', 1::smallint, 1::smallint)")]
        stage.append(
            ("a GPK's report lists only their supervised teachers", seen == ["GPK Ujian", "Guru Ujian"], str(seen))
        )

        act_as("gb.uji")
        seen = [row[0] for row in r.q(f"select full_name from erph.pantau_teachers({SK}, '2026/2027', 1::smallint, 1::smallint)")]
        stage.append(
            ("a Guru Besar's lists the whole school", seen == ["GB Ujian", "GPK Ujian", "Guru Ujian"], str(seen))
        )

        # Reassigned away, the same GPK loses them again - forward scope, not a
        # rewrite of anything already signed.
        r.q(
            f"""
            update erph.school_member set supervisor_id = null
             where user_id = (select id from erph.user where username = 'uji')
               and school_id = {SK};
            """
        )
        conn.commit()
        act_as("gpk.uji")
        seen = [row[0] for row in r.q(f"select full_name from erph.pantau_teachers({SK}, '2026/2027', 1::smallint, 1::smallint)")]
        stage.append(
            ("and loses them when reassigned away", seen == ["GPK Ujian"], str(seen))
        )
        # Put it back - the rest of the fixture assumes the assignment exists.
        r.q(
            f"""
            update erph.school_member
               set supervisor_id = (select id from erph.user where username = 'gpk.uji')
             where user_id = (select id from erph.user where username = 'uji')
               and school_id = {SK};
            """
        )
        conn.commit()

        for role in ("anon", "authenticated", "service_role"):
            allowed = r.one(
                f"select has_function_privilege('{role}', "
                "'erph.remind_teachers(uuid,text,smallint,uuid[])', 'execute')"
            )[0]
            stage.append((f"{role} cannot send reminders", not allowed))

        # ── the trend and the headline must agree ──────────────────────────
        # Two separate implementations compute the same compliance figure: one
        # for the week on the card, one for the six weeks on the chart. If
        # they drift, /sekolah shows a number beside a bar that contradicts it,
        # and neither is obviously wrong on its own.
        one_week = read_as_authenticated(
            f"select compliance from erph.school_week_stats({SK}::uuid, '2026/2027'::text, 1::smallint)"
        )
        in_range = read_as_authenticated(
            f"select compliance from erph.school_week_history({SK}::uuid, '2026/2027'::text, 1::smallint, 6::smallint) where week = 1"
        )
        stage.append(
            (
                "the weekly chart agrees with the weekly figure",
                one_week == in_range,
                f"{one_week} vs {in_range}",
            )
        )

        # ── the denominator is what the school owes, not who teaches ────────
        # One active Guru Biasa in this school, and a school that runs Monday
        # to Friday owes five RPH a week. The percentage used to divide
        # approved *plans* by *teachers*, so a teacher who finished their week
        # put the school at 500% and two teachers with six plans between them
        # read as 300% - a figure nobody at the school recognised.
        n_teachers = read_as_authenticated(
            f"select teachers from erph.school_week_stats({SK}::uuid, '2026/2027'::text, 1::smallint)"
        )
        owed = read_as_authenticated(
            f"select expected from erph.school_week_stats({SK}::uuid, '2026/2027'::text, 1::smallint)"
        )
        stage.append(
            (
                "the weekly expectation is teachers x RPH per week",
                n_teachers == 1 and owed == 5,
                f"{n_teachers} teacher(s) owe {owed}",
            )
        )
        # And the school's own rule, rather than a constant: move it and the
        # expectation must move with it. Written straight to the row because
        # the gate on `admin_set_setting` belongs to the admin section below -
        # here only the arithmetic is under test.
        r.q(f"update erph.school_setting set rph_per_week = 4 where school_id = {SK}")
        conn.commit()
        owed_four = read_as_authenticated(
            f"select expected from erph.school_week_stats({SK}::uuid, '2026/2027'::text, 1::smallint)"
        )
        r.q(f"update erph.school_setting set rph_per_week = 5 where school_id = {SK}")
        conn.commit()
        stage.append(
            (
                "…and it is the school's own rule, not a constant",
                owed_four == 4,
                f"rph_per_week=4 → {owed_four}",
            )
        )

        # ── a teacher may not decide their own work ─────────────────────────
        act_as("uji")
        msg = refused(f"select erph.sahkan_rph({DOC})")
        stage.append(("Guru Biasa cannot sahkan", "Guru Penolong Kanan" in msg))
        msg = refused(f"select erph.hantar_balik_rph({DOC})")
        stage.append(("Guru Biasa cannot hantar balik", "Guru Penolong Kanan" in msg))

        # ── approval is gated on a verified signature existing ──────────────
        # erph.sahkan_rph accepts no signature: it insists one is already on
        # file for this exact document version and signer, and only our server
        # can put it there. Calling the RPC directly must fail.
        act_as("gpk.uji")
        msg = refused(f"select erph.sahkan_rph({DOC})")
        stage.append(("sahkan without a signature is refused", "Tandatangan" in msg))

        def sign_as(username: str) -> None:
            """Stand in for /api/rpc/review, which is the only thing that
            writes this table - it verifies the ECDSA signature first."""
            r.q(
                f"""
                insert into erph.rph_signature (document_id, document_version, signer_id,
                                                signer_name, signer_title,
                                                alg, public_key, signature, envelope)
                select d.id, d.version, u.id, u.full_name, null,
                       'ES256', 'cHVibGlj', 'c2ln',
                       jsonb_build_object(
                         'v', 1, 'alg', 'ES256', 'kid', 'cHVibGlj',
                         'doc', d.id::text, 'ver', d.version,
                         'signer', u.id::text, 'decision', 'sahkan',
                         'hash', 'dummy', 'at', now()::text)
                  from erph.rph_document d, erph.user u
                 where d.id = {DOC} and u.username = '{username}'
                on conflict do nothing;
                """
            )
            conn.commit()

        sign_as("gpk.uji")
        # The trigger protects RPC callers too, not just the review UI.
        r.q(f"""
            insert into erph.rph_document
              (school_id, owner_id, class_ids, subject_code, session, week_no, plan_date, payload)
            select school_id, owner_id, class_ids, subject_code, session, 52,
                   date_trunc('week', (now() at time zone 'UTC') + interval '8 hours')::date,
                   payload
              from erph.rph_document where id = {DOC}
        """)
        conn.commit()
        current_doc = r.one(f"select id from erph.rph_document where school_id = {SK} and week_no = 52")[0]
        act_as("gpk.uji")
        msg = refused(f"select erph.submit_rph('{current_doc}', false)")
        stage.append(("a reviewer cannot submit a current-week draft", "minggu tersebut tamat" in msg, msg))
        act_as("uji")
        r.q(f"select erph.submit_rph('{current_doc}', false)")
        conn.commit()
        msg = refused(f"select erph.submit_rph('{current_doc}', false)")
        stage.append(
            ("a submitted plan cannot be submitted again", "sudah dihantar" in msg, msg)
        )
        act_as("gpk.uji")
        r.q(f"""
            insert into erph.rph_signature (document_id, document_version, signer_id,
                                            signer_name, signer_title,
                                            alg, public_key, signature, envelope)
            select d.id, d.version, u.id, u.full_name, null,
                   'ES256', 'cHVibGlj', 'c2ln',
                   jsonb_build_object(
                     'v', 1, 'alg', 'ES256', 'kid', 'cHVibGlj',
                     'doc', d.id::text, 'ver', d.version,
                     'signer', u.id::text, 'decision', 'sahkan',
                     'hash', 'dummy', 'at', now()::text)
              from erph.rph_document d, erph.user u
             where d.id = '{current_doc}' and u.username = 'gpk.uji'
        """)
        conn.commit()
        msg = refused(f"select erph.sahkan_rph('{current_doc}')")
        stage.append(("a reviewer cannot approve a current-week plan", "minggu tersebut tamat" in msg, msg))

        # Feedback, unlike approval, is allowed during the week so the teacher
        # can still correct it before the week closes.
        r.q(f"select erph.hantar_balik_rph('{current_doc}', 'Ujian')")
        conn.commit()
        current_status = r.one(
            f"select status::text from erph.rph_document where id = '{current_doc}'"
        )[0]
        stage.append(
            (
                "a reviewer can return a current-week plan",
                current_status == "returned",
                current_status,
            )
        )

        first_submitted = r.one(
            f"select submitted_at from erph.rph_document where id = {DOC}"
        )[0]
        msg = refused(f"select erph.hantar_balik_rph({DOC}, null)")
        stage.append(("hantar balik without a reason is refused", "Sebab" in msg, msg))
        msg = refused(f"select erph.hantar_balik_rph({DOC}, repeat('x', 2001))")
        stage.append(("hantar balik caps feedback at 2000 characters", "panjang" in msg, msg))
        r.q(f"select erph.hantar_balik_rph({DOC}, 'Objektif belum jelas')")
        conn.commit()
        status = r.one(f"select status::text from erph.rph_document where id = {DOC}")[0]
        stage.append(("hantar balik -> returned", status == "returned"))

        # The teacher fixes it and resubmits; the version moves on, so the old
        # signature no longer covers this plan.
        act_as("uji")
        r.q(f"select erph.submit_rph({DOC}, true)")
        conn.commit()
        later_submitted = r.one(
            f"select submitted_at from erph.rph_document where id = {DOC}"
        )[0]
        stage.append(
            (
                "resubmission keeps the first submitted_at",
                later_submitted == first_submitted,
                f"{first_submitted} → {later_submitted}",
            )
        )

        submitted_body = r.one(
            f"""
            select body
              from erph.notification
             where user_id = (select id from erph.user where username = 'gpk.uji')
               and type = 'submitted'
             order by created_at desc
             limit 1
            """
        )[0]
        stage.append(
            (
                "resubmission notifies the GPK with the plan identity",
                submitted_body is not None
                and "5 Ujian" in submitted_body
                and "05/10/2026" in submitted_body,
                str(submitted_body),
            )
        )

        act_as("gpk.uji")
        msg = refused(f"select erph.sahkan_rph({DOC})")
        stage.append(
            ("a signature for the previous version no longer counts", "Tandatangan" in msg)
        )

        sign_as("gpk.uji")
        r.q(f"select erph.sahkan_rph({DOC}, 'Memuaskan')")
        conn.commit()
        status = r.one(f"select status::text from erph.rph_document where id = {DOC}")[0]
        stage.append(("sahkan -> approved", status == "approved"))

        # The approval record and its signature belong to the version that was
        # judged; the document itself moves to N+1. Export must anchor there,
        # not on `rph_document.version`. This is the invariant the export
        # regression test relies on.
        signed_at_review = r.one(
            f"""
            select count(*)
              from erph.rph_document d
              join erph.rph_review rv
                on rv.document_id = d.id and rv.grade = 1
              join erph.rph_signature s
                on s.document_id = d.id
               and s.document_version = rv.document_version
               and s.signer_id = rv.reviewer_id
             where d.id = {DOC}
               and d.status = 'approved'
               and rv.document_version = d.version - 1
            """
        )[0]
        stage.append(
            (
                "approval signature stays on the reviewed version",
                signed_at_review == 1,
                str(signed_at_review),
            )
        )

        approved_notification = r.one(
            f"""
            select link_view, body
              from erph.notification n
             where n.user_id = (select owner_id from erph.rph_document where id = {DOC})
               and n.type = 'approved'
             order by n.created_at desc
             limit 1
            """
        )
        expected_link = r.one(
            f"select 'editor/' || id::text from erph.rph_document where id = {DOC}"
        )[0]
        stage.append(
            (
                "approval notification links to the plan",
                approved_notification[0] == expected_link,
                f"got {approved_notification[0]}",
            )
        )
        stage.append(
            (
                "approval notification names the plan",
                approved_notification[1] is not None
                and "5 Ujian" in approved_notification[1]
                and "05/10/2026" in approved_notification[1],
                str(approved_notification[1]),
            )
        )

        act_as("gpk.uji")
        r.q(f"select erph.comment_rph({DOC}, 'Sila semak semula objektif.')")
        conn.commit()
        feedback_row = r.one(
            f"select count(*) from erph.rph_feedback where document_id = {DOC}"
        )[0]
        feedback_status = r.one(
            f"select status::text from erph.rph_document where id = {DOC}"
        )[0]
        feedback_notice = r.one(
            f"""
            select count(*) from erph.notification
             where user_id = (select owner_id from erph.rph_document where id = {DOC})
               and type = 'comment'
            """
        )[0]
        stage.append(
            (
                "a comment-only feedback is stored without changing status",
                feedback_row == 1 and feedback_status == "approved" and feedback_notice == 1,
                f"rows={feedback_row} status={feedback_status} notices={feedback_notice}",
            )
        )

        # ── the grade is a factual claim ───────────────────────────────────
        # Lampiran 7 grades a plan 1 = lengkap, 0 = tidak lengkap. Recording
        # 1 for a plan that is missing sections puts a false statement into a
        # statutory record, and the school's compliance figures are built from
        # the grade - so a false grade is a false figure.
        r.q(
            f"""
            insert into erph.rph_document (school_id, owner_id, class_ids, subject_code,
                                           session, week_no, plan_date, payload)
            select s.id, u.id, array[c.id], 'MAT', '2026/2027', 4, '2026-10-26',
                   jsonb_build_object('objektif', 'Hanya objektif')
              from erph.school s, erph.user u, erph.class c
             where s.kod_sekolah='SKTEST' and c.nama='5 Ujian' and u.username='uji';
            """
        )
        conn.commit()
        incomplete = r.one(
            f"select id from erph.rph_document where school_id = {SK} and week_no = 4"
        )[0]
        act_as("uji")
        r.q(f"select erph.submit_rph('{incomplete}', true)")
        conn.commit()
        act_as("gpk.uji")
        # Signed and ready: the refusal has to come from the completeness, not
        # from a missing signature.
        r.q(
            f"""
            insert into erph.rph_signature (document_id, document_version, signer_id,
                                            signer_name, signer_title,
                                            alg, public_key, signature, envelope)
            select d.id, d.version, u.id, u.full_name, null,
                   'ES256', 'cHVibGlj', 'c2ln',
                   jsonb_build_object(
                     'v', 1, 'alg', 'ES256', 'kid', 'cHVibGlj',
                     'doc', d.id::text, 'ver', d.version,
                     'signer', u.id::text, 'decision', 'sahkan',
                     'hash', 'dummy', 'at', now()::text)
              from erph.rph_document d, erph.user u
             where d.id = '{incomplete}' and u.username = 'gpk.uji'
            on conflict do nothing;
            """
        )
        conn.commit()
        msg = refused(f"select erph.sahkan_rph('{incomplete}')")
        stage.append(
            ("an incomplete plan cannot be approved as complete", "belum lengkap" in msg, msg)
        )

        # …and the school may turn the requirement off, which is its own
        # decision: the administrator answers for the school, and a school that
        # does not require completeness may approve one.
        r.q(f"update erph.school_setting set require_complete = false where school_id = {SK}")
        conn.commit()
        r.q(f"select erph.sahkan_rph('{incomplete}', 'Disahkan juga')")
        conn.commit()
        status = r.one(f"select status::text from erph.rph_document where id = '{incomplete}'")[0]
        stage.append(
            ("…unless the school has turned the requirement off", status == "approved", status)
        )
        checklist = r.one(
            f"""
            select checklist->>'standard_kandungan', checklist->>'objektif',
                   checklist->>'standard_pembelajaran', checklist->>'kriteria_kejayaan',
                   checklist->>'aktiviti', checklist->>'refleksi'
              from erph.rph_review
             where document_id = '{incomplete}' and grade = 1
             order by created_at desc
             limit 1
            """
        )
        stage.append(
            (
                "checklist records which sections were missing",
                checklist == ("false", "true", "false", "false", "false", "false"),
                str(checklist),
            )
        )
        r.q(f"update erph.school_setting set require_complete = true where school_id = {SK}")
        conn.commit()

        # One approved plan out of the five this school owes in week 1: 20%.
        # Not 100%, and not 20% *of a headcount* - the number only means
        # something beside the expectation it is measured against.
        pct = read_as_authenticated(
            f"select compliance from erph.school_week_stats({SK}::uuid, '2026/2027'::text, 1::smallint)"
        )
        stage.append(
            (
                "one approved plan of five owed reads as 20%",
                float(pct) == 20.0,
                f"got {pct}",
            )
        )

        # A school with no active Guru Biasa owes nothing, so there is no rate
        # to give. Postgres's `least()` ignores NULLs - `least(100, NULL)` is
        # 100 - so without the explicit guard this reports full compliance for
        # a school that has not been scored at all. Only the teacher is
        # deactivated: the caller has to stay a member or the function refuses
        # to answer at all, which is a different check passing.
        r.q(
            f"update erph.school_member set is_active = false "
            f"where school_id = {SK} and role = 'guru_biasa'"
        )
        conn.commit()
        unscored = read_as_authenticated(
            f"select compliance from erph.school_week_stats({SK}::uuid, '2026/2027'::text, 1::smallint)"
        )
        r.q(f"update erph.school_member set is_active = true where school_id = {SK}")
        conn.commit()
        stage.append(
            (
                "a school with no teacher owes nothing and is not scored",
                unscored is None,
                f"got {unscored}",
            )
        )

        # ── a decided plan cannot be re-decided by replaying the call ───────
        msg = refused(f"select erph.sahkan_rph({DOC})")
        stage.append(("a decided plan cannot be re-sahkan", "peringkat semakan" in msg))
        msg = refused(f"select erph.hantar_balik_rph({DOC})")
        stage.append(("…nor hantar balik", "peringkat semakan" in msg))

        # ── a batch is all-or-nothing ───────────────────────────────────────
        r.q(
            f"""
            insert into erph.rph_document (school_id, owner_id, class_ids,
                                           subject_code, session, week_no, plan_date, payload)
            select s.id, u.id, array[c.id], 'MAT', '2026/2027', 10, '2026-05-18',
                   jsonb_build_object(
                     'payload_version', 2,
                     'standard_kandungan', 'SK',
                     'standard_pembelajaran', 'SP',
                     'objektif', 'O',
                     'kriteria_kejayaan', 'K',
                     'aktiviti', jsonb_build_array(jsonb_build_object('nama', 'A')),
                     'refleksi', 'R')
              from erph.school s, erph.user u, erph.class c
             where s.kod_sekolah='SKTEST' and c.nama='5 Ujian' and u.username='uji';
            insert into erph.rph_document (school_id, owner_id, class_ids,
                                           subject_code, session, week_no, plan_date, payload)
            select s.id, u.id, array[c.id], 'MAT', '2026/2027', 10, '2026-05-19',
                   jsonb_build_object('payload_version', 2, 'objektif', 'only')
              from erph.school s, erph.user u, erph.class c
             where s.kod_sekolah='SKTEST' and c.nama='5 Ujian' and u.username='uji';
            """
        )
        conn.commit()
        batch_ids = [
            row[0]
            for row in r.q(
                f"select id from erph.rph_document where school_id = {SK} and week_no = 10"
            )
        ]
        act_as("uji")
        msg = refused(
            "select erph.submit_rph_batch(array["
            + ",".join(f"'{i}'" for i in batch_ids)
            + "]::uuid[])"
        )
        statuses = [
            row[0]
            for row in r.q(
                f"select status::text from erph.rph_document where week_no = 10 "
                f"and school_id = {SK}"
            )
        ]
        stage.append(
            (
                "a batch with one incomplete plan submits none",
                "belum lengkap" in msg and statuses == ["draft", "draft"],
                f"{msg} · {statuses}",
            )
        )
        complete_doc = r.one(
            f"select id from erph.rph_document where school_id = {SK} "
            f"and week_no = 10 and plan_date = '2026-05-18'"
        )[0]
        r.q(f"select erph.submit_rph_batch(array['{complete_doc}']::uuid[])")
        conn.commit()
        batch_ok = r.one(
            f"select status::text from erph.rph_document where id = '{complete_doc}'"
        )[0]
        stage.append(("…but the complete plan can go on its own", batch_ok == "submitted"))

        for item in stage:
            label, ok = item[0], item[1]
            # Details were being dropped here even though the `checks` printer
            # below shows them, which is why a failing assertion in this stage
            # reported nothing but its own name.
            detail = item[2] if len(item) > 2 else ""
            print(f"  [{'OK ' if ok else 'FAIL'}] {label}" + (f" - {detail}" if detail else ""))
            errors += 0 if ok else 1
    except Exception as e:  # noqa: BLE001
        conn.rollback()
        print(f"  [FAIL] one-stage flow: {str(e).splitlines()[0][:160]}")
        errors += 1

    # ── admin set-up: every gate must actually refuse ───────────────────────
    # These are `security definer` functions that bypass RLS, so the role check
    # *inside* them is the only thing standing between a teacher and the ability
    # to mint accounts or reset passwords. Executing them as a non-admin is the
    # only way to prove the check fires rather than merely being present.
    try:
        r.q(
            """
            insert into erph.user (username, password_hash, full_name, role)
            values ('admin.uji', 'scrypt$x', 'Pentadbir Ujian', 'pentadbir');
            insert into erph.school_member (school_id, user_id, role)
            select s.id, u.id, 'pentadbir' from erph.school s, erph.user u
            where s.kod_sekolah = 'SKTEST' and u.username = 'admin.uji';
            """
        )
        conn.commit()

        admin: list[tuple[str, bool]] = []
        NEW_HASH = "'scrypt$16384$8$1$abcdefghijklmnop$qrstuvwxyz'"

        # A Guru Biasa must not be able to reach any of the admin functions.
        act_as("uji")
        msg = refused(
            f"select erph.admin_create_member({SK}, 'guru.baru', 'Guru Baru', "
            f"'guru_biasa', {NEW_HASH})"
        )
        admin.append(("Guru Biasa cannot create an account", "pentadbir" in msg))

        msg = refused(
            f"select erph.admin_reset_password({SK}, (select id from erph.user "
            f"where username='uji'), {NEW_HASH})"
        )
        admin.append(("Guru Biasa cannot reset a password", "pentadbir" in msg))

        msg = refused(f"select erph.admin_set_class({SK}, null, '6 Ujian', 6::smallint, '2026/2027', true)")
        admin.append(("Guru Biasa cannot add a class", "pentadbir" in msg))

        msg = refused(f"select erph.admin_set_subject({SK}, 'MAT', false)")
        admin.append(("Guru Biasa cannot deactivate a subject", "pentadbir" in msg))

        # The administrator reaches all of them.
        act_as("admin.uji")
        new_id = r.one(
            f"select erph.admin_create_member({SK}, 'guru.baru', 'Guru Baru', "
            f"'guru_biasa', {NEW_HASH})"
        )[0]
        # Commit now: the next assertion deliberately rolls back on refusal, and
        # an uncommitted insert would be undone by that rollback.
        conn.commit()
        admin.append(("Administrator creates an account", new_id is not None))

        # The account must be enrolled too: a user with no school cannot sync,
        # review or report, and would be invisible to the list that fixes it.
        enrolled = r.one(
            f"select count(*) from erph.school_member m join erph.user u on u.id=m.user_id "
            f"where m.school_id = {SK} and u.username='guru.baru'"
        )[0]
        admin.append(("new account is enrolled in the school", enrolled == 1))

        # Duplicate usernames must be refused, on the lowercased name - `Admin`
        # and `admin` are the same person to a case-insensitive login.
        msg = refused(
            f"select erph.admin_create_member({SK}, 'GURU.BARU', 'Seorang Lagi', "
            f"'guru_biasa', {NEW_HASH})"
        )
        admin.append(
            ("duplicate username refused case-insensitively", "telah digunakan" in msg)
        )

        # Creating the same class twice must name the class, not raise a raw
        # unique_violation that would surface in the UI as Postgres jargon.
        r.q(f"select erph.admin_set_class({SK}, null, '6 Ujian', 6::smallint, '2026/2027', true)")
        conn.commit()
        msg = refused(f"select erph.admin_set_class({SK}, null, '6 Ujian', 6::smallint, '2026/2027', true)")
        admin.append(("duplicate class refused by name", "sudah wujud" in msg))

        # Password reset must invalidate the old password and clear the lockout.
        r.q(
            f"update erph.user set failed_logins = 5, locked_until = now() + interval '15 minutes' "
            f"where username = 'guru.baru'"
        )
        conn.commit()
        r.q(
            f"select erph.admin_reset_password({SK}, "
            f"(select id from erph.user where username='guru.baru'), {NEW_HASH})"
        )
        conn.commit()
        lock = r.one(
            "select failed_logins, locked_until from erph.user where username='guru.baru'"
        )
        admin.append(("reset clears the lockout", lock[0] == 0 and lock[1] is None))

        # The session is an administrator setting now, so a malformed one has to
        # be caught here rather than surfacing as a CHECK-constraint violation.
        msg = refused(
            f"select erph.admin_set_setting({SK}, 5::smallint, '16:00', true, 'sekolah-2026')"
        )
        admin.append(("malformed session refused", "TTTT/TTTT" in msg))

        r.q(f"select erph.admin_set_setting({SK}, 5::smallint, '16:00', true, '2027/2028')")
        conn.commit()
        sess = r.one(
            f"select current_session from erph.school_setting where school_id = {SK}"
        )[0]
        admin.append(("administrator can roll the session over", sess == "2027/2028"))
        # Put it back so later assertions see the fixture's own value.
        r.q(f"select erph.admin_set_setting({SK}, 5::smallint, '16:00', true, '2026/2027')")
        conn.commit()

        # ── the school's own week numbering ──────────────────────────────
        # A declared week cascades forward, so what these write paths are
        # really guarding is two rows that individually look fine but
        # contradict each other - the pair that makes numbering run backwards.
        act_as("uji")
        msg = refused(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 34::smallint, "
            f"'2026-10-19'::date, '2026-10-23'::date, null, null)"
        )
        admin.append(("Guru Biasa cannot set the calendar", "pentadbir" in msg, msg))

        act_as("admin.uji")
        msg = refused(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 34::smallint, "
            f"'2026-10-20'::date, '2026-10-24'::date, null, null)"
        )
        admin.append(("a week may only start on a Monday", "Isnin" in msg))

        msg = refused(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 34::smallint, "
            f"'2026-10-19'::date, '2026-10-22'::date, null, null)"
        )
        admin.append(("…and must end on that week's Friday", "Jumaat" in msg))

        r.q(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 34::smallint, "
            f"'2026-10-19'::date, '2026-10-23'::date, 'Minggu PTS', null)"
        )
        conn.commit()
        row = r.one(
            "select week_no, start_date, end_date, label from erph.academic_calendar "
            "where start_date = '2026-10-19'"
        )
        admin.append(
            (
                "a declared week is stored with its name",
                row is not None
                and row[0] == 34
                and str(row[1]) == "2026-10-19"
                and str(row[2]) == "2026-10-23"
                and row[3] == "Minggu PTS",
                f"{row}",
            )
        )

        # The cascade itself: the very next Monday agrees with it, so 34 → 35
        # and nothing between them needs a row of its own.
        r.q(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 35::smallint, "
            f"'2026-10-26'::date, '2026-10-30'::date, null, null)"
        )
        conn.commit()

        # Too low a number on a later date - 36 is what 2 Nov owes 26 Oct, so
        # declaring 33 would make numbering run backwards across the pair.
        msg = refused(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 33::smallint, "
            f"'2026-11-02'::date, '2026-11-06'::date, null, null)"
        )
        admin.append(("a later week may not number below its neighbour", "sekurang-kurangnya" in msg, msg))

        # The mirror of it: too high a number on an earlier date pushes
        # everything after it past the rows that are already standing.
        msg = refused(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 40::smallint, "
            f"'2026-10-12'::date, '2026-10-16'::date, null, null)"
        )
        admin.append(("an earlier week may not push its successor down", "tidak melebihi" in msg, msg))

        # And one number may only ever belong to one Monday.
        msg = refused(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 35::smallint, "
            f"'2026-11-02'::date, '2026-11-06'::date, null, null)"
        )
        admin.append(("one number belongs to one date", "tarikh lain" in msg, msg))

        # An edit arrives with the week it is replacing, so the old row goes in
        # the same transaction rather than being left standing beside the new.
        r.q(
            f"select erph.admin_set_calendar_week({SK}, '2026/2027', 36::smallint, "
            f"'2026-10-26'::date, '2026-10-30'::date, null, 35::smallint)"
        )
        conn.commit()
        after_edit = r.q(
            "select week_no from erph.academic_calendar where start_date = '2026-10-26'"
        )
        admin.append(
            (
                "an edit replaces rather than duplicates",
                len(after_edit) == 1 and after_edit[0][0] == 36,
                f"{after_edit}",
            )
        )

        # Handing a week back to the grid is a delete and nothing else - no
        # copy of the override lives anywhere else in the system.
        r.q(f"select erph.admin_clear_calendar_week({SK}, '2026/2027', 34::smallint)")
        r.q(f"select erph.admin_clear_calendar_week({SK}, '2026/2027', 36::smallint)")
        conn.commit()
        left = r.one("select count(*) from erph.academic_calendar")[0]
        admin.append(("clearing hands the week back to the grid", left == 0, f"{left} left"))

        # ── school identity ───────────────────────────────────────────────
        act_as("uji")
        msg = refused(
            f"select erph.admin_set_school({SK}, 'SKTEST', 'Tidak Sah', null, null, null, '/logo.png')"
        )
        admin.append(("Guru Biasa cannot change school info", "pentadbir" in msg))

        act_as("admin.uji")
        msg = refused(
            f"select erph.admin_set_school({SK}, 'SKTEST', 'X', null, null, null, 'javascript:alert(1)')"
        )
        admin.append(("malformed logo URL refused", "URL" in msg))

        # The code is checked before anything is written, so a malformed one
        # changes nothing at all - and the message is a sentence a person can
        # act on rather than Postgres naming a constraint.
        msg = refused(
            f"select erph.admin_set_school({SK}, 'bad code!', 'X', null, null, null, '/logo.png')"
        )
        admin.append(("malformed school code refused", "3-24 aksara" in msg, msg))
        admin.append(
            (
                "a refused write leaves the code alone",
                r.one(f"select kod_sekolah from erph.school where id = {SK}")[0] == "SKTEST",
            )
        )

        # The code is a label, not a foreign key - nothing joins on it - so
        # changing it has to be possible for a pentadbir. It is changed here
        # and put straight back: every fixture below resolves this school
        # through `kod_sekolah='SKTEST'`, so leaving it as SK9999 would make
        # the assertions (and the cleanup) silently see no rows at all.
        r.q(
            f"select erph.admin_set_school({SK}, 'SK9999', 'Sekolah Ujian Baharu', 'PPD Ujian', "
            f"'JPN Ujian', 'Bersatu Kita Teguh', '/logo.png')"
        )
        conn.commit()
        row = r.one(
            f"select kod_sekolah, nama, ppd, motto, logo_url from erph.school where id = {SK}"
        )
        admin.append(
            (
                "administrator can set school info and its code",
                row
                == (
                    "SK9999",
                    "Sekolah Ujian Baharu",
                    "PPD Ujian",
                    "Bersatu Kita Teguh",
                    "/logo.png",
                ),
                str(row),
            )
        )

        # Restore the fixture's own code - `SK` is a subquery on it, and so is
        # the DELETE that reaps this fixture.
        r.q(
            f"select erph.admin_set_school({SK}, 'SKTEST', 'Sekolah Ujian Baharu', 'PPD Ujian', "
            f"'JPN Ujian', null, null)"
        )
        conn.commit()

        # ── supervision assignment ─────────────────────────────────────────
        # This is the switch that decides which plans a GPK can even see, so
        # who may throw it matters as much as the check that reads it.
        def uid(name: str) -> str:
            value = r.one(f"select id from erph.user where username = '{name}'")[0]
            return f"'{value}'"

        act_as("uji")
        msg = refused(
            f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('gpk.uji')})"
        )
        admin.append(("Guru Biasa cannot assign supervisors", "pentadbir" in msg))

        act_as("admin.uji")
        msg = refused(
            f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('uji')})"
        )
        admin.append(("nobody supervises themselves", "diri sendiri" in msg))

        # A Guru Biasa is not a valid supervisor - assigning one would quietly
        # hand them read access to every plan belonging to the person they
        # "supervise", which is precisely the access the scope check denies.
        msg = refused(
            f"select erph.admin_set_supervisor({SK}, {uid('gpk.uji')}, {uid('uji')})"
        )
        admin.append(("a Guru Biasa cannot be a supervisor", "GPK atau Guru Besar" in msg))

        r.q(f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('gpk.uji')})")
        conn.commit()
        admin.append(
            (
                "administrator can assign a GPK",
                r.one(
                    f"select u.username from erph.school_member m "
                    f"join erph.user u on u.id = m.supervisor_id "
                    f"where m.school_id = {SK} and m.user_id = {uid('uji')}"
                )[0]
                == "gpk.uji",
            )
        )

        # Clearing it puts the teacher back under the Guru Besar alone, which
        # is the state a brand-new account starts in.
        r.q(f"select erph.admin_set_supervisor({SK}, {uid('uji')}, null)")
        conn.commit()
        admin.append(
            (
                "and can clear it again",
                r.one(
                    f"select supervisor_id from erph.school_member "
                    f"where school_id = {SK} and user_id = {uid('uji')}"
                )[0]
                is None,
            )
        )
        # The flow block above left it assigned; restore the same state so the
        # cleanup and any later assertion see a coherent fixture.
        r.q(f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('gpk.uji')})")
        conn.commit()

        # ── the supervisor must be the level above, not a peer ─────────────
        # The accounts UI only offers the level above, but the function is the
        # authorization boundary. A direct call must not be able to install a
        # peer GPK (or a GPK above a Guru Besar) as a reviewer.
        msg = refused(
            f"select erph.admin_set_supervisor({SK}, {uid('gb.uji')}, {uid('gpk.uji')})"
        )
        admin.append(
            (
                "a GPK cannot supervise a Guru Besar",
                "Guru Besar hanya boleh diselia" in msg,
                msg,
            )
        )

        r.q(f"select erph.admin_set_supervisor({SK}, {uid('gpk.uji')}, {uid('gb.uji')})")
        conn.commit()
        admin.append(
            (
                "a Guru Besar can supervise a GPK",
                r.one(
                    f"select u.username from erph.school_member m "
                    f"join erph.user u on u.id = m.supervisor_id "
                    f"where m.school_id = {SK} and m.user_id = {uid('gpk.uji')}"
                )[0]
                == "gb.uji",
            )
        )
        r.q(f"select erph.admin_set_supervisor({SK}, {uid('gpk.uji')}, null)")
        conn.commit()

        # Promoting a teacher to GPK must not leave the GPK who supervised them
        # in place: that would make a peer the reviewer of their own work.
        r.q(
            f"select erph.admin_set_member({SK}, {uid('uji')}, "
            f"'gpk'::erph.member_role, true)"
        )
        conn.commit()
        admin.append(
            (
                "promotion revalidates the old supervisor",
                r.one(
                    f"select supervisor_id from erph.school_member "
                    f"where school_id = {SK} and user_id = {uid('uji')}"
                )[0]
                is None,
            )
        )
        msg = refused(
            f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('gpk.uji')})"
        )
        admin.append(("a GPK cannot be supervised by a peer GPK", "Guru Besar" in msg, msg))

        r.q(
            f"select erph.admin_set_member({SK}, {uid('uji')}, "
            f"'guru_biasa'::erph.member_role, true)"
        )
        conn.commit()
        r.q(f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('gpk.uji')})")
        conn.commit()

        # A GPK who is deactivated cannot keep the teachers assigned to them.
        # Those plans would otherwise fall out of every GPK queue.
        r.q(
            f"select erph.admin_set_member({SK}, {uid('gpk.uji')}, "
            f"'gpk'::erph.member_role, false)"
        )
        conn.commit()
        admin.append(
            (
                "deactivating a GPK clears their supervisees",
                r.one(
                    f"select supervisor_id from erph.school_member "
                    f"where school_id = {SK} and user_id = {uid('uji')}"
                )[0]
                is None,
            )
        )
        r.q(
            f"select erph.admin_set_member({SK}, {uid('gpk.uji')}, "
            f"'gpk'::erph.member_role, true)"
        )
        conn.commit()
        r.q(f"select erph.admin_set_supervisor({SK}, {uid('uji')}, {uid('gpk.uji')})")
        conn.commit()

        # ── deactivating an account deactivates the membership too ────────
        # `admin_set_member` writes both rows that hold the role, and it has
        # to write both halves of the change: every SQL policy reads
        # `school_member.is_active`, so a dismissed teacher left active in the
        # membership would still sit in a monitoring roster, still satisfy
        # `has_role` inside the review RPCs, and still be reminded.
        act_as("admin.uji")
        uji_role = r.one("select role::text from erph.user where username='uji'")[0]
        r.q(
            f"select erph.admin_set_member({SK}, {uid('uji')}, "
            f"'{uji_role}'::erph.member_role, false)"
        )
        conn.commit()
        member_active = r.one(
            f"select m.is_active from erph.school_member m "
            f"where m.school_id = {SK} and m.user_id = {uid('uji')}"
        )[0]
        admin.append(
            (
                "deactivating an account deactivates its membership",
                member_active is False,
                f"membership still active={member_active}",
            )
        )
        # Restore the fixture: the rest of the run expects an active teacher.
        r.q(
            f"select erph.admin_set_member({SK}, {uid('uji')}, "
            f"'{uji_role}'::erph.member_role, true)"
        )
        conn.commit()

        # ── the school's figures are a supervisor's question ──────────────
        # `school_week_history` is SECURITY DEFINER, so the caller's own RLS is
        # never consulted: the check inside it is the only thing between a
        # stranger and a school's year. It had none, and its single-week
        # sibling accepted any member - so a Guru Biasa was the one role that
        # could still see the school from a dashboard which hid the card.
        act_as("gpk.uji")
        own_history = r.one(
            f"select count(*) from erph.school_week_history({SK}::uuid, "
            f"'2026/2027'::text, 1::smallint, 2::smallint)"
        )[0]
        admin.append(
            (
                "a supervisor still reads their school's history",
                own_history == 2,
                f"got {own_history}",
            )
        )
        # Belongs to this school, and still may not: the totals are a
        # supervisor's question, not a teacher's.
        act_as("uji")
        msg = refused(
            f"select count(*) from erph.school_week_history({SK}::uuid, "
            f"'2026/2027'::text, 1::smallint, 2::smallint)"
        )
        admin.append(
            ("a Guru Biasa may not read the school's figures", "dibenarkan" in msg, msg)
        )
        msg = refused(
            f"select compliance from erph.school_week_stats({SK}::uuid, "
            f"'2026/2027'::text, 1::smallint)"
        )
        admin.append(
            ("…nor the week's compliance", "dibenarkan" in msg, msg)
        )
        # A school they do not belong to is refused for the same reason a
        # supervisor is allowed the first: the check is the same one.
        act_as("gpk.uji")
        msg = refused(
            f"select * from erph.school_week_history("
            f"'00000000-0000-4000-8000-0000000000ff'::uuid, '2026/2027'::text, "
            f"1::smallint, 2::smallint)"
        )
        admin.append(("a school they do not belong to is refused", "dibenarkan" in msg, msg))

        # ── a plan under review is not rewritten by its owner ─────────────
        # The editor locks a plan once it has been submitted, and the server
        # now says the same. A client that bypassed the editor used to be able
        # to change the content of a plan sitting in a reviewer's queue - and
        # the version moved under the signature that reviewer was about to make.
        r.q(
            """
            insert into erph.rph_document (school_id, owner_id, class_ids, subject_code,
                                           session, week_no, plan_date, payload)
            select s.id, u.id, array[c.id], 'MAT', '2026/2027', 2, '2026-10-12',
                   '{"objektif":"asli"}'::jsonb
              from erph.school s, erph.user u, erph.class c
             where s.kod_sekolah='SKTEST' and c.nama='5 Ujian' and u.username='uji';
            """
        )
        conn.commit()
        doc2 = r.one(
            f"select id from erph.rph_document where school_id = {SK} and week_no = 2"
        )[0]
        class_id = r.one("select id from erph.class where nama='5 Ujian'")[0]

        act_as("uji")
        # Submitted the legitimate way, so the plan is genuinely under review.
        r.q(f"select erph.submit_rph('{doc2}', true)")
        conn.commit()
        before = r.one(
            f"select payload::text, version, status::text "
            f"from erph.rph_document where id = '{doc2}'"
        )

        op = json.dumps(
            [
                {
                    "op_id": str(uuid.uuid4()),
                    "id": str(doc2),
                    "class_ids": [str(class_id)],
                    "subject_code": "MAT",
                    "session": "2026/2027",
                    "week_no": 2,
                    "plan_date": "2026-10-12",
                    "payload": {"objektif": "DIBAWAH"},
                    # A status the server does not accept. It must be dropped,
                    # not turned into a withdrawal from the reviewer's queue.
                    "status": "draft",
                }
            ]
        )
        r.q(f"select erph.sync_rph('{op}'::jsonb)")
        conn.commit()
        after = r.one(
            f"select payload::text, version, status::text "
            f"from erph.rph_document where id = '{doc2}'"
        )
        admin.append(
            (
                "a plan under review keeps its content",
                "DIBAWAH" not in after[0] and "asli" in after[0],
                f"payload now {after[0][:70]}",
            )
        )
        admin.append(
            ("…and its version", after[1] == before[1], f"{before[1]} → {after[1]}")
        )
        admin.append(
            (
                "…and stays in the reviewer's queue",
                after[2] == "submitted",
                f"status now {after[2]}",
            )
        )

        # ── one plan may cover several classes ─────────────────────────────
        # 020 widened `class_id` to `class_ids`: the wizard ticks classes, so a
        # plan filed for two classes is one document with both. The op's set is
        # canonicalised server-side, an overlap with an existing plan merges
        # onto it, and a lone `class_id` - what the first release sent - is
        # still honoured as a one-element set, because an installed PWA keeps
        # running the app shell it precached.
        #
        # '6 Ujian' already exists - the admin console test above created it.
        class_id2 = r.one("select id from erph.class where nama='6 Ujian'")[0]

        act_as("uji")
        multi_op = json.dumps(
            [
                {
                    "op_id": str(uuid.uuid4()),
                    "id": str(uuid.uuid4()),
                    "class_ids": [str(class_id), str(class_id2)],
                    "subject_code": "MAT",
                    "session": "2026/2027",
                    "week_no": 6,
                    "plan_date": "2026-11-02",
                    "payload": {"objektif": "Dua kelas"},
                },
                # The same logical plan, flushed from a second device with the
                # scalar wire format: one of the two classes, same key.
                {
                    "op_id": str(uuid.uuid4()),
                    "class_id": str(class_id2),
                    "subject_code": "MAT",
                    "session": "2026/2027",
                    "week_no": 6,
                    "plan_date": "2026-11-02",
                    "payload": {"objektif": "Dari peranti kedua"},
                },
            ]
        )
        r.q(f"select erph.sync_rph('{multi_op}'::jsonb)")
        conn.commit()
        merged = r.one(
            f"""
            select class_ids::text, payload->>'objektif', (select count(*) from erph.rph_document d3
             where d3.owner_id = (select id from erph.user where username='uji')
               and d3.session = '2026/2027' and d3.week_no = 6)
              from erph.rph_document
             where school_id = {SK} and week_no = 6
            """
        )
        got_ids = set(str(merged[0]).strip("{}").split(",")) & {str(class_id), str(class_id2)}
        admin.append(
            ("sync applies a multi-class plan as one document", merged[2] == 1, f"{merged[2]} rows"),
        )
        admin.append(
            ("…and the overlapping op unions into it", sorted(got_ids) == sorted([str(class_id), str(class_id2)]), merged[0]),
        )
        admin.append(
            ("…with the newer payload", merged[1] == "Dari peranti kedua", str(merged[1])),
        )

        # ── reopening an approval is controlled and audited ────────────────
        act_as("gpk.uji")
        msg = refused(f"select erph.batal_sahkan_rph({DOC}, 'Salah tanda')")
        admin.append(("a GPK cannot reopen an approval", "Guru Besar" in msg, msg))

        msg = refused(f"select erph.batal_sahkan_rph({DOC}, '   ')")
        admin.append(("reopening needs a reason", "Sebab" in msg, msg))

        act_as("gb.uji")
        r.q(f"select erph.batal_sahkan_rph({DOC}, 'Salah tanda')")
        conn.commit()
        reopened = r.one(
            f"select status::text, grade from erph.rph_document where id = {DOC}"
        )
        admin.append(
            (
                "a Guru Besar can reopen an approval",
                reopened == ("returned", 0),
                str(reopened),
            )
        )
        reopen_notice = r.one(
            f"""
            select title, body
              from erph.notification
             where user_id = (select owner_id from erph.rph_document where id = {DOC})
               and title = 'Pengesahan RPH dibatalkan'
             order by created_at desc
             limit 1
            """
        )
        admin.append(
            (
                "the teacher is told why the approval was reopened",
                reopen_notice is not None and "Salah tanda" in reopen_notice[1],
                str(reopen_notice),
            )
        )
        reopened_audit = r.one(
            f"""
            select count(*) from erph.audit_log
             where entity_id = {DOC} and action = 'batal_sahkan'
            """
        )[0]
        admin.append(("the reopening leaves an audit row", reopened_audit == 1))

        # ── the Administrator is visible only to a pentadbir ──────────────
        # Two policies, both of which previously let a GPK read the
        # Administrator's account through `shares_school_with` / `is_staff`.
        #
        # These must run as `authenticated`: this connection owns the tables
        # and owners bypass RLS entirely, so querying as ourselves would prove
        # nothing but our own privilege. `SET ROLE` is transactional, so a
        # rollback restores it along with everything else.
        def visible_to_gpk(sql: str):
            """Row count the GPK sees, or `denied` if the grant refused outright."""
            try:
                r.q("set role authenticated")
                value = r.q(sql)[0][0]
                conn.commit()
                return value
            except Exception as e:  # noqa: BLE001
                conn.rollback()
                return f"denied: {str(e).splitlines()[0][:60]}"

        act_as("gpk.uji")
        profiles = visible_to_gpk("select count(*) from erph.user where role = 'pentadbir'")
        admin.append(
            ("a GPK cannot read a pentadbir's profile", profiles in (0,) or str(profiles).startswith("denied"), str(profiles))
        )
        members = visible_to_gpk(
            "select count(*) from erph.school_member where role = 'pentadbir'"
        )
        admin.append(("a GPK cannot read a pentadbir's membership", members == 0, str(members)))
        # …but they can still see themselves, or monitoring breaks for exactly
        # the people who need it.
        own = visible_to_gpk("select count(*) from erph.school_member where role = 'gpk'")
        admin.append(("a GPK still reads their own membership", own == 1, str(own)))

        # `SET ROLE` survives a COMMIT (it is reverted by ROLLBACK only), so the
        # seed below would otherwise run as `authenticated` and hit RLS.
        r.q("reset role")
        conn.commit()

        for label, ok, *rest in admin:
            print(f"  [{'OK ' if ok else 'FAIL'}] {label}")
            errors += 0 if ok else 1
    except Exception as e:  # noqa: BLE001
        conn.rollback()
        print(f"  [FAIL] admin set-up: {str(e).splitlines()[0][:160]}")
        errors += 1

    # ── clean up EVERYTHING the behaviour tests created, before seeding ────
    # Order matters: rph_document.school_id has no ON DELETE (deliberate - a
    # statutory record must not vanish with its school), so the document has to
    # go first or the school delete fails and every later count is polluted by
    # fixture rows (this is exactly how the seed assertions first "failed").
    try:
        r.q(
            f"""
            -- rph_revision is append-only: only a purge may delete from it.
            select set_config('app.purge', '1', false);
            delete from erph.rph_document where school_id = {SK};
            delete from erph.school where id = {SK};  -- cascades member/class/setting
            delete from erph.user where username in
              ('uji', 'gpk.uji', 'gb.uji', 'admin.uji', 'guru.baru');
            delete from erph.subject where code = 'MAT';
            select set_config('app.purge', '0', false);
            """
        )
        conn.commit()
    except Exception as e:  # noqa: BLE001
        conn.rollback()
        print(f"  [cleanup] {str(e).splitlines()[0][:160]}")

    # ── layer 4: seed data ────────────────────────────────────────────────
    # The seed is SQL too, so it gets executed and asserted on rather than
    # trusted: a hash column that silently lost its value, or a membership row
    # that never landed, would only surface as "why can't I log in?".
    seed_file = ROOT / "db" / "seed.sql"
    if not seed_file.exists():
        print("\nseed: db/seed.sql not found - skipped")
    else:
        print("\nseed:")
        seed_sql = seed_file.read_text(encoding="utf-8")
        seed_errors_before = errors
        try:
            with conn.cursor() as cur:
                cur.execute(seed_sql)
            conn.commit()
            print("  [OK ] db/seed.sql applied")
        except Exception as e:  # noqa: BLE001
            conn.rollback()
            print(f"  [FAIL] {str(e).splitlines()[0][:190]}")
            errors += 1

        if errors == seed_errors_before:
            seed_checks: list[tuple[str, bool, str]] = []

            def scheck(label, cond, detail=""):
                seed_checks.append((label, bool(cond), detail))

            n_users = r.one("select count(*) from erph.user")[0]
            roles = {row[0] for row in r.q("select distinct role from erph.user")}
            expected_roles = {
                "guru_biasa",
                "gpk",
                "guru_besar",
                "pentadbir",
                "system",
            }
            scheck(
                "one account per member_role",
                n_users == 5 and roles == expected_roles,
                f"{n_users} accounts, roles={sorted(roles)}",
            )

            orphan = r.one(
                """select count(*) from erph.user u
                   where u.is_active
                     and not exists (select 1 from erph.school_member m
                                     where m.user_id = u.id)"""
            )[0]
            scheck("every active account has a school membership", orphan == 0, f"{orphan} orphaned")

            bad_hash = r.one(
                """select count(*) from erph.user
                   where is_active and password_hash not like 'scrypt$%'"""
            )[0]
            scheck("active accounts carry a scrypt hash", bad_hash == 0, f"{bad_hash} malformed")

            inactive = r.one(
                "select count(*) from erph.user where role = 'system' and not is_active"
            )[0]
            scheck("system account cannot log in (is_active=false)", inactive == 1, f"got {inactive}")

            n_subj = r.one("select count(*) from erph.subject")[0]
            n_cls = r.one("select count(*) from erph.class")[0]
            scheck("3 subjects and 3 classes", n_subj == 3 and n_cls == 3,
                   f"subjects={n_subj} classes={n_cls}")

            submitted = r.one(
                """select count(*) from erph.rph_document where status = 'submitted'"""
            )[0]
            scheck("one submitted plan for the reviewer screens", submitted == 1,
                   f"found {submitted}")

            # the seeded plan must actually satisfy KPM completeness, or the
            # reviewer would grade something the teacher could not have submitted
            pct = r.one(
                """select erph.rph_completeness(payload) from erph.rph_document
                   where status = 'submitted' limit 1"""
            )
            scheck("seeded plan scores 100% complete", pct and pct[0] == 100,
                   f"got {pct[0] if pct else None}")

            print("seed inventory:")
            for label, ok, detail in seed_checks:
                print(
                    f"  [{'OK ' if ok else 'FAIL'}] {label}"
                    + (f" - {detail}" if not ok else "")
                )
                if not ok:
                    errors += 1

    conn.close()
    print()
    print("RESULT:", "schema executed + verified" if errors == 0 else f"{errors} failure(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
