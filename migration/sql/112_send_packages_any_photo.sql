-- AKK Hub — a package can go to clients with ANY photo (Before, During, After or Completion).
--   The old rule needed Completion, or both Before and After. It sits in several functions
--   (send, client list, client change check, admin export list), so this rewrites it in every live
--   definition in schema progress, and updates the send error message to match.
-- Idempotent. Depends on 104_manager_send_packages.sql.

do $do$
declare
    r record;
    v_old text;
    v_new text;
begin
    for r in
        select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'progress' and p.prokind = 'f'
    loop
        v_old := pg_get_functiondef(r.oid);
        v_new := regexp_replace(v_old,
            'p\.has_completion\s+or\s+\(\s*p\.has_before\s+and\s+p\.has_after\s*\)',
            '(p.has_completion or p.has_before or p.has_during or p.has_after)', 'gi');
        v_new := regexp_replace(v_new,
            'No eligible packages to send\.[^'']*',
            'No packages could be sent. A package can be sent once it is approved, not already sent, and has at least one photo.', 'g');
        if v_new <> v_old then
            execute v_new;
        end if;
    end loop;
end;
$do$;
