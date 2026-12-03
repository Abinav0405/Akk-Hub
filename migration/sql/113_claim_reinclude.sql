-- AKK Hub — Reinclude a JSR in a later claim for the amount the payment cert cut.
--   Example: claim C-1 claims JSR-001 at $100, the payment cert approves $75. In a later claim
--   JSR-001 can be "reincluded" and goes on that claim at $25 (claimed − certified on C-1).
--   If that claim is certified short too, the JSR can be reincluded again for what is still left.
--
--   A JSR can now sit on several claims (claim_jsrs already allowed it; jsrs.claim_id points at
--   the latest one). Reinclusion is only offered once the earlier claim has its payment cert
--   (status paymentcert or later) and that line was certified below what was claimed.
--
--   Changes:
--     claim_jsrs.reincluded_from  the earlier claim a reincluded line came from
--     claim_jsrs.added_at         order of a JSR's claims ("latest" claim)
--     _jsr_claim_line             can this JSR go on this claim, and at what amount
--     _claim_release_jsrs         takes a claim's JSRs off it and relinks them to their prior claim
--     staff_list_claim_jsrs       new p_claim_id arg + reinclude columns (signature changes → drop)
--     staff_save_claim            uses _jsr_claim_line / _claim_release_jsrs
--     staff_delete_claim          same, and refuses while a later claim reincluded one of its JSRs
--     _claim_json                 each line carries reincluded_from / reincluded_from_no
-- Idempotent.

begin;

alter table progress.claim_jsrs
  add column if not exists reincluded_from uuid references progress.progress_claims(id) on delete set null;
alter table progress.claim_jsrs
  add column if not exists added_at timestamptz;

update progress.claim_jsrs cj
   set added_at = c.created_at
  from progress.progress_claims c
 where c.id = cj.claim_id and cj.added_at is null;
update progress.claim_jsrs set added_at = now() where added_at is null;

alter table progress.claim_jsrs alter column added_at set default now();
alter table progress.claim_jsrs alter column added_at set not null;

create index if not exists claim_jsrs_jsr_added_idx on progress.claim_jsrs (jsr_id, added_at desc);
create index if not exists claim_jsrs_reincluded_from_idx on progress.claim_jsrs (reincluded_from) where reincluded_from is not null;

-- ─── Can this JSR go on claim p_for_claim (null = a new claim), and for how much? ────────────
--   No earlier claim  → the usual rule: approved / client-accepted, not on another claim; full amount.
--   Earlier claim     → only when that claim has its payment cert and certified this line below
--                       what it claimed; amount = claimed − certified on that claim.
create or replace function progress._jsr_claim_line(p_jsr_id uuid, p_for_claim uuid)
 returns table(ok boolean, amount numeric, source_claim uuid, source_claim_no text,
               source_status text, prev_claimed numeric, prev_certified numeric)
 language plpgsql
 stable security definer
 set search_path to 'progress', 'extensions'
as $function$
#variable_conflict use_column
declare
  j record;
  src record;
begin
  select jj.id, jj.status, jj.claim_id into j from jsrs jj where jj.id = p_jsr_id;
  if j.id is null then
    return query select false, null::numeric, null::uuid, null::text, null::text, null::numeric, null::numeric;
    return;
  end if;

  select cj.claim_id, c.claim_no, c.status, cj.amount_at_claim, cj.certified_amount
    into src
    from claim_jsrs cj
    join progress_claims c on c.id = cj.claim_id
   where cj.jsr_id = p_jsr_id
     and cj.claim_id is distinct from p_for_claim
   order by cj.added_at desc
   limit 1;

  if src.claim_id is null then
    return query select
      ((j.claim_id is null and j.status in ('approved','passedout','c-approved','c-certified','c-partial','paymentcert'))
        or (p_for_claim is not null and j.claim_id = p_for_claim)),
      _jsr_claim_amount(p_jsr_id),
      null::uuid, null::text, null::text, null::numeric, null::numeric;
    return;
  end if;

  return query select
    (src.status in ('paymentcert','invoiceprepared','invoicesubmitted','paymentpending','paid')
       and src.certified_amount is not null
       and src.certified_amount < src.amount_at_claim
       and (j.claim_id = src.claim_id or (p_for_claim is not null and j.claim_id = p_for_claim))),
    round(src.amount_at_claim - coalesce(src.certified_amount, 0), 2),
    src.claim_id, src.claim_no, src.status, src.amount_at_claim, src.certified_amount;
end;
$function$;

-- ─── Take every JSR off a claim; each goes back to its previous claim, or to its pre-claim status.
create or replace function progress._claim_release_jsrs(p_claim_id uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'progress', 'extensions'
as $function$
declare
  v_ids uuid[];
begin
  select coalesce(array_agg(distinct x.id), '{}'::uuid[]) into v_ids
    from (
      select cj.jsr_id as id from claim_jsrs cj where cj.claim_id = p_claim_id
      union
      select jj.id from jsrs jj where jj.claim_id = p_claim_id
    ) x;

  delete from claim_jsrs where claim_id = p_claim_id;

  update jsrs j set
    claim_id = l.claim_id,
    claimed_month = l.month,
    status = case when l.claim_id is null then coalesce(j.prior_status, 'approved') else 'claimed' end,
    prior_status = case when l.claim_id is null then null else j.prior_status end,
    updated_at = now()
  from (
    select u.id, lc.claim_id, c.month
      from unnest(v_ids) as u(id)
      left join lateral (
        select cj.claim_id from claim_jsrs cj where cj.jsr_id = u.id order by cj.added_at desc limit 1
      ) lc on true
      left join progress_claims c on c.id = lc.claim_id
  ) l
  where j.id = l.id;
end;
$function$;

revoke all on function progress._jsr_claim_line(uuid, uuid) from public, anon, authenticated;
revoke all on function progress._claim_release_jsrs(uuid) from public, anon, authenticated;
grant execute on function progress._jsr_claim_line(uuid, uuid) to service_role;
grant execute on function progress._claim_release_jsrs(uuid) to service_role;

-- ─── JSRs a claim editor can pick ──────────────────────────────────────────────────────────────
drop function if exists progress.staff_list_claim_jsrs(uuid, text);
drop function if exists progress.staff_list_claim_jsrs(uuid, text, uuid);
create function progress.staff_list_claim_jsrs(p_contract_id uuid, p_manager_token text default null::text, p_claim_id uuid default null::uuid)
 returns table(id uuid, jsr_no text, jsr_date date, site_name text, sc_work text, wo_ref text,
               total numeric, status text, claim_no text, claimed_month text, selectable boolean,
               reinclude boolean, reinclude_from_no text, reinclude_from_status text,
               prev_claimed numeric, prev_certified numeric, full_total numeric)
 language plpgsql
 security definer
 set search_path to 'progress', 'extensions'
as $function$
#variable_conflict use_column
begin
  perform _require_jsr_any(p_manager_token, array['create_claim','edit_claim','view_claims']);
  return query
    select j.id, j.jsr_no, j.jsr_date, s.name, j.sc_work, j.wo_ref,
           l.amount, j.status, cl.claim_no, j.claimed_month,
           coalesce(l.ok, false),
           (l.source_claim is not null), l.source_claim_no, l.source_status,
           l.prev_claimed, l.prev_certified, _jsr_claim_amount(j.id)
    from jsrs j
    join sites s on s.id = j.site_id
    left join progress_claims cl on cl.id = j.claim_id
    cross join lateral _jsr_claim_line(j.id, p_claim_id) l
    where j.contract_id = p_contract_id
      and (j.status in ('approved','passedout','c-approved','c-certified','c-partial','paymentcert','claimed') or j.claim_id is not null)
    order by j.created_at desc;
end;
$function$;

revoke all on function progress.staff_list_claim_jsrs(uuid, text, uuid) from public;
grant execute on function progress.staff_list_claim_jsrs(uuid, text, uuid) to public, anon, authenticated, service_role;

-- ─── Save a claim ─────────────────────────────────────────────────────────────────────────────
create or replace function progress.staff_save_claim(p_payload jsonb, p_submit boolean default false, p_claim_id uuid default null::uuid, p_manager_token text default null::text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'progress', 'extensions'
as $function$
declare
  a record;
  v_id uuid := p_claim_id;
  v_ct contracts%rowtype;
  v_jsrs uuid[];
  v_jid uuid;
  v_total numeric := 0;
  v_amt numeric;
  v_line record;
  v_status text;
  v_month text;
  v_is_new boolean := false;
begin
  select * into a from _jsr_staff_actor(p_manager_token);
  if v_id is null then
    perform _require_jsr_perm(p_manager_token, 'create_claim');
  else
    perform _require_jsr_perm(p_manager_token, 'edit_claim');
  end if;
  if p_submit then
    perform _require_jsr_perm(p_manager_token, 'submit_claim');
  end if;
  v_jsrs := _uuid_array_from_jsonb(p_payload->'jsr_ids');
  if v_jsrs is null or coalesce(cardinality(v_jsrs),0) = 0 then
    raise exception 'Select at least one JSR for this claim';
  end if;
  select coalesce(array_agg(distinct x), '{}'::uuid[]) into v_jsrs from unnest(v_jsrs) x;
  if p_payload->>'contract_id' is null then raise exception 'Select a contract'; end if;
  select * into v_ct from contracts where id = (p_payload->>'contract_id')::uuid and is_active;
  if v_ct.id is null then raise exception 'Contract not found'; end if;
  v_month := coalesce(p_payload->>'month', to_char(current_date, 'YYYY-MM'));
  if v_month !~ '^\d{4}-\d{2}$' then raise exception 'Claim month is required'; end if;

  -- Check every JSR before anything changes (an edited claim checks against itself).
  foreach v_jid in array v_jsrs loop
    select * into v_line from _jsr_claim_line(v_jid, v_id);
    if not exists (select 1 from jsrs j where j.id = v_jid and j.contract_id = v_ct.id)
       or not coalesce(v_line.ok, false) then
      raise exception 'One or more JSRs cannot be included (wrong contract, already claimed, or not approved)';
    end if;
  end loop;

  if v_id is null then
    v_is_new := true;
    v_status := case when p_submit then 'submitted' else 'draft' end;
    insert into progress_claims (
      claim_no, company_id, contract_id, month, claim_date, pc_no, price, prev_cert,
      include_jsr_details, include_photos, status, created_by, created_by_role, created_by_name
    ) values (
      _next_claim_no(v_month),
      coalesce((p_payload->>'company_id')::uuid, v_ct.company_id),
      v_ct.id, v_month,
      coalesce((p_payload->>'claim_date')::date, current_date),
      coalesce((p_payload->>'pc_no')::int, v_ct.pc_no),
      coalesce((p_payload->>'price')::numeric, v_ct.price),
      coalesce((p_payload->>'prev_cert')::numeric, v_ct.prev_cert),
      coalesce((p_payload->>'include_jsr_details')::boolean, true),
      coalesce((p_payload->>'include_photos')::boolean, false),
      v_status, a.actor_id, a.actor_role, a.actor_name
    ) returning id into v_id;
  else
    select status into v_status from progress_claims where id = v_id;
    if v_status is null then raise exception 'Claim not found'; end if;
    if v_status not in ('draft','rejected') then
      raise exception 'Only draft or rejected claims can be edited';
    end if;
    perform _claim_release_jsrs(v_id);
    v_status := case when p_submit then 'submitted' else v_status end;
    update progress_claims set
      company_id = coalesce((p_payload->>'company_id')::uuid, company_id),
      contract_id = v_ct.id, month = v_month,
      claim_date = coalesce((p_payload->>'claim_date')::date, claim_date),
      pc_no = coalesce((p_payload->>'pc_no')::int, pc_no),
      price = coalesce((p_payload->>'price')::numeric, price),
      prev_cert = coalesce((p_payload->>'prev_cert')::numeric, prev_cert),
      include_jsr_details = coalesce((p_payload->>'include_jsr_details')::boolean, include_jsr_details),
      include_photos = coalesce((p_payload->>'include_photos')::boolean, include_photos),
      status = v_status, updated_at = now()
    where id = v_id;
  end if;

  foreach v_jid in array v_jsrs loop
    select * into v_line from _jsr_claim_line(v_jid, v_id);
    if not coalesce(v_line.ok, false) then
      raise exception 'One or more JSRs cannot be included (wrong contract, already claimed, or not approved)';
    end if;
    v_amt := coalesce(v_line.amount, 0);
    v_total := v_total + v_amt;
    insert into claim_jsrs (claim_id, jsr_id, amount_at_claim, reincluded_from)
    values (v_id, v_jid, v_amt, v_line.source_claim);
    update jsrs set
      -- A reincluded JSR keeps the status it had before its first claim.
      prior_status = case when v_line.source_claim is null then status else prior_status end,
      status = 'claimed',
      claim_id = v_id,
      claimed_month = v_month,
      updated_at = now()
    where id = v_jid;
  end loop;

  update progress_claims set this_month_total = v_total, updated_at = now() where id = v_id;

  if v_is_new then
    perform _log_workflow('claim', v_id, 'Claim created',
      (select claim_no from progress_claims where id = v_id) || ' · ' || v_month || ' · $ ' || v_total::text || ' · ' || v_ct.code,
      a.actor_id, a.actor_role, a.actor_name);
  end if;
  if p_submit then
    perform _log_workflow('claim', v_id, 'Submitted (internal)', '', a.actor_id, a.actor_role, a.actor_name);
  end if;
  return v_id;
end;
$function$;

-- ─── Delete a claim ───────────────────────────────────────────────────────────────────────────
create or replace function progress.staff_delete_claim(p_claim_id uuid, p_manager_token text default null::text)
 returns void
 language plpgsql
 security definer
 set search_path to 'progress', 'extensions'
as $function$
declare
  a record;
  v_status text;
  v_claim_no text;
  v_later text;
  v_paths text[] := '{}';
begin
  perform _require_jsr_perm(p_manager_token, 'delete_claim');
  select * into a from _jsr_staff_actor(p_manager_token);

  select status, claim_no into v_status, v_claim_no from progress_claims where id = p_claim_id;
  if v_status is null then raise exception 'Claim not found'; end if;
  if a.actor_role <> 'admin'
     and v_status in ('invoiceprepared','invoicesubmitted','paymentpending','paid') then
    raise exception 'This claim cannot be deleted after invoicing or payment has started';
  end if;

  select string_agg(distinct c.claim_no, ', ') into v_later
    from claim_jsrs cj join progress_claims c on c.id = cj.claim_id
   where cj.reincluded_from = p_claim_id;
  if v_later is not null then
    raise exception 'A JSR on this claim was reincluded in claim %. Delete that claim first.', v_later;
  end if;

  -- Release the JSRs on this claim back to where they were before it.
  perform _claim_release_jsrs(p_claim_id);

  select coalesce(array_agg(x.storage_path) filter (where x.storage_path is not null), '{}'::text[])
    into v_paths
  from client_attachments x
  where x.entity_type = 'claim' and x.entity_id = p_claim_id;

  delete from invoices where entity_type = 'claim' and entity_id = p_claim_id;
  delete from workflow_events where entity_type = 'claim' and entity_id = p_claim_id;
  delete from client_attachments where entity_type = 'claim' and entity_id = p_claim_id;
  delete from progress_claims where id = p_claim_id;

  if exists (select 1 from storage.buckets where id = 'jsr-attachments')
     and cardinality(v_paths) > 0 then
    begin
      delete from storage.objects
       where bucket_id = 'jsr-attachments'
         and name like 'attachments/%'
         and name = any (v_paths);
    exception when others then
      raise warning 'staff_delete_claim storage cleanup: %', sqlerrm;
    end;
  end if;
end;
$function$;

-- ─── Claim JSON: each line says which claim it was reincluded from ──────────────────────────
create or replace function progress._claim_json(p_id uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'progress', 'extensions'
as $function$
declare
  cl progress_claims%rowtype;
  v jsonb;
begin
  select * into cl from progress_claims where id = p_id;
  if cl.id is null then return null; end if;

  select jsonb_build_object(
    'id', cl.id,
    'claim_no', cl.claim_no,
    'company_id', cl.company_id,
    'contract_id', cl.contract_id,
    'month', cl.month,
    'claim_date', cl.claim_date,
    'pc_no', cl.pc_no,
    'price', cl.price,
    'prev_cert', cl.prev_cert,
    'this_month_total', cl.this_month_total,
    'updated_at', cl.updated_at,
    'include_jsr_details', cl.include_jsr_details,
    'include_photos', cl.include_photos,
    'status', cl.status,
    'created_by_name', cl.created_by_name,
    'created_at', cl.created_at,
    'reviewed_by_name', cl.reviewed_by_name,
    'reviewed_at', cl.reviewed_at,
    'passed_by_name', cl.passed_by_name,
    'passed_at', cl.passed_at,
    'client_response', cl.client_response,
    'client_submitted_amount', cl.client_submitted_amount,
    'client_certified_amount', cl.client_certified_amount,
    'client_reason', cl.client_reason,
    'client_comments', cl.client_comments,
    'client_responded_by_name', cl.client_responded_by_name,
    'client_responded_at', cl.client_responded_at,
    'client_response_submitted', cl.client_response_submitted,
    'client_ack_at', cl.client_ack_at,
    'company', (select jsonb_build_object(
      'id', co.id, 'name', co.name, 'addr', co.addr, 'reg', co.reg,
      'email', co.email, 'web', co.web, 'phone', co.phone, 'sub_by', co.sub_by,
      'logo_path', coalesce(nullif(trim(co.logo_path), ''), _settings_logo())
    ) from companies co where co.id = cl.company_id),
    'contract', (select jsonb_build_object(
      'id', ct.id, 'code', ct.code, 'schedule', ct.schedule, 'description', ct.description,
      'contract_title', ct.contract_title, 'sc_works', ct.sc_works, 'sc_work', ct.sc_work,
      'loa', ct.loa, 'jsr_prefix', ct.jsr_prefix, 'pc_no', ct.pc_no, 'price', ct.price,
      'prev_cert', ct.prev_cert, 'rate', ct.rate, 'client_name', ct.client_name,
      'client_attn', ct.client_attn, 'company_id', ct.company_id
    ) from contracts ct where ct.id = cl.contract_id),
    'jsrs', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', j.id, 'jsr_no' , j.jsr_no, 'wo_ref', j.wo_ref, 'sc_work', j.sc_work,
        'jsr_date', j.jsr_date, 'total', cj.amount_at_claim, 'certified_amount', cj.certified_amount,
        'reincluded_from', cj.reincluded_from,
        'reincluded_from_no', (select pc.claim_no from progress_claims pc where pc.id = cj.reincluded_from),
        'status', j.status,
        'site_name', s.name, 'location', j.location, 'item_count',
        (select count(*) from jsr_items it where it.jsr_id = j.id),
        'package_ids', coalesce((select jsonb_agg(jp.package_id) from jsr_packages jp where jp.jsr_id = j.id), '[]'::jsonb),
        'items', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', it.id, 'sort_no', it.sort_no, 'code', it.code, 'description', it.description,
            'unit', it.unit, 'qty', it.qty, 'rate', it.rate, 'amount', it.amount,
            'certified_qty', it.certified_qty, 'certified_rate', it.certified_rate, 'certified_amount', it.certified_amount,
            'remarks', it.remarks, 'is_custom', it.is_custom, 'package_ids', to_jsonb(it.package_ids)
          ) order by it.sort_no)
          from jsr_items it where it.jsr_id = j.id
        ), '[]'::jsonb)
      ) order by j.jsr_date, j.jsr_no)
      from claim_jsrs cj
      join jsrs j on j.id = cj.jsr_id
      join sites s on s.id = j.site_id
      where cj.claim_id = cl.id
    ), '[]'::jsonb),
    'history', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id, 'at', e.at, 'action', e.action, 'details', e.details,
        'actor_name', e.actor_name, 'actor_role', e.actor_role
      ) order by e.at desc)
      from workflow_events e where e.entity_type = 'claim' and e.entity_id = cl.id
    ), '[]'::jsonb),
    'attachments', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', a.id, 'file_name', a.file_name, 'storage_path', a.storage_path,
        'uploaded_at', a.uploaded_at, 'uploaded_by_name', a.uploaded_by_name
      ) order by a.uploaded_at)
      from client_attachments a where a.entity_type = 'claim' and a.entity_id = cl.id
    ), '[]'::jsonb),
    'invoice', (
      select jsonb_build_object(
        'id', inv.id, 'invoice_no', inv.invoice_no, 'invoice_date', inv.invoice_date,
        'amount', inv.amount, 'reference', inv.reference, 'notes', inv.notes,
        'prepared_by_name', inv.prepared_by_name, 'prepared_at', inv.prepared_at,
        'submitted_at', inv.submitted_at
      ) from invoices inv where inv.entity_type = 'claim' and inv.entity_id = cl.id
    )
  ) into v;
  return v;
end;
$function$;

notify pgrst, 'reload schema';

commit;
