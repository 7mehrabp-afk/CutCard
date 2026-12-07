-- CUTCARD: support long services such as 5-hour groom packages.
-- Run once in Supabase SQL Editor. Existing appointments are preserved.

alter table public.appointments
  drop constraint if exists appointments_duration_minutes_check;

alter table public.appointments
  add constraint appointments_duration_minutes_check
  check (duration_minutes between 15 and 360);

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
  if p_duration < 15 or p_duration > 360 or p_start <= now() then return false; end if;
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
  if p_duration < 15 or p_duration > 360 then return; end if;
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
  if p_duration not between 15 and 360 then raise exception 'invalid_duration'; end if;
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

revoke all on function public._cutcard_appointment_slot_valid(uuid,timestamptz,integer) from public;
grant execute on function public._cutcard_appointment_slot_valid(uuid,timestamptz,integer) to authenticated;
revoke all on function public.get_public_appointment_slots(uuid,date,integer) from public;
grant execute on function public.get_public_appointment_slots(uuid,date,integer) to anon,authenticated;
revoke all on function public.create_barber_appointment(uuid,uuid,timestamptz,integer,text,text,text) from public;
grant execute on function public.create_barber_appointment(uuid,uuid,timestamptz,integer,text,text,text) to authenticated;
