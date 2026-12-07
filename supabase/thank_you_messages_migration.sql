-- CUTCARD: non-repeating customer thank-you messages after each recorded visit.
-- Run this migration once in the Supabase SQL Editor.

alter table public.customers
  add column if not exists thank_you_order integer[] not null default '{}',
  add column if not exists thank_you_position integer not null default 1,
  add column if not exists thank_you_pending integer[] not null default '{}';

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
  v_order integer[];
  v_position integer;
  v_message integer;
begin
  select c.shop_id, s.stamps_per_visit, s.stamp_goal, c.stamps,
         coalesce(c.thank_you_order,'{}'::integer[]),
         coalesce(c.thank_you_position,1)
    into v_shop_id, v_amount, v_goal, v_old_stamps, v_order, v_position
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

  v_total := (case when v_old_stamps >= v_goal then 0 else v_old_stamps end) + v_amount;
  v_new_stamps := case
    when v_total > 0 and mod(v_total, v_goal) = 0 then v_goal
    else mod(v_total, v_goal)
  end;

  if cardinality(v_order) <> 10 or v_position > 10 or v_position < 1 then
    select array_agg(n order by random()) into v_order
    from generate_series(1,10) as g(n);
    v_position := 1;
  end if;

  v_message := v_order[v_position];

  update public.customers
  set stamps = v_new_stamps,
      completed_cards = coalesce(completed_cards, 0) + (v_total / v_goal),
      thank_you_order = v_order,
      thank_you_position = v_position + 1,
      thank_you_pending = array_append(coalesce(thank_you_pending,'{}'::integer[]), v_message)
  where id = p_customer_id;

  insert into public.stamp_history(customer_id, amount)
  values (p_customer_id, v_amount);

  return v_new_stamps;
end;
$$;

revoke all on function public.add_customer_stamp(uuid) from public;
grant execute on function public.add_customer_stamp(uuid) to authenticated;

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
  v_thank_you_messages integer[] := '{}'::integer[];
begin
  select c.* into v_customer
  from public.customers c
  where c.card_token = p_token
  for update;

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

  -- Thank-you messages are read through a separate non-destructive queue endpoint.
  -- Keep them pending until the customer closes the message overlay.
  v_thank_you_messages := '{}'::integer[];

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
    'recent_history', v_recent_history,
    'thank_you_messages', to_jsonb(v_thank_you_messages)
  );
end;
$$;

revoke all on function public.get_customer_card(uuid) from public;
grant execute on function public.get_customer_card(uuid) to anon, authenticated;

-- Dedicated queue consumer: keeps thank-you delivery independent from get_customer_card.
create or replace function public.consume_customer_thank_you_messages(p_token uuid)
returns integer[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id uuid;
  v_profile_completed_at timestamptz;
  v_messages integer[] := '{}'::integer[];
begin
  select c.id, c.profile_completed_at, coalesce(c.thank_you_pending,'{}'::integer[])
    into v_customer_id, v_profile_completed_at, v_messages
  from public.customers c
  where c.card_token = p_token
  for update;

  if v_customer_id is null or v_profile_completed_at is null then
    return '{}'::integer[];
  end if;

  if cardinality(v_messages) > 0 then
    update public.customers
    set thank_you_pending = '{}'::integer[]
    where id = v_customer_id;
  end if;

  return v_messages;
end;
$$;

revoke all on function public.consume_customer_thank_you_messages(uuid) from public;
grant execute on function public.consume_customer_thank_you_messages(uuid) to anon, authenticated;


-- Read pending messages without deleting them. Delivery is acknowledged only after display.
create or replace function public.peek_customer_thank_you_messages(p_token uuid)
returns integer[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_messages integer[] := '{}'::integer[];
begin
  select coalesce(c.thank_you_pending,'{}'::integer[])
    into v_messages
  from public.customers c
  where c.card_token = p_token
    and c.profile_completed_at is not null;
  return coalesce(v_messages,'{}'::integer[]);
end;
$$;

revoke all on function public.peek_customer_thank_you_messages(uuid) from public;
grant execute on function public.peek_customer_thank_you_messages(uuid) to anon, authenticated;

create or replace function public.ack_customer_thank_you_messages(p_token uuid, p_count integer)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_removed integer := 0;
  v_pending integer[] := '{}'::integer[];
begin
  if coalesce(p_count,0) < 1 then return 0; end if;
  select coalesce(c.thank_you_pending,'{}'::integer[])
    into v_pending
  from public.customers c
  where c.card_token = p_token
    and c.profile_completed_at is not null
  for update;
  if not found then return 0; end if;

  v_removed := least(cardinality(v_pending), p_count);
  if v_removed > 0 then
    update public.customers
    set thank_you_pending = case
      when cardinality(v_pending) <= v_removed then '{}'::integer[]
      else v_pending[(v_removed + 1):cardinality(v_pending)]
    end
    where card_token = p_token;
  end if;
  return v_removed;
end;
$$;

revoke all on function public.ack_customer_thank_you_messages(uuid, integer) from public;
grant execute on function public.ack_customer_thank_you_messages(uuid, integer) to anon, authenticated;
