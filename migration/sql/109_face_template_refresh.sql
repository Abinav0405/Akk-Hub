-- AKK Hub — Face ID: keep each worker's saved face up to date. Idempotent. Adds only new
-- functions; the existing login checks (complete_worker_login_after_face, face_device_login) are
-- unchanged and still reject at a distance of 0.50.
--
-- Why: older saved faces were made from a single camera frame (often on the office webcam), so a
-- genuine face on the worker's own phone could sit near the limit and fail several times. Right
-- after a confident face login the app sends the averaged live face, and the saved face moves 20%
-- towards it — so it adapts to the worker's phone and lighting over a few logins.
--
-- Guard rails: a full worker session made in the last 5 minutes, once per session, and only when
-- the live face is already a close match (< 0.45). A password alone could already re-enrol the
-- face (enroll_worker_face), so this grants nothing new.

create or replace function attendance._face_blend(a jsonb, b jsonb, w double precision)
returns jsonb
language sql
immutable
as $$
    select jsonb_agg(round((((a ->> i)::float8) * (1 - w) + ((b ->> i)::float8) * w)::numeric, 6) order by i)
      from generate_series(0, 127) as i
$$;

create or replace function attendance.refresh_face_template(p_session_token uuid, p_live_embedding jsonb)
returns boolean
language plpgsql
security definer
set search_path to 'attendance'
as $$
declare
    s record;
    v_table text;
    v_stored jsonb;
begin
    if p_session_token is null or p_live_embedding is null
       or jsonb_typeof(p_live_embedding) <> 'array' or jsonb_array_length(p_live_embedding) <> 128 then
        return false;
    end if;

    select rs.session_token, rs.subject_id, rs.session_data
      into s
      from attendance.role_sessions rs
     where rs.session_token = p_session_token
       and rs.role = 'worker'
       and coalesce(rs.session_kind, 'full') = 'full'
       and rs.expires_at > now()
       and rs.created_at > now() - interval '5 minutes'
       and coalesce((rs.session_data ->> 'faceRefreshed')::boolean, false) = false
       for update;
    if not found then
        return false;
    end if;

    -- Once per session, whatever the outcome.
    update attendance.role_sessions
       set session_data = session_data || '{"faceRefreshed": true}'::jsonb
     where session_token = p_session_token;

    v_table := case
        when s.session_data ->> 'workerType' = 'local' or s.session_data ->> 'tableName' = 'local_worker_details'
            then 'local_worker_details'
        else 'worker_details'
    end;

    execute format(
        'select face_embedding from %I where employee_id = $1 and coalesce(face_id_set, false) and coalesce(in_company, true)',
        v_table
    ) into v_stored using s.subject_id;

    if v_stored is null or attendance.face_embedding_distance(v_stored, p_live_embedding) >= 0.45 then
        return false;
    end if;

    execute format(
        'update %I set face_embedding = attendance._face_blend(face_embedding, $2, 0.2) where employee_id = $1',
        v_table
    ) using s.subject_id, p_live_embedding;
    return true;
end;
$$;

revoke all on function attendance._face_blend(jsonb, jsonb, double precision) from public, anon, authenticated;
revoke all on function attendance.refresh_face_template(uuid, jsonb) from public;
grant execute on function attendance.refresh_face_template(uuid, jsonb) to anon, authenticated;
