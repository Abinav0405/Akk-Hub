-- AKK Hub — managers and admins can create site progress (photo) packages themselves.
--   · staff_create_package: same checks as worker_create_package, but for a manager session or an admin
--   · the package has no employee (worker_id null) and is already "with staff" (submitted_to_staff = true),
--     so it shows on the Site packages board straight away as Pending; photos are added from the package
--     dialog through staff_add_package_images, as before
--   · logged in package_edit_log as 'create'
-- Idempotent.

create or replace function progress.staff_create_package(
    p_site_id uuid,
    p_lcb_id text,
    p_package_date date,
    p_description text default null,
    p_manager_token text default null
)
returns uuid
language plpgsql
security definer
set search_path to 'progress', 'extensions'
as $$
declare
    v_actor record;
    v_package_id uuid;
    v_label text;
    v_lcb text := trim(coalesce(p_lcb_id, ''));
begin
    select * into v_actor from _current_staff_actor(p_manager_token);

    if p_site_id is null or not exists (select 1 from sites s where s.id = p_site_id and s.is_active = true) then
        raise exception 'Site not found';
    end if;
    select s.section_label into v_label from sites s where s.id = p_site_id;

    if length(v_lcb) = 0 then
        raise exception '% is required', coalesce(nullif(trim(v_label), ''), 'Section');
    end if;
    if p_package_date is null then
        raise exception 'Date is required';
    end if;

    insert into packages (worker_id, site_id, lcb_id, section_label, package_date, description,
                          submitted_to_staff, submitted_to_staff_at)
    values (
        null,
        p_site_id,
        v_lcb,
        coalesce(nullif(trim(v_label), ''), 'LCB'),
        p_package_date,
        nullif(trim(coalesce(p_description, '')), ''),
        true,
        now()
    )
    returning id into v_package_id;

    insert into package_edit_log (package_id, edited_by, edited_by_role, edit_type, detail)
    values (v_package_id, v_actor.actor_id, v_actor.actor_kind, 'create',
            jsonb_build_object('site_id', p_site_id, 'lcb_id', v_lcb, 'package_date', p_package_date));

    return v_package_id;
end;
$$;

revoke all on function progress.staff_create_package(uuid, text, date, text, text) from public;
grant execute on function progress.staff_create_package(uuid, text, date, text, text) to anon, authenticated;
