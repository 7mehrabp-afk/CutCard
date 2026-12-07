-- CUTCARD premium customer QR card: tier insignias + recent stamp history.
-- Run this migration in Supabase SQL Editor after the frontend deployment.
-- Existing customer records and stamp history are preserved.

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
  v_total_visits integer := 0;
  v_recent_history jsonb := '[]'::jsonb;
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

  select count(*)::integer into v_total_visits
  from public.stamp_history h
  where h.customer_id = v_customer.id;

  select coalesce(
    jsonb_agg(
      jsonb_build_object('amount', recent.amount, 'created_at', recent.created_at)
      order by recent.created_at desc
    ),
    '[]'::jsonb
  )
  into v_recent_history
  from (
    select h.amount, h.created_at
    from public.stamp_history h
    where h.customer_id = v_customer.id
    order by h.created_at desc
    limit 8
  ) recent;

  return jsonb_build_object(
    'customer_name', v_customer.name,
    'profile_display_name', v_customer.profile_display_name,
    'profile_avatar', v_customer.profile_avatar,
    'profile_accent', v_customer.profile_accent,
    'profile_completed_at', v_customer.profile_completed_at,
    'shop_name', v_shop.name,
    'manager_name', v_shop.manager_name,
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
    'referral_thanks_pending', coalesce(v_customer.referral_thanks_pending,0),
    'total_visits', v_total_visits,
    'recent_history', v_recent_history
  );
end;
$$;

revoke all on function public.get_customer_card(uuid) from public;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;
