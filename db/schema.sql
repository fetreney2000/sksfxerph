-- ============================================================================
-- eRPH · Supabase / PostgreSQL 15 schema  ·  v2 (refined)
-- Sistem Rancangan Pengajaran Harian - single school, Supabase free tier
--
-- Conventions
--   * snake_case, uuid PKs (client pre-generates ids for offline sync)
--   * every tenant-owned row carries school_id → RLS becomes a one-liner
--   * server clock for all timestamps; client clock only via client_updated_at
--   * enums for closed value sets; check constraints for open sets
--   * business-rule writes go through SECURITY DEFINER RPCs; table policies
--     are mostly SELECT + owner-write
--
-- Section map
--   1 Extensions        8 RPCs (submit / review / sync / stats)
--   2 Enum types        9 Triggers (append-only guards)
--   3 Helpers          10 Indexes (inline with tables)
--   3b erph.actor()    11 Row Level Security
--   4 Org & identity   12 Storage buckets & policies
--   5 Reference data   13 Views
--   6 Teaching context 14 pg_cron jobs (commented)
--   7 Core documents   15 Expose schema + grants
--
-- Auth: Supabase Auth (GoTrue) is NOT used. Accounts are `erph.user`
-- (username + scrypt hash), sessions are signed cookies minted by our route
-- handlers, and `erph.actor()` (§3b) is the only way anything learns who is
-- making a request.
-- ============================================================================

-- ── 1 · EXTENSIONS ───────────────────────────────────────────────────────────
create extension if not exists pg_trgm;   -- typo-tolerant search on DSKP text
-- pg_cron is toggled per project in Supabase (Database → Extensions)

-- ── 1b · SCHEMA ─────────────────────────────────────────────────────────────
-- Everything lives in `erph`, NOT `public`, so the app's tables never collide
-- with extensions or other integrations that install into `public`, and the
-- blast radius of a mistaken grant is one schema instead of everything.
create schema if not exists erph;
--
-- Exposing it to the Data API is a two-step process (Supabase "Using custom
-- schemas"); the GRANTs are at the END of this file, after the objects exist:
--   1. Dashboard → Settings → API → Exposed schemas → add `erph`
--   2. run this file (the grants are part of it)
--
-- Every object below is schema-qualified on purpose. RLS policies evaluate
-- under the *requesting role's* search_path (`"$user", public`), so an
-- unqualified `is_member(...)` in a policy would not resolve at runtime even
-- though the migration applied cleanly.

-- ── 2 · ENUM TYPES ───────────────────────────────────────────────────────────
create type erph.member_role as enum (
  -- Renamed from teacher/coordinator/admin to the job titles people recognise.
  -- `pentadbir` is new: app set-up only, deliberately outside `is_staff`, so it
  -- can never review, monitor or read the audit log.
  'guru_biasa',   -- Guru Mata Pelajaran; writes and submits own RPH
  'gpk',          -- Guru Penolong Kanan; reviews and monitors
  'guru_besar',   -- PGB; approves what the GPK forwards
  'pentadbir',    -- Administrator; set-up and manage the app only
  'system'        -- seeded/service accounts
);

-- The office a person actually holds, printed on the JAWATAN row of the weekly
-- cover sheet. Deliberately *not* the same question as `member_role`:
--
--   · `member_role` is what the account may do inside the app. Three people
--     with completely different jobs can hold 'gpk', and 'guru_biasa' says
--     nothing about whether the person is, say, a subject coordinator.
--   · `erph.jawatan` is who they are to the district reading the printed
--     sheet, which is why one role maps to several jawatan (the three
--     Penolong Kanan offices) and why it has to be chosen rather than derived.
--
-- NULL means "not set yet" and prints as "-". It is never guessed: a cover
-- sheet that names an office nobody set would be a claim the school never
-- made, which is the failure this column exists to replace.
create type erph.jawatan as enum (
  'guru_biasa',      -- Guru Biasa
  'pk_pentadbiran',  -- Penolong Kanan Pentadbiran
  'pk_hem',          -- Penolong Kanan HEM
  'pk_kokum',        -- Penolong Kanan Kokum
  'guru_besar'       -- Guru Besar
);

-- One-stage review: Guru Biasa submits -> GPK or Guru Besar decides. The
-- `forwarded` value remains only for rows written by the retired two-stage
-- flow; migration 032 converts them to `submitted` so they are decidable
-- again. Nothing in the current app produces it.
create type erph.rph_status as enum
  ('draft','submitted','forwarded','approved','returned');

create type erph.curriculum as enum ('KSSR','KSSM','PRASEKOLAH');

create type erph.template_visibility as enum ('private','school','system');

create type erph.notification_type as enum
  ('deadline','forwarded','submitted','returned','approved','comment','reminder','system');

-- ── 3 · HELPERS (SQL functions used by triggers & policies) ──────────────────
create or replace function erph.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

-- Append-only guard: UPDATE/DELETE blocked unless a purge switch is set
-- (retention job: select set_config('app.purge','1',true); …)
create or replace function erph.forbid_mutation()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.purge', true), '0') = '1' then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  raise exception '% tidak dibenarkan pada %.% (jadual hanya boleh dibaca)',
    tg_op, tg_table_schema, tg_table_name;
end $$;

-- Review-state guard: status / grade / reviewed_* may ONLY change inside
-- SECURITY DEFINER RPCs (app.rpc='1') or trusted server code (app.allow_review='1').
-- Prevents a client from PATCHing status='approved' directly through PostgREST.
create or replace function erph.guard_review_fields()
returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE'
     and (new.status is distinct from old.status
          or new.grade is distinct from old.grade
          or new.reviewed_by is distinct from old.reviewed_by)
     and coalesce(current_setting('app.rpc', true), '0') <> '1'
     and coalesce(current_setting('app.allow_review', true), '0') <> '1'
  then
    raise exception 'Status semakan hanya boleh ditukar melalui submit_rph(), sahkan_rph() atau hantar_balik_rph()';
  end if;
  return new;
end $$;

-- Completeness per KPM FAQ (profil SK/SP, objektif, aktiviti, refleksi, intervensi)
-- Completeness per the school's submitted form, not the KPM circular: the four
-- things it cannot be issued without. MUST match `completeness()` in
-- lib/schemas/rph.ts byte for byte - tests/unit/completeness.test.ts runs the
-- same fixtures through both so the editor's meter and `submit_rph`'s gate can
-- never disagree.
-- returns 0..100 → drives the editor progress meter and the submit gate
create or replace function erph.rph_completeness(p_payload jsonb,
                                                  p_subject_code text default '')
returns smallint language plpgsql stable as $$
declare
  v int := 0;
  v_act jsonb := coalesce(p_payload->'aktiviti', '[]'::jsonb);
  v_dskp_exempt boolean;
begin
  select upper(coalesce(p_subject_code, '')) = 'BKAUNSELING'
      or exists (
           select 1 from erph.subject s
            where s.code = p_subject_code
              and lower(regexp_replace(btrim(s.nama), '\s+', ' ', 'g'))
                  = 'bimbingan dan kaunseling'
         )
    into v_dskp_exempt;

  -- 1. Standard Kandungan + Standard Pembelajaran
  if v_dskp_exempt
     or (nullif(trim(coalesce(p_payload->>'standard_kandungan','')), '') is not null
         and nullif(trim(coalesce(p_payload->>'standard_pembelajaran','')), '') is not null)
  then v := v + 25; end if;

  -- 2. Objektif + Kriteria Kejayaan
  if v_dskp_exempt
     or (nullif(trim(coalesce(p_payload->>'objektif','')), '') is not null
         and nullif(trim(coalesce(p_payload->>'kriteria_kejayaan','')), '') is not null)
  then v := v + 25; end if;

  -- 3. at least one Aktiviti PdPC carrying a name. `exists` over the array
  -- rather than a check on element 0: an activity list whose first entry is a
  -- blank separator line is not an empty list, and refusing to submit over it
  -- would be a gate that cannot be satisfied by filling the form correctly.
  if jsonb_typeof(v_act) = 'array' and exists (
       select 1 from jsonb_array_elements(v_act) e
        where nullif(trim(coalesce(e->>'nama','')), '') is not null)
  then v := v + 25; end if;

  -- 4. Refleksi
  if nullif(trim(coalesce(p_payload->>'refleksi','')), '') is not null
  then v := v + 25; end if;

  return v::smallint;
end $$;

-- The six rows the reviewer's AutoCheck shows, stored with the decision.
-- Completeness alone says 25/50/75/100; when a school turns the 100% gate off,
-- that number does not say *which* sections were missing from an approved
-- plan. This does, and it is the record Lampiran 7 is read against.
create or replace function erph.review_checklist(p_payload jsonb, p_stage text,
                                                  p_completeness smallint,
                                                  p_subject_code text default '')
returns jsonb language plpgsql stable as $$
declare
  v_dskp_exempt boolean;
begin
  select upper(coalesce(p_subject_code, '')) = 'BKAUNSELING'
      or exists (
           select 1 from erph.subject s
            where s.code = p_subject_code
              and lower(regexp_replace(btrim(s.nama), '\s+', ' ', 'g'))
                  = 'bimbingan dan kaunseling'
         )
    into v_dskp_exempt;

  return jsonb_build_object(
    'stage', p_stage,
    'completeness', p_completeness,
    'dskp_exempt', v_dskp_exempt,
    'standard_kandungan',
      v_dskp_exempt
      or nullif(trim(coalesce(p_payload->>'standard_kandungan','')), '') is not null,
    'standard_pembelajaran',
      v_dskp_exempt
      or nullif(trim(coalesce(p_payload->>'standard_pembelajaran','')), '') is not null,
    'objektif',
      v_dskp_exempt
      or nullif(trim(coalesce(p_payload->>'objektif','')), '') is not null,
    'kriteria_kejayaan',
      v_dskp_exempt
      or nullif(trim(coalesce(p_payload->>'kriteria_kejayaan','')), '') is not null,
    'aktiviti',
      (jsonb_typeof(coalesce(p_payload->'aktiviti', '[]'::jsonb)) = 'array'
       and exists (
         select 1 from jsonb_array_elements(coalesce(p_payload->'aktiviti', '[]'::jsonb)) e
          where nullif(trim(coalesce(e->>'nama','')), '') is not null)),
    'refleksi',
      nullif(trim(coalesce(p_payload->>'refleksi','')), '') is not null
  );
end $$;

-- ── 3b · WHO IS ACTING ──────────────────────────────────────────────────────
-- Single source of identity. Replaces `auth.uid()` because Supabase Auth
-- (GoTrue) is no longer used: accounts live in `erph.user`, sessions are our
-- own signed cookies, and no browser holds a Supabase JWT.
--
-- Two kinds of caller reach Postgres:
--
--   1. Someone with the PUBLISHABLE key hitting PostgREST directly (role
--      `anon`/`authenticated`). There is no `sub` in that token, so actor =
--      NULL and every RLS policy denies them. Deliberate: the browser must go
--      through our route handlers, and this is the backstop if it doesn't.
--
--   2. Our route handlers, authenticated with the SECRET key and identifying
--      the user via the `X-Erph-User` header.
--
-- The header is only honoured when the caller has already proven it holds the
-- secret key (`role = 'service_role'`, or `current_user` where the claims GUC
-- is absent). That proof comes from the key's signature, which is never
-- exposed to a browser - so a publishable-key caller cannot send
-- `X-Erph-User: <someone-else>` and impersonate them.
create or replace function erph.actor()
returns uuid
language plpgsql stable
set search_path = erph, public
as $$
declare
  v_claims jsonb;
  v_role   text;
  v_hdr    text;
begin
  begin
    v_claims := nullif(current_setting('request.jwt.claims', true), '')::jsonb;
  exception when others then
    v_claims := null;
  end;

  v_role := coalesce(v_claims->>'role', '');

  if v_role = 'service_role' or current_user = 'service_role' then
    -- Trusted path: read the identifying header, in whichever shape
    -- PostgREST exposes it (JSON object since v12, dotted GUC before that).
    begin
      v_hdr := nullif(current_setting('request.headers', true), '')::jsonb->>'x-erph-user';
    exception when others then
      v_hdr := nullif(current_setting('request.headers.x-erph-user', true), '');
    end;

    if v_hdr is not null
       and v_hdr ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then
      return v_hdr::uuid;
    end if;
    return null;
  end if;

  -- Unprivileged path: only a genuine token subject counts.
  return nullif(v_claims->>'sub', '')::uuid;
exception when others then
  -- Any malformed claims/header must fail closed, never open.
  return null;
end $$;

-- ── 4 · ORG & IDENTITY ───────────────────────────────────────────────────────
create table erph.school (
  id          uuid primary key default gen_random_uuid(),
  kod_sekolah text unique not null,                    -- KPM school code (natural key)
  nama        text not null,
  level       text not null check (level in ('prasekolah','rendah','menengah','kembar')),
  ppd         text,                                    -- district name (kept simple on free tier)
  jpn         text,                                    -- state name
  -- The two things the school owns about itself. `motto` is printed on the
  -- login screen; `logo_url` points into the public `school-assets` bucket.
  -- The crest is *not* stored here: a 166 KB image in a row read on every
  -- navigation would be paid for by every request, and `next/image` could not
  -- cache or re-encode it.
  motto       text,
  logo_url    text,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table erph.user (
  id            uuid primary key default gen_random_uuid(),
  -- Credentials. Supabase Auth (GoTrue) is deliberately NOT used: accounts live
  -- here and passwords are verified by our own handler (lib/server/auth).
  username      text not null,                        -- case-insensitive (index below)
  password_hash text not null,                        -- PHC-style scrypt string
  role          erph.member_role not null default 'guru_biasa',
  -- The office held at the school, for the JAWATAN row of the cover sheet.
  -- NULL until an administrator sets it - see erph.jawatan above.
  jawatan       erph.jawatan,
  is_active     boolean not null default true,
  failed_logins int not null default 0,               -- brute-force lockout
  locked_until  timestamptz,                          -- null = not locked
  password_changed_at timestamptz not null default now(),
  last_login_at timestamptz,

  -- Sign-in with a KPM Google account (DELIMa, @moe-dl.edu.my). NULL means
  -- "not linked yet", and password login keeps working whatever this says -
  -- the pentadbir has no MOE account at all.
  --
  -- `google_sub` is the identity. Google's `sub` is stable for the life of an
  -- account and the address is not, so it alone is used to find the row on
  -- every sign-in after the first. `google_email` is kept for display and for
  -- that first link, and deliberately not consulted again: an address handed to
  -- someone else must not become a way into the previous holder's account.
  --
  -- The UNIQUE index is doing more than tidiness - it is what makes linking
  -- idempotent under concurrent first sign-ins, since the loser of that race
  -- gets a constraint violation rather than two claims on one identity.
  google_sub    text unique,
  google_email  text,

  full_name     text not null,
  email         text,                                 -- optional; login is by username
  moe_id        text,                                 -- staff/teacher id if known
  phone         text,
  locale        text not null default 'ms-MY',
  avatar_url    text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index profile_email_idx on erph.user (lower(email));
-- Login matches case-insensitively and `/api/admin/accounts` creates accounts
-- from a form, so uniqueness has to hold on the *lowercased* name: `Admin` and
-- `admin` are the same person, not two. Without this the second insert wins the
-- race and both name the same teacher.
create unique index user_username_uniq on erph.user (lower(username));

create table erph.school_member (
  school_id  uuid not null references erph.school(id) on delete cascade,
  user_id    uuid not null references erph.user(id) on delete cascade,
  role       erph.member_role not null default 'guru_biasa',
  -- Free text, never written by any code path, and NOT what the cover sheet
  -- prints: the JAWATAN row reads erph.user.jawatan. This column being all
  -- NULL while still being the one the signature route consulted is exactly
  -- why every cover printed "-" beneath the signer's name.
  title      text,
  -- Who supervises this member's plans. NULL means *nobody*, and that is the
  -- deliberate default: a teacher with no supervisor is visible only to a Guru
  -- Besar, because "GPK can only view, review and sahkan rph of teachers under
  -- their supervision" has to mean something even when nobody assigned yet.
  -- Points at erph.user, not school_member, so it stays readable from the
  -- member's own row; the pair is checked in erph.admin_set_supervisor rather
  -- than as a column CHECK, because "is this user an active gpk in *this*
  -- school" is a cross-row question a CHECK cannot ask.
  supervisor_id uuid references erph.user(id) on delete set null,
  invited_at timestamptz not null default now(),
  joined_at  timestamptz,
  is_active  boolean not null default true,
  primary key (school_id, user_id)
);
create index school_member_user_idx       on erph.school_member (user_id) where is_active;
create index school_member_school_role_idx on erph.school_member (school_id, role) where is_active;
-- Scope lookup for every supervision check: one index scan per policy row.
create index school_member_supervisor_idx on erph.school_member (school_id, supervisor_id)
  where supervisor_id is not null;

create table erph.school_setting (
  school_id       uuid primary key references erph.school(id) on delete cascade,
  current_session text not null default '2026/2027'
                  check (current_session ~ '^[0-9]{4}/[0-9]{4}$'),
  submit_weekday  smallint not null default 5 check (submit_weekday between 1 and 7), -- 5 = Jumaat
  submit_time     time not null default '16:00',
  timezone        text not null default 'Asia/Kuala_Lumpur',
  require_complete boolean not null default true,      -- block submit below 100%
  -- How many RPH one teacher owes in a week: the school runs Monday to
  -- Friday, so five. It is a *setting* because it is the denominator behind
  -- "pematuhan sekolah" - hardcoded it would be one school's rule baked into
  -- every deployment, and absent the percentage had no denominator at all
  -- and divided approved plans by the teacher headcount, which is how two
  -- teachers with six approved plans between them read as 300%.
  rph_per_week    smallint not null default 5 check (rph_per_week between 1 and 7),
  updated_at      timestamptz not null default now()
);

-- ── 5 · REFERENCE DATA (seeded by CI; read-only to clients) ──────────────────
create table erph.subject (
  code       text primary key,                          -- 'MAT','BM','SAIN' …
  nama       text not null,
  curriculum erph.curriculum not null,
  is_active  boolean not null default true
);

create table erph.dskp_standard (
  id                    bigint generated always as identity primary key,
  dskp_version          int not null,                   -- e.g. 2026 (KSSR Semakan)
  curriculum            erph.curriculum not null,
  subject_code          text not null references erph.subject(code),
  tahap                 text not null,                  -- 'Tahun 5' / 'Tingkatan 3'
  bidang                text,
  kod_sk                text,                           -- '3.1'
  standard_kandungan    text not null,
  kod_sp                text,                           -- '3.1.1'
  standard_pembelajaran text not null,
  -- two-arg to_tsvector(regconfig, text) is IMMUTABLE → legal in a generated column.
  -- 'simple' config: Malay has no tsvector dictionary (never use 'english').
  search_tsv tsvector generated always as (
    to_tsvector('simple',
      coalesce(standard_kandungan,'') || ' ' ||
      coalesce(standard_pembelajaran,'') || ' ' ||
      coalesce(bidang,'') || ' ' || coalesce(kod_sk,'') || ' ' || coalesce(kod_sp,''))
  ) stored,
  unique (dskp_version, subject_code, tahap, kod_sk, kod_sp)
);
create index dskp_search_idx on erph.dskp_standard using gin (search_tsv);
create index dskp_trgm_idx   on erph.dskp_standard using gin (standard_kandungan gin_trgm_ops);
create index dskp_filter_idx on erph.dskp_standard (subject_code, tahap, dskp_version);

create table erph.academic_calendar (
  school_id       uuid not null references erph.school(id) on delete cascade,
  session         text not null check (session ~ '^[0-9]{4}/[0-9]{4}$'),
  week_no         smallint not null check (week_no between 1 and 52),
  start_date      date not null,
  end_date        date not null,
  submit_deadline timestamptz,
  label           text,                                 -- 'Minggu PTS', 'Minggu Peperiksaan'
  primary key (school_id, session, week_no),
  check (end_date >= start_date)
);

-- ── 6 · TEACHING CONTEXT ─────────────────────────────────────────────────────
create table erph.class (
  id         uuid primary key default gen_random_uuid(),
  school_id  uuid not null references erph.school(id) on delete cascade,
  nama       text not null,                             -- '5 Amanah'
  tahun      smallint check (tahun between 1 and 6),
  tingkatan  smallint check (tingkatan between 1 and 6),
  session    text not null check (session ~ '^[0-9]{4}/[0-9]{4}$'),
  is_active  boolean not null default true,
  created_at timestamptz not null default now(),
  unique (school_id, session, nama),
  check (tahun is not null or tingkatan is not null)
);
create index class_school_idx on erph.class (school_id, session);

create table erph.teaching_assignment (
  class_id     uuid not null references erph.class(id) on delete cascade,
  user_id      uuid not null references erph.user(id) on delete cascade,
  subject_code text not null references erph.subject(code),
  session      text not null,
  primary key (class_id, user_id, subject_code, session)
);
create index assignment_user_idx on erph.teaching_assignment (user_id, session);

-- NOTE on murid (pupils): deliberately NOT modelled in v1. RPH only needs the
-- class headcount (payload.bilangan_murid); pupil-level data would add PDPA
-- surface with zero benefit for lesson planning.

-- ── 7 · CORE DOCUMENT ────────────────────────────────────────────────────────
create table erph.rph_document (
  -- client pre-generates id offline → same id arrives at sync time
  id               uuid primary key default gen_random_uuid(),
  school_id        uuid not null references erph.school(id),
  owner_id         uuid not null references erph.user(id),
  class_ids        uuid[] not null
                   constraint rph_document_class_ids_check
                   check (cardinality(class_ids) between 1 and 30),
                   -- wizard step 1 ⇒ NOT NULL; one plan may cover several classes.
                   -- No FK: a foreign key cannot span array elements, so tenant
                   -- and teaching checks move to classes_in_school() /
                   -- teaches_classes() in the policies, and sync_rph validates
                   -- every element before it writes. Classes are archived, never
                   -- deleted, so a dangling id has nowhere to come from.
  subject_code     text not null references erph.subject(code),
  session          text not null check (session ~ '^[0-9]{4}/[0-9]{4}$'),
  week_no          smallint not null check (week_no between 1 and 52),
  plan_date        date not null,
  -- Lesson slot. Part of the document's identity (editor step 1), shown in the
  -- review queue, and edited offline - so it belongs beside plan_date rather
  -- than inside the free-form payload.
  slot_time        time not null default '07:30',
  -- Masa Tamat. The school's form prints both times, so both are stored - one
  -- start time leaves the printed page to invent an end time, and that is how
  -- a five-hour lesson ends up on an approved document.
  slot_time_end    time not null default '12:40',
  status           erph.rph_status not null default 'draft',

  -- flexible body: shape differs by level and evolves with KPM circulars
  payload          jsonb not null default '{}'::jsonb,
  payload_version  smallint not null default 1,          -- bump when the form shape changes

  -- derived columns → filter/search/sort without parsing JSONB per row
  standard_kandungan    text generated always as (payload->>'standard_kandungan') stored,
  standard_pembelajaran text generated always as (payload->>'standard_pembelajaran') stored,
  search_tsv tsvector generated always as (
    to_tsvector('simple',
      coalesce(payload->>'standard_kandungan','') || ' ' ||
      coalesce(payload->>'standard_pembelajaran','') || ' ' ||
      coalesce(payload->>'objektif','') || ' ' ||
      coalesce(payload->>'refleksi',''))
  ) stored,
  -- coarse projection for list views; submit RPC recomputes with rph_completeness()
  completeness smallint generated always as (
    case
      when payload->>'standard_kandungan' is not null
       and payload->>'standard_pembelajaran' is not null
       and payload->>'objektif' is not null
       and payload->>'refleksi' is not null then 100
      when payload->>'objektif' is not null then 50
      else 0
    end
  ) stored,

  -- review denormalisation (authoritative history lives in rph_review)
  grade        smallint check (grade in (0,1)),
  reviewed_by  uuid references erph.user(id),
  reviewed_at  timestamptz,

  -- concurrency + offline sync
  version          int not null default 1,               -- optimistic lock, +1 per accepted write
  client_updated_at timestamptz not null default now(),  -- client clock (offline)
  content_hash     text,                                 -- skip no-op writes
  submitted_at     timestamptz,
  deleted_at       timestamptz,                          -- soft delete (statutory retention)

  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
-- Idempotency key: one live plan per teacher×class-set×subject×week×date.
-- `class_ids` is stored canonically - sorted and de-duplicated, which sync_rph
-- does before it writes - so array equality under the btree is deterministic
-- and an exact-duplicate race (the same plan flushed twice from two tabs)
-- still collides here and merges, exactly as the single-class key did.
create unique index rph_document_uniq
  on erph.rph_document (owner_id, class_ids, subject_code, session, week_no, plan_date)
  where deleted_at is null;
create index rph_document_school_week_idx on erph.rph_document (school_id, session, week_no, status);
create index rph_document_owner_idx       on erph.rph_document (owner_id, session, week_no, plan_date)
  where deleted_at is null;
create index rph_document_queue_idx       on erph.rph_document (school_id, status, submitted_at)
  where deleted_at is null;
create index rph_document_search_idx      on erph.rph_document using gin (search_tsv);
create index rph_document_updated_idx     on erph.rph_document (updated_at desc);

-- Append-only revision trail (Akta 550 / Peraturan 8 ⇒ never rewrite history).
-- What is versioned is what was *filed*: rows are written when a plan is
-- submitted (see submit_rph's 'resubmit' insert), not on every draft save, so
-- the trail answers "what did the teacher hand in, and when" rather than
-- replaying each keystroke. Draft edits between filings share a version.
create table erph.rph_revision (
  id           bigint generated always as identity primary key,
  document_id  uuid not null references erph.rph_document(id) on delete cascade,
  version      int not null,
  payload      jsonb not null,
  completeness smallint not null check (completeness between 0 and 100),
  actor_id     uuid,                                     -- null = system/import
  reason       text not null check (reason in
                 ('create','edit','autosave','import','ai-generate','sync','resubmit')),
  created_at   timestamptz not null default now(),
  unique (document_id, version)
);

-- One row per review decision; the document keeps only the latest state
create table erph.rph_review (
  id               bigint generated always as identity primary key,
  document_id      uuid not null references erph.rph_document(id) on delete cascade,
  document_version int not null,                          -- which version was judged
  reviewer_id      uuid not null references erph.user(id),
  grade            smallint not null check (grade in (0,1)), -- KPM: 1 = lengkap, 0 = tidak
  comment          text,                                  -- feedback; teacher- and supervisor-visible
  checklist        jsonb,                                 -- auto-check results at review time
  created_at       timestamptz not null default now()
);
create index rph_review_doc_idx     on erph.rph_review (document_id, created_at desc);
create index rph_review_reviewer_idx on erph.rph_review (reviewer_id, created_at desc);

-- Feedback that does not change the plan's status. The review row carries a
-- decision; this carries a note. Kept separate so a comment can never be
-- mistaken for a return in the history or the compliance figures.
create table erph.rph_feedback (
  id          bigint generated always as identity primary key,
  document_id uuid not null references erph.rph_document(id) on delete cascade,
  author_id   uuid not null references erph.user(id),
  comment     text not null check (char_length(trim(comment)) between 1 and 2000),
  created_at  timestamptz not null default now()
);
create index rph_feedback_doc_idx on erph.rph_feedback (document_id, created_at desc);

-- ── SIGNATURE ────────────────────────────────────────────────────────────────
-- Appended by the server, and only after the server has cryptographically
-- verified the signature.
--
-- Why the work is split this way: PostgreSQL cannot check an ECDSA signature.
-- pgcrypto's own documentation says "No support for signing", so a
-- `verify_signature()` RPC is not something this schema can offer. Rather than
-- pretend otherwise, the guarantee is built from what the database *can*
-- enforce - who may write:
--
--   1. This table has NO insert or update policy. Only `service_role` can
--      append, and `service_role` is only ever our server code.
--   2. /api/rpc/review verifies the ECDSA signature against the canonical
--      envelope first, and inserts here only if it verifies.
--   3. erph.sahkan_rph refuses to approve a plan that has no matching row
--      below, so a GPK who calls the RPC directly to skip step 2 gets
--      "Tandatangan diperlukan" rather than an approval nobody signed.
--
-- `envelope` is jsonb rather than the signed bytes on purpose: jsonb does not
-- preserve byte order, so it is re-canonicalised (RFC 8785) on every
-- verification. Canonicalisation is a function of the *data model*, so the
-- bytes come out identical - which is the whole reason the signature covers
-- canonical JSON instead of a serialisation.
--
-- The public key is repeated on every row rather than read from a registry:
-- an archival signature has to stay verifiable after its key is retired, and
-- verification must not depend on a row someone can later edit.
create table erph.rph_signature (
  id               bigint generated always as identity primary key,
  document_id      uuid not null references erph.rph_document(id) on delete cascade,
  document_version int not null,                          -- the version covered
  signer_id        uuid not null references erph.user(id),
  -- The name and office as they stood when the signature was made. Export
  -- falls back to the current user row only for legacy rows, so a later
  -- promotion or name change cannot rewrite an old signed record.
  signer_name      text,
  signer_title     text,
  alg              text not null check (alg in ('ES256')),
  public_key       text not null,                        -- base64url SPKI/P-256
  signature        text not null,                        -- base64url, raw r||s
  envelope         jsonb not null,                       -- what was signed
  signed_at        timestamptz not null default now(),
  unique (document_id, document_version, signer_id)
);
create index rph_signature_doc_idx    on erph.rph_signature (document_id, signed_at desc);
create index rph_signature_signer_idx on erph.rph_signature (signer_id, signed_at desc);

-- ── 8 · TEMPLATES, NOTIFICATIONS, SYNC, EXPORTS, AUDIT ───────────────────────
create table erph.rph_template (
  id           uuid primary key default gen_random_uuid(),
  school_id    uuid references erph.school(id) on delete cascade,  -- null = system/global
  owner_id     uuid references erph.user(id) on delete set null,
  title        text not null,
  subject_code text references erph.subject(code),
  tahap        text,
  curriculum   erph.curriculum,
  payload      jsonb not null,
  visibility   erph.template_visibility not null default 'private',
  use_count    int not null default 0,
  cloned_from  uuid references erph.rph_template(id) on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index rph_template_lookup_idx on erph.rph_template (school_id, subject_code, visibility);

-- ── 8a · RPT LINKS ─────────────────────────────────────────────────────────
-- A teacher's Rancangan Pengajaran Tahunan lives in their own Google Drive;
-- the file bytes never touch this database. What is stored here is the link
-- to it, titled per subject, so a GPK or Guru Besar can open and check it.
-- One row per (teacher, session, title): re-attaching the same subject's RPT
-- updates the link rather than stacking a second row the reviewer has to
-- guess between.
create table erph.rpt_link (
  id         uuid primary key default gen_random_uuid(),
  school_id  uuid not null references erph.school(id) on delete cascade,
  owner_id   uuid not null references erph.user(id) on delete cascade,
  session    text not null,
  title      text not null check (char_length(title) between 1 and 120),
  url        text not null check (char_length(url) between 1 and 2000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists rpt_link_owner_title_uniq
  on erph.rpt_link (school_id, owner_id, session, lower(title));
create index rpt_link_school_idx on erph.rpt_link (school_id, session);

create table erph.notification (
  id         uuid primary key default gen_random_uuid(),
  school_id  uuid references erph.school(id) on delete cascade,
  user_id    uuid not null references erph.user(id) on delete cascade,
  type       erph.notification_type not null,
  title      text not null,
  body       text,
  link_view  text,                                       -- 'dashboard', 'review', or 'editor/<id>'
  read_at    timestamptz,
  created_at timestamptz not null default now()
);
create index notification_user_idx on erph.notification (user_id, read_at, created_at desc);

-- Sync idempotency: op_id is minted once on the client and replayed on retry
create table erph.sync_op (
  op_id     uuid primary key,
  user_id   uuid not null references erph.user(id) on delete cascade,
  entity    text not null,
  entity_id uuid not null,
  result    jsonb,
  applied_at timestamptz not null default now()
);
create index sync_op_user_idx on erph.sync_op (user_id, applied_at desc);

create table erph.export_file (
  id          uuid primary key default gen_random_uuid(),
  document_id uuid references erph.rph_document(id) on delete cascade,
  school_id   uuid references erph.school(id) on delete cascade,
  bucket      text not null,
  path        text not null,
  format      text not null check (format in ('pdf','docx','zip')),
  bytes       int,
  created_by  uuid references erph.user(id),
  created_at  timestamptz not null default now()
);

create table erph.audit_log (
  id         bigint generated always as identity primary key,
  school_id  uuid,
  actor_id   uuid,
  entity     text not null,
  entity_id  uuid,
  action     text not null,                              -- 'submit','review','purge','login'
  before     jsonb,
  after      jsonb,
  ip         inet,
  user_agent text,
  created_at timestamptz not null default now()
);
create index audit_log_school_idx on erph.audit_log (school_id, created_at desc);
create index audit_log_entity_idx on erph.audit_log (entity, entity_id, created_at desc);

-- ── 9 · RPCs (SECURITY DEFINER = RLS-aware service layer) ────────────────────
-- Cross-tenant helpers are SECURITY DEFINER so policy expressions never
-- re-enter RLS on the same table (which Postgres rejects as infinite recursion).

create or replace function erph.is_member(p_school uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (select 1 from erph.school_member
                 where user_id = erph.actor() and school_id = p_school and is_active);
$$;

create or replace function erph.is_staff(p_school uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (select 1 from erph.school_member
                 where user_id = erph.actor() and school_id = p_school
                   and role in ('gpk','guru_besar') and is_active);
$$;

create or replace function erph.has_role(p_school uuid, p_roles erph.member_role[])
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (select 1 from erph.school_member
                 where user_id = erph.actor() and school_id = p_school
                   and role = any(p_roles) and is_active);
$$;

-- ── Supervision scope ────────────────────────────────────────────────────────
-- The role check used to be the whole test: `has_role(school, ['gpk'])` meant
-- "may read every plan in this school". Per-supervisor assignment turns that
-- into a *relationship*, so the role alone proves nothing - a GPK is now
-- defined by which teachers point at them.
--
-- Both functions are SECURITY DEFINER because they read school_member through
-- an authenticated connection whose RLS would otherwise only let the caller
-- see themselves.

-- Does the actor supervise `p_member` in `p_school`?
create or replace function erph.supervises(p_school uuid, p_member uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (
    select 1
      from erph.school_member t
     where t.school_id = p_school
       and t.user_id = p_member
       and t.is_active
       and t.supervisor_id = erph.actor()
  );
$$;

-- May the actor act on a plan owned by `p_owner`?
--
--   • everyone on their own plans (the owner path already exists separately,
--     but a policy written in terms of this must not lose it);
--   • a Guru Besar on the whole school - "guru besar will have access to all
--     teacher's rph", so no assignment is needed for them and none is asked;
--   • a GPK only on the teachers assigned to them.
--
-- A teacher whose supervisor_id is NULL therefore reaches no GPK at all -
-- which is the safe default, not an oversight.
create or replace function erph.may_supervise(p_school uuid, p_owner uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select erph.actor() = p_owner
      or erph.has_role(p_school, array['guru_besar']::erph.member_role[])
      or erph.supervises(p_school, p_owner);
$$;

-- Who should hear about a newly submitted plan?
--
-- The GPK assigned to the teacher when there is one; otherwise every active
-- Guru Besar, because the plan would otherwise sit in a queue nobody watches.
-- The function is SECURITY DEFINER for the same reason as `supervises`: the
-- submitter is a teacher whose RLS can see only their own membership row.
create or replace function erph.reviewers_for(p_school uuid, p_owner uuid)
returns table (user_id uuid)
language sql stable security definer set search_path = erph, public as $$
  with assigned as (
    select s.supervisor_id
      from erph.school_member s
      join erph.school_member sup
        on sup.school_id = s.school_id
       and sup.user_id = s.supervisor_id
       and sup.is_active
       and sup.role in ('gpk','guru_besar')
     where s.school_id = p_school
       and s.user_id = p_owner
       and s.is_active
       and s.supervisor_id is not null
  )
  select assigned.supervisor_id
    from assigned
  union
  select g.user_id
    from erph.school_member g
   where g.school_id = p_school
     and g.role = 'guru_besar'
     and g.is_active
     and not exists (select 1 from assigned);
$$;

-- A supervisor is an active gpk/guru_besar member of the same school, and the
-- assignment must point *up* the hierarchy:
--
--   guru_biasa  → gpk or guru_besar
--   gpk         → guru_besar only
--   guru_besar  → another guru_besar
--
-- The accounts screen already offers only the level above, but this function is
-- the authorization boundary: a direct API call must not be able to assign a
-- peer GPK, or a GPK above a Guru Besar, and quietly hand out review scope
-- that the UI would never offer.
--
-- Checked here rather than in a column CHECK because it spans rows:
-- `supervisor_id` alone cannot see the supervisor's own membership or role.
create or replace function erph.admin_set_supervisor(p_school uuid, p_member uuid,
                                                     p_supervisor uuid)
returns void language plpgsql security definer set search_path = erph, public as $$
declare
  v_member_role erph.member_role;
  v_supervisor_role erph.member_role;
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_member = p_supervisor then
    raise exception 'Anda tidak boleh menyelia diri sendiri';
  end if;

  select role into v_member_role
    from erph.school_member
   where school_id = p_school and user_id = p_member;
  if not found then
    raise exception 'Guru ini bukan ahli sekolah ini';
  end if;

  if v_member_role not in ('guru_biasa','gpk','guru_besar') then
    if p_supervisor is not null then
      raise exception 'Peranan ini tidak mempunyai penyelia';
    end if;
  elsif p_supervisor is not null then
    select role into v_supervisor_role
      from erph.school_member
     where school_id = p_school and user_id = p_supervisor
       and is_active;
    if not found or v_supervisor_role not in ('gpk','guru_besar') then
      raise exception 'Penyelia mesti GPK atau Guru Besar yang aktif';
    end if;
    if v_member_role = 'gpk' and v_supervisor_role <> 'guru_besar' then
      raise exception 'GPK hanya boleh diselia oleh Guru Besar';
    end if;
    if v_member_role = 'guru_besar' and v_supervisor_role <> 'guru_besar' then
      raise exception 'Guru Besar hanya boleh diselia oleh Guru Besar lain';
    end if;
  end if;

  update erph.school_member set supervisor_id = p_supervisor
   where school_id = p_school and user_id = p_member;

  -- Reassigning a supervisor orphans nothing, but a teacher moved from one GPK
  -- to another must not leave the previous GPK holding a plan they can no
  -- longer open. Nothing is rewritten - plans keep who signed them - only the
  -- *forward* scope changes, which is exactly what the UPDATE above does.
end $$;

-- Per-teacher monitoring for `/sekolah`.
--
-- Counts, never content: what a supervisor is accountable for is whether a
-- teacher is submitting, not what they wrote. This is the one place the app
-- names individuals, so it is also the one place where `may_supervise` has to
-- be applied *inside* the function - SECURITY DEFINER means the caller's RLS
-- is not consulted, and a handler that fetched school_member and then filtered
-- in JavaScript would be one careless edit away from showing a GPK their whole
-- school.
create or replace function erph.pantau_teachers(p_school uuid, p_session text,
                                                p_first_week smallint,
                                                p_last_week smallint)
returns table (user_id uuid, full_name text, role erph.member_role,
               week_total bigint, week_done bigint,
               session_total bigint, session_done bigint,
               returned_total bigint, fixed_total bigint,
               last_reviewed_at timestamptz,
               classes text)
language sql stable security definer set search_path = erph, public as $$
  select m.user_id, u.full_name, m.role,
         count(d.id) filter (where d.week_no between p_first_week and p_last_week),
         count(d.id) filter (where d.week_no between p_first_week and p_last_week
                             and d.status = 'approved'),
         count(d.id),
         count(d.id) filter (where d.status = 'approved'),
         -- Of the plans this teacher has had sent back, and how many are
         -- approved now. This is the pair that separates a teacher who acts on
         -- feedback from one who does not: `returned_t` alone counts who is
         -- *currently* returned, so a teacher who fixes everything and one who
         -- ignores every return look identical once the first is caught up.
         --
         -- Read from rph_review rather than the document, because the document
         -- only ever carries the latest decision - the history of a plan that
         -- was returned and then approved is exactly what makes it "fixed".
         (select count(*) from erph.rph_document d2
           where d2.owner_id = m.user_id and d2.school_id = p_school
             and d2.session = p_session and d2.deleted_at is null
             and exists (select 1 from erph.rph_review r
                          where r.document_id = d2.id and r.grade = 0)),
         (select count(*) from erph.rph_document d2
           where d2.owner_id = m.user_id and d2.school_id = p_school
             and d2.session = p_session and d2.deleted_at is null
             and exists (select 1 from erph.rph_review r
                          where r.document_id = d2.id and r.grade = 0)
             and exists (select 1 from erph.rph_review r
                          where r.document_id = d2.id and r.grade = 1)),
         max(d.reviewed_at),
         -- Classes per teacher, as a self-contained subquery rather than a
         -- join: a plan now covers several classes, so joining class onto the
         -- document would multiply every row of it and inflate the counts
         -- above - and the function body is SQL with a GROUP BY on the
         -- teacher, which an outer reference to d.class_ids cannot survive.
         (select string_agg(distinct c.nama, ', ' order by c.nama)
            from erph.rph_document d2
            join erph.class c on c.id = any(d2.class_ids)
           where d2.owner_id = m.user_id
             and d2.school_id = p_school
             and d2.session = p_session
             and d2.deleted_at is null)
    from erph.school_member m
    join erph.user u on u.id = m.user_id
    left join erph.rph_document d
           on d.owner_id = m.user_id
          and d.school_id = m.school_id
          and d.session = p_session
          and d.deleted_at is null
   where m.school_id = p_school
     and m.is_active
     and m.role in ('guru_biasa','gpk','guru_besar')
     -- The scope, applied to the *result* rather than to a join: the pentadbir
     -- passes only for their own row, a GPK for themselves and their assigned
     -- teachers, a Guru Besar for everyone. `system` never reaches here at all.
     and erph.may_supervise(p_school, m.user_id)
   group by m.user_id, u.full_name, m.role
   order by u.full_name;
$$;

-- Nudge the teachers the caller supervises who have not finished this week.
--
-- Scope is applied *inside* the function through `erph.may_supervise`, the
-- same predicate `pantau_teachers` filters its result with. SECURITY DEFINER
-- means the caller's RLS is not consulted at all, so a handler that resolved
-- the roster in JavaScript and posted a list of ids would be one careless
-- edit away from letting a GPK nudge every teacher in the district.
--
-- `p_targets` is honoured but never trusted: an id outside the caller's scope
-- simply does not match. Passing nothing reminds everyone late.
--
-- Returns how many were notified, so the caller reports a fact rather than
-- repeating a count the client happened to send.
create or replace function erph.remind_teachers(p_school uuid, p_session text,
                                                p_week smallint,
                                                p_targets uuid[] default null)
returns integer
language plpgsql security definer set search_path = erph, public as $$
declare
  v_actor  uuid := erph.actor();
  v_title  text := format('Peringatan: RPH minggu %s belum lengkap', p_week);
  v_count  integer;
begin
  if v_actor is null then
    raise exception 'Belum log masuk';
  end if;

  with target as (
    select m.user_id
      from erph.school_member m
     where m.school_id = p_school
       and m.is_active
       -- Nobody nudges themselves; the row is theirs to act on.
       and m.user_id <> v_actor
       and erph.may_supervise(p_school, m.user_id)
       and (p_targets is null or m.user_id = any(p_targets))
       -- "Late" is anything that is not fully approved: a week with no plan at
       -- all, and a week whose plans exist but none are sealed. Both need the
       -- same nudge; neither is the same as a teacher mid-task, whose plans
       -- are simply still awaiting a decision.
       and (
             not exists (
               select 1 from erph.rph_document d
                where d.owner_id = m.user_id and d.school_id = p_school
                  and d.session = p_session and d.deleted_at is null
                  and d.week_no = p_week)
          or exists (
               select 1 from erph.rph_document d
                where d.owner_id = m.user_id and d.school_id = p_school
                  and d.session = p_session and d.deleted_at is null
                  and d.week_no = p_week
                  and d.status <> 'approved')
       )
       -- One nudge per teacher per week, however many times the button is
       -- pressed. Without this a Guru Besar tapping repeatedly fills the
       -- teacher's bell with identical rows, which is how a notification
       -- system trains people to ignore it.
       and not exists (
             select 1 from erph.notification n
              where n.user_id = m.user_id
                and n.type = 'reminder'
                and n.title = v_title)
  ), inserted as (
    insert into erph.notification (school_id, user_id, type, title, body, link_view)
    select p_school, t.user_id, 'reminder'::erph.notification_type, v_title,
           format('Sila lengkapkan dan hantar RPH bagi sesi %s, minggu %s.',
                  p_session, p_week),
           'dashboard'
      from target t
    returning 1
  )
  select count(*) into v_count from inserted;

  return v_count;
end $$;

-- Per-week figures across a range, for the trend and the sparkline.
--
-- `school_week_stats` answers "how is this week doing"; this answers "how has
-- it been going". Same permission and same reasoning - counts and a
-- percentage, never a name, so any member may see the school's shape without
-- seeing who is behind it.
--
-- `expected` is the number of RPH the school owes in that week - the active
-- guru_biasa headcount times the school's own `rph_per_week` (five for a
-- school that runs Monday to Friday) - and `teachers` is the headcount
-- itself, which the roster beside this chart needs. They were one number
-- until the denominator was fixed: dividing approved *plans* by *teachers*
-- is what made a five-plan week read as 500%.
--
-- The headcount is the one counted *now*, not per week: historical
-- membership is not recorded, so a teacher who left in week 3 would still be
-- counted in week 1's denominator. That is stated rather than faked with a
-- zero, and it only ever makes an older week look slightly worse than it was.
--
-- `avg_minutes` is submission to review decision, and only for plans that
-- have been decided. Averaging over the undecided would be timing a clock
-- that has not stopped, so a week still in progress returns NULL and the
-- caller shows nothing rather than a number climbing by the minute.
create or replace function erph.school_week_history(p_school uuid, p_session text,
                                                    p_first_week smallint,
                                                    p_last_week smallint)
returns table (week smallint, teachers int, expected int, submitted int,
               approved int, returned_t int, drafts int, compliance numeric,
               avg_minutes numeric)
language plpgsql stable security definer set search_path = erph, public as $$
begin
  -- The same permission shape as the single-week function beside it, which
  -- is to say: a supervisor, or the school's own Administrator.
  --
  -- Both checks were missing here and `is_member` elsewhere, so the school's
  -- figures were the one screen a Guru Biasa could still see the school on -
  -- the dashboard hid the card while the endpoint served it. Being SECURITY
  -- DEFINER, neither ever consulted the caller's RLS, so the check inside is
  -- the only thing standing between a stranger and a school's year: headcount,
  -- submissions, approvals, compliance and how long the school takes to
  -- review.
  if not erph.is_staff(p_school)
     and not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Tidak dibenarkan';
  end if;

  return query
  with active as (
    select count(*)::int n from erph.school_member
     where school_id = p_school and role = 'guru_biasa' and is_active
  ), cfg as (
    -- One row even when the settings row is missing, so the join never
    -- drops a week: the default is the same five as the column's own.
    select coalesce(max(rph_per_week), 5)::int per_week
      from erph.school_setting
     where school_id = p_school
  ), docs as (
    select week_no, status, grade, submitted_at, reviewed_at
      from erph.rph_document
     where school_id = p_school and session = p_session
       and deleted_at is null
       and week_no between p_first_week and p_last_week
  )
  select w.week::smallint,
         a.n,
         (a.n * c.per_week)::int,
         count(d.*) filter (where d.status <> 'draft')::int,
         count(d.*) filter (where d.grade = 1)::int,
         count(d.*) filter (where d.status = 'returned' or d.grade = 0)::int,
         count(d.*) filter (where d.status = 'draft')::int,
         -- Same `least`/NULL trap as the week's own figure: a school with no
         -- active Guru Biasa has no denominator, so the week is unscored
         -- rather than perfect.
         case when a.n * c.per_week = 0 then null
              else least(100, round(100.0 * count(d.*) filter (where d.grade = 1)
                    / (a.n * c.per_week), 1)) end,
         round(avg(extract(epoch from (d.reviewed_at - d.submitted_at)) / 60.0)
               filter (where d.reviewed_at is not null
                       and d.submitted_at is not null
                       and d.reviewed_at >= d.submitted_at), 1)
    from generate_series(p_first_week::int, p_last_week::int) w(week)
    cross join active a
    cross join cfg c
    left join docs d on d.week_no = w.week
   group by w.week, a.n, c.per_week
   order by w.week;
end $$;

create or replace function erph.my_schools()
returns uuid[] language sql stable security definer set search_path = erph, public as $$
  select coalesce(array_agg(school_id) filter (where is_active), '{}')
  from erph.school_member where user_id = erph.actor();
$$;

-- does `p_user` share a school with the caller, where the caller is staff?
create or replace function erph.shares_school_with(p_user uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (
    select 1
    from erph.school_member a
    join erph.school_member b on a.school_id = b.school_id
    where a.user_id = erph.actor() and a.is_active
      and a.role in ('gpk','guru_besar')
      and b.user_id = p_user and b.is_active);
$$;

-- is this class in this school? used by rph_document WITH CHECK so a client
-- cannot plant a row into another tenant by pairing its own class with a
-- foreign school_id (the FK alone doesn't guarantee they agree)
create or replace function erph.class_in_school(p_class uuid, p_school uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (select 1 from erph.class c where c.id = p_class and c.school_id = p_school);
$$;

-- may this caller draft for this class? lenient by design: assignment to the
-- class, OR staff of the class's school, OR any assignment within that school
-- (teachers cover classes ad hoc; the hard tenant boundary is class_in_school)
create or replace function erph.teaches_class(p_class uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select exists (
      -- direct assignment to this class
      select 1 from erph.teaching_assignment t
      where t.class_id = p_class and t.user_id = erph.actor()
    ) or exists (
      -- staff of the class's school
      select 1 from erph.class c where c.id = p_class and erph.is_staff(c.school_id)
    ) or exists (
      -- any assignment within the class's school (teachers cover classes ad hoc)
      select 1 from erph.class c
      where c.id = p_class
        and exists (
          select 1 from erph.teaching_assignment t2
          join erph.class c2 on c2.id = t2.class_id
          where t2.user_id = erph.actor() and c2.school_id = c.school_id)
    );
$$;

-- Array forms for rph_document.class_ids: one plan may cover several classes,
-- and every one of them must pass the same test the single-class version
-- applied. Expressed as "no element fails" rather than "some element passes",
-- so an empty or all-NULL list can never sneak through - unnest of an empty
-- array yields no rows, which makes these vacuously true, and the table's
-- cardinality check is what refuses that case.
create or replace function erph.classes_in_school(p_ids uuid[], p_school uuid)
returns boolean language sql stable security definer set search_path = erph, public as $$
  select not exists (
    select 1 from unnest(p_ids) u(id)
     where not exists (
       select 1 from erph.class c where c.id = u.id and c.school_id = p_school));
$$;

create or replace function erph.teaches_classes(p_ids uuid[])
returns boolean language sql stable security definer set search_path = erph, public as $$
  select not exists (
    select 1 from unnest(p_ids) u(id)
     where not erph.teaches_class(u.id));
$$;

-- The plan identity a notification body needs. A teacher with ten plans must
-- be able to tell which class, subject and date a decision is about; the same
-- label is used by submissions to the reviewer.
create or replace function erph.plan_label(p_class_ids uuid[], p_subject_code text,
                                            p_plan_date date)
returns text language sql stable security definer set search_path = erph, public as $$
  select coalesce(
           (select string_agg(c.nama, ', ' order by c.nama)
              from erph.class c where c.id = any(p_class_ids)),
           'Kelas')
         || ' · ' ||
         coalesce(
           (select s.nama from erph.subject s where s.code = p_subject_code),
           p_subject_code)
         || ' · ' ||
         to_char(p_plan_date, 'DD/MM/YYYY');
$$;

-- Approval is allowed only after the plan's calendar week ends in Malaysia.
-- A *return* is different: it is corrective feedback, and a reviewer may send
-- one during the week so the teacher can still act on it. That return still
-- passes the role/scope/self/status checks in `hantar_balik_rph`.
--
-- Staff submissions and approvals are enforced on the row, including direct
-- RPC callers, rather than only by the browser.
create or replace function erph.guard_past_week_review()
returns trigger language plpgsql security definer set search_path = erph, public as $$
begin
  if (old.status = 'submitted' and new.status = 'approved')
     -- forwarded -> submitted is the legacy normalization in migration 032,
     -- not a reviewer filing a current-week plan on someone's behalf.
     or (new.status = 'submitted' and old.status not in ('submitted', 'forwarded')
         and old.owner_id is distinct from erph.actor()) then
    if old.plan_date >= date_trunc('week', (now() at time zone 'UTC') + interval '8 hours')::date then
      if new.status = 'approved' then
        raise exception 'RPH hanya boleh disahkan selepas minggu tersebut tamat';
      else
        raise exception 'RPH hanya boleh dihantar selepas minggu tersebut tamat';
      end if;
    end if;
    if old.owner_id is distinct from erph.actor()
       and not erph.may_supervise(old.school_id, old.owner_id) then
      raise exception 'RPH di luar bidang penyeliaan anda';
    end if;
  end if;
  return new;
end $$;

create trigger guard_past_week_review before update on erph.rph_document
for each row execute function erph.guard_past_week_review();

-- SUBMIT ─ enforce KPM completeness, stamp state, keep history
create or replace function erph.submit_rph(p_document uuid, p_force boolean default false)
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_doc erph.rph_document%rowtype;
  v_pct smallint;
  v_require boolean;
  v_label text;
begin
  perform set_config('app.rpc', '1', true);              -- unlocks guard_review_fields

  select * into v_doc from erph.rph_document
   where id = p_document and deleted_at is null for update;
  if not found then raise exception 'RPH tidak dijumpai'; end if;
  v_label := erph.plan_label(v_doc.class_ids, v_doc.subject_code, v_doc.plan_date);

  -- NULL-actor guard, matching sync_rph's.
  --
  -- This is load-bearing: `owner_id <> erph.actor()` evaluates to NULL when no
  -- actor can be resolved, and PL/pgSQL treats NULL in IF as false - so the
  -- "Tidak dibenarkan" branch would be skipped and ANY caller (including one with
  -- just the publishable key, for whom actor() is always null) could submit
  -- another teacher's plan. `IS DISTINCT FROM` never yields NULL.
  if erph.actor() is null then
    raise exception 'Belum log masuk';
  end if;

  -- Owner, or a reviewer who actually supervises that teacher. Holding the
  -- GPK role is not enough: a GPK acting on a plan outside their assignment
  -- would be a second authorization path around may_supervise.
  if v_doc.owner_id is distinct from erph.actor() then
    if not erph.has_role(v_doc.school_id, array['gpk','guru_besar']::erph.member_role[]) then
      raise exception 'Tidak dibenarkan';
    end if;
    if not erph.may_supervise(v_doc.school_id, v_doc.owner_id) then
      raise exception 'RPH di luar bidang penyeliaan anda';
    end if;
  end if;

  -- Only a working copy may be filed. A submitted plan cannot be re-submitted:
  -- that would reset submitted_at (and the on-time figure built from it) and
  -- append a second audit row for the same filing.
  if v_doc.status not in ('draft','returned') then
    if v_doc.status = 'approved' then raise exception 'Telah disahkan lengkap'; end if;
    -- With the Guru Besar already: only the reviewer rung may move it from here.
    if v_doc.status = 'forwarded' then raise exception 'Sedang menunggu kelulusan Guru Besar'; end if;
    raise exception 'RPH sudah dihantar untuk semakan';
  end if;

  v_pct := erph.rph_completeness(v_doc.payload, v_doc.subject_code);

  -- The school's own rule, read rather than assumed.
  --
  -- `school_setting.require_complete` is what the administrator sets on
  -- /pentadbiran → Sesi & tarikh akhir ("Halang penghantaran sehingga
  -- kelengkapan 100%"). It used to be written by `admin_set_setting` and read
  -- by *nothing*: the gate below was hard-coded to 100%, so the switch in the
  -- console did nothing at all - a setting that looked like a control and was
  -- not one.
  --
  -- `p_force` is retained for controlled fixtures that need a submitted
  -- incomplete plan. No HTTP route exposes it: `/api/rpc/submit` always calls
  -- with the default, so a school's completeness rule cannot be bypassed by a
  -- crafted request.
  select coalesce(
           (select require_complete from erph.school_setting
             where school_id = v_doc.school_id),
           true)
    into v_require;

  if v_pct < 100 and v_require and not p_force then
    return jsonb_build_object('ok', false, 'completeness', v_pct,
      'error', 'RPH belum lengkap - lengkapkan setiap seksyen wajib');
  end if;

  update erph.rph_document
     -- `submitted_at` is the *first* filing. A return and resubmission must not
     -- erase the original hand-in time, or an on-time plan turns late through
     -- no fault of the teacher. `sync_rph` has always preserved it this way.
     set status = 'submitted', submitted_at = coalesce(submitted_at, now()),
         grade = null, reviewed_by = null, reviewed_at = null,
         version = version + 1, client_updated_at = now()
   where id = p_document
  returning * into v_doc;

  insert into erph.rph_revision (document_id, version, payload, completeness, actor_id, reason)
  values (v_doc.id, v_doc.version, v_doc.payload, v_pct, erph.actor(), 'resubmit')
  on conflict (document_id, version) do nothing;

  insert into erph.audit_log (school_id, actor_id, entity, entity_id, action, after)
  values (v_doc.school_id, erph.actor(), 'rph_document', v_doc.id, 'submit',
          jsonb_build_object('completeness', v_pct, 'status', 'submitted'));

  -- The reviewer gets the plan's identity, not just "something was submitted".
  -- A GPK submitting on the teacher's behalf does not need to notify themself.
  insert into erph.notification (school_id, user_id, type, title, body, link_view)
  select v_doc.school_id, r.user_id, 'submitted'::erph.notification_type,
         'RPH dihantar untuk semakan', v_label, 'review'
    from erph.reviewers_for(v_doc.school_id, v_doc.owner_id) r
   where r.user_id <> erph.actor();

  return jsonb_build_object('ok', true, 'status', 'submitted', 'completeness', v_pct,
                            'version', v_doc.version);
end $$;

-- BATCH SUBMIT ─ one week, one transaction
--
-- The archive's whole-week action must not leave half a week filed when a
-- later plan is refused. This validates every plan first, then updates them
-- together; any raise rolls the function back, so either the whole set is
-- submitted or none of it is.
create or replace function erph.submit_rph_batch(p_documents uuid[])
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_actor uuid := erph.actor();
  v_ids uuid[];
  v_count int;
  v_doc erph.rph_document%rowtype;
  v_pct smallint;
  v_require boolean;
  v_label text;
  v_items jsonb := '[]'::jsonb;
begin
  perform set_config('app.rpc', '1', true);

  if v_actor is null then
    raise exception 'Belum log masuk';
  end if;
  if p_documents is null or coalesce(array_length(p_documents, 1), 0) = 0
     or array_length(p_documents, 1) > 50 then
    raise exception 'Senarai RPH tidak sah';
  end if;

  v_ids := array(select distinct unnest(p_documents) order by 1);

  -- Lock every row before validating, so two tabs cannot both pass the status
  -- check and then write the same set.
  perform 1 from erph.rph_document
   where id = any(v_ids) and deleted_at is null
   order by id
   for update;
  select count(*) into v_count
    from erph.rph_document
   where id = any(v_ids) and deleted_at is null;
  if v_count <> array_length(v_ids, 1) then
    raise exception 'Sebahagian RPH tidak dijumpai';
  end if;

  -- Validate every row before writing any of them.
  for v_doc in
    select * from erph.rph_document
     where id = any(v_ids)
     order by plan_date, id
  loop
    if v_doc.owner_id is distinct from v_actor then
      if not erph.has_role(v_doc.school_id,
                           array['gpk','guru_besar']::erph.member_role[]) then
        raise exception 'Tidak dibenarkan';
      end if;
      if not erph.may_supervise(v_doc.school_id, v_doc.owner_id) then
        raise exception 'RPH di luar bidang penyeliaan anda';
      end if;
    end if;

    if v_doc.status not in ('draft','returned') then
      raise exception 'RPH % (%) tidak boleh dihantar - sudah dihantar atau disahkan',
        v_doc.plan_date, v_doc.subject_code;
    end if;

    v_pct := erph.rph_completeness(v_doc.payload, v_doc.subject_code);
    select coalesce(
             (select require_complete from erph.school_setting
               where school_id = v_doc.school_id),
             true)
      into v_require;
    if v_pct < 100 and v_require then
      raise exception 'RPH % (%) belum lengkap - lengkapkan setiap seksyen wajib',
        v_doc.plan_date, v_doc.subject_code;
    end if;
  end loop;

  update erph.rph_document
     -- First filing, same as `submit_rph`: a whole-week resubmission must not
     -- rewrite every plan's on-time timestamp.
     set status = 'submitted', submitted_at = coalesce(submitted_at, now()),
         grade = null, reviewed_by = null, reviewed_at = null,
         version = version + 1, client_updated_at = now()
   where id = any(v_ids);

  for v_doc in
    select * from erph.rph_document
     where id = any(v_ids)
     order by plan_date, id
  loop
    v_pct := erph.rph_completeness(v_doc.payload, v_doc.subject_code);
    v_label := erph.plan_label(v_doc.class_ids, v_doc.subject_code, v_doc.plan_date);
    insert into erph.rph_revision (document_id, version, payload, completeness,
                                   actor_id, reason)
    values (v_doc.id, v_doc.version, v_doc.payload, v_pct, v_actor, 'resubmit')
    on conflict (document_id, version) do nothing;

    insert into erph.audit_log (school_id, actor_id, entity, entity_id, action, after)
    values (v_doc.school_id, v_actor, 'rph_document', v_doc.id, 'submit',
            jsonb_build_object('completeness', v_pct, 'status', 'submitted',
                               'batch', true));

    insert into erph.notification (school_id, user_id, type, title, body, link_view)
    select v_doc.school_id, r.user_id, 'submitted'::erph.notification_type,
           'RPH dihantar untuk semakan', v_label, 'review'
      from erph.reviewers_for(v_doc.school_id, v_doc.owner_id) r
     where r.user_id <> v_actor;

    v_items := v_items || jsonb_build_array(
      jsonb_build_object('id', v_doc.id, 'version', v_doc.version));
  end loop;

  return jsonb_build_object('ok', true, 'count', array_length(v_ids, 1),
                            'items', v_items);
end $$;

-- REVIEW ─ KPM Lampiran 7: 1 = lengkap, 0 = tidak lengkap
--
-- ── ONE stage, not two ─────────────────────────────────────────────────────
-- The GPK → Guru Besar hop is gone. A GPK reviews and then either **sahkan**
-- (approve, signed) or **hantar balik** (return to the teacher). A Guru Besar
-- can do everything a GPK can, on any teacher's plan in the school, so no
-- assignment is needed for them and none is asked for.
--
-- `forwarded` remains in the rph_status enum because Postgres cannot drop a
-- value, but nothing produces it any more.
--
-- Three checks are shared by both functions and neither is optional:
--   · supervision scope, so a GPK is never told a plan exists that is not theirs
--   · no self-review, since a GPK also teaches
--   · only `submitted` plans can be decided, so a decided plan cannot be
--     re-decided by replaying the call

-- Approve. The signature is deliberately NOT a parameter: the caller must
-- already hold a verified row in erph.rph_signature for this exact document
-- version and this signer, and only our server can write one.
create or replace function erph.sahkan_rph(p_document uuid,
                                           p_comment text default null)
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_doc erph.rph_document%rowtype;
  v_pct smallint;
  v_require boolean;
  v_label text;
  v_body text;
begin
  perform set_config('app.rpc', '1', true);

  select * into v_doc from erph.rph_document
   where id = p_document and deleted_at is null for update;
  if not found then raise exception 'RPH tidak dijumpai'; end if;
  v_label := erph.plan_label(v_doc.class_ids, v_doc.subject_code, v_doc.plan_date);
  v_body := v_label || coalesce(E'\n' || nullif(trim(p_comment), ''), '');

  if not erph.has_role(v_doc.school_id, array['gpk','guru_besar']::erph.member_role[]) then
    raise exception 'Peranan Guru Penolong Kanan atau Guru Besar diperlukan';
  end if;
  if not erph.may_supervise(v_doc.school_id, v_doc.owner_id) then
    raise exception 'RPH di luar bidang penyeliaan anda';
  end if;
  if v_doc.owner_id = erph.actor() then
    raise exception 'Anda tidak boleh mengesahkan RPH sendiri';
  end if;
  if v_doc.status <> 'submitted' then
    raise exception 'RPH tidak dalam peringkat semakan';
  end if;
  if p_comment is not null and length(trim(p_comment)) > 2000 then
    raise exception 'Komen terlalu panjang (maksimum 2000 aksara)';
  end if;

  -- The server verified the ECDSA signature before inserting the row; this
  -- second pass checks that the row *describes this decision*. It catches a
  -- row written for another document/version/signer/decision, or with a key
  -- that does not match the envelope, even if it somehow reached the table.
  if not exists (
    select 1 from erph.rph_signature s
     where s.document_id = v_doc.id
       and s.document_version = v_doc.version
       and s.signer_id = erph.actor()
       and s.alg = 'ES256'
       and length(s.signature) > 0
       and s.envelope->>'v' = '1'
       and s.envelope->>'alg' = 'ES256'
       and s.envelope->>'kid' = s.public_key
       and s.envelope->>'doc' = v_doc.id::text
       and s.envelope->>'ver' = v_doc.version::text
       and s.envelope->>'signer' = erph.actor()::text
       and s.envelope->>'decision' = 'sahkan'
  ) then
    raise exception 'Tandatangan diperlukan';
  end if;

  -- The grade is a factual claim.
  --
  -- Lampiran 7 grades a plan 1 = lengkap, 0 = tidak lengkap. Recording 1 for
  -- a plan that is missing sections would put a false statement into a
  -- statutory record, and nothing downstream could tell it from a real one:
  -- the review row carries the completeness, but the *grade* is what the
  -- school's compliance figures are built from.
  --
  -- So an approval needs the same completeness the school asked for at
  -- submission. A school that has turned the requirement off may still approve
  -- an incomplete plan - that is its own policy, set by the administrator who
  -- answers for it.
  v_pct := erph.rph_completeness(v_doc.payload, v_doc.subject_code);
  select coalesce(
           (select require_complete from erph.school_setting
             where school_id = v_doc.school_id),
           true)
    into v_require;
  if v_pct < 100 and v_require then
    raise exception 'RPH belum lengkap untuk disahkan - kembalikan kepada guru';
  end if;

  insert into erph.rph_review (document_id, document_version, reviewer_id, grade, comment, checklist)
  values (v_doc.id, v_doc.version, erph.actor(), 1, trim(p_comment),
          erph.review_checklist(v_doc.payload, 'sahkan', v_pct, v_doc.subject_code));

  update erph.rph_document
     set status = 'approved'::erph.rph_status,
         grade = 1, reviewed_by = erph.actor(), reviewed_at = now(),
         version = version + 1
   where id = p_document;

  insert into erph.notification (school_id, user_id, type, title, body, link_view)
  values (v_doc.school_id, v_doc.owner_id, 'approved'::erph.notification_type,
          'RPH disahkan', v_body,
          'editor/' || v_doc.id::text);

  insert into erph.audit_log (school_id, actor_id, entity, entity_id, action, after)
  values (v_doc.school_id, erph.actor(), 'rph_document', v_doc.id, 'sahkan',
          jsonb_build_object('status', 'approved', 'comment', p_comment));

  return jsonb_build_object('ok', true, 'grade', 1, 'status', 'approved');
end $$;

-- Return it to the teacher, with the reason. No signature: nothing was
-- approved, so there is nothing to attest to.
create or replace function erph.hantar_balik_rph(p_document uuid,
                                                 p_comment text default null)
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_doc erph.rph_document%rowtype;
  v_pct smallint;
  v_label text;
  v_body text;
begin
  perform set_config('app.rpc', '1', true);

  select * into v_doc from erph.rph_document
   where id = p_document and deleted_at is null for update;
  if not found then raise exception 'RPH tidak dijumpai'; end if;
  v_pct := erph.rph_completeness(v_doc.payload, v_doc.subject_code);
  v_label := erph.plan_label(v_doc.class_ids, v_doc.subject_code, v_doc.plan_date);
  v_body := v_label || E'\n' || trim(p_comment);

  if not erph.has_role(v_doc.school_id, array['gpk','guru_besar']::erph.member_role[]) then
    raise exception 'Peranan Guru Penolong Kanan atau Guru Besar diperlukan';
  end if;
  if not erph.may_supervise(v_doc.school_id, v_doc.owner_id) then
    raise exception 'RPH di luar bidang penyeliaan anda';
  end if;
  if v_doc.owner_id = erph.actor() then
    raise exception 'Anda tidak boleh mengembalikan RPH sendiri';
  end if;
  if v_doc.status <> 'submitted' then
    raise exception 'RPH tidak dalam peringkat semakan';
  end if;

  -- A return without a reason is not actionable. The API enforces this too;
  -- the SQL is the last line for any other caller.
  if nullif(trim(p_comment), '') is null then
    raise exception 'Sebab pengembalian diperlukan';
  end if;
  if length(trim(p_comment)) > 2000 then
    raise exception 'Komen terlalu panjang (maksimum 2000 aksara)';
  end if;

  insert into erph.rph_review (document_id, document_version, reviewer_id, grade, comment, checklist)
  values (v_doc.id, v_doc.version, erph.actor(), 0, trim(p_comment),
          erph.review_checklist(v_doc.payload, 'hantar_balik', v_pct, v_doc.subject_code));

  update erph.rph_document
     set status = 'returned'::erph.rph_status,
         grade = 0, reviewed_by = erph.actor(), reviewed_at = now(),
         version = version + 1
   where id = p_document;

  insert into erph.notification (school_id, user_id, type, title, body, link_view)
  values (v_doc.school_id, v_doc.owner_id, 'returned'::erph.notification_type,
          'RPH perlu dibaiki', v_body,
          'editor/' || v_doc.id::text);

  insert into erph.audit_log (school_id, actor_id, entity, entity_id, action, after)
  values (v_doc.school_id, erph.actor(), 'rph_document', v_doc.id, 'hantar_balik',
          jsonb_build_object('status', 'returned', 'comment', trim(p_comment)));

  return jsonb_build_object('ok', true, 'grade', 0, 'status', 'returned');
end $$;

-- Leave feedback without changing the plan's status. A note is not a return:
-- it must not move the plan into the teacher's correction queue or affect the
-- compliance figures, so it lives in `rph_feedback` instead of `rph_review`.
create or replace function erph.comment_rph(p_document uuid, p_comment text)
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_doc erph.rph_document%rowtype;
  v_text text := nullif(trim(p_comment), '');
  v_label text;
begin
  perform set_config('app.rpc', '1', true);

  if v_text is null then
    raise exception 'Maklum balas diperlukan';
  end if;
  if length(v_text) > 2000 then
    raise exception 'Maklum balas terlalu panjang (maksimum 2000 aksara)';
  end if;

  select * into v_doc from erph.rph_document
   where id = p_document and deleted_at is null for update;
  if not found then raise exception 'RPH tidak dijumpai'; end if;

  if not erph.has_role(v_doc.school_id,
                       array['gpk','guru_besar']::erph.member_role[]) then
    raise exception 'Peranan Guru Penolong Kanan atau Guru Besar diperlukan';
  end if;
  if not erph.may_supervise(v_doc.school_id, v_doc.owner_id) then
    raise exception 'RPH di luar bidang penyeliaan anda';
  end if;
  if v_doc.owner_id = erph.actor() then
    raise exception 'Anda tidak boleh memberi maklum balas pada RPH sendiri';
  end if;

  v_label := erph.plan_label(v_doc.class_ids, v_doc.subject_code, v_doc.plan_date);

  insert into erph.rph_feedback (document_id, author_id, comment)
  values (v_doc.id, erph.actor(), v_text);

  insert into erph.notification (school_id, user_id, type, title, body, link_view)
  values (v_doc.school_id, v_doc.owner_id, 'comment'::erph.notification_type,
          'Maklum balas baharu', v_label || E'\n' || v_text,
          'editor/' || v_doc.id::text);

  insert into erph.audit_log (school_id, actor_id, entity, entity_id, action, after)
  values (v_doc.school_id, erph.actor(), 'rph_document', v_doc.id, 'comment',
          jsonb_build_object('comment', v_text));

  return jsonb_build_object('ok', true);
end $$;

-- Reopen an approval. A sealed plan is otherwise immutable, so a mistaken
-- approval had no accountable way back. Only a Guru Besar (for any plan in the
-- school) or the pentadbir (recovery) may call this, and the reason is
-- mandatory because the teacher receives it.
--
-- The old approval row stays in the append-only history; this adds the
-- reopening as a grade-0 decision and returns the plan to the teacher, who can
-- edit and resubmit it. The next submission moves the version on, so neither
-- the old signature nor the old review can be replayed against the new text.
create or replace function erph.batal_sahkan_rph(p_document uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_doc erph.rph_document%rowtype;
  v_pct smallint;
  v_label text;
  v_reason text := nullif(trim(p_reason), '');
begin
  perform set_config('app.rpc', '1', true);

  if v_reason is null then
    raise exception 'Sebab pembatalan diperlukan';
  end if;
  if length(v_reason) > 2000 then
    raise exception 'Sebab pembatalan terlalu panjang (maksimum 2000 aksara)';
  end if;

  select * into v_doc from erph.rph_document
   where id = p_document and deleted_at is null for update;
  if not found then raise exception 'RPH tidak dijumpai'; end if;

  if not erph.has_role(v_doc.school_id,
                       array['guru_besar','pentadbir']::erph.member_role[]) then
    raise exception 'Hanya Guru Besar atau pentadbir boleh membatalkan pengesahan';
  end if;
  if v_doc.status <> 'approved' then
    raise exception 'Hanya RPH yang telah disahkan boleh dibuka semula';
  end if;

  v_pct := erph.rph_completeness(v_doc.payload, v_doc.subject_code);
  v_label := erph.plan_label(v_doc.class_ids, v_doc.subject_code, v_doc.plan_date);

  insert into erph.rph_review (document_id, document_version, reviewer_id, grade,
                               comment, checklist)
  values (v_doc.id, v_doc.version, erph.actor(), 0, v_reason,
          erph.review_checklist(v_doc.payload, 'batal_sahkan', v_pct, v_doc.subject_code));

  update erph.rph_document
     set status = 'returned'::erph.rph_status,
         grade = 0, reviewed_by = erph.actor(), reviewed_at = now(),
         version = version + 1
   where id = p_document;

  insert into erph.notification (school_id, user_id, type, title, body, link_view)
  values (v_doc.school_id, v_doc.owner_id, 'returned'::erph.notification_type,
          'Pengesahan RPH dibatalkan', v_label || E'\n' || v_reason,
          'editor/' || v_doc.id::text);

  insert into erph.audit_log (school_id, actor_id, entity, entity_id, action, after)
  values (v_doc.school_id, erph.actor(), 'rph_document', v_doc.id, 'batal_sahkan',
          jsonb_build_object('status', 'returned', 'reason', v_reason));

  return jsonb_build_object('ok', true, 'status', 'returned');
end $$;

-- SYNC ─ batch, idempotent, offline-friendly; returns authoritative versions.
-- p_ops: [{op_id, id?, entity:'rph', class_ids (or legacy single class_id),
--          subject_code, session, week_no, plan_date, payload, status?,
--          client_updated_at?, content_hash?}]
create or replace function erph.sync_rph(p_ops jsonb)
returns jsonb language plpgsql security definer set search_path = erph, public as $$
declare
  v_op jsonb; v_op_id uuid; v_id uuid; v_uid uuid := erph.actor();
  v_school uuid; v_doc_id uuid; v_ver int; v_status erph.rph_status;
  v_rows int; v_pct smallint; v_client_ts timestamptz;
  v_class_ids uuid[]; v_by_id boolean;
  v_out jsonb := '[]'::jsonb;
begin
  if v_uid is null then raise exception 'Belum log masuk'; end if;
  perform set_config('app.rpc', '1', true);

  -- resolve caller's school once (all ops must belong to it)
  select school_id into v_school
    from erph.school_member where user_id = v_uid and is_active
   order by invited_at limit 1;
  if v_school is null then raise exception 'Tiada keahlian sekolah aktif'; end if;

  for v_op in select * from jsonb_array_elements(p_ops) loop
    -- One malformed op must not take the batch with it: the other
    -- twenty-four are the teacher's real work, and they were not malformed.
    -- So each op is applied inside its own block and a failure is reported
    -- rather than raised.
    --
    -- `retryable` is the distinction the client acts on. A rejection the
    -- server decided on - a class that is not in this school - will be
    -- rejected forever, so the client drops the op and tells the teacher. A
    -- failure the server did not expect may well succeed next time, so the
    -- client keeps the op and tries again, which is only possible because the
    -- block is a subtransaction: everything this op did, including the claim
    -- on its op id, has been rolled back by the time the handler runs.
    v_op_id := null;
    v_id := null;
    v_doc_id := null;
    begin
      v_op_id := (v_op->>'op_id')::uuid;
      v_id    := coalesce((v_op->>'id')::uuid, gen_random_uuid());
      v_pct    := erph.rph_completeness(v_op->'payload', v_op->>'subject_code');
      v_client_ts := coalesce((v_op->>'client_updated_at')::timestamptz, now());

      -- 1) idempotency: replayed ops are no-ops
      insert into erph.sync_op (op_id, user_id, entity, entity_id)
      values (v_op_id, v_uid, 'rph', v_id)
      on conflict (op_id) do nothing;
      get diagnostics v_rows = row_count;
      if v_rows = 0 then
        v_out := v_out || jsonb_build_array(
          jsonb_build_object('op_id', v_op_id, 'result', 'duplicate'));
        continue;
      end if;

      -- 2) the classes this op writes to. `class_ids` is the wire format now -
      -- one plan may cover several classes. A lone `class_id` is what the first
      -- release sent, and is still honoured as a one-element set: an installed
      -- PWA keeps running the app shell it precached, and refusing it would
      -- strand every queued plan on that device.
      --
      -- Canonical order is decided here, not at the client: sorted and
      -- de-duplicated, so the btree under rph_document_uniq compares equal sets
      -- as equal and the unique index keeps catching an exact-duplicate race.
      v_class_ids :=
        coalesce(
          (select array_agg(distinct x::uuid order by x::uuid)
             from jsonb_array_elements_text(v_op->'class_ids') t(x)),
          (select array[(v_op->>'class_id')::uuid]));
      if v_class_ids is null
         or exists (select 1 from unnest(v_class_ids) u(id) where u.id is null) then
        v_out := v_out || jsonb_build_array(
          jsonb_build_object('op_id', v_op_id, 'result', 'rejected', 'retryable', false,
                             'error', 'Sekurang-kurangnya satu kelas diperlukan'));
        continue;
      end if;

      -- 2b) validate every class belongs to caller's school + session
      if exists (
           select 1 from unnest(v_class_ids) u(id)
            where not exists (
              select 1 from erph.class c
               where c.id = u.id
                 and c.school_id = v_school
                 and c.session = v_op->>'session'
                 and c.is_active))
      then
        v_out := v_out || jsonb_build_array(
          jsonb_build_object('op_id', v_op_id, 'result', 'rejected', 'retryable', false,
                             'error', 'Kelas ini bukan milik sekolah atau sesi anda'));
        continue;
      end if;
      if not exists (select 1 from erph.subject where code = v_op->>'subject_code') then
        v_out := v_out || jsonb_build_array(
          jsonb_build_object('op_id', v_op_id, 'result', 'rejected', 'retryable', false,
                             'error', 'mata pelajaran tidak dikenali'));
        continue;
      end if;

      -- 3) resolve canonical row: by id, else by natural key (merge duplicates).
      --
      -- The class half of the natural key is now an *overlap* (`&&`): the same
      -- lesson written twice collides only when both claim a shared class.
      -- Disjoint sets are two different lessons and may coexist.
      --
      -- Which branch resolved the row decides how the class list merges below.
      -- An op that names its own row (by id) is authoritative and the list may
      -- shrink - that is the editor's "untick a class" doing its job. An op
      -- resolved by key is an offline duplicate, and its classes union *in*
      -- rather than overwriting, so two devices that split the classes of one
      -- lesson between them lose nothing when they finally reach the server.
      v_by_id := false;
      select id, version, status into v_doc_id, v_ver, v_status
        from erph.rph_document
       where owner_id = v_uid and deleted_at is null
         and id = v_id;
      if found then
        v_by_id := true;
      else
        select id, version, status into v_doc_id, v_ver, v_status
          from erph.rph_document
         where owner_id = v_uid and deleted_at is null
           and subject_code = v_op->>'subject_code'
           and session = v_op->>'session'
           and week_no = (v_op->>'week_no')::smallint
           and plan_date = (v_op->>'plan_date')::date
           and class_ids && v_class_ids
         limit 1;
      end if;

      if v_doc_id is not null then
        begin
        update erph.rph_document
           set -- The class list. An op that named its own row (v_by_id) is
               -- authoritative, so the set may shrink: that is the editor's
               -- "untick a class" doing its job. An op resolved by natural key
               -- is an offline duplicate, so its classes union *in* rather than
               -- overwrite, and two devices that split one lesson's classes
               -- between them lose nothing when they reach the server.
               class_ids = case when v_by_id
                                then v_class_ids
                                else (select array_agg(distinct x order by x)
                                        from unnest(erph.rph_document.class_ids
                                                    || v_class_ids) t(x))
                           end,
               -- A plan a reviewer is reading is not editable. The editor already
               -- locks a plan once it has been submitted (`weekLocked`), and the
               -- server now says the same: only a draft, or a returned plan the
               -- teacher is fixing, may be rewritten. Without this a client that
               -- bypassed the editor could change the content of a plan sitting
               -- in a reviewer's queue - and the version would move under the
               -- signature that reviewer is about to make.
               payload = case when status in ('draft','returned')
                              then v_op->'payload' else payload end,
               version = version + case when status in ('draft','returned')
                              then 1 else 0 end,
               client_updated_at = v_client_ts,
               slot_time = coalesce((v_op->>'slot_time')::time, slot_time),
               slot_time_end = coalesce((v_op->>'slot_time_end')::time, slot_time_end),
               content_hash = case when status in ('draft','returned')
                              then coalesce(v_op->>'content_hash', content_hash)
                              else content_hash end,
               -- Status is server-managed. The client may request only:
               --   • nothing (null)     → keep current state
               --   • 'submitted'        → allowed ONLY when 100% complete
               -- Everything else (including leaving approved/returned) is dropped,
               -- so sync can never bypass submit_rph()'s completeness gate or
               -- let a teacher self-approve their own plan.
               status = case
                          when v_op->>'status' is null then status
                          when status in ('approved', 'returned')
                               and v_op->>'status' <> 'submitted' then status
                          when v_op->>'status' = 'submitted' and v_pct = 100
                            then 'submitted'::erph.rph_status
                          when v_op->>'status' = 'submitted' then status
                          -- Dropped, as the comment above says: an unrecognised
                          -- status leaves the plan where it is. It used to become
                          -- 'draft', which let a client withdraw its own plan
                          -- from a reviewer's queue without going through
                          -- submit_rph() at all.
                          else status
                        end,
               submitted_at = case when v_op->>'status' = 'submitted' and v_pct = 100
                                   and submitted_at is null
                                   then now() else submitted_at end
         where id = v_doc_id and owner_id = v_uid
        returning version, status into v_ver, v_status;
        exception when unique_violation then
          -- The by-id rewrite claimed a class set that collides with another
          -- live plan on the same subject, week and date - a teacher unticking
          -- one class while a second plan still claims another. Refusing would
          -- leave the op retryable and the queue stuck behind it, so instead
          -- the lists union and the teacher resolves the overlap in the editor.
          update erph.rph_document
             set class_ids = (select array_agg(distinct x order by x)
                                from unnest(erph.rph_document.class_ids
                                            || v_class_ids) t(x)),
                payload = case when status in ('draft','returned')
                               then v_op->'payload' else payload end,
                version = version + case when status in ('draft','returned')
                               then 1 else 0 end,
                client_updated_at = v_client_ts,
                slot_time = coalesce((v_op->>'slot_time')::time, slot_time),
                slot_time_end = coalesce((v_op->>'slot_time_end')::time, slot_time_end),
                content_hash = case when status in ('draft','returned')
                               then coalesce(v_op->>'content_hash', content_hash)
                               else content_hash end,
                status = case
                          when v_op->>'status' is null then status
                          when status in ('approved', 'returned')
                               and v_op->>'status' <> 'submitted' then status
                          when v_op->>'status' = 'submitted' and v_pct = 100
                            then 'submitted'::erph.rph_status
                          else status
                        end,
                submitted_at = case when v_op->>'status' = 'submitted' and v_pct = 100
                                    and submitted_at is null
                                    then now() else submitted_at end
          where id = v_doc_id and owner_id = v_uid
        returning version, status into v_ver, v_status;
        end;
      else
        begin
          insert into erph.rph_document
            (id, school_id, owner_id, class_ids, subject_code, session, week_no, plan_date,
             slot_time, slot_time_end, payload, status, version, client_updated_at, content_hash, submitted_at)
          values
            (v_id, v_school, v_uid, v_class_ids, v_op->>'subject_code',
             v_op->>'session', (v_op->>'week_no')::smallint, (v_op->>'plan_date')::date,
             coalesce((v_op->>'slot_time')::time, '07:30'::time),
             coalesce((v_op->>'slot_time_end')::time, '12:40'::time),
             v_op->'payload',
             -- New documents are always drafts: submitting is an explicit act
             -- through submit_rph(), and the same 100% gate applies here.
             case when v_op->>'status' = 'submitted' and v_pct = 100
                  then 'submitted'::erph.rph_status
                  else 'draft'::erph.rph_status end,
             1, v_client_ts, v_op->>'content_hash',
             case when v_op->>'status' = 'submitted' and v_pct = 100 then now() end)
          returning id, version, status into v_doc_id, v_ver, v_status;
        exception when unique_violation then
          -- race: another request created the same logical plan → merge into it.
          -- The class lists union: the racing op may have arrived with a wider
          -- set than the row that won the insert, and dropping a class here
          -- would strand a lesson a device already filed.
          update erph.rph_document
             set class_ids = (select array_agg(distinct x order by x)
                                from unnest(erph.rph_document.class_ids
                                            || v_class_ids) t(x)),
                 -- Same rule as the branch above: a plan under review is not
                 -- rewritten, and its version does not move either.
                 payload = case when status in ('draft','returned')
                                then v_op->'payload' else payload end,
                 version = version + case when status in ('draft','returned')
                                then 1 else 0 end,
                 client_updated_at = v_client_ts,
                 slot_time = coalesce((v_op->>'slot_time')::time, slot_time),
                 slot_time_end = coalesce((v_op->>'slot_time_end')::time, slot_time_end)
           where owner_id = v_uid
             and class_ids && v_class_ids
             and subject_code = v_op->>'subject_code'
             and session = v_op->>'session'
             and week_no = (v_op->>'week_no')::smallint
             and plan_date = (v_op->>'plan_date')::date
             and deleted_at is null
          returning id, version, status into v_doc_id, v_ver, v_status;
        end;
      end if;

      if v_doc_id is null then
        v_out := v_out || jsonb_build_array(
          jsonb_build_object('op_id', v_op_id, 'result', 'rejected', 'retryable', false,
                             'error', 'tidak dapat mengenal pasti rujukan dokumen'));
        continue;
      end if;

      insert into erph.rph_revision (document_id, version, payload, completeness, actor_id, reason)
      values (v_doc_id, v_ver, v_op->'payload', v_pct, v_uid, 'sync')
      on conflict (document_id, version) do nothing;

      update erph.sync_op set result = jsonb_build_object('id', v_doc_id, 'version', v_ver)
       where op_id = v_op_id;

      v_out := v_out || jsonb_build_array(jsonb_build_object(
        'op_id', v_op_id, 'result', 'applied', 'id', v_doc_id,
        'version', v_ver, 'status', v_status, 'completeness', v_pct));
    exception when others then
      -- The block is a subtransaction, so everything this op did - the claim on
      -- its op id included - has been rolled back by the time the handler
      -- runs. The op id is therefore still free and the client can retry the
      -- very same op. Burnt, it would come back as 'duplicate' and the
      -- client's queue would drop it: the teacher's edit, gone, because the
      -- server had a bad minute.
      v_out := v_out || jsonb_build_array(
        jsonb_build_object('op_id', coalesce(v_op_id::text, v_op->>'op_id'),
                           'result', 'rejected', 'retryable', true,
                           'error', left(sqlerrm, 160)));
    end;
  end loop;

  return v_out;
end $$;

-- School compliance for one week (drives the admin dashboard in one round-trip)
--
-- `teachers` is the headcount and `expected` is how many RPH the school owes
-- that week - teachers × the school's own `rph_per_week`, which is five for a
-- school that runs Monday to Friday. The two used to be the same number, so
-- the percentage divided approved *plans* by *teachers*: a teacher who
-- finished their five put the school at 500%, and two teachers with six
-- approved plans between them read as 300%.
--
-- `compliance` is capped at 100. A school that submits more than the week
-- requires - one plan per class, say - has met its requirement rather than
-- exceeded it, and the counts beside it still say exactly how many were
-- approved.
create or replace function erph.school_week_stats(p_school uuid, p_session text, p_week smallint)
returns table (teachers int, expected int, submitted int, approved int,
               returned_t int, drafts int, compliance numeric)
language plpgsql stable security definer set search_path = erph, public as $$
declare
  v_teachers int := 0;
  v_per_week int := 5;
begin
  -- Whole-school figures are a supervisor's question, not a teacher's.
  --
  -- The check was `is_member`, which made this the one thing a Guru Biasa
  -- could still see the school through - the dashboard hid the card but the
  -- route served it. Now it is the same rule as `/api/stats`: a teacher's
  -- dashboard is about their own week, and the school's compliance percentage
  -- beside it is an answer to a question they are not the one to answer.
  --
  -- The Administrator keeps it: they already answer for the school's figures
  -- on `/utama` through `admin_list_overview`, and `v_school_compliance` is
  -- `security_invoker` - a check that ignored them would make a table they
  -- already hold error rather than quietly show less.
  if not erph.is_staff(p_school)
     and not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Tidak dibenarkan';
  end if;

  select count(*)::int into v_teachers
    from erph.school_member
   where school_id = p_school and role = 'guru_biasa' and is_active;

  -- The school's own rule, read rather than assumed. The default only ever
  -- applies to a school whose settings row has not been created yet.
  select coalesce(max(rph_per_week), 5)::int into v_per_week
    from erph.school_setting
   where school_id = p_school;

  return query
  with d as (
    select status, grade from erph.rph_document
     where school_id = p_school and session = p_session
       and week_no = p_week and deleted_at is null
  )
  select
    v_teachers,
    (v_teachers * v_per_week)::int,
    (select count(*)::int from d where status <> 'draft'),
    (select count(*)::int from d where grade = 1),
    (select count(*)::int from d where status = 'returned' or grade = 0),
    (select count(*)::int from d where status = 'draft'),
    -- `least` ignores NULL arguments, so `least(100, NULL)` is 100 - a school
    -- with no active Guru Biasa would report full compliance instead of no
    -- figure at all. The zero denominator is therefore handled here and
    -- returns NULL: not scored, rather than scored zero or scored perfectly.
    case when v_teachers * v_per_week = 0 then null
         else least(100, round(100.0 * coalesce((select count(*) from d where grade = 1), 0)
               / (v_teachers * v_per_week), 1)) end;
end $$;

-- ── 10 · ADMIN (app set-up) ───────────────────────────────────────────────────
-- Every handler runs as the secret-key role and therefore bypasses RLS, so
-- without these nothing below a DBA could ever change a role or a setting.
-- Putting the rules here keeps them auditable, and each refuses anyone who is
-- not the school's `pentadbir` before touching a row.
--
-- A password never reaches this section as anything but a PHC string: the
-- route hashes it with scrypt first (lib/server/auth/password.ts), so reading
-- these functions still yields no way back to what a teacher typed.

-- Does this office belong to that role? Returns the jawatan when it does and
-- NULL when it does not - one answer both callers need: `admin_set_member`
-- uses it to clear an office a new role cannot hold, and `admin_set_jawatan`
-- uses the same expression to refuse one that was never valid.
--
-- The mapping is the constraint the UI enforces too (JAWATAN_BY_ROLE in
-- lib/types.ts). Stated here as well because a check constraint on the table
-- would fire *after* a role change had already gone through, turning a
-- routine demotion into a 23514 the administrator cannot act on.
create or replace function erph.jawatan_for(p_role erph.member_role,
                                            p_jawatan erph.jawatan)
returns erph.jawatan language sql immutable set search_path = erph, public as $$
  select case
    when p_jawatan is null then null
    when p_jawatan = 'guru_biasa'   then case when p_role = 'guru_biasa' then p_jawatan end
    when p_jawatan = 'guru_besar'   then case when p_role = 'guru_besar' then p_jawatan end
    -- the three Penolong Kanan offices, all of them held under 'gpk'
    when p_role = 'gpk' then p_jawatan
    else null
  end;
$$;

-- Who supervises whom is part of the roster, not a separate screen: the
-- administrator assigning a teacher needs the GPK's name beside them, and the
-- "nobody supervises this teacher yet" state has to be visible rather than
-- discoverable later when a GPK's queue is mysteriously empty.
create or replace function erph.admin_list_members(p_school uuid)
returns table (user_id uuid, username text, full_name text, email text,
               role erph.member_role, jawatan erph.jawatan, is_active boolean,
               last_login_at timestamptz, locked_until timestamptz,
               failed_logins int, password_changed_at timestamptz,
               supervisor_id uuid, supervisor_name text)
language sql stable security definer set search_path = erph, public as $$
  select m.user_id, u.username, u.full_name, u.email, m.role, u.jawatan,
         u.is_active, u.last_login_at, u.locked_until, u.failed_logins,
         u.password_changed_at, m.supervisor_id, sup.full_name
    from erph.school_member m
    join erph.user u on u.id = m.user_id
    left join erph.user sup on sup.id = m.supervisor_id
   where m.school_id = p_school and erph.has_role(p_school, array['pentadbir']::erph.member_role[])
   order by m.role, u.username;
$$;

-- Create an account and enrol it in the school in one step. Splitting the two
-- would leave a window where a user exists with no school - unable to sync,
-- review or report, and invisible to the very list that would fix it.
create or replace function erph.admin_create_member(p_school uuid, p_username text,
                                                    p_full_name text,
                                                    p_role erph.member_role,
                                                    p_password_hash text,
                                                    p_email text default null,
                                                    p_jawatan erph.jawatan default null)
returns uuid language plpgsql security definer set search_path = erph, public as $$
declare
  v_id uuid;
  -- Login matches case-insensitively (`.ilike` in /api/auth/login), so the
  -- name is normalized here too: `GURU.BARU` must land on the "already used"
  -- check, not bounce off a format rule that rejects capitals the login
  -- screen would have accepted.
  v_username text := lower(trim(p_username));
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_role = 'system' then
    raise exception 'Peranan sistem tidak boleh diberikan kepada akaun';
  end if;
  if v_username !~ '^[a-z0-9._-]{3,32}$' then
    raise exception 'Nama pengguna: 3-32 aksara, huruf kecil, nombor, titik atau tanda hubung';
  end if;
  if nullif(trim(p_full_name), '') is null then
    raise exception 'Nama penuh diperlukan';
  end if;
  -- The office may be left for later - but if it is given here it has to fit
  -- the role, or a GPK account could be born already printed as "Guru Besar".
  if p_jawatan is not null and erph.jawatan_for(p_role, p_jawatan) is distinct from p_jawatan then
    raise exception 'Jawatan tidak sepadan dengan peranan akaun';
  end if;
  if p_password_hash is null or length(p_password_hash) < 20 then
    raise exception 'Kata laluan tidak sah';
  end if;
  -- Race backstop for the app-side check: `user_username_uniq` is what actually
  -- makes this hold when two tabs submit the same name at once.
  if exists (select 1 from erph.user u where lower(u.username) = v_username) then
    raise exception 'Nama pengguna ini telah digunakan';
  end if;

  insert into erph.user (username, password_hash, full_name, email, role, jawatan)
  values (v_username, p_password_hash, trim(p_full_name),
          nullif(trim(p_email), ''), p_role, p_jawatan)
  returning id into v_id;

  insert into erph.school_member (school_id, user_id, role)
  values (p_school, v_id, p_role);

  return v_id;
end $$;

-- Reset a forgotten password AND lock every session that still holds one:
-- `toUser` rejects a cookie issued before `password_changed_at`, so this is
-- "log out all devices" as a side effect rather than a separate step.
-- The lockout counters clear with it - otherwise a teacher who forgot their
-- password stays locked out of the new one.
create or replace function erph.admin_reset_password(p_school uuid, p_user uuid,
                                                     p_password_hash text)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if not exists (select 1 from erph.school_member
                 where school_id = p_school and user_id = p_user) then
    raise exception 'Pemilik akaun ini bukan ahli sekolah ini';
  end if;
  if p_password_hash is null or length(p_password_hash) < 20 then
    raise exception 'Kata laluan tidak sah';
  end if;

  update erph.user
     set password_hash = p_password_hash,
         password_changed_at = now(),
         failed_logins = 0,
         locked_until = null
   where id = p_user;
end $$;

-- Lift a brute-force lock without changing the password: the teacher knows
-- their password, they simply mistyped it five times.
create or replace function erph.admin_unlock_member(p_school uuid, p_user uuid)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if not exists (select 1 from erph.school_member
                 where school_id = p_school and user_id = p_user) then
    raise exception 'Pemilik akaun ini bukan ahli sekolah ini';
  end if;

  update erph.user set failed_logins = 0, locked_until = null where id = p_user;
end $$;

-- Sets the role and the active flag together, on both of the rows that hold
-- the role: `erph.user` (what the route guard and the session read) and
-- `erph.school_member` (what every SQL policy reads). Nothing else keeps them
-- in step, so writing one alone would let a demoted account keep its
-- privileges through whichever layer it reached next - and would make the
-- "peranan dikemas kini" toast a description of half a change.
--
-- A role change also revalidates supervision: the member's own supervisor must
-- still be above the new role, and a demoted/deactivated reviewer must not keep
-- teachers pointing at them. Otherwise a promotion could leave a peer GPK
-- reviewing their work, and a deactivation could strand a whole queue.
create or replace function erph.admin_set_member(p_school uuid, p_user uuid,
                                                 p_role erph.member_role,
                                                 p_active boolean)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_role = 'system' then
    raise exception 'Peranan sistem tidak boleh diberikan kepada akaun';
  end if;
  if not exists (select 1 from erph.school_member
                 where school_id = p_school and user_id = p_user) then
    raise exception 'Pemilik akaun ini bukan ahli sekolah ini';
  end if;
  -- Both rows, both halves of the change. `is_active` travels with the role
  -- onto the membership as well as onto the account: every SQL policy reads
  -- `school_member.is_active`, so deactivating an account that left
  -- `school_member` active would keep a dismissed teacher in the monitoring
  -- roster, still satisfy `has_role(..., 'guru_besar')` inside the review
  -- RPCs, and still receive reminders. The route guard reads
  -- `erph.user.is_active` and would have denied them, so the two models
  -- would have disagreed about the same person.
  update erph.school_member set role = p_role, is_active = p_active
   where school_id = p_school and user_id = p_user;
  -- The jawatan travels with the role: an office the new role cannot hold is
  -- cleared rather than left for the cover sheet to print under a name that
  -- never held it. Refusing instead would turn a routine demotion into an
  -- error the administrator has no way to resolve from that screen.
  update erph.user
     set is_active = p_active,
         role = p_role,
         jawatan = erph.jawatan_for(p_role, erph.user.jawatan)
   where id = p_user;

  -- Revalidate the member's own supervisor against the *new* role. A teacher
  -- promoted to GPK must not keep the GPK who used to supervise them - that
  -- would make a peer the reviewer of their own work - and a role with no
  -- supervisor level at all (pentadbir/system) must not keep one either.
  update erph.school_member m
     set supervisor_id = null
   where m.school_id = p_school
     and m.user_id = p_user
     and m.supervisor_id is not null
     and not exists (
       select 1
         from erph.school_member s
        where s.school_id = p_school
          and s.user_id = m.supervisor_id
          and s.user_id <> m.user_id
          and s.is_active
          and (
            (p_role = 'guru_biasa' and s.role in ('gpk','guru_besar'))
            or (p_role in ('gpk','guru_besar') and s.role = 'guru_besar')
          )
     );

  -- A member who stops being a GPK/Guru Besar, or is deactivated, can no
  -- longer supervise anyone. Clear the assignments that pointed at them rather
  -- than leaving plans in a scope whose owner cannot open them; the
  -- administrator can then assign those teachers to someone active.
  if not p_active or p_role not in ('gpk','guru_besar') then
    update erph.school_member
       set supervisor_id = null
     where school_id = p_school
       and supervisor_id = p_user;
  elsif p_role = 'gpk' then
    -- A GPK may supervise Guru Biasa only. Any peer GPK, Guru Besar, or
    -- non-teaching role still pointing at them is an assignment this role
    -- cannot honour.
    update erph.school_member m
       set supervisor_id = null
     where m.school_id = p_school
       and m.supervisor_id = p_user
       and exists (
         select 1
           from erph.school_member s
          where s.school_id = p_school
            and s.user_id = m.user_id
            and s.role <> 'guru_biasa'
       );
  end if;
end $$;

-- Sets the office printed on the cover sheet, or clears it. Separate from
-- `admin_set_member` because it is a different question - "what may this
-- account do" versus "what is this person called on paper" - and folding it
-- into the role write would mean every role change silently had to re-decide
-- an office nobody was asking about.
--
-- The mismatch check is here rather than as a CHECK on the table so that the
-- refusal arrives as a sentence in Malay in front of the person who can fix
-- it, instead of as 23514.
create or replace function erph.admin_set_jawatan(p_school uuid, p_user uuid,
                                                  p_jawatan erph.jawatan)
returns void language plpgsql security definer set search_path = erph, public as $$
declare
  v_role erph.member_role;
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if not exists (select 1 from erph.school_member
                 where school_id = p_school and user_id = p_user) then
    raise exception 'Pemilik akaun ini bukan ahli sekolah ini';
  end if;
  select role into v_role from erph.user where id = p_user;
  if p_jawatan is not null and erph.jawatan_for(v_role, p_jawatan) is distinct from p_jawatan then
    raise exception 'Jawatan tidak sepadan dengan peranan akaun';
  end if;

  update erph.user set jawatan = p_jawatan where id = p_user;
end $$;

-- The session and the weekly rule are real settings, not build constants:
-- turning the school year over - or saying how many RPH one teacher owes a
-- week - is the administrator's job, and it has to take effect for everyone
-- at once. Validated here because the CHECKs on `school_setting` would
-- otherwise surface to the UI as a raw Postgres error.
--
-- `p_rph_per_week` is what `pematuhan sekolah` divides by, which is why it is
-- asked for rather than assumed: a school on a four-day week, or one that
-- runs every day, must not be measured against somebody else's timetable.
create or replace function erph.admin_set_setting(p_school uuid, p_weekday smallint,
                                                  p_time time,
                                                  p_require_complete boolean,
                                                  p_session text default null,
                                                  p_rph_per_week smallint default null)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_weekday not between 1 and 7 then raise exception 'Hari mesti antara 1 dan 7'; end if;
  if p_session is not null and p_session !~ '^[0-9]{4}/[0-9]{4}$' then
    raise exception 'Sesi mesti dalam bentuk TTTT/TTTT';
  end if;
  if p_rph_per_week is not null and p_rph_per_week not between 1 and 7 then
    raise exception 'Bilangan RPH seminggu mesti antara 1 dan 7';
  end if;
  update erph.school_setting
     set submit_weekday = p_weekday,
         submit_time = p_time,
         require_complete = p_require_complete,
         current_session = coalesce(p_session, current_session),
         rph_per_week = coalesce(p_rph_per_week, rph_per_week)
   where school_id = p_school;
end $$;

-- ── Classes ──────────────────────────────────────────────────────────────────
-- `rph_document.class_ids` is NOT NULL and `sync_rph` refuses a class outside
-- the caller's school and session, so a class list the administrator cannot
-- edit means a class list nobody can ever plan against. This is the source the
-- editor reads - the demo fixtures in `lib/demo/seed.ts` are local-mode only
-- and their ids (`c-5a`) are not even valid UUIDs, so they must never reach sync.

create or replace function erph.admin_list_classes(p_school uuid, p_session text)
returns table (id uuid, nama text, tahun smallint, tingkatan smallint,
               is_active boolean, doc_count bigint)
language sql stable security definer set search_path = erph, public as $$
  select c.id, c.nama, c.tahun, c.tingkatan, c.is_active,
         (select count(*) from erph.rph_document d
           where c.id = any(d.class_ids) and d.deleted_at is null)
    from erph.class c
   where c.school_id = p_school and c.session = p_session
     and erph.has_role(p_school, array['pentadbir']::erph.member_role[])
   order by c.is_active desc, c.nama;
$$;

create or replace function erph.admin_set_class(p_school uuid, p_id uuid,
                                                p_nama text, p_tahun smallint,
                                                p_session text, p_active boolean)
returns uuid language plpgsql security definer set search_path = erph, public as $$
declare
  v_id uuid := p_id;
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_session !~ '^[0-9]{4}/[0-9]{4}$' then
    raise exception 'Sesi mesti dalam bentuk TTTT/TTTT';
  end if;
  if nullif(trim(p_nama), '') is null then
    raise exception 'Nama kelas diperlukan';
  end if;
  if p_tahun is not null and p_tahun not between 1 and 6 then
    raise exception 'Tahun mesti antara 1 dan 6';
  end if;

  if v_id is null then
    begin
      insert into erph.class (school_id, nama, tahun, session, is_active)
      values (p_school, trim(p_nama), p_tahun, p_session, coalesce(p_active, true))
      returning id into v_id;
    exception when unique_violation then
      raise exception 'Kelas "%s" sudah wujud dalam sesi ini', trim(p_nama);
    end;
  else
    -- Renaming onto a neighbour trips the same unique constraint, and swallowing
    -- it would report success while the name stayed put.
    begin
      update erph.class
         set nama = trim(p_nama),
             tahun = coalesce(p_tahun, tahun),
             is_active = coalesce(p_active, is_active)
       where id = v_id and school_id = p_school
      returning id into v_id;
    exception when unique_violation then
      raise exception 'Kelas "%s" sudah wujud dalam sesi ini', trim(p_nama);
    end;
    if v_id is null then
      raise exception 'Kelas tidak dijumpai';
    end if;
  end if;

  return v_id;
end $$;

-- ── Subjects ─────────────────────────────────────────────────────────────────
-- Reference data the school turns on for the subjects it actually teaches.
-- Never deleted: `rph_document.subject_code` and `dskp_standard.subject_code`
-- both reference it, so a removal would take every plan written against it.
-- `is_active` is what the editor's subject picker reads.

create or replace function erph.admin_list_subjects(p_school uuid)
returns table (code text, nama text, curriculum erph.curriculum,
               is_active boolean, doc_count bigint)
language sql stable security definer set search_path = erph, public as $$
  select s.code, s.nama, s.curriculum, s.is_active,
         (select count(*) from erph.rph_document d
           where d.subject_code = s.code and d.deleted_at is null)
    from erph.subject s
   where erph.has_role(p_school, array['pentadbir']::erph.member_role[])
   order by s.curriculum, s.nama;
$$;

create or replace function erph.admin_set_subject(p_school uuid, p_code text,
                                                  p_active boolean)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if not exists (select 1 from erph.subject where code = p_code) then
    raise exception 'Mata pelajaran tidak dijumpai';
  end if;

  update erph.subject set is_active = p_active where code = p_code;
end $$;

create or replace function erph.admin_create_subject(p_school uuid, p_code text,
                                                     p_nama text,
                                                     p_curriculum erph.curriculum)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_code !~ '^[A-Z0-9]{2,12}$' then
    raise exception 'Kod subjek: 2-12 aksara huruf besar atau nombor';
  end if;
  if nullif(trim(p_nama), '') is null then
    raise exception 'Nama mata pelajaran diperlukan';
  end if;
  if exists (select 1 from erph.subject where code = p_code) then
    raise exception 'Kod subjek ini telah digunakan';
  end if;

  insert into erph.subject (code, nama, curriculum, is_active)
  values (p_code, trim(p_nama), p_curriculum, true);
end $$;

/**
 * Name and email for an account that already exists.
 *
 * Both were frozen at creation: the name printed on every RPH the person
 * writes, and the address Google sign-in links to on a first visit. A typo or
 * a name change could only be fixed by deleting the account and importing it
 * again - taking that teacher's plans with them, which is not a fix, it is a
 * different way of losing them.
 *
 * The *username* is deliberately not offered. It is what the app signs a
 * person in as, and for an imported DELIMa account it is the id the school's
 * directory handed out; renaming it would strand every device already signed
 * in on the old one.
 */
create or replace function erph.admin_set_profile(p_school uuid, p_user uuid,
                                                  p_full_name text, p_email text)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if not exists (select 1 from erph.school_member
                  where school_id = p_school and user_id = p_user) then
    raise exception 'Pemilik akaun ini bukan ahli sekolah ini';
  end if;
  if nullif(trim(p_full_name), '') is null then
    raise exception 'Nama penuh diperlukan';
  end if;
  -- Optional - an account with no address is allowed - but a value that is
  -- present has to be an address. `email` is what `resolveAccount` matches on
  -- the first time someone signs in with Google, so a malformed one would
  -- quietly deny them rather than fail anywhere they could see.
  if p_email is not null and p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'E-mel tidak sah';
  end if;

  update erph.user
     set full_name = trim(p_full_name),
         email = nullif(lower(trim(p_email)), '')
   where id = p_user;
end $$;

/**
 * The name and curriculum of a subject that already exists.
 *
 * The code is not offered: `rph_document.subject_code`,
 * `dskp_standard.subject_code` and `teaching_assignment.subject_code` all
 * point at it, so renaming one would either fail outright or leave every plan
 * already written against the subject pointing at nothing.
 */
create or replace function erph.admin_edit_subject(p_school uuid, p_code text,
                                                   p_nama text,
                                                   p_curriculum erph.curriculum)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if nullif(trim(p_nama), '') is null then
    raise exception 'Nama mata pelajaran diperlukan';
  end if;
  if not exists (select 1 from erph.subject where code = p_code) then
    raise exception 'Mata pelajaran tidak dijumpai';
  end if;

  update erph.subject
     set nama = trim(p_nama), curriculum = p_curriculum
   where code = p_code;
end $$;

-- The school's own identity - code, name, district/state, motto, logo.
--
-- `kod_sekolah` travels with the rest of the identity rather than being locked
-- to the build. It used to be excluded on the grounds that it had to match
-- `NEXT_PUBLIC_SCHOOL_CODE`, but that constant turned out to be load-bearing
-- only for `resolveSchool()`, which no longer looks the row up by it: nothing
-- in the database references the code (`school_id` is the foreign key
-- everywhere), so changing it cannot orphan a document, a class or a membership.
--
-- It stays UNIQUE and it is still the natural key the *seed* uses, so it gets
-- the same non-empty check as the name rather than no check at all.
create or replace function erph.admin_set_school(p_school uuid, p_kod_sekolah text,
                                                 p_nama text,
                                                 p_ppd text, p_jpn text,
                                                 p_motto text, p_logo_url text)
returns void language plpgsql security definer set search_path = erph, public as $$
declare
  v_kod   text := nullif(trim(p_kod_sekolah), '');
  v_rows  integer;
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if v_kod is null then
    raise exception 'Kod sekolah diperlukan';
  end if;
  -- KPM codes are alphanumeric (BBA4039); the seed's SK0000 and a hyphen are
  -- allowed. Length is capped by the column's own use as a natural key rather
  -- than left to the form.
  if v_kod !~ '^[A-Za-z0-9][A-Za-z0-9._-]{2,23}$' then
    raise exception 'Kod sekolah 3-24 aksara: huruf, nombor, titik, - atau _ sahaja';
  end if;
  if nullif(trim(p_nama), '') is null then
    raise exception 'Nama sekolah diperlukan';
  end if;
  -- Only a path under our own origin or an explicit URL. A `javascript:` value
  -- stored here would be rendered as an image `src` across the app.
  if p_logo_url is not null and p_logo_url !~ '^(/|https?://)' then
    raise exception 'Logo mesti dalam bentuk URL yang sah';
  end if;

  begin
    update erph.school
       set kod_sekolah = v_kod,
           nama    = trim(p_nama),
           ppd     = nullif(trim(p_ppd), ''),
           jpn     = nullif(trim(p_jpn), ''),
           motto   = nullif(trim(p_motto), ''),
           logo_url = p_logo_url
     where id = p_school;
    -- Captured here rather than read as FOUND afterwards: the row-count lives
    -- inside a block whose whole purpose is to intercept an exception, and
    -- relying on FOUND to survive that boundary is a guess this file should
    -- not have to make.
    get diagnostics v_rows = row_count;
  exception when unique_violation then
    -- Never surfaces as Postgres' "duplicate key value … school_kod_sekolah_key":
    -- the API passes this text straight through to the form.
    raise exception 'Kod sekolah itu sudah digunakan';
  end;

  if v_rows = 0 then
    raise exception 'Sekolah tidak dijumpai';
  end if;
end $$;

-- ── Calendar ─────────────────────────────────────────────────────────────────

-- The administrator's answer to "which week is this date?".
--
-- These are writers only: the week number itself is computed in TypeScript
-- (lib/config.ts) and SQL never derives one from a date - it filters on the
-- `week_no` the client sends. So the job here is purely to keep the table
-- honest, which is more than a plain INSERT policy can do, because a declared
-- week **cascades**: setting 19–23 Oct to week 34 makes 26 Oct 35 and 2 Nov
-- 36. Two rows can therefore contradict each other even when each one is
-- individually valid, and the monotonicity checks below are what refuse the
-- pair that would make numbering run backwards.
--
-- `p_from_week_no` is how an *edit* arrives: the row that currently holds this
-- Monday has to go before the new one lands, or the upsert would leave the old
-- declaration standing under its own week number and two anchors would claim
-- the same date. Deleting first keeps the whole edit in one transaction.
create or replace function erph.admin_set_calendar_week(p_school uuid, p_session text,
                                                        p_week_no smallint,
                                                        p_start_date date,
                                                        p_end_date date,
                                                        p_label text default null,
                                                        p_from_week_no smallint default null)
returns void language plpgsql security definer set search_path = erph, public as $$
declare
  v_prev_week  smallint;
  v_prev_start date;
  v_next_week  smallint;
  v_next_start date;
  v_min_week   smallint;
  v_max_week   smallint;
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_week_no is null or p_week_no not between 1 and 52 then
    raise exception 'Minggu mesti antara 1 dan 52';
  end if;
  if p_session is null or p_session !~ '^[0-9]{4}/[0-9]{4}$' then
    raise exception 'Sesi mesti dalam bentuk TTTT/TTTT';
  end if;
  if p_start_date is null or p_end_date is null then
    raise exception 'Tarikh mula dan akhir diperlukan';
  end if;
  -- A Monday, or the 7-day cascade from this row lands mid-week and every week
  -- after it is off by a day. `isodow`: Monday = 1 … Sunday = 7.
  if extract(isodow from p_start_date) <> 1 then
    raise exception 'Tarikh mula mesti hari Isnin';
  end if;
  -- schoolDays() always renders the five days from that Monday, so a Friday
  -- that is not start + 4 would be a week whose own end date disagrees with
  -- the days it prints.
  if p_end_date <> p_start_date + 4 then
    raise exception 'Tarikh akhir mesti hari Jumaat minggu yang sama';
  end if;

  if p_from_week_no is not null then
    if not exists (select 1 from erph.academic_calendar
                    where school_id = p_school and session = p_session
                      and week_no = p_from_week_no) then
      raise exception 'Tetapan minggu lama tidak dijumpai';
    end if;
    delete from erph.academic_calendar
     where school_id = p_school and session = p_session and week_no = p_from_week_no;
  end if;

  -- The new number must be free: it may update the row already sitting on this
  -- Monday (a relabel, or the number itself), but it may not take a number that
  -- belongs to a different Monday.
  if exists (select 1 from erph.academic_calendar
              where school_id = p_school and session = p_session
                and week_no = p_week_no and start_date <> p_start_date) then
    raise exception 'Minggu % sudah ditetapkan pada tarikh lain', p_week_no;
  end if;
  -- And one date may only ever be one week.
  if exists (select 1 from erph.academic_calendar
              where school_id = p_school and session = p_session
                and start_date = p_start_date and week_no <> p_week_no) then
    raise exception 'Tarikh itu sudah ditetapkan kepada minggu lain';
  end if;

  select week_no, start_date into v_prev_week, v_prev_start
    from erph.academic_calendar
   where school_id = p_school and session = p_session and start_date < p_start_date
   order by start_date desc limit 1;

  -- Both bounds are *stated*, not described. "The previous week plus the
  -- distance between the dates" is a correct account of a constraint and a
  -- useless answer to someone who has to pick a number - the message is the
  -- one thing the person at the form can act on.
  if v_prev_week is not null then
    v_min_week := v_prev_week + ((p_start_date - v_prev_start) / 7);
    if p_week_no < v_min_week then
      raise exception 'Minggu mesti sekurang-kurangnya %', v_min_week;
    end if;
  end if;

  select week_no, start_date into v_next_week, v_next_start
    from erph.academic_calendar
   where school_id = p_school and session = p_session and start_date > p_start_date
   order by start_date asc limit 1;

  if v_next_week is not null then
    v_max_week := v_next_week - ((v_next_start - p_start_date) / 7);
    if p_week_no > v_max_week then
      raise exception 'Minggu mesti tidak melebihi %', v_max_week;
    end if;
  end if;

  insert into erph.academic_calendar (school_id, session, week_no, start_date, end_date, label)
  values (p_school, p_session, p_week_no, p_start_date, p_end_date, nullif(trim(p_label), ''))
  on conflict (school_id, session, week_no)
  do update set start_date = excluded.start_date,
                end_date   = excluded.end_date,
                label      = excluded.label;
end $$;

-- Hand a week back to the automatic assignment. Deleting the row is the whole
-- of it: nothing else in the app holds a copy of the override, so the next load
-- of the calendar is back on the grid with no residue to clean up.
create or replace function erph.admin_clear_calendar_week(p_school uuid, p_session text,
                                                          p_week_no smallint)
returns void language plpgsql security definer set search_path = erph, public as $$
begin
  if not erph.has_role(p_school, array['pentadbir']::erph.member_role[]) then
    raise exception 'Peranan pentadbir diperlukan';
  end if;
  if p_week_no is null or p_week_no not between 1 and 52 then
    raise exception 'Minggu mesti antara 1 dan 52';
  end if;

  delete from erph.academic_calendar
   where school_id = p_school and session = p_session and week_no = p_week_no;
end $$;

-- ── 11 · TRIGGERS ────────────────────────────────────────────────────────────
create trigger tr_school_updated   before update on erph.school
  for each row execute function erph.set_updated_at();
create trigger tr_profile_updated  before update on erph.user
  for each row execute function erph.set_updated_at();
create trigger tr_setting_updated  before update on erph.school_setting
  for each row execute function erph.set_updated_at();
create trigger tr_document_updated before update on erph.rph_document
  for each row execute function erph.set_updated_at();
create trigger tr_template_updated before update on erph.rph_template
  for each row execute function erph.set_updated_at();

-- review state may only move inside RPCs / trusted server code
create trigger tr_document_guard before update on erph.rph_document
  for each row execute function erph.guard_review_fields();

-- append-only enforcement (statutory record)
create trigger tr_revision_appendonly before update or delete on erph.rph_revision
  for each row execute function erph.forbid_mutation();
create trigger tr_review_appendonly   before update or delete on erph.rph_review
  for each row execute function erph.forbid_mutation();
create trigger tr_audit_appendonly    before update or delete on erph.audit_log
  for each row execute function erph.forbid_mutation();

-- ── 12 · ROW LEVEL SECURITY ──────────────────────────────────────────────────
-- PostgREST exposes every table in `erph`; an unpoliced table would be
-- world-readable to anyone holding the publishable key. Pattern: permissive
-- SELECT policies that call SECURITY DEFINER helpers (never inline subqueries
-- on the same table → recursion), writes only via owner policy or RPC.
--
-- Identity in every policy comes from `erph.actor()`, not `auth.uid()` - see
-- §3b. With no Supabase Auth in play, a direct PostgREST call resolves actor
-- to NULL and is denied outright; our own traffic arrives through route
-- handlers that authenticate first.
alter table erph.school              enable row level security;
alter table erph.user             enable row level security;
alter table erph.school_member       enable row level security;
alter table erph.school_setting      enable row level security;
alter table erph.subject             enable row level security;
alter table erph.dskp_standard       enable row level security;
alter table erph.academic_calendar   enable row level security;
alter table erph.class               enable row level security;
alter table erph.teaching_assignment enable row level security;
alter table erph.rph_document        enable row level security;
alter table erph.rph_revision        enable row level security;
alter table erph.rph_review          enable row level security;
alter table erph.rph_feedback        enable row level security;
-- Enabled, and with only a SELECT policy below: writes are service_role-only
-- by virtue of having no policy at all.
alter table erph.rph_signature       enable row level security;
alter table erph.rph_template        enable row level security;
alter table erph.rpt_link            enable row level security;
alter table erph.notification        enable row level security;
alter table erph.sync_op             enable row level security;
alter table erph.export_file         enable row level security;
alter table erph.audit_log           enable row level security;

create policy school_read on erph.school
  for select using (erph.is_member(erph.school.id));

create policy setting_read on erph.school_setting
  for select using (erph.is_member(erph.school_setting.school_id));

-- The Administrator's account belongs to them, not to the staff who work
-- alongside them. Without the second condition a GPK or Guru Besar can read a
-- pentadbir's membership and profile through `shares_school_with` / `is_staff`
-- - which is how "the pentadbir is visible only to a pentadbir" is enforced at
-- the row level rather than only in the tables a developer remembered to hide
-- them from. `admin_list_members` is SECURITY DEFINER, so the pentadbir's own
-- view of the roster is unaffected.
create policy profile_read on erph.user
  for select using (
    id = erph.actor()
    or (erph.shares_school_with(erph.user.id) and erph.user.role <> 'pentadbir')
  );
create policy profile_self_update on erph.user
  for update using (id = erph.actor()) with check (id = erph.actor());

-- Staff may read the roster to monitor it - except the Administrator's own row,
-- for the same reason as `profile_read` below. A Guru Biasa never sees anyone
-- but themselves either way, since `is_staff` is false for them.
create policy member_read on erph.school_member
  for select using (
    user_id = erph.actor()
    or (erph.is_staff(erph.school_member.school_id)
        and erph.school_member.role <> 'pentadbir')
  );

-- reference data: read-only for any signed-in user
create policy subject_read   on erph.subject         for select to authenticated using (true);
create policy dskp_read      on erph.dskp_standard   for select to authenticated using (true);
create policy calendar_read  on erph.academic_calendar for select to authenticated using (true);

create policy class_read on erph.class
  for select using (erph.is_member(erph.class.school_id));

create policy assignment_read on erph.teaching_assignment
  for select using (
    user_id = erph.actor()
    or exists (select 1 from erph.class c where c.id = erph.teaching_assignment.class_id
                 and erph.is_staff(c.school_id))
  );

-- core document: owner may select/insert/update payload only - deliberately NO
-- delete policy (soft delete goes through server code), and status changes are
-- blocked by guard_review_fields even for the owner
create policy rph_owner_select on erph.rph_document
  for select using (owner_id = erph.actor() and deleted_at is null);
create policy rph_owner_insert on erph.rph_document
  for insert with check (
    owner_id = erph.actor()
    and school_id in (select unnest(erph.my_schools()))
    and erph.classes_in_school(class_ids, school_id)
    and erph.teaches_classes(class_ids)
  );
create policy rph_owner_update on erph.rph_document
  for update using (owner_id = erph.actor() and deleted_at is null)
  with check (
    owner_id = erph.actor()
    and school_id in (select unnest(erph.my_schools()))
    and erph.classes_in_school(class_ids, school_id)
  );
-- A GPK reads only the plans of the teachers assigned to them; a Guru Besar
-- reads the whole school, and everyone reads their own.
--
-- This used to be `has_role(school, ['gpk'])` alone - which meant *every plan
-- in the school*. `may_supervise` subsumes the role test entirely: it grants a
-- Guru Besar school-wide, grants a GPK through `supervises`, and grants the
-- owner their own row. Note what falls out for free - the Administrator, who
-- holds no `rph`, gets nothing here either.
create policy rph_reviewer_read on erph.rph_document
  for select using (deleted_at is null and erph.may_supervise(school_id, owner_id));

-- history tables: SELECT only → writes happen inside SECURITY DEFINER RPCs
-- Scope follows the plan it belongs to, so a GPK who is moved off a teacher
-- stops seeing that teacher's revision history too - not just new decisions.
create policy rph_revision_read on erph.rph_revision
  for select using (exists (select 1 from erph.rph_document d
                            where d.id = erph.rph_revision.document_id
                              and erph.may_supervise(d.school_id, d.owner_id)));
create policy rph_review_read on erph.rph_review
  for select using (exists (select 1 from erph.rph_document d
                            where d.id = erph.rph_review.document_id
                              and erph.may_supervise(d.school_id, d.owner_id)));

-- Same audience as the review history: the teacher, their supervisors and the
-- Guru Besar. Writes happen only through erph.comment_rph().
create policy rph_feedback_read on erph.rph_feedback
  for select using (exists (select 1 from erph.rph_document d
                            where d.id = erph.rph_feedback.document_id
                              and erph.may_supervise(d.school_id, d.owner_id)));

-- Signatures are readable by everyone who can read the plan, so a client can
-- verify one itself rather than taking the server's word for it - and by the
-- owner, so a teacher can see who sealed their RPH. There is deliberately no
-- INSERT or UPDATE policy: see erph.rph_signature above.
create policy rph_signature_read on erph.rph_signature
  for select using (exists (select 1 from erph.rph_document d
                            where d.id = erph.rph_signature.document_id
                              and erph.may_supervise(d.school_id, d.owner_id)));

create policy template_read on erph.rph_template
  for select using (
    owner_id = erph.actor()
    or (visibility = 'system' and erph.actor() is not null)
    or (visibility = 'school' and erph.is_member(erph.rph_template.school_id))
  );
create policy template_insert on erph.rph_template
  for insert with check (owner_id = erph.actor() and visibility <> 'system');
create policy template_update on erph.rph_template
  for update using (owner_id = erph.actor()) with check (owner_id = erph.actor());

-- A teacher's RPT links: the owner manages their own, and whoever may
-- supervise the teacher may open them - a GPK their supervised teachers, a
-- Guru Besar the whole school. No separate reviewer policy needed:
-- `may_supervise` already grants the owner their own row too.
create policy rpt_owner_write on erph.rpt_link
  for all using (owner_id = erph.actor()) with check (owner_id = erph.actor());
create policy rpt_reviewer_read on erph.rpt_link
  for select using (erph.may_supervise(school_id, owner_id));

create policy notification_read on erph.notification
  for select using (user_id = erph.actor());
create policy notification_mark_read on erph.notification
  for update using (user_id = erph.actor()) with check (user_id = erph.actor());

create policy sync_op_read on erph.sync_op
  for select using (user_id = erph.actor());

create policy export_read on erph.export_file
  for select using (
    created_by = erph.actor()
    or exists (
      select 1 from erph.rph_document d
       where d.id = erph.export_file.document_id
         -- The same scope as the plan itself: owner, whole school for a Guru
         -- Besar, and only assigned teachers for a GPK.
         and erph.may_supervise(d.school_id, d.owner_id)
    )
  );

create policy audit_admin_read on erph.audit_log
  for select using (erph.has_role(erph.audit_log.school_id, array['guru_besar','gpk']::erph.member_role[]));

-- ── 13 · STORAGE (private buckets, plus one public crest) ────────────────────
insert into storage.buckets (id, name, public) values
  ('rph-exports', 'rph-exports', false),
  ('attachments', 'attachments', false),
  -- Public: the school crest renders on the login screen before any session
  -- exists, and `next/image` fetches it server-side without a cookie.
  ('school-assets', 'school-assets', true)
on conflict (id) do nothing;

-- path convention: rph-exports/<document_id>/<export-id>-<file>.docx
--                  rph-exports/archive/<export-id>/<name>-<format>.zip
--                  attachments/<user_id>/<file>
--                  school-assets/<school_id>/logo.<ext>
--
-- These policies call erph.has_role() → erph.actor(), and erph.actor() only
-- honours a caller-supplied identity for `service_role`. Storage requests do
-- not arrive through PostgREST with our X-Erph-User header, so a direct client
-- read resolves to NULL and is DENIED. The route handlers upload and read with
-- the service key (which bypasses these policies) and stream the file back, so
-- no browser needs direct Storage access.
--
-- Before exposing these buckets to clients: either proxy Storage through a
-- route handler (same pattern as every other DB access), or extend erph.actor()
-- with a Storage-specific identity source. Do not simply relax the policy to
-- `using (true)` - the buckets would then be readable by anyone holding the
-- publishable key.
create policy storage_read on storage.objects
  for select to authenticated using (
       (bucket_id = 'rph-exports'
        and exists (select 1 from erph.rph_document d
                     where d.id::text = (storage.foldername(name))[1]
                       and (d.owner_id = erph.actor()
                            or erph.has_role(d.school_id, array['guru_besar','gpk']::erph.member_role[]))))
    or (bucket_id = 'attachments'
        and (storage.foldername(name))[1] = erph.actor()::text)
  );
create policy storage_upload_attachments on storage.objects
  for insert to authenticated with check (
    bucket_id = 'attachments' and (storage.foldername(name))[1] = erph.actor()::text
  );

-- The school crest. Public on purpose and *only* public: it is rendered on the
-- login screen, before anyone has a session, and `next/image` fetches it
-- server-side without a cookie. Everything else in storage stays behind
-- `storage_read`.
--
-- Dropped first because unlike its neighbours it depends on no `erph.*`
-- function, so `drop schema erph cascade` does not take it with them - a
-- second run over the same database would otherwise collide with itself.
drop policy if exists storage_read_school_logo on storage.objects;
create policy storage_read_school_logo on storage.objects
  for select using (bucket_id = 'school-assets');

-- ── 14 · VIEWS (security_invoker ⇒ RLS still applies through the view) ───────
create view erph.v_teacher_week
with (security_invoker = true) as
select d.school_id, d.owner_id, d.session, d.week_no,
       count(*) filter (where d.status = 'draft')     as drafts,
       -- 'submitted' means "has left the teacher", including the stage with the
       -- Guru Besar; only `approved` counts as done.
       count(*) filter (where d.status in ('submitted','forwarded')) as submitted,
       count(*) filter (where d.status = 'approved')  as approved,
       count(*) filter (where d.status = 'returned')  as returned,
       round(avg(d.completeness), 1)                  as avg_completeness
from erph.rph_document d
where d.deleted_at is null
group by 1,2,3,4;

-- The same figures as `school_week_stats`, grouped over a whole session.
--
-- It used to compute `approved / count(distinct owner_id)` - the definition
-- the percentage was fixed *from*: plans divided by the teacher headcount, so
-- a finished week read as 500% and nothing capped it. It now asks the same
-- function the dashboard asks, so the two cannot drift apart; the counts stay
-- here because they are what a report is actually filed from.
create view erph.v_school_compliance
with (security_invoker = true) as
with docs as (
  select school_id, session, week_no,
         count(*)                                            as total_docs,
         -- keyed on status, not `grade`: a GPK's grade-1 "accepted" sits at
         -- `forwarded` and is not an approval until the Guru Besar signs it.
         count(*) filter (where status = 'approved')         as approved,
         count(*) filter (where status = 'returned')         as rejected,
         count(*) filter (where status in ('submitted','forwarded')) as pending
    from erph.rph_document
   where deleted_at is null
   group by 1,2,3
)
select docs.school_id, docs.session, docs.week_no,
       docs.total_docs, docs.approved, docs.rejected, docs.pending,
       s.teachers, s.expected, s.compliance as compliance_pct
  from docs
  -- SECURITY DEFINER, so the headcount is the school's own and not whatever
  -- the caller's row-level security would let them count.
  cross join lateral erph.school_week_stats(docs.school_id, docs.session, docs.week_no) s;

-- ── 15 · pg_cron JOBS (enable after seeding the calendar) ────────────────────
-- -- Thursday 20:00: nudge teachers with incomplete drafts
-- select cron.schedule('erph-deadline-nag', '0 20 * * 4', $$
--   insert into erph.notification (school_id, user_id, type, title, body, link_view)
--   select distinct sm.school_id, sm.user_id, 'deadline',
--          'RPH belum lengkap',
--          'Mohon lengkapkan sebelum Jumaat 4:00 petang', 'dashboard'
--   from erph.school_member sm
--   join erph.rph_document d on d.owner_id = sm.user_id and d.school_id = sm.school_id
--   where sm.role = 'guru_biasa' and sm.is_active
--     and d.status = 'draft' and d.completeness < 100
--     and d.deleted_at is null
--     and d.session = '2026/2027';
-- $$);
--
-- -- Daily 00:10: retention purge for soft-deleted rows older than 5 years
-- select cron.schedule('erph-retention', '10 0 * * *', $$
--   select set_config('app.purge','1',true);
--   delete from erph.rph_document where deleted_at < now() - interval '5 years';
-- $$);
--
-- NOTE (free tier): pg_cron runs inside Supabase - any cadence is free.
-- The KEEP-AWAKE heartbeat must come from OUTSIDE (Vercel daily cron →
-- GET /api/heartbeat → trivial query), because a paused project stops pg_cron too.

-- ── 16 · EXPOSE THE SCHEMA TO THE DATA API ─────────────────────────────────
-- Required by Supabase's "Using custom schemas" guide. PostgREST connects as
-- `authenticator` and switches to `authenticated`/`anon`; without USAGE on the
-- schema and privileges on its objects, every request 404s even though RLS
-- would have allowed it.
--
-- Order matters: `GRANT ... ON ALL ...` covers what exists now, while
-- `ALTER DEFAULT PRIVILEGES` covers everything created later by this role.
-- Run step 1 of the two-step setup first:
--   Dashboard → Settings → API → Exposed schemas → add `erph`
grant usage on schema erph to anon, authenticated, service_role;
grant all on all tables in schema erph to anon, authenticated, service_role;
grant all on all routines in schema erph to anon, authenticated, service_role;
-- Reminder sending is no longer offered, including through direct RPC calls.
revoke execute on function erph.remind_teachers(uuid, text, smallint, uuid[])
  from public, anon, authenticated, service_role;
grant all on all sequences in schema erph to anon, authenticated, service_role;
alter default privileges for role postgres in schema erph
  grant all on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema erph
  grant all on routines to anon, authenticated, service_role;
alter default privileges for role postgres in schema erph
  grant all on sequences to anon, authenticated, service_role;

-- NOTE: granting broadly is correct here because RLS is the real guard - the
-- same model Supabase itself uses for `public`. Every table in this schema has
-- RLS enabled (see §11), and writes go through SECURITY DEFINER RPCs.
--
-- EXCEPT `erph.user`: it holds password hashes, so it is revoked outright from
-- the API roles. The service role (route handlers, SECURITY DEFINER functions)
-- keeps access; PostgREST clients get "permission denied" before RLS is even
-- consulted. Column-level grants would still leak via PostgREST metadata, so
-- the whole table goes.
revoke all on erph.user from anon, authenticated;

-- The one exception, and it is narrow: a signed-in teacher may correct their
-- own name and address. `profile_self_update` below is the row-level rule for
-- it - and a row-level rule cannot say *which* columns, so the column grant
-- has to say it here.
--
-- This is the defence that survives a mistake elsewhere. With the whole table
-- revoked, nothing can be updated through PostgREST at all; but the revoke is
-- a single statement at the end of a 2,300-line file, and if it were ever
-- lost - a regenerated grant, a hand-edited deployment - the policy alone
-- would permit updating `role`, `is_active` and `password_hash` on one's own
-- row. `role` alone would be enough: the route guards read `erph.user.role`,
-- so a `guru_biasa` who could write it could make themselves a `pentadbir`.
--
-- Two layers, then: the policy says *whose* row, the grant says *which
-- columns*. Neither is enough alone, and each fails closed on its own.
grant update (full_name, email) on erph.user to authenticated;
