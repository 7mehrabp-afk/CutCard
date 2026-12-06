-- CUTCARD v2: full-card visibility, superadmin-only tier names, one-time QR celebrations.
-- Safe to run once after loyalty_levels_migration.sql.

alter table public.customers
  add column if not exists last_celebrated_level integer not null default 0;

-- A completed card remains visibly full (5/5, 10/10). The NEXT visit starts
-- the next card at zero before adding the new visit's stamps.
create or replace function public.add_customer_stamp(p_customer_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop_id uuid;
  v_amount integer;
  v_goal integer;
  v_old_stamps integer;
  v_total integer;
  v_new_stamps integer;
begin
  select c.shop_id, s.stamps_per_visit, s.stamp_goal, c.stamps
    into v_shop_id, v_amount, v_goal, v_old_stamps
  from public.customers c
  join public.shops s on s.id = c.shop_id
  where c.id = p_customer_id
    and s.is_active
    and (s.expires_at is null or s.expires_at > now())
  for update of c;

  if v_shop_id is null then
    raise exception 'subscription_inactive_or_customer_missing';
  end if;

  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = v_shop_id and m.user_id = auth.uid()
  )) then
    raise exception 'not_allowed';
  end if;

  -- If the previous card is already full, this visit belongs to the next card.
  v_total := (case when v_old_stamps >= v_goal then 0 else v_old_stamps end) + v_amount;
  v_new_stamps := case
    when v_total > 0 and mod(v_total, v_goal) = 0 then v_goal
    else mod(v_total, v_goal)
  end;

  update public.customers
  set stamps = v_new_stamps,
      completed_cards = coalesce(completed_cards, 0) + (v_total / v_goal)
  where id = p_customer_id;

  insert into public.stamp_history(customer_id, amount)
  values (p_customer_id, v_amount);

  return v_new_stamps;
end;
$$;

-- Only the platform superadmin can change shop-wide tier names and base theme.
create or replace function public.update_shop_card_design(
  p_shop_id uuid,
  p_card_theme text,
  p_title_5 text,
  p_title_10 text,
  p_title_50 text,
  p_title_100 text
) returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  if p_card_theme not in ('black-gold','emerald-gold','navy-silver') then
    raise exception 'invalid_card_theme';
  end if;

  update public.shops
  set card_theme = p_card_theme,
      title_level_5 = coalesce(nullif(trim(p_title_5), ''), 'عضو برتر'),
      title_level_10 = coalesce(nullif(trim(p_title_10), ''), 'مشتری ویژه VIP'),
      title_level_50 = coalesce(nullif(trim(p_title_50), ''), 'مشتری افسانه‌ای'),
      title_level_100 = coalesce(nullif(trim(p_title_100), ''), 'پادشاه CUTCARD')
  where id = p_shop_id;
end;
$$;

revoke all on function public.update_shop_card_design(uuid,text,text,text,text,text) from public;
grant execute on function public.update_shop_card_design(uuid,text,text,text,text,text) to authenticated;

-- The QR page announces each milestone once per customer, on the first scan
-- after reaching it. Milestones are announced in order: 5, 10, 50, 100.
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
    'celebration_level', v_celebration
  );
end;
$$;

revoke all on function public.get_customer_card(uuid) from public;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;
revoke all on function public.add_customer_stamp(uuid) from public;
grant execute on function public.add_customer_stamp(uuid) to authenticated;
