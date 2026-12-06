-- CUTCARD production security + RPC migration
-- Run once in Supabase SQL Editor. Keeps existing demo tables/data.

create table if not exists public.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'barber' check (role in ('barber','super_admin')),
  created_at timestamptz not null default now()
);

create table if not exists public.shop_members (
  shop_id uuid not null references public.shops(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  member_role text not null default 'barber' check (member_role in ('owner','barber')),
  created_at timestamptz not null default now(),
  primary key (shop_id,user_id)
);

create index if not exists shop_members_user_id_idx on public.shop_members(user_id);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.profiles(user_id,role)
  values (new.id,'barber')
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created_cutcard on auth.users;
create trigger on_auth_user_created_cutcard
after insert on auth.users
for each row execute function public.handle_new_user();

create or replace function public.is_super_admin()
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.user_id = auth.uid() and p.role = 'super_admin'
  );
$$;

create or replace function public.my_cutcard_role()
returns text language sql stable security definer set search_path = ''
as $$
  select coalesce((select p.role from public.profiles p where p.user_id=auth.uid()),'barber');
$$;

alter table public.profiles enable row level security;
alter table public.shop_members enable row level security;

drop policy if exists "profile read self" on public.profiles;
create policy "profile read self" on public.profiles
for select to authenticated using (user_id = auth.uid() or public.is_super_admin());

drop policy if exists "members read own memberships" on public.shop_members;
create policy "members read own memberships" on public.shop_members
for select to authenticated using (user_id = auth.uid() or public.is_super_admin());

drop policy if exists "shops member read" on public.shops;
create policy "shops member read" on public.shops
for select to authenticated using (
  public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = shops.id and m.user_id = auth.uid()
  )
);

drop policy if exists "customers member read" on public.customers;
create policy "customers member read" on public.customers
for select to authenticated using (
  public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = customers.shop_id and m.user_id = auth.uid()
  )
);

drop policy if exists "stamp history member read" on public.stamp_history;
create policy "stamp history member read" on public.stamp_history
for select to authenticated using (
  public.is_super_admin() or exists (
    select 1 from public.customers c
    join public.shop_members m on m.shop_id=c.shop_id
    where c.id=stamp_history.customer_id and m.user_id=auth.uid()
  )
);

drop policy if exists "prices authenticated read" on public.subscription_prices;
create policy "prices authenticated read" on public.subscription_prices
for select to authenticated using (true);

revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
revoke insert, update, delete on public.profiles from anon, authenticated;
revoke all on public.shop_members from anon, authenticated;
grant select on public.shop_members to authenticated;
revoke all on public.shops, public.customers, public.stamp_history, public.subscription_prices from anon, authenticated;
grant select on public.shops, public.customers, public.stamp_history, public.subscription_prices to authenticated;

create or replace function public.create_shop(
  p_name text, p_manager text, p_phone text, p_plan_months integer,
  p_price bigint, p_barber_email text
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare v_shop_id uuid; v_user_id uuid;
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  if p_plan_months not in (1,2,3,6,12) then raise exception 'invalid_plan'; end if;
  select u.id into v_user_id from auth.users u
  where lower(u.email)=lower(trim(p_barber_email)) limit 1;
  if v_user_id is null then raise exception 'barber_account_not_found'; end if;
  insert into public.shops(name,manager_name,phone,plan_months,price,expires_at)
  values(trim(p_name),nullif(trim(p_manager),''),nullif(trim(p_phone),''),p_plan_months,p_price,
    now() + make_interval(days => p_plan_months * 30))
  returning id into v_shop_id;
  insert into public.shop_members(shop_id,user_id,member_role)
  values(v_shop_id,v_user_id,'owner');
  return v_shop_id;
end;
$$;

create or replace function public.update_shop_settings(
  p_shop_id uuid, p_goal integer, p_per_visit integer, p_reward text
) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  update public.shops
  set stamp_goal=greatest(2,least(30,p_goal)),
      stamps_per_visit=greatest(1,least(5,p_per_visit)),
      reward_title=coalesce(nullif(trim(p_reward),''),'جایزه وفاداری')
  where id=p_shop_id;
end;
$$;

create or replace function public.create_customer(
  p_shop_id uuid, p_name text, p_phone text default null
) returns table(id uuid, card_token uuid)
language plpgsql security definer set search_path = ''
as $$
begin
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  if not exists (select 1 from public.shops s where s.id=p_shop_id and s.is_active
    and (s.expires_at is null or s.expires_at > now())) then raise exception 'subscription_inactive'; end if;
  return query insert into public.customers(shop_id,name,phone)
  values(p_shop_id,trim(p_name),nullif(trim(p_phone),''))
  returning customers.id, customers.card_token;
end;
$$;

create or replace function public.add_customer_stamp(p_customer_id uuid)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare v_shop_id uuid; v_amount integer; v_count integer; v_goal integer;
begin
  select c.shop_id,s.stamps_per_visit,s.stamp_goal
  into v_shop_id,v_amount,v_goal
  from public.customers c join public.shops s on s.id=c.shop_id
  where c.id=p_customer_id and s.is_active
    and (s.expires_at is null or s.expires_at > now());
  if v_shop_id is null then raise exception 'subscription_inactive_or_customer_missing'; end if;
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m where m.shop_id=v_shop_id and m.user_id=auth.uid()
  )) then raise exception 'not_allowed'; end if;
  update public.customers c
  set stamps=least(v_goal,c.stamps+v_amount)
  where c.id=p_customer_id
  returning c.stamps into v_count;
  insert into public.stamp_history(customer_id,amount)
  values(p_customer_id,v_amount);
  return v_count;
end;
$$;

create or replace function public.set_shop_status(p_shop_id uuid,p_active boolean)
returns void language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  update public.shops set is_active=p_active where id=p_shop_id;
end;
$$;

create or replace function public.renew_shop(p_shop_id uuid,p_months integer,p_price bigint)
returns void language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  if p_months not in (1,2,3,6,12) then raise exception 'invalid_plan'; end if;
  update public.shops set plan_months=p_months,price=p_price,is_active=true,
    expires_at=greatest(coalesce(expires_at,now()),now()) + make_interval(days => p_months*30)
  where id=p_shop_id;
end;
$$;

create or replace function public.get_customer_card(p_token uuid)
returns jsonb language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'customer_name',c.name,'shop_name',s.name,'stamps',c.stamps,
    'stamp_goal',s.stamp_goal,'reward_title',s.reward_title,
    'remaining',greatest(s.stamp_goal-c.stamps,0)
  )
  from public.customers c join public.shops s on s.id=c.shop_id
  where c.card_token=p_token and s.is_active=true
  limit 1;
$$;

revoke all on function public.is_super_admin() from public;
revoke all on function public.my_cutcard_role() from public;
revoke all on function public.create_shop(text,text,text,integer,bigint,text) from public;
revoke all on function public.update_shop_settings(uuid,integer,integer,text) from public;
revoke all on function public.create_customer(uuid,text,text) from public;
revoke all on function public.add_customer_stamp(uuid) from public;
revoke all on function public.set_shop_status(uuid,boolean) from public;
revoke all on function public.renew_shop(uuid,integer,bigint) from public;
revoke all on function public.get_customer_card(uuid) from public;

grant execute on function public.is_super_admin() to authenticated;
grant execute on function public.my_cutcard_role() to authenticated;
grant execute on function public.create_shop(text,text,text,integer,bigint,text) to authenticated;
grant execute on function public.update_shop_settings(uuid,integer,integer,text) to authenticated;
grant execute on function public.create_customer(uuid,text,text) to authenticated;
grant execute on function public.add_customer_stamp(uuid) to authenticated;
grant execute on function public.set_shop_status(uuid,boolean) to authenticated;
grant execute on function public.renew_shop(uuid,integer,bigint) to authenticated;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;
