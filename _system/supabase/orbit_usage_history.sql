-- ============================================================
-- ORBIT - Usage history (Orbit Usage admin feature, layer 2)
-- Run in Supabase SQL Editor AFTER orbit_presence.sql.
-- Idempotent - safe to re-run.
--
-- Adds orbit_usage_log: one row per login (keyed by session
-- token), with last_seen_at bumped by each heartbeat. Rows older
-- than 90 days are swept on each login. orbit_usage_history is
-- an admin-only RPC returning who was active within a time range.
-- ============================================================

create table if not exists orbit_usage_log (
  token        text primary key,
  domain_id    text not null references orbit_directory(domain_id),
  signed_in_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);
create index if not exists ix_orbit_usage_seen on orbit_usage_log (last_seen_at);

-- Deny-all RLS on the log table; access is only via the security-definer
-- RPCs below (matches orbit_auth_setup.sql model).
alter table orbit_usage_log enable row level security;

-- orbit_login rewritten: same contract as orbit_auth_setup.sql,
-- plus a usage_log row for the new session and the 90-day sweep.
create or replace function orbit_login(p_domain text, p_passcode text default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  d   orbit_directory%rowtype;
  tok text;
begin
  select * into d from orbit_directory where upper(domain_id) = upper(trim(p_domain));
  if not found then
    return json_build_object('ok', false, 'code', 'unknown_user',
                             'error', 'Domain ID not found in the ORBIT Leadership roster.');
  end if;
  if d.password_hash is null then
    return json_build_object('ok', false, 'code', 'setup', 'needSetup', true,
      'error', 'First-time sign-in: set your personal password.');
  end if;
  if p_passcode is null or crypt(p_passcode, d.password_hash) <> d.password_hash then
    return json_build_object('ok', false, 'code', 'need_passcode',
      'error', 'Incorrect or missing password.', 'needPasscode', true);
  end if;
  delete from orbit_sessions where expires_at < now();
  delete from orbit_usage_log where last_seen_at < now() - interval '90 days';
  insert into orbit_sessions (domain_id, role) values (d.domain_id, d.role)
    returning token into tok;
  insert into orbit_usage_log (token, domain_id) values (tok, d.domain_id);
  return json_build_object(
    'ok', true, 'token', tok,
    'profile', json_build_object(
      'id', d.domain_id, 'name', d.name, 'role', d.role,
      'email', d.email, 'manager', d.manager));
end $$;

-- orbit_setup_password rewritten: same contract, plus usage_log row.
create or replace function orbit_setup_password(p_domain text, p_bootstrap text,
        p_new_password text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  d orbit_directory%rowtype; shared text; tok text;
begin
  select * into d from orbit_directory where upper(domain_id) = upper(trim(p_domain));
  if not found then
    return json_build_object('ok', false, 'error', 'Unknown Domain ID.'); end if;
  if d.password_hash is not null then
    return json_build_object('ok', false, 'error', 'Password already set - sign in normally.'); end if;
  select value into shared from orbit_settings where key = 'leadership_passcode';
  if shared is null then
    return json_build_object('ok', false, 'error',
      'Onboarding passcode not configured yet - ask your admin.'); end if;
  if p_bootstrap is null or crypt(p_bootstrap, shared) <> shared then
    return json_build_object('ok', false, 'error', 'Incorrect team passcode.'); end if;
  if p_new_password is null or length(p_new_password) < 8 then
    return json_build_object('ok', false, 'error', 'Password must be at least 8 characters.'); end if;
  update orbit_directory set password_hash = crypt(p_new_password, gen_salt('bf'))
    where domain_id = d.domain_id;
  delete from orbit_sessions where expires_at < now();
  insert into orbit_sessions (domain_id, role) values (d.domain_id, d.role)
    returning token into tok;
  insert into orbit_usage_log (token, domain_id) values (tok, d.domain_id);
  return json_build_object(
    'ok', true, 'token', tok,
    'profile', json_build_object(
      'id', d.domain_id, 'name', d.name, 'role', d.role,
      'email', d.email, 'manager', d.manager));
end $$;

-- orbit_heartbeat rewritten: bumps last_seen_at on both the session
-- and its usage_log row.
create or replace function orbit_heartbeat(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  update orbit_sessions
     set last_seen_at = now()
   where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  update orbit_usage_log set last_seen_at = now() where token = p_token;
  return json_build_object('ok', true);
end $$;

-- Admin-only: usage history for a time range (client sends local
-- day bounds as ISO timestamps). Returns one row per login.
create or replace function orbit_usage_history(p_token text, p_from timestamptz,
        p_to timestamptz)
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
  if p_from is null or p_to is null or p_from >= p_to then
    return json_build_object('ok', false, 'error', 'Invalid time range.');
  end if;
  return (
    select json_build_object('ok', true, 'users', coalesce(json_agg(row_to_json(t)), '[]'::json))
    from (
      select d.domain_id as id, d.name, d.role,
             l.signed_in_at as signed_in, l.last_seen_at as last_seen
        from orbit_usage_log l
        join orbit_directory d on d.domain_id = l.domain_id
       where l.signed_in_at < p_to and l.last_seen_at >= p_from
       order by l.last_seen_at desc
    ) t
  );
end $$;

grant execute on function orbit_login(text, text)                to anon, authenticated;
grant execute on function orbit_setup_password(text, text, text) to anon, authenticated;
grant execute on function orbit_heartbeat(text)                  to anon, authenticated;
grant execute on function orbit_usage_history(text, timestamptz, timestamptz) to anon, authenticated;
