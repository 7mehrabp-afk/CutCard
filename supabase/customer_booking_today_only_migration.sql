-- CUTCARD: customer QR bookings are restricted to the shop's current local day.
-- Existing appointments and barber-created appointments are not changed.
create or replace function public.cutcard_restrict_customer_booking_to_today()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_timezone text;
  v_booking_day date;
  v_today date;
begin
  if coalesce(new.booking_source, '') <> 'customer' then
    return new;
  end if;

  select coalesce(s.timezone, 'UTC')
    into v_timezone
  from public.appointment_settings s
  where s.shop_id = new.shop_id;

  v_timezone := coalesce(v_timezone, 'UTC');
  v_booking_day := (new.starts_at at time zone v_timezone)::date;
  v_today := (now() at time zone v_timezone)::date;

  if v_booking_day <> v_today then
    raise exception 'customer_booking_today_only';
  end if;

  return new;
end;
$$;

drop trigger if exists cutcard_customer_booking_today_only on public.appointments;
create trigger cutcard_customer_booking_today_only
before insert on public.appointments
for each row
execute function public.cutcard_restrict_customer_booking_to_today();

revoke all on function public.cutcard_restrict_customer_booking_to_today() from public;
