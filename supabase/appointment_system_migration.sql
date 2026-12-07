-- CUTCARD appointment booking system.
-- Safe additive migration: preserves existing shops, customers, cards and stamp history.

create table if not exists public.appointment_settings (
  shop_id uuid primary key references public.shops(id) on delete cascade,
  open_time time not null default '09:00',
  close_time time not null default '21:00',
  slot_minutes integer not null default 15 check (slot_minutes in (15,30,60)),
  working_days smallint[] not null default array[1,2,3,4,5,6]::smallint[],
  timezone text not null default 'UTC',
  updated_at timestamptz not null default now(),
  constraint appointment_hours_valid check (close_time > open_time)
);

create table if not exists public.appointments (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  service_name text not null,
  duration_minutes integer not null check (duration_minutes between 15 and 240),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  customer_note text,
  internal_note text,
  status text not null default 'pending'
    check (status in ('pending','confirmed','cancelled','completed','no_show')),
  booking_source text not null default 'customer'
    check (booking_source in ('customer','barber')),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  confirmed_at timestamptz,
  constraint appointment_time_valid check (ends_at > starts_at),
  constraint appointment_duration_valid check (ends_at = starts_at + make_interval(mins => duration_minutes))
);

create index if not exists appointments_shop_start_idx
  on public.appointments(shop_id, starts_at) where status in ('pending','confirmed');
create index if not exists appointments_customer_start_idx
  on public.appointments(customer_id, starts_at desc);

alter table public.appointment_settings enable row level security;
alter table public.appointments enable row level security;
revoke all on public.appointment_settings, public.appointments from anon, authenticated;

create or replace function public._cutcard_appointment_slot_valid(
  p_shop_id uuid, p_start timestamptz, p_duration integer
) returns boolean
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_settings public.appointment_settings%rowtype;
  v_local timestamp;
  v_day integer;
  v_seconds integer;
begin
  if p_duration < 15 or p_duration > 240 or p_start <= now() then return false; end if;
  if not exists(select 1 from public.shops s where s.id=p_shop_id and s.is_active
    and (s.expires_at is null or s.expires_at > now())) then return false; end if;
  select * into v_settings from public.appointment_settings where shop_id=p_shop_id;
  if not found then return false; end if;
  v_local := p_start at time zone v_settings.timezone;
  v_day := extract(dow from v_local)::integer;
  if not (v_day::smallint = any(v_settings.working_days)) then return false; end if;
  if v_local::time < v_settings.open_time then return false; end if;
  if (v_local + make_interval(mins => p_duration)) > (v_local::date + v_settings.close_time) then return false; end if;
  v_seconds := extract(epoch from (v_local::time - v_settings.open_time))::integer;
  if mod(v_seconds, v_settings.slot_minutes * 60) <> 0 then return false; end if;
  return true;
end;
$$;

create or replace function public.get_appointment_settings(p_shop_id uuid)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_settings public.appointment_settings%rowtype;
begin
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  insert into public.appointment_settings(shop_id) values(p_shop_id)
  on conflict (shop_id) do nothing;
  select * into v_settings from public.appointment_settings where shop_id=p_shop_id;
  return jsonb_build_object(
    'open_time',to_char(v_settings.open_time,'HH24:MI'),
    'close_time',to_char(v_settings.close_time,'HH24:MI'),
    'slot_minutes',v_settings.slot_minutes,
    'working_days',v_settings.working_days,
    'timezone',v_settings.timezone
  );
end;
$$;

create or replace function public.save_appointment_settings(
  p_shop_id uuid, p_open_time time, p_close_time time,
  p_slot_minutes integer, p_working_days smallint[], p_timezone text
) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  if p_open_time is null or p_close_time is null or p_close_time <= p_open_time then
    raise exception 'invalid_working_hours';
  end if;
  if p_slot_minutes not in (15,30,60) then raise exception 'invalid_slot_interval'; end if;
  if p_working_days is null or cardinality(p_working_days)=0
     or exists(select 1 from unnest(p_working_days) d where d < 0 or d > 6) then
    raise exception 'invalid_working_days';
  end if;
  if not exists(select 1 from pg_timezone_names where name=p_timezone) then
    raise exception 'invalid_timezone';
  end if;
  insert into public.appointment_settings(shop_id,open_time,close_time,slot_minutes,working_days,timezone,updated_at)
  values(p_shop_id,p_open_time,p_close_time,p_slot_minutes,p_working_days,p_timezone,now())
  on conflict(shop_id) do update set
    open_time=excluded.open_time, close_time=excluded.close_time,
    slot_minutes=excluded.slot_minutes, working_days=excluded.working_days,
    timezone=excluded.timezone, updated_at=now();
end;
$$;

create or replace function public.get_public_appointment_slots(
  p_token uuid, p_date date, p_duration integer
) returns table(slot_start timestamptz, slot_end timestamptz)
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_customer_id uuid; v_shop_id uuid; v_settings public.appointment_settings%rowtype;
  v_local_start timestamp; v_local_end timestamp; v_candidate timestamp; v_start timestamptz;
begin
  if p_date < (now() at time zone 'UTC')::date - 1
     or p_date > (now() at time zone 'UTC')::date + 60 then return; end if;
  if p_duration < 15 or p_duration > 240 then return; end if;
  select c.id,c.shop_id into v_customer_id,v_shop_id
  from public.customers c join public.shops s on s.id=c.shop_id
  where c.card_token=p_token and s.is_active
    and (s.expires_at is null or s.expires_at > now());
  if v_customer_id is null then return; end if;
  select * into v_settings from public.appointment_settings where shop_id=v_shop_id;
  if not found then return; end if;
  if not (extract(dow from p_date)::smallint = any(v_settings.working_days)) then return; end if;
  v_local_start := p_date + v_settings.open_time;
  v_local_end := p_date + v_settings.close_time - make_interval(mins => p_duration);
  if v_local_end < v_local_start then return; end if;
  v_candidate := v_local_start;
  while v_candidate <= v_local_end loop
    v_start := v_candidate at time zone v_settings.timezone;
    if v_start > now()
       and not exists (
         select 1 from public.appointments a
         where a.shop_id=v_shop_id and a.status in ('pending','confirmed')
           and a.starts_at < v_start + make_interval(mins => p_duration)
           and a.ends_at > v_start
       ) then
      slot_start := v_start;
      slot_end := v_start + make_interval(mins => p_duration);
      return next;
    end if;
    v_candidate := v_candidate + make_interval(mins => v_settings.slot_minutes);
  end loop;
end;
$$;

create or replace function public.create_customer_appointment_request(
  p_token uuid, p_start timestamptz, p_duration integer,
  p_service text, p_customer_note text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare v_customer_id uuid; v_shop_id uuid; v_id uuid; v_day date;
begin
  select c.id,c.shop_id into v_customer_id,v_shop_id
  from public.customers c join public.shops s on s.id=c.shop_id
  where c.card_token=p_token and s.is_active
    and (s.expires_at is null or s.expires_at > now());
  if v_customer_id is null then raise exception 'invalid_customer_card'; end if;
  if p_duration not between 15 and 240 then raise exception 'invalid_duration'; end if;
  if length(trim(coalesce(p_service,''))) < 1 or length(p_service) > 80 then raise exception 'invalid_service'; end if;
  if length(coalesce(p_customer_note,'')) > 1000 then raise exception 'note_too_long'; end if;
  v_day := (p_start at time zone coalesce((select timezone from public.appointment_settings where shop_id=v_shop_id),'UTC'))::date;
  perform pg_advisory_xact_lock(hashtext(v_shop_id::text),hashtext(v_day::text));
  if not public._cutcard_appointment_slot_valid(v_shop_id,p_start,p_duration) then
    raise exception 'slot_not_available';
  end if;
  if exists(select 1 from public.appointments a where a.shop_id=v_shop_id
    and a.status in ('pending','confirmed')
    and a.starts_at < p_start + make_interval(mins => p_duration)
    and a.ends_at > p_start) then raise exception 'slot_not_available'; end if;
  insert into public.appointments(shop_id,customer_id,service_name,duration_minutes,starts_at,ends_at,customer_note,status,booking_source)
  values(v_shop_id,v_customer_id,trim(p_service),p_duration,p_start,
    p_start + make_interval(mins => p_duration),nullif(trim(coalesce(p_customer_note,'')),''),'pending','customer')
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function public.create_barber_appointment(
  p_shop_id uuid, p_customer_id uuid, p_start timestamptz,
  p_duration integer, p_service text, p_customer_note text default null,
  p_internal_note text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_day date;
begin
  if not (public.is_super_admin() or exists(
    select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  if not exists(select 1 from public.customers c where c.id=p_customer_id and c.shop_id=p_shop_id) then
    raise exception 'customer_not_in_shop';
  end if;
  if p_duration not between 15 and 240 then raise exception 'invalid_duration'; end if;
  if length(trim(coalesce(p_service,''))) < 1 or length(p_service)>80 then raise exception 'invalid_service'; end if;
  if length(coalesce(p_customer_note,''))>1000 or length(coalesce(p_internal_note,''))>2000 then raise exception 'note_too_long'; end if;
  v_day := (p_start at time zone coalesce((select timezone from public.appointment_settings where shop_id=p_shop_id),'UTC'))::date;
  perform pg_advisory_xact_lock(hashtext(p_shop_id::text),hashtext(v_day::text));
  if not public._cutcard_appointment_slot_valid(p_shop_id,p_start,p_duration) then raise exception 'slot_not_available'; end if;
  if exists(select 1 from public.appointments a where a.shop_id=p_shop_id
    and a.status in ('pending','confirmed')
    and a.starts_at < p_start + make_interval(mins => p_duration)
    and a.ends_at > p_start) then raise exception 'slot_not_available'; end if;
  insert into public.appointments(shop_id,customer_id,service_name,duration_minutes,starts_at,ends_at,
    customer_note,internal_note,status,booking_source,created_by,confirmed_at)
  values(p_shop_id,p_customer_id,trim(p_service),p_duration,p_start,
    p_start+make_interval(mins=>p_duration),nullif(trim(coalesce(p_customer_note,'')),''),
    nullif(trim(coalesce(p_internal_note,'')),''),'confirmed','barber',auth.uid(),now())
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function public.list_shop_appointments(
  p_shop_id uuid, p_from timestamptz, p_to timestamptz
) returns table(
  id uuid, customer_id uuid, customer_name text, customer_phone text,
  service_name text, duration_minutes integer, starts_at timestamptz, ends_at timestamptz,
  customer_note text, internal_note text, status text, booking_source text, created_at timestamptz
)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not (public.is_super_admin() or exists(
    select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  return query
  select a.id,a.customer_id,c.name,c.phone,a.service_name,a.duration_minutes,a.starts_at,a.ends_at,
    a.customer_note,a.internal_note,a.status,a.booking_source,a.created_at
  from public.appointments a join public.customers c on c.id=a.customer_id
  where a.shop_id=p_shop_id and a.starts_at >= p_from and a.starts_at < p_to
  order by a.starts_at;
end;
$$;

create or replace function public.update_shop_appointment(
  p_appointment_id uuid, p_status text, p_internal_note text default null
) returns void
language plpgsql security definer set search_path = ''
as $$
declare v_shop_id uuid; v_start timestamptz; v_end timestamptz;
begin
  select a.shop_id,a.starts_at,a.ends_at into v_shop_id,v_start,v_end
  from public.appointments a where a.id=p_appointment_id for update;
  if v_shop_id is null then raise exception 'appointment_not_found'; end if;
  if not (public.is_super_admin() or exists(
    select 1 from public.shop_members m where m.shop_id=v_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  if p_status not in ('confirmed','cancelled','completed','no_show') then raise exception 'invalid_status'; end if;
  if length(coalesce(p_internal_note,''))>2000 then raise exception 'note_too_long'; end if;
  if p_status='confirmed' and exists(
    select 1 from public.appointments a where a.shop_id=v_shop_id and a.id<>p_appointment_id
      and a.status='confirmed' and a.starts_at<v_end and a.ends_at>v_start
  ) then raise exception 'slot_not_available'; end if;
  update public.appointments set status=p_status,
    internal_note=coalesce(nullif(trim(coalesce(p_internal_note,'')),''),internal_note),
    confirmed_at=case when p_status='confirmed' then coalesce(confirmed_at,now()) else confirmed_at end,
    updated_at=now()
  where id=p_appointment_id;
end;
$$;

create or replace function public.get_customer_appointments(p_token uuid)
returns table(
  id uuid, service_name text, duration_minutes integer, starts_at timestamptz,
  ends_at timestamptz, status text, customer_note text
)
language sql stable security definer set search_path = ''
as $$
  select a.id,a.service_name,a.duration_minutes,a.starts_at,a.ends_at,a.status,a.customer_note
  from public.appointments a
  join public.customers c on c.id=a.customer_id
  where c.card_token=p_token and a.starts_at >= now()-interval '30 days'
  order by a.starts_at desc limit 30;
$$;

create or replace function public.cancel_customer_appointment(p_token uuid,p_appointment_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  update public.appointments a set status='cancelled',updated_at=now()
  from public.customers c
  where a.id=p_appointment_id and a.customer_id=c.id and c.card_token=p_token
    and a.status in ('pending','confirmed') and a.starts_at>now();
  if not found then raise exception 'appointment_cannot_be_cancelled'; end if;
end;
$$;

revoke all on function public._cutcard_appointment_slot_valid(uuid,timestamptz,integer) from public;
revoke all on function public.get_appointment_settings(uuid) from public;
revoke all on function public.save_appointment_settings(uuid,time,time,integer,smallint[],text) from public;
revoke all on function public.get_public_appointment_slots(uuid,date,integer) from public;
revoke all on function public.create_customer_appointment_request(uuid,timestamptz,integer,text,text) from public;
revoke all on function public.create_barber_appointment(uuid,uuid,timestamptz,integer,text,text,text) from public;
revoke all on function public.list_shop_appointments(uuid,timestamptz,timestamptz) from public;
revoke all on function public.update_shop_appointment(uuid,text,text) from public;
revoke all on function public.get_customer_appointments(uuid) from public;
revoke all on function public.cancel_customer_appointment(uuid,uuid) from public;

grant execute on function public.get_appointment_settings(uuid) to authenticated;
grant execute on function public.save_appointment_settings(uuid,time,time,integer,smallint[],text) to authenticated;
grant execute on function public.get_public_appointment_slots(uuid,date,integer) to anon,authenticated;
grant execute on function public.create_customer_appointment_request(uuid,timestamptz,integer,text,text) to anon,authenticated;
grant execute on function public.create_barber_appointment(uuid,uuid,timestamptz,integer,text,text,text) to authenticated;
grant execute on function public.list_shop_appointments(uuid,timestamptz,timestamptz) to authenticated;
grant execute on function public.update_shop_appointment(uuid,text,text) to authenticated;
grant execute on function public.get_customer_appointments(uuid) to anon,authenticated;
grant execute on function public.cancel_customer_appointment(uuid,uuid) to anon,authenticated;
