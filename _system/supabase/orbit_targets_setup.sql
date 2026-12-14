-- ============================================================
-- ORBIT - Targets module (Leadership Portal)
-- Run in Supabase SQL Editor AFTER orbit_auth_setup.sql.
-- Idempotent - safe to re-run.
--
-- Assistant managers supply per-day production targets for their
-- associates. One row per (domain_id, fn, target_date). Same model
-- as the rest of ORBIT auth: deny-all RLS on the table, access
-- only via security-definer RPCs with a valid session token.
-- ============================================================

create table if not exists orbit_targets (
  domain_id   text        not null,
  fn          text        not null,
  target_date date        not null,
  target      numeric     not null check (target >= 0),
  entered_by  text        not null,
  updated_at  timestamptz not null default now(),
  primary key (domain_id, fn, target_date)
);
create index if not exists ix_orbit_targets_date on orbit_targets (target_date);

alter table orbit_targets enable row level security;

-- Save targets for a batch of associates on one date.
-- p_rows: json array [{id, fn, date, tgt}]
-- Any signed-in portal user (leadership or admin) may write;
-- entered_by is stamped with the caller's domain id.
create or replace function orbit_targets_save(p_token text, p_rows jsonb)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s orbit_sessions%rowtype; r jsonb; n int := 0;
begin
  select * into s from orbit_sessions where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    return json_build_object('ok', false, 'error', 'No rows supplied.');
  end if;
  for r in select * from jsonb_array_elements(p_rows)
  loop
    if r->>'id' is null or r->>'fn' is null or r->>'date' is null or r->>'tgt' is null then
      continue;
    end if;
    insert into orbit_targets (domain_id, fn, target_date, target, entered_by, updated_at)
    values (r->>'id', r->>'fn', (r->>'date')::date, (r->>'tgt')::numeric, s.domain_id, now())
    on conflict (domain_id, fn, target_date)
    do update set target = excluded.target,
                  entered_by = excluded.entered_by,
                  updated_at = now();
    n := n + 1;
  end loop;
  return json_build_object('ok', true, 'saved', n);
end $$;

-- List stored targets for a date range (inclusive).
create or replace function orbit_targets_list(p_token text, p_from date, p_to date)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s orbit_sessions%rowtype;
begin
  select * into s from orbit_sessions where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  return (
    select json_build_object('ok', true, 'targets', coalesce(json_agg(row_to_json(t)), '[]'::json))
    from (
      select domain_id as id, fn, target_date as date, target as tgt,
             entered_by, updated_at
        from orbit_targets
       where target_date between coalesce(p_from, target_date) and coalesce(p_to, target_date)
       order by target_date desc, domain_id
    ) t
  );
end $$;

grant execute on function orbit_targets_save(text, jsonb)        to anon, authenticated;
grant execute on function orbit_targets_list(text, date, date)   to anon, authenticated;

-- Force PostgREST to pick up the new functions immediately.
notify pgrst, 'reload schema';
