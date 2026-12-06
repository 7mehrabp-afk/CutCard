-- CUTCARD customer referral rewards
-- Run once in Supabase SQL Editor. Existing customer data and stamps are preserved.

alter table public.customers
  add column if not exists referred_by_customer_id uuid,
  add column if not exists referral_thanks_pending integer not null default 0;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'customers_referred_by_customer_id_fkey'
      and conrelid = 'public.customers'::regclass
  ) then
    alter table public.customers
      add constraint customers_referred_by_customer_id_fkey
      foreign key (referred_by_customer_id)
      references public.customers(id)
      on delete set null;
  end if;
end;
$$;

create or replace function public.create_customer_with_referral(
  p_shop_id uuid,
  p_name text,
  p_phone text default null,
  p_referrer_id uuid default null
)
returns table(id uuid, card_token uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id uuid;
  v_card_token uuid;
  v_referrer record;
  v_total integer;
  v_new_stamps integer;
begin
  if not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  if not exists (
    select 1 from public.shops s
    where s.id = p_shop_id
      and s.is_active
      and (s.expires_at is null or s.expires_at > now())
  ) then
    raise exception 'subscription_inactive';
  end if;

  if length(trim(coalesce(p_name,''))) < 1 then
    raise exception 'customer_name_required';
  end if;

  if p_referrer_id is not null then
    select c.id, c.shop_id, c.stamps, coalesce(c.completed_cards,0) as completed_cards,
           s.stamp_goal
      into v_referrer
    from public.customers c
    join public.shops s on s.id = c.shop_id
    where c.id = p_referrer_id
      and c.shop_id = p_shop_id
      and s.is_active
      and (s.expires_at is null or s.expires_at > now())
    for update of c;

    if not found then
      raise exception 'referrer_not_found_in_this_shop';
    end if;
  end if;

  insert into public.customers(shop_id,name,phone,referred_by_customer_id)
  values(p_shop_id,trim(p_name),nullif(trim(coalesce(p_phone,'')),''),p_referrer_id)
  returning customers.id, customers.card_token
    into v_customer_id, v_card_token;

  if p_referrer_id is not null then
    -- Referral bonus is exactly two stamps. A full previous card remains full;
    -- the referral reward begins the next card, matching normal visit behavior.
    v_total := (case when v_referrer.stamps >= v_referrer.stamp_goal then 0 else v_referrer.stamps end) + 2;
    v_new_stamps := case
      when v_total > 0 and mod(v_total, v_referrer.stamp_goal) = 0 then v_referrer.stamp_goal
      else mod(v_total, v_referrer.stamp_goal)
    end;

    update public.customers
    set stamps = v_new_stamps,
        completed_cards = coalesce(completed_cards,0) + (v_total / v_referrer.stamp_goal),
        referral_thanks_pending = coalesce(referral_thanks_pending,0) + 1
    where id = p_referrer_id;

    insert into public.stamp_history(customer_id,amount)
    values(p_referrer_id,2);
  end if;

  return query select v_customer_id, v_card_token;
end;
$$;

create or replace function public.consume_referral_thanks(p_token uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
begin
  update public.customers
  set referral_thanks_pending = 0
  where card_token = p_token
  returning referral_thanks_pending into v_count;

  -- Return the count atomically from a separate read before clearing it.
  if not found then return 0; end if;
  return coalesce(v_count,0);
end;
$$;

-- Replace consume function with an atomic read-and-clear implementation.
create or replace function public.consume_referral_thanks(p_token uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
begin
  select coalesce(c.referral_thanks_pending,0)
    into v_count
  from public.customers c
  where c.card_token = p_token
  for update;

  if not found or v_count < 1 then return 0; end if;

  update public.customers
  set referral_thanks_pending = 0
  where card_token = p_token;

  return v_count;
end;
$$;

-- Extend the current public card payload with pending referral thank-you count.
create or replace function public.get_customer_card(p_token uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer public.customers%rowtype;
  v_shop public.shops%rowtype;
  v_level integer := 0;
  v_celebration integer := 0;
begin
  select c.* into v_customer
  from public.customers c
  where c.card_token = p_token;

  if not found then return null; end if;

  select s.* into v_shop
  from public.shops s
  where s.id = v_customer.shop_id and s.is_active = true;

  if not found then return null; end if;

  if coalesce(v_customer.completed_cards,0) >= 5 and v_customer.last_celebrated_level < 5 then
    v_celebration := 5;
  elsif coalesce(v_customer.completed_cards,0) >= 10 and v_customer.last_celebrated_level < 10 then
    v_celebration := 10;
  elsif coalesce(v_customer.completed_cards,0) >= 50 and v_customer.last_celebrated_level < 50 then
    v_celebration := 50;
  elsif coalesce(v_customer.completed_cards,0) >= 100 and v_customer.last_celebrated_level < 100 then
    v_celebration := 100;
  end if;

  if v_celebration > 0 then
    update public.customers
    set last_celebrated_level = v_celebration
    where id = v_customer.id;
  end if;

  if coalesce(v_customer.completed_cards,0) >= 100 then v_level := 100;
  elsif coalesce(v_customer.completed_cards,0) >= 50 then v_level := 50;
  elsif coalesce(v_customer.completed_cards,0) >= 10 then v_level := 10;
  elsif coalesce(v_customer.completed_cards,0) >= 5 then v_level := 5;
  end if;

  return jsonb_build_object(
    'customer_name', v_customer.name,
    'profile_display_name', v_customer.profile_display_name,
    'profile_avatar', v_customer.profile_avatar,
    'profile_accent', v_customer.profile_accent,
    'profile_completed_at', v_customer.profile_completed_at,
    'shop_name', v_shop.name,
    'stamps', v_customer.stamps,
    'stamp_goal', v_shop.stamp_goal,
    'reward_title', v_shop.reward_title,
    'remaining', greatest(v_shop.stamp_goal - v_customer.stamps, 0),
    'completed_cards', coalesce(v_customer.completed_cards, 0),
    'card_theme', v_shop.card_theme,
    'title_level_5', v_shop.title_level_5,
    'title_level_10', v_shop.title_level_10,
    'title_level_50', v_shop.title_level_50,
    'title_level_100', v_shop.title_level_100,
    'current_level', v_level,
    'celebration_level', v_celebration,
    'referral_thanks_pending', coalesce(v_customer.referral_thanks_pending,0)
  );
end;
$$;

revoke all on function public.create_customer_with_referral(uuid,text,text,uuid) from public;
grant execute on function public.create_customer_with_referral(uuid,text,text,uuid) to authenticated;
revoke all on function public.consume_referral_thanks(uuid) from public;
grant execute on function public.consume_referral_thanks(uuid) to anon, authenticated;
revoke all on function public.get_customer_card(uuid) from public;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;
