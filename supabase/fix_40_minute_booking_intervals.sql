-- CUTCARD: enforce 40-minute booking start intervals.
-- Run this once in Supabase SQL Editor.

alter table public.appointment_settings
  drop constraint if exists appointment_settings_slot_minutes_check;

alter table public.appointment_settings
  add constraint appointment_settings_slot_minutes_check
  check (slot_minutes = 40);

-- Move every existing shop to the new 40-minute interval while preserving
-- opening hours, closing hours, working days and timezone.
update public.appointment_settings
set slot_minutes = 40,
    updated_at = now()
where slot_minutes <> 40;

create or replace function public.save_appointment_settings(
  p_shop_id uuid,
  p_open_time time,
  p_close_time time,
  p_slot_minutes integer,
  p_working_days smallint[],
  p_timezone text
) returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (public.is_super_admin() or exists (
    select 1
    from public.shop_members m
    where m.shop_id = p_shop_id and m.user_id = auth.uid()
  )) then
    raise exception 'not_allowed';
  end if;

  if p_open_time is null or p_close_time is null or p_close_time <= p_open_time then
    raise exception 'invalid_working_hours';
  end if;

  if p_slot_minutes <> 40 then
    raise exception 'invalid_slot_interval';
  end if;

  if p_working_days is null or cardinality(p_working_days) = 0
     or exists (
       select 1 from unnest(p_working_days) d where d < 0 or d > 6
     ) then
    raise exception 'invalid_working_days';
  end if;

  if not exists (
    select 1 from pg_timezone_names where name = p_timezone
  ) then
    raise exception 'invalid_timezone';
  end if;

  insert into public.appointment_settings(
    shop_id, open_time, close_time, slot_minutes, working_days, timezone, updated_at
  )
  values (
    p_shop_id, p_open_time, p_close_time, 40, p_working_days, p_timezone, now()
  )
  on conflict (shop_id) do update set
    open_time = excluded.open_time,
    close_time = excluded.close_time,
    slot_minutes = 40,
    working_days = excluded.working_days,
    timezone = excluded.timezone,
    updated_at = now();
end;
$$;
