-- CUTCARD: expose barber-created appointments and barber-written customer notes on the customer's own QR page.
-- Safe, non-destructive migration: only replaces the customer-scoped read RPC.
drop function if exists public.get_customer_appointments(uuid);

create function public.get_customer_appointments(p_token uuid)
returns table(
  id uuid,
  service_name text,
  duration_minutes integer,
  starts_at timestamptz,
  ends_at timestamptz,
  status text,
  customer_note text,
  booking_source text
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
    a.booking_source
  from public.appointments a
  join public.customers c on c.id = a.customer_id
  where c.card_token = p_token
    and a.starts_at >= now() - interval '30 days'
  order by a.starts_at desc
  limit 30;
$$;

revoke all on function public.get_customer_appointments(uuid) from public;
grant execute on function public.get_customer_appointments(uuid) to anon, authenticated;
