-- ============================================================
-- ORBIT - Anonymous usage counts (Orbit Usage admin feature, layer 3)
-- Run in Supabase SQL Editor AFTER orbit_usage_history.sql.
-- Idempotent - safe to re-run.
--
-- Associates use the dashboard without signing in, so they can't
-- be identified. Each browser gets a random client_id (no PII)
-- and pings orbit_anon_ping on the same 60s heartbeat. Counts are
-- surfaced to admins via the rewritten orbit_active_users /
-- orbit_usage_history RPCs (new 'anon_*' fields). Rows older than
-- 90 days are swept on each ping.
-- ============================================================

create table if not exists orbit_anon_usage (
  client_id    text primary key,
  first_seen_at timestamptz not null default now(),
  last_seen_at  timestamptz not null default now()
);
create index if not exists ix_orbit_anon_seen on orbit_anon_usage (last_seen_at);

-- Deny-all RLS; access only via the security-definer RPCs below.
alter table orbit_anon_usage enable row level security;

-- Anonymous heartbeat: upsert the client row, sweep >90-day rows.
create or replace function orbit_anon_ping(p_client_id text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_client_id is null or length(p_client_id) < 8 or length(p_client_id) > 64 then
    return json_build_object('ok', false, 'error', 'Bad client id.');
  end if;
  insert into orbit_anon_usage (client_id) values (p_client_id)
  on conflict (client_id) do update set last_seen_at = now();
  delete from orbit_anon_usage where last_seen_at < now() - interval '90 days';
  return json_build_object('ok', true);
end $$;

-- orbit_active_users rewritten: same contract plus anonymous counts.
-- anon_active = signed-out browsers seen in the last 5 min;
-- anon_24h    = signed-out browsers seen in the last 24 hours.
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
    select json_build_object(
      'ok', true,
      'users', coalesce(json_agg(row_to_json(t)), '[]'::json),
      'anon_active', (select count(*) from orbit_anon_usage
                      where last_seen_at >= now() - interval '5 minutes'),
      'anon_24h',    (select count(*) from orbit_anon_usage
                      where last_seen_at >= now() - interval '24 hours'))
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

-- orbit_usage_history rewritten: same contract plus anon_count, the
-- number of signed-out browsers active within the range.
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
    select json_build_object(
      'ok', true,
      'users', coalesce(json_agg(row_to_json(t)), '[]'::json),
      'anon_count', (select count(*) from orbit_anon_usage
                     where first_seen_at < p_to and last_seen_at >= p_from))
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

grant execute on function orbit_anon_ping(text) to anon, authenticated;
grant execute on function orbit_active_users(text) to anon, authenticated;
grant execute on function orbit_usage_history(text, timestamptz, timestamptz) to anon, authenticated;
