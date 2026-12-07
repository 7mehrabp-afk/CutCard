-- CUTCARD: optional barber-to-customer message when confirming an online appointment.
-- Run this migration once in the Supabase SQL Editor.

alter table public.appointments
  add column if not exists barber_message text;

create or replace function public.confirm_shop_appointment_with_message(
  p_appointment_id uuid,
  p_barber_message text
) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop_id uuid;
  v_start timestamptz;
  v_end timestamptz;
  v_status text;
begin
  if length(coalesce(p_barber_message, '')) > 1000 then
    raise exception 'message_too_long';
  end if;

  select a.shop_id, a.starts_at, a.ends_at, a.status
    into v_shop_id, v_start, v_end, v_status
  from public.appointments a
  where a.id = p_appointment_id
  for update;

  if v_shop_id is null then
    raise exception 'appointment_not_found';
  end if;

  if not (
    public.is_super_admin()
    or exists (
      select 1
      from public.shop_members m
      where m.shop_id = v_shop_id
        and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  if v_status <> 'pending' then
    raise exception 'appointment_not_pending';
  end if;

  if exists (
    select 1
    from public.appointments a
    where a.shop_id = v_shop_id
      and a.id <> p_appointment_id
      and a.status = 'confirmed'
      and a.starts_at < v_end
      and a.ends_at > v_start
  ) then
    raise exception 'slot_not_available';
  end if;

  update public.appointments
  set status = 'confirmed',
      barber_message = nullif(trim(coalesce(p_barber_message, '')), ''),
      confirmed_at = coalesce(confirmed_at, now()),
      updated_at = now()
  where id = p_appointment_id;
end;
$$;

drop function if exists public.get_customer_appointments_v2(uuid);

create function public.get_customer_appointments_v2(p_token uuid)
returns table(
  id uuid,
  service_name text,
  duration_minutes integer,
  starts_at timestamptz,
  ends_at timestamptz,
  status text,
  customer_note text,
  booking_source text,
  barber_message text
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    a.id,
    a.service_name,
    a.duration_minutes,
    a.starts_at,
    a.ends_at,
    a.status,
    a.customer_note,
    a.booking_source,
    a.barber_message
  from public.appointments a
  join public.customers c on c.id = a.customer_id
  where c.card_token = p_token
    and a.starts_at >= now() - interval '30 days'
  order by a.starts_at desc
  limit 30;
$$;

revoke all on function public.confirm_shop_appointment_with_message(uuid, text) from public;
grant execute on function public.confirm_shop_appointment_with_message(uuid, text) to authenticated;

revoke all on function public.get_customer_appointments_v2(uuid) from public;
grant execute on function public.get_customer_appointments_v2(uuid) to anon, authenticated;
