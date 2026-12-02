-- AKK Hub — clearer message when packages can't be sent to clients.
--   Sending skips packages without Completion photos (or both Before and After); the old message only
--   said "approved and not already sent", so admins and managers couldn't tell why a send was refused.
--   Same behaviour as 104_manager_send_packages.sql — only the error text changes.
-- Idempotent. Depends on 104_manager_send_packages.sql.

create or replace function progress._pkg_send_core(p_actor uuid, p_role text, p_package_ids uuid[], p_exporter_ids uuid[])
returns integer
language plpgsql
security definer
set search_path to 'progress', 'extensions'
as $$
declare
    v_ids uuid[];
    v_rec record;
    v_label jsonb;
begin
    if p_package_ids is null or coalesce(cardinality(p_package_ids), 0) = 0 then
        raise exception 'Select at least one package';
    end if;
    select * into v_rec from _export_recipients(p_exporter_ids);

    select coalesce(array_agg(s.id), '{}') into v_ids from (
        select p.id from packages p
         where p.id = any (p_package_ids)
           and p.approval_status = 'approved'
           and p.sent_to_export = false
           and (p.has_completion or (p.has_before and p.has_after))
         for update
    ) s;
    if cardinality(v_ids) = 0 then
        raise exception 'No packages could be sent. A package can be sent once it is approved, not already sent, and has Completion photos (or both Before and After photos).';
    end if;

    delete from package_exporters where package_id = any (v_ids);
    update packages
       set sent_to_export = true,
           sent_to_export_at = now(),
           sent_to_export_by = p_actor,
           export_everyone = (cardinality(v_rec.v_ids) = 0),
           updated_at = now()
     where id = any (v_ids);
    if cardinality(v_rec.v_ids) > 0 then
        insert into package_exporters (package_id, exporter_id, assigned_by)
        select pid, eid, p_actor from unnest(v_ids) pid cross join unnest(v_rec.v_ids) eid;
    end if;

    v_label := case when cardinality(v_rec.v_ids) = 0 then to_jsonb('everyone'::text) else to_jsonb(v_rec.v_names) end;
    insert into package_edit_log (package_id, edited_by, edited_by_role, edit_type, detail)
    select pid, p_actor, p_role, 'send_to_export', jsonb_build_object('recipients', v_label) from unnest(v_ids) pid;

    return cardinality(v_ids);
end;
$$;
revoke all on function progress._pkg_send_core(uuid, text, uuid[], uuid[]) from public, anon, authenticated;
