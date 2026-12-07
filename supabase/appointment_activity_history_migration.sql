-- CUTCARD appointment activity history and customer cancellation rules
-- Safe additive migration: does not delete appointments, customers, stamps, or existing settings.

create table if not exists public.appointment_activity_logs (
  id bigint generated always as identity primary key,
  appointment_id uuid not null,
  shop_id uuid not null,
  customer_id uuid not null,
  action text not null check (action in ('confirmed','cancelled')),
  actor_type text not null check (actor_type in ('customer','barber')),
  service_name text not null,
  starts_at timestamptz not null,
  created_at timestamptz not null default now()
);

create index if not exists appointment_activity_customer_recent_idx
  on public.appointment_activity_logs(customer_id, created_at desc);
create index if not exists appointment_activity_shop_recent_idx
  on public.appointment_activity_logs(shop_id, created_at desc);

alter table public.appointment_activity_logs enable row level security;
revoke all on public.appointment_activity_logs from anon, authenticated;

create or replace function public._cutcard_log_appointment_status_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor text;
begin
  if old.status is distinct from new.status
     and new.status in ('confirmed','cancelled') then
    v_actor := case when auth.uid() is null then 'customer' else 'barber' end;

    insert into public.appointment_activity_logs
      (appointment_id,shop_id,customer_id,action,actor_type,service_name,starts_at)
    values
      (new.id,new.shop_id,new.customer_id,new.status,v_actor,new.service_name,new.starts_at);

    delete from public.appointment_activity_logs l
    where l.id in (
      select id from public.appointment_activity_logs
      where customer_id=new.customer_id
      order by created_at desc,id desc
      offset 5
    );

    delete from public.appointment_activity_logs l
    where l.id in (
      select id from public.appointment_activity_logs
      where shop_id=new.shop_id
      order by created_at desc,id desc
      offset 10
    );
  end if;
  return new;
end;
$$;

drop trigger if exists cutcard_appointment_status_log on public.appointments;
create trigger cutcard_appointment_status_log
after update of status on public.appointments
for each row execute function public._cutcard_log_appointment_status_change();

-- A customer may cancel a pending request, but cannot cancel a confirmed booking.
create or replace function public.cancel_customer_appointment(
  p_token uuid,
  p_appointment_id uuid
) returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.appointments a
  set status='cancelled',updated_at=now()
  from public.customers c
  where a.id=p_appointment_id
    and a.customer_id=c.id
    and c.card_token=p_token
    and a.status='pending'
    and a.starts_at>now();

  if not found then
    raise exception 'appointment_cannot_be_cancelled';
  end if;
end;
$$;

create or replace function public.get_customer_appointment_logs(p_token uuid)
returns table(
  action text,
  actor_type text,
  service_name text,
  starts_at timestamptz,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select l.action,l.actor_type,l.service_name,l.starts_at,l.created_at
  from public.appointment_activity_logs l
  join public.customers c on c.id=l.customer_id
  where c.card_token=p_token
  order by l.created_at desc,l.id desc
  limit 5;
$$;

create or replace function public.get_shop_appointment_logs(p_shop_id uuid)
returns table(
  action text,
  actor_type text,
  customer_name text,
  service_name text,
  starts_at timestamptz,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id=p_shop_id and m.user_id=auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  return query
  select l.action,l.actor_type,c.name,l.service_name,l.starts_at,l.created_at
  from public.appointment_activity_logs l
  join public.customers c on c.id=l.customer_id
  where l.shop_id=p_shop_id
  order by l.created_at desc,l.id desc
  limit 10;
end;
$$;

revoke all on function public._cutcard_log_appointment_status_change() from public;
revoke all on function public.get_customer_appointment_logs(uuid) from public;
revoke all on function public.get_shop_appointment_logs(uuid) from public;
grant execute on function public.get_customer_appointment_logs(uuid) to anon,authenticated;
grant execute on function public.get_shop_appointment_logs(uuid) to authenticated;
