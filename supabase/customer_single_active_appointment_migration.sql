-- CUTCARD: pending online requests remain visible to other customers.
-- Only confirmed appointments reserve a time slot; each customer card may keep one active request.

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

  -- Public QR visitors cannot see slots while they have an active request/booking.
  -- Authenticated barbers can still use this RPC from their management panel.
  if auth.uid() is null and exists (
    select 1 from public.appointments a
    where a.customer_id=v_customer_id
      and a.status in ('pending','confirmed')
      and a.starts_at > now()
  ) then return; end if;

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

  -- Serialize requests per customer card to prevent two rapid submissions.
  perform pg_advisory_xact_lock(hashtext(v_customer_id::text),hashtext('cutcard_customer_booking'));
  if exists (
    select 1 from public.appointments a
    where a.customer_id=v_customer_id
      and a.status in ('pending','confirmed')
      and a.starts_at > now()
  ) then raise exception 'customer_has_active_appointment'; end if;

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

 
-- Confirm only one overlapping request, even if two staff actions arrive at once.
create or replace function public.update_shop_appointment(
  p_appointment_id uuid, p_status text, p_internal_note text default null
) returns void
language plpgsql security definer set search_path = ''
as $
declare v_shop_id uuid; v_start timestamptz; v_end timestamptz; v_day date;
begin
  select a.shop_id,a.starts_at,a.ends_at into v_shop_id,v_start,v_end
  from public.appointments a where a.id=p_appointment_id for update;
  if v_shop_id is null then raise exception 'appointment_not_found'; end if;
  if not (public.is_super_admin() or exists(
    select 1 from public.shop_members m where m.shop_id=v_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  if p_status not in ('confirmed','cancelled','completed','no_show') then raise exception 'invalid_status'; end if;
  if length(coalesce(p_internal_note,''))>2000 then raise exception 'note_too_long'; end if;
  if p_status='confirmed' then
    v_day := (v_start at time zone coalesce((select timezone from public.appointment_settings where shop_id=v_shop_id),'UTC'))::date;
    perform pg_advisory_xact_lock(hashtext(v_shop_id::text),hashtext(v_day::text));
    if exists(
      select 1 from public.appointments a where a.shop_id=v_shop_id and a.id<>p_appointment_id
        and a.status='confirmed' and a.starts_at<v_end and a.ends_at>v_start
    ) then raise exception 'slot_not_available'; end if;
  end if;
  update public.appointments set status=p_status,
    internal_note=coalesce(nullif(trim(coalesce(p_internal_note,'')),''),internal_note),
    confirmed_at=case when p_status='confirmed' then coalesce(confirmed_at,now()) else confirmed_at end,
    updated_at=now()
  where id=p_appointment_id;
end;
$;

revoke all on function public.get_public_appointment_slots(uuid,date,integer) from public;
revoke all on function public.create_customer_appointment_request(uuid,timestamptz,integer,text,text) from public;
grant execute on function public.get_public_appointment_slots(uuid,date,integer) to anon,authenticated;
grant execute on function public.create_customer_appointment_request(uuid,timestamptz,integer,text,text) to anon,authenticated;
