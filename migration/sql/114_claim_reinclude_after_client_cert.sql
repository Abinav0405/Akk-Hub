-- AKK Hub — Reinclude opens as soon as the client has certified the earlier claim.
--   113 waited for "Payment cert received" (paymentcert or later), so claims the client had
--   certified (c-certified / c-partial / c-approved) kept their short lines locked.
--   A line certified at $0 is reincluded for its full claimed amount (claimed − 0).
-- Idempotent. Depends on 113_claim_reinclude.sql.

begin;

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
    (src.status in ('c-approved','c-certified','c-partial','paymentcert','invoiceprepared','invoicesubmitted','paymentpending','paid')
       and src.certified_amount is not null
       and src.certified_amount < src.amount_at_claim
       and (j.claim_id = src.claim_id or (p_for_claim is not null and j.claim_id = p_for_claim))),
    round(src.amount_at_claim - coalesce(src.certified_amount, 0), 2),
    src.claim_id, src.claim_no, src.status, src.amount_at_claim, src.certified_amount;
end;
$function$;

revoke all on function progress._jsr_claim_line(uuid, uuid) from public, anon, authenticated;
grant execute on function progress._jsr_claim_line(uuid, uuid) to service_role;

commit;
