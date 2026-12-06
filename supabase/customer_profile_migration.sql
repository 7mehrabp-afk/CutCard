-- CUTCARD customer profile: one-time setup on the first QR scan.
-- Run this file once in Supabase SQL Editor.

alter table public.customers
  add column if not exists profile_display_name text,
  add column if not exists profile_avatar text,
  add column if not exists profile_accent text,
  add column if not exists profile_completed_at timestamptz;

create or replace function public.save_customer_profile(
  p_token uuid,
  p_display_name text,
  p_avatar text,
  p_accent text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := trim(coalesce(p_display_name, ''));
begin
  if length(v_name) < 1 or length(v_name) > 24 then
    raise exception 'invalid_display_name';
  end if;

  if p_avatar not in (
    'woman1','woman2','woman3','woman4','girl','younggirl','youngwoman','womanbusiness','womanhijab',
    'boy','youngman','man','beard','oldman','oldwoman','mafia1','mafia2','mafia3','grandma'
  ) then
    raise exception 'invalid_avatar';
  end if;

  if p_accent not in ('#c49a55','#87965b','#6f9fa1','#a87991','#7186ad','#bd8060') then
    raise exception 'invalid_profile_color';
  end if;

  update public.customers c
  set profile_display_name = v_name,
      profile_avatar = p_avatar,
      profile_accent = p_accent,
      profile_completed_at = now()
  from public.shops s
  where c.card_token = p_token
    and c.shop_id = s.id
    and s.is_active = true
    and c.profile_completed_at is null;

  return found;
end;
$$;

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
    'celebration_level', v_celebration
  );
end;
$$;

revoke all on function public.save_customer_profile(uuid,text,text,text) from public;
grant execute on function public.save_customer_profile(uuid,text,text,text) to anon, authenticated;
revoke all on function public.get_customer_card(uuid) from public;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;
