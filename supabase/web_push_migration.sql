-- CUTCARD Web Push: additive migration. Existing appointments/customers/cards are preserved.
create extension if not exists pg_net with schema net;
create extension if not exists pg_cron;

create table if not exists public.push_subscriptions (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references auth.users(id) on delete cascade,
 shop_id uuid not null references public.shops(id) on delete cascade,
 endpoint text not null unique,
 subscription jsonb not null,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);
create index if not exists push_subscriptions_shop_user_idx on public.push_subscriptions(shop_id,user_id);
alter table public.push_subscriptions enable row level security;
drop policy if exists "push subscriptions read own" on public.push_subscriptions;
create policy "push subscriptions read own" on public.push_subscriptions for select to authenticated using(user_id=auth.uid());
drop policy if exists "push subscriptions insert own shop" on public.push_subscriptions;
create policy "push subscriptions insert own shop" on public.push_subscriptions for insert to authenticated
with check(user_id=auth.uid() and (public.is_super_admin() or exists(select 1 from public.shop_members sm where sm.shop_id=push_subscriptions.shop_id and sm.user_id=auth.uid())));
drop policy if exists "push subscriptions update own" on public.push_subscriptions;
create policy "push subscriptions update own" on public.push_subscriptions for update to authenticated
using(user_id=auth.uid()) with check(user_id=auth.uid() and (public.is_super_admin() or exists(select 1 from public.shop_members sm where sm.shop_id=push_subscriptions.shop_id and sm.user_id=auth.uid())));
drop policy if exists "push subscriptions delete own" on public.push_subscriptions;
create policy "push subscriptions delete own" on public.push_subscriptions for delete to authenticated using(user_id=auth.uid());
grant select,insert,update,delete on public.push_subscriptions to authenticated;

create table if not exists public.push_deliveries (
 id bigserial primary key,
 appointment_id uuid not null references public.appointments(id) on delete cascade,
 user_id uuid not null references auth.users(id) on delete cascade,
 event_type text not null check(event_type in ('new_request','confirmed','reminder')),
 created_at timestamptz not null default now(),
 unique(appointment_id,user_id,event_type)
);
alter table public.push_deliveries enable row level security;
revoke all on public.push_deliveries from anon,authenticated;

create or replace function public._cutcard_dispatch_push(p_shop_id uuid,p_appointment_id uuid,p_event_type text)
returns void language plpgsql security definer set search_path=''
as $$
declare v_url text; v_secret text;
begin
 select decrypted_secret into v_url from vault.decrypted_secrets where name='cutcard_push_function_url' limit 1;
 select decrypted_secret into v_secret from vault.decrypted_secrets where name='cutcard_push_secret' limit 1;
 if v_url is null or v_secret is null then
   raise warning 'CUTCARD push Vault secrets are not configured; event was not dispatched.';
   return;
 end if;
 perform net.http_post(
   url:=v_url,
   headers:=jsonb_build_object('Content-Type','application/json','x-cutcard-push-secret',v_secret),
   body:=jsonb_build_object('shop_id',p_shop_id,'appointment_id',p_appointment_id,'event_type',p_event_type)
 );
end;
$$;
revoke all on function public._cutcard_dispatch_push(uuid,uuid,text) from public,anon,authenticated;

create or replace function public._cutcard_appointment_push_trigger()
returns trigger language plpgsql security definer set search_path=''
as $$
declare v_type text;
begin
 if tg_op='INSERT' then
   if new.status='pending' and new.booking_source='customer' then v_type:='new_request';
   elsif new.status='confirmed' then v_type:='confirmed';
   end if;
 elsif tg_op='UPDATE' and old.status is distinct from new.status then
   if new.status='confirmed' then v_type:='confirmed'; end if;
 end if;
 if v_type is not null then perform public._cutcard_dispatch_push(new.shop_id,new.id,v_type); end if;
 return new;
end;
$$;
drop trigger if exists cutcard_appointment_push_after_change on public.appointments;
create trigger cutcard_appointment_push_after_change after insert or update of status on public.appointments
for each row execute function public._cutcard_appointment_push_trigger();

create or replace function public.cutcard_send_due_appointment_reminders()
returns void language plpgsql security definer set search_path=''
as $$
declare r record; v_url text; v_secret text;
begin
 select decrypted_secret into v_url from vault.decrypted_secrets where name='cutcard_push_function_url' limit 1;
 select decrypted_secret into v_secret from vault.decrypted_secrets where name='cutcard_push_secret' limit 1;
 if v_url is null or v_secret is null then raise warning 'CUTCARD push secrets missing; reminders will be retried on the next cron run.'; return; end if;
 for r in
   select a.id,a.shop_id,sm.user_id
   from public.appointments a
   join public.shop_members sm on sm.shop_id=a.shop_id
   where a.status='confirmed'
     and a.starts_at between now()+interval '9 minutes' and now()+interval '10 minutes'
     and exists(select 1 from public.push_subscriptions ps where ps.shop_id=a.shop_id and ps.user_id=sm.user_id)
     and not exists(select 1 from public.push_deliveries d where d.appointment_id=a.id and d.user_id=sm.user_id and d.event_type='reminder')
 loop
   insert into public.push_deliveries(appointment_id,user_id,event_type)
   values(r.id,r.user_id,'reminder') on conflict do nothing;
   if found then perform public._cutcard_dispatch_push(r.shop_id,r.id,'reminder'); end if;
 end loop;
end;
$$;
revoke all on function public.cutcard_send_due_appointment_reminders() from public,anon,authenticated;

do $$
begin
 if exists(select 1 from cron.job where jobname='cutcard-appointment-push-reminders') then
   perform cron.unschedule('cutcard-appointment-push-reminders');
 end if;
 perform cron.schedule('cutcard-appointment-push-reminders','* * * * *','select public.cutcard_send_due_appointment_reminders();');
end $$;
