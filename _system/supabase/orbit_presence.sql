-- ============================================================
-- ORBIT - Presence / usage tracking (Orbit Usage admin feature)
-- Run in Supabase SQL Editor AFTER orbit_auth_setup.sql.
-- Idempotent - safe to re-run.
--
-- Adds last_seen_at to orbit_sessions; signed-in clients ping
-- orbit_heartbeat() every ~60s. orbit_active_users() is an
-- admin-only RPC that returns the latest session per user so
-- the UI can show who is currently using the tool.
-- ============================================================

alter table orbit_sessions
  add column if not exists last_seen_at timestamptz not null default now();

create index if not exists ix_orbit_sessions_seen on orbit_sessions (last_seen_at);

-- Heartbeat: bump last_seen_at for a valid, unexpired session.
-- Called by the client every ~60s while signed in.
create or replace function orbit_heartbeat(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  update orbit_sessions
     set last_seen_at = now()
   where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  return json_build_object('ok', true);
end $$;

-- Admin-only: who is signed in, newest session per user.
-- Returns: { ok:true, users:[{id,name,role,last_seen,signed_in}] }
-- 'last_seen' within ~5 min = currently using the tool.
create or replace function orbit_active_users(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare me orbit_sessions%rowtype;
begin
  select * into me from orbit_sessions where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  if me.role <> 'admin' then
    return json_build_object('ok', false, 'code', 'forbidden',
                             'error', 'Orbit Usage is available to admins only.');
  end if;
  return (
    select json_build_object('ok', true, 'users', coalesce(json_agg(row_to_json(t)), '[]'::json))
    from (
      select distinct on (s.domain_id)
             d.domain_id as id, d.name, d.role,
             s.last_seen_at as last_seen, s.created_at as signed_in
        from orbit_sessions s
        join orbit_directory d on d.domain_id = s.domain_id
       where s.expires_at > now()
       order by s.domain_id, s.last_seen_at desc
    ) t
  );
end $$;

grant execute on function orbit_heartbeat(text)     to anon, authenticated;
grant execute on function orbit_active_users(text)  to anon, authenticated;
