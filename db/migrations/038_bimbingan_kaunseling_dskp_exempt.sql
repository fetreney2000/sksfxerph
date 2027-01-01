-- ============================================================================
-- eRPH - MIGRATION 038 - Bimbingan Dan Kaunseling has no DSKP section
-- ============================================================================
-- Run AFTER 037. Safe to run more than once.
--
-- A Bimbingan Dan Kaunseling plan (subject code BKAUNSELING, or a subject
-- named exactly that) has no DSKP standards, so its two DSKP completeness
-- checkpoints are satisfied without filling those fields. The editor disables
-- Bahagian 2 for the subject; the submission and approval gates below use the
-- same rule so the server agrees with the teacher's screen. Old functions are
-- dropped first because adding a parameter creates an overload rather than
-- replacing it.

drop function if exists erph.rph_completeness(jsonb);
drop function if exists erph.review_checklist(jsonb, text, smallint);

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

