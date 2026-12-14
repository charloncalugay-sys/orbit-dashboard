-- ============================================================
-- ORBIT - Roster AM overrides (Leadership Portal roster editing)
-- Run in Supabase SQL Editor AFTER orbit_auth_setup.sql.
-- Idempotent - safe to re-run.
--
-- The CGS roster file remains the authoritative source refreshed
-- by Refresh_ORBIT.ps1. Manual AM changes made in the portal are
-- stored here as overrides: one row per domain, carrying the new
-- AM and the date it becomes effective. The app applies the
-- override on/after its effective date; future dates show as
-- scheduled changes.
-- ============================================================

create table if not exists orbit_roster_overrides (
  domain_id      text primary key,
  am             text        not null,
  effective_date date        not null,
  entered_by     text        not null,
  updated_at     timestamptz not null default now()
);
create index if not exists ix_orbit_roster_ovr_date on orbit_roster_overrides (effective_date);

-- fn column added 2026-12: overrides can reassign function as well as AM.
-- am/fn are nullable — NULL means "this field follows the CGS roster".
alter table orbit_roster_overrides add column if not exists fn text;
alter table orbit_roster_overrides alter column am drop not null;
alter table orbit_roster_overrides alter column fn drop not null;

alter table orbit_roster_overrides enable row level security;

-- Set (or clear) an AM/function override for one associate.
-- Both p_am and p_fn NULL -> delete the override (back to CGS roster).
drop function if exists orbit_roster_ovr_save(text, text, text, date);
create or replace function orbit_roster_ovr_save(p_token text, p_domain text,
        p_am text, p_fn text, p_effective date)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s orbit_sessions%rowtype;
begin
  select * into s from orbit_sessions where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  if p_domain is null or trim(p_domain) = '' then
    return json_build_object('ok', false, 'error', 'Missing domain id.');
  end if;
  if p_am is null and p_fn is null then
    delete from orbit_roster_overrides where domain_id = p_domain;
    return json_build_object('ok', true, 'deleted', true);
  end if;
  if p_effective is null then
    return json_build_object('ok', false, 'error', 'Effective date is required.');
  end if;
  insert into orbit_roster_overrides (domain_id, am, fn, effective_date, entered_by, updated_at)
  values (p_domain, p_am, p_fn, p_effective, s.domain_id, now())
  on conflict (domain_id)
  do update set am = excluded.am,
                fn = excluded.fn,
                effective_date = excluded.effective_date,
                entered_by = excluded.entered_by,
                updated_at = now();
  return json_build_object('ok', true);
end $$;

-- List all overrides.
create or replace function orbit_roster_ovr_list(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s orbit_sessions%rowtype;
begin
  select * into s from orbit_sessions where token = p_token and expires_at > now();
  if not found then
    return json_build_object('ok', false, 'code', 'expired', 'error', 'Session expired.');
  end if;
  return (
    select json_build_object('ok', true, 'overrides', coalesce(json_agg(row_to_json(t)), '[]'::json))
    from (
      select domain_id as id, am, fn, effective_date as effective,
             entered_by, updated_at
        from orbit_roster_overrides
       order by updated_at desc
    ) t
  );
end $$;

grant execute on function orbit_roster_ovr_save(text, text, text, text, date) to anon, authenticated;
grant execute on function orbit_roster_ovr_list(text)                         to anon, authenticated;

-- Force PostgREST to pick up the new function signature immediately
-- (avoids "not found in the schema cache" right after running).
notify pgrst, 'reload schema';
