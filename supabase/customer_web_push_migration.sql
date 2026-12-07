-- CUTCARD customer QR-card background push
create table if not exists public.customer_push_subscriptions (
 id uuid primary key default gen_random_uuid(),
 customer_id uuid not null references public.customers(id) on delete cascade,
 shop_id uuid not null references public.shops(id) on delete cascade,
 endpoint text not null unique,
 subscription jsonb not null,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);
create index if not exists customer_push_subscriptions_customer_idx
 on public.customer_push_subscriptions(customer_id,shop_id);
alter table public.customer_push_subscriptions enable row level security;
revoke all on public.customer_push_subscriptions from anon,authenticated;

create or replace function public.register_customer_push_subscription(
 p_token uuid,p_endpoint text,p_subscription jsonb
) returns boolean
language plpgsql security definer set search_path=''
as $$
declare v_customer_id uuid; v_shop_id uuid;
begin
 if p_endpoint is null or length(p_endpoint)<20 or p_subscription is null
   or p_subscription->>'endpoint' is distinct from p_endpoint then
   raise exception 'invalid_push_subscription';
 end if;
 select c.id,c.shop_id into v_customer_id,v_shop_id
 from public.customers c join public.shops s on s.id=c.shop_id
 where c.card_token=p_token and s.is_active
   and (s.expires_at is null or s.expires_at>now());
 if v_customer_id is null then raise exception 'invalid_customer_card'; end if;
 insert into public.customer_push_subscriptions(customer_id,shop_id,endpoint,subscription,updated_at)
 values(v_customer_id,v_shop_id,p_endpoint,p_subscription,now())
 on conflict(endpoint) do update set customer_id=excluded.customer_id,
   shop_id=excluded.shop_id,subscription=excluded.subscription,updated_at=now();
 return true;
end;
$$;
revoke all on function public.register_customer_push_subscription(uuid,text,jsonb) from public;
grant execute on function public.register_customer_push_subscription(uuid,text,jsonb) to anon,authenticated;

create table if not exists public.customer_push_deliveries (
 id bigserial primary key,
 appointment_id uuid not null references public.appointments(id) on delete cascade,
 customer_id uuid not null references public.customers(id) on delete cascade,
 event_type text not null check(event_type='reminder'),
 created_at timestamptz not null default now(),
 unique(appointment_id,customer_id,event_type)
);
alter table public.customer_push_deliveries enable row level security;
revoke all on public.customer_push_deliveries from anon,authenticated;

create or replace function public.cutcard_send_due_customer_push_reminders()
returns void language plpgsql security definer set search_path=''
as $$
declare r record;
begin
 for r in
   select a.id,a.shop_id,a.customer_id
   from public.appointments a
   where a.status='confirmed'
     and a.starts_at between now()+interval '14 minutes' and now()+interval '15 minutes'
     and exists(select 1 from public.customer_push_subscriptions ps
       where ps.customer_id=a.customer_id and ps.shop_id=a.shop_id)
     and not exists(select 1 from public.customer_push_deliveries d
       where d.appointment_id=a.id and d.customer_id=a.customer_id and d.event_type='reminder')
 loop
   insert into public.customer_push_deliveries(appointment_id,customer_id,event_type)
   values(r.id,r.customer_id,'reminder') on conflict do nothing;
   if found then perform public._cutcard_dispatch_push(r.shop_id,r.id,'reminder'); end if;
 end loop;
end;
$$;
revoke all on function public.cutcard_send_due_customer_push_reminders() from public,anon,authenticated;
do $$
begin
 if exists(select 1 from cron.job where jobname='cutcard-customer-push-reminders') then
   perform cron.unschedule('cutcard-customer-push-reminders');
 end if;
 perform cron.schedule('cutcard-customer-push-reminders','* * * * *',
   'select public.cutcard_send_due_customer_push_reminders();');
end $$;
