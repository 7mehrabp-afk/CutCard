-- CUTCARD loyalty progression and card personalization migration
-- Run once in Supabase SQL Editor. Existing customers and stamps are preserved.
alter table public.customers
  add column if not exists completed_cards integer not null default 0;

alter table public.shops
  add column if not exists card_theme text not null default 'black-gold',
  add column if not exists title_level_5 text not null default 'عضو برتر',
  add column if not exists title_level_10 text not null default 'مشتری ویژه VIP',
  add column if not exists title_level_50 text not null default 'مشتری افسانه‌ای',
  add column if not exists title_level_100 text not null default 'پادشاه CUTCARD';

-- Carry forward any cards that were already full before this upgrade.
update public.customers c
set completed_cards = coalesce(c.completed_cards, 0) + (c.stamps / s.stamp_goal),
    stamps = mod(c.stamps, s.stamp_goal)
from public.shops s
where s.id = c.shop_id
  and s.stamp_goal > 0
  and c.stamps >= s.stamp_goal;

alter table public.shops
  drop constraint if exists shops_card_theme_check;
alter table public.shops
  add constraint shops_card_theme_check
  check (card_theme in ('black-gold','emerald-gold','navy-silver'));

create or replace function public.add_customer_stamp(p_customer_id uuid)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  v_shop_id uuid;
  v_amount integer;
  v_stamps integer;
  v_goal integer;
begin
  select c.shop_id, s.stamps_per_visit, s.stamp_goal
    into v_shop_id, v_amount, v_goal
  from public.customers c
  join public.shops s on s.id = c.shop_id
  where c.id = p_customer_id
    and s.is_active
    and (s.expires_at is null or s.expires_at > now());

  if v_shop_id is null then
    raise exception 'subscription_inactive_or_customer_missing';
  end if;

  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = v_shop_id and m.user_id = auth.uid()
  )) then
    raise exception 'not_allowed';
  end if;

  update public.customers c
  set
    stamps = mod(c.stamps + v_amount, v_goal),
    completed_cards = coalesce(c.completed_cards, 0)
      + ((c.stamps + v_amount) / v_goal)
  where c.id = p_customer_id
  returning c.stamps into v_stamps;

  insert into public.stamp_history(customer_id, amount)
  values (p_customer_id, v_amount);

  return v_stamps;
end;
$$;

create or replace function public.update_shop_card_design(
  p_shop_id uuid,
  p_card_theme text,
  p_title_5 text,
  p_title_10 text,
  p_title_50 text,
  p_title_100 text
) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = p_shop_id and m.user_id = auth.uid()
  )) then
    raise exception 'not_allowed';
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

create or replace function public.get_customer_card(p_token uuid)
returns jsonb language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'customer_name', c.name,
    'shop_name', s.name,
    'stamps', c.stamps,
    'stamp_goal', s.stamp_goal,
    'reward_title', s.reward_title,
    'remaining', greatest(s.stamp_goal - c.stamps, 0),
    'completed_cards', coalesce(c.completed_cards, 0),
    'card_theme', s.card_theme,
    'title_level_5', s.title_level_5,
    'title_level_10', s.title_level_10,
    'title_level_50', s.title_level_50,
    'title_level_100', s.title_level_100
  )
  from public.customers c
  join public.shops s on s.id = c.shop_id
  where c.card_token = p_token and s.is_active = true
  limit 1;
$$;

revoke all on function public.update_shop_card_design(uuid,text,text,text,text,text) from public;
grant execute on function public.update_shop_card_design(uuid,text,text,text,text,text) to authenticated;
revoke all on function public.get_customer_card(uuid) from public;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;
revoke all on function public.add_customer_stamp(uuid) from public;
grant execute on function public.add_customer_stamp(uuid) to authenticated;
