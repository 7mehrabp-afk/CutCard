-- CUTCARD additive features: customer feedback, digital gift cards, customer return alerts
-- Safe additive migration: does not alter or delete existing customer, stamp, or appointment rows.

create table if not exists public.appointment_feedback (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  appointment_id uuid not null references public.appointments(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  rating smallint not null check (rating between 1 and 5),
  comment text check (comment is null or char_length(comment) <= 500),
  created_at timestamptz not null default now(),
  constraint appointment_feedback_one_per_appointment unique (appointment_id)
);

create index if not exists appointment_feedback_shop_recent_idx
  on public.appointment_feedback (shop_id, created_at desc);

create table if not exists public.gift_cards (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  customer_id uuid references public.customers(id) on delete set null,
  code text not null unique,
  gift_type text not null check (gift_type in ('credit','service')),
  amount bigint,
  service_name text,
  recipient_name text,
  recipient_phone text,
  note text,
  status text not null default 'active' check (status in ('active','redeemed','cancelled','expired')),
  expires_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  redeemed_at timestamptz,
  redeemed_by_customer_id uuid references public.customers(id) on delete set null,
  constraint gift_cards_value_valid check (
    (gift_type = 'credit' and amount is not null and amount > 0 and service_name is null)
    or
    (gift_type = 'service' and service_name is not null and char_length(service_name) between 1 and 100 and amount is null)
  ),
  constraint gift_cards_expiry_valid check (expires_at is null or expires_at > created_at)
);

create index if not exists gift_cards_shop_created_idx
  on public.gift_cards (shop_id, created_at desc);
create index if not exists gift_cards_shop_status_idx
  on public.gift_cards (shop_id, status, expires_at);
create index if not exists appointment_feedback_customer_idx on public.appointment_feedback (customer_id);
create index if not exists gift_cards_customer_idx on public.gift_cards (customer_id);
create index if not exists gift_cards_created_by_idx on public.gift_cards (created_by);
create index if not exists gift_cards_redeemed_by_customer_idx on public.gift_cards (redeemed_by_customer_id);
create index if not exists appointments_shop_completed_customer_start_idx on public.appointments (shop_id, customer_id, starts_at desc) where status='completed';

alter table public.appointment_feedback enable row level security;
alter table public.gift_cards enable row level security;
revoke all on table public.appointment_feedback from public, anon, authenticated;
revoke all on table public.gift_cards from public, anon, authenticated;
grant all on table public.appointment_feedback to service_role;
grant all on table public.gift_cards to service_role;

-- A customer can submit one review only for their own completed appointment,
-- identified by the unguessable QR card token.
create or replace function public.submit_customer_appointment_feedback(
  p_token uuid,
  p_appointment_id uuid,
  p_rating integer,
  p_comment text default null
)
returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_customer_id uuid;
  v_shop_id uuid;
  v_status text;
  v_rows integer;
  v_comment text := nullif(trim(coalesce(p_comment, '')), '');
begin
  if p_token is null or p_appointment_id is null or p_rating is null or p_rating < 1 or p_rating > 5 then
    raise exception 'invalid_feedback';
  end if;
  if v_comment is not null and char_length(v_comment) > 500 then
    raise exception 'feedback_too_long';
  end if;

  select c.id into v_customer_id
  from public.customers c
  where c.card_token = p_token;

  if v_customer_id is null then
    raise exception 'invalid_customer_token';
  end if;

  select a.shop_id, a.status into v_shop_id, v_status
  from public.appointments a
  where a.id = p_appointment_id
    and a.customer_id = v_customer_id;

  if v_shop_id is null or v_status <> 'completed' then
    raise exception 'appointment_not_completed';
  end if;

  insert into public.appointment_feedback(shop_id, appointment_id, customer_id, rating, comment)
  values (v_shop_id, p_appointment_id, v_customer_id, p_rating, v_comment)
  on conflict (appointment_id) do nothing;

  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    raise exception 'feedback_already_submitted';
  end if;
  return true;
end;
$function$;

create or replace function public.get_customer_feedback_status(p_token uuid)
returns table(appointment_id uuid, rating smallint, comment text, created_at timestamptz)
language sql
stable
security definer
set search_path to ''
as $function$
  select f.appointment_id, f.rating, f.comment, f.created_at
  from public.appointment_feedback f
  join public.customers c on c.id = f.customer_id
  where c.card_token = p_token
  order by f.created_at desc
  limit 30;
$function$;

create or replace function public.list_shop_appointment_feedback(p_shop_id uuid)
returns table(
  id uuid,
  rating smallint,
  comment text,
  created_at timestamptz,
  customer_name text,
  service_name text,
  starts_at timestamptz
)
language plpgsql
stable
security definer
set search_path to ''
as $function$
begin
  if auth.uid() is null or not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  return query
  select f.id, f.rating, f.comment, f.created_at, c.name, a.service_name, a.starts_at
  from public.appointment_feedback f
  join public.customers c on c.id = f.customer_id
  join public.appointments a on a.id = f.appointment_id
  where f.shop_id = p_shop_id
  order by f.created_at desc
  limit 50;
end;
$function$;

create or replace function public.create_shop_gift_card(
  p_shop_id uuid,
  p_gift_type text,
  p_amount bigint default null,
  p_service_name text default null,
  p_customer_id uuid default null,
  p_recipient_name text default null,
  p_recipient_phone text default null,
  p_expires_at timestamptz default null,
  p_note text default null
)
returns table(gift_card_id uuid, gift_code text)
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_code text;
  v_id uuid;
  v_name text := nullif(trim(coalesce(p_recipient_name, '')), '');
  v_phone text := nullif(trim(coalesce(p_recipient_phone, '')), '');
  v_service text := nullif(trim(coalesce(p_service_name, '')), '');
  v_note text := nullif(trim(coalesce(p_note, '')), '');
begin
  if auth.uid() is null or not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  if p_gift_type is null or p_gift_type not in ('credit','service') then raise exception 'invalid_gift_type'; end if;
  if p_expires_at is not null and p_expires_at <= now() then raise exception 'invalid_expiry'; end if;
  if v_name is not null and char_length(v_name) > 80 then raise exception 'recipient_name_too_long'; end if;
  if v_phone is not null and char_length(v_phone) > 30 then raise exception 'recipient_phone_too_long'; end if;
  if v_note is not null and char_length(v_note) > 250 then raise exception 'gift_note_too_long'; end if;

  if p_customer_id is not null then
    select coalesce(v_name, c.name), coalesce(v_phone, c.phone)
      into v_name, v_phone
    from public.customers c
    where c.id = p_customer_id and c.shop_id = p_shop_id;
    if not found then raise exception 'customer_not_in_shop'; end if;
  elsif v_name is null then
    raise exception 'recipient_required';
  end if;

  if p_gift_type = 'credit' then
    if p_amount is null or p_amount < 1000 or p_amount > 1000000000 or v_service is not null then
      raise exception 'invalid_gift_amount';
    end if;
  else
    if v_service is null or char_length(v_service) > 100 or p_amount is not null then
      raise exception 'invalid_gift_service';
    end if;
  end if;

  loop
    v_code := 'CUT-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
    exit when not exists (select 1 from public.gift_cards g where g.code = v_code);
  end loop;

  insert into public.gift_cards(
    shop_id, customer_id, code, gift_type, amount, service_name,
    recipient_name, recipient_phone, note, expires_at, created_by
  )
  values (
    p_shop_id, p_customer_id, v_code, p_gift_type,
    case when p_gift_type = 'credit' then p_amount else null end,
    case when p_gift_type = 'service' then v_service else null end,
    v_name, v_phone, v_note, p_expires_at, auth.uid()
  )
  returning id into v_id;

  return query select v_id, v_code;
end;
$function$;

create or replace function public.list_shop_gift_cards(p_shop_id uuid)
returns table(
  id uuid,
  code text,
  gift_type text,
  amount bigint,
  service_name text,
  recipient_name text,
  recipient_phone text,
  gift_status text,
  expires_at timestamptz,
  created_at timestamptz,
  redeemed_at timestamptz,
  customer_id uuid,
  note text
)
language plpgsql
stable
security definer
set search_path to ''
as $function$
begin
  if auth.uid() is null or not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  return query
  select g.id, g.code, g.gift_type, g.amount, g.service_name,
    g.recipient_name, g.recipient_phone,
    case when g.status = 'active' and g.expires_at is not null and g.expires_at <= now()
      then 'expired' else g.status end,
    g.expires_at, g.created_at, g.redeemed_at, g.customer_id, g.note
  from public.gift_cards g
  where g.shop_id = p_shop_id
  order by g.created_at desc
  limit 100;
end;
$function$;

create or replace function public.redeem_shop_gift_card(
  p_shop_id uuid,
  p_code text,
  p_customer_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_gift public.gift_cards%rowtype;
begin
  if auth.uid() is null or not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  if p_customer_id is not null and not exists (
    select 1 from public.customers c
    where c.id = p_customer_id and c.shop_id = p_shop_id
  ) then
    raise exception 'customer_not_in_shop';
  end if;

  update public.gift_cards g
  set status = 'redeemed',
      redeemed_at = now(),
      redeemed_by_customer_id = coalesce(p_customer_id, g.customer_id)
  where g.shop_id = p_shop_id
    and g.code = upper(trim(coalesce(p_code, '')))
    and g.status = 'active'
    and (g.expires_at is null or g.expires_at > now())
  returning g.* into v_gift;

  if not found then
    raise exception 'gift_card_unavailable_or_expired';
  end if;

  return jsonb_build_object(
    'code', v_gift.code,
    'gift_type', v_gift.gift_type,
    'amount', v_gift.amount,
    'service_name', v_gift.service_name,
    'recipient_name', v_gift.recipient_name,
    'redeemed_at', v_gift.redeemed_at
  );
end;
$function$;

create or replace function public.get_shop_customer_alerts(p_shop_id uuid)
returns table(
  customer_id uuid,
  customer_name text,
  customer_phone text,
  visit_count integer,
  last_visit timestamptz,
  average_interval_days integer,
  expected_return_at timestamptz,
  days_overdue integer
)
language plpgsql
stable
security definer
set search_path to ''
as $function$
begin
  if auth.uid() is null or not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  return query
  with completed_visits as (
    select a.customer_id, a.starts_at,
      lag(a.starts_at) over (partition by a.customer_id order by a.starts_at) as previous_visit
    from public.appointments a
    where a.shop_id = p_shop_id
      and a.status = 'completed'
      and a.starts_at < now()
  ),
  visit_stats as (
    select v.customer_id,
      count(*)::integer as visit_count,
      max(v.starts_at) as last_visit,
      avg(extract(epoch from (v.starts_at - v.previous_visit)) / 86400.0)
        filter (where v.previous_visit is not null) as average_gap
    from completed_visits v
    group by v.customer_id
  ),
  due_customers as (
    select c.id as customer_id, c.name as customer_name, c.phone as customer_phone,
      s.visit_count, s.last_visit,
      round(s.average_gap)::integer as average_interval_days,
      (s.last_visit + (s.average_gap * 1.25)::double precision * interval '1 day') as expected_return_at
    from visit_stats s
    join public.customers c on c.id = s.customer_id and c.shop_id = p_shop_id
    where s.visit_count >= 3
      and s.average_gap between 7 and 120
      and not exists (
        select 1 from public.appointments a
        where a.customer_id = c.id
          and a.shop_id = p_shop_id
          and a.status in ('pending','confirmed')
          and a.starts_at > now()
      )
  )
  select d.customer_id, d.customer_name, d.customer_phone, d.visit_count,
    d.last_visit, d.average_interval_days, d.expected_return_at,
    greatest(0, floor(extract(epoch from (now() - d.expected_return_at)) / 86400)::integer) as days_overdue
  from due_customers d
  where d.expected_return_at < now() - interval '7 days'
  order by d.expected_return_at asc
  limit 25;
end;
$function$;

-- Explicit function grants: public token-based feedback endpoints are the only anonymous calls.
revoke all on function public.submit_customer_appointment_feedback(uuid,uuid,integer,text) from public, anon, authenticated;
grant execute on function public.submit_customer_appointment_feedback(uuid,uuid,integer,text) to anon, authenticated;

revoke all on function public.get_customer_feedback_status(uuid) from public, anon, authenticated;
grant execute on function public.get_customer_feedback_status(uuid) to anon, authenticated;

revoke all on function public.list_shop_appointment_feedback(uuid) from public, anon, authenticated;
grant execute on function public.list_shop_appointment_feedback(uuid) to authenticated;

revoke all on function public.create_shop_gift_card(uuid,text,bigint,text,uuid,text,text,timestamptz,text) from public, anon, authenticated;
grant execute on function public.create_shop_gift_card(uuid,text,bigint,text,uuid,text,text,timestamptz,text) to authenticated;

revoke all on function public.list_shop_gift_cards(uuid) from public, anon, authenticated;
grant execute on function public.list_shop_gift_cards(uuid) to authenticated;

revoke all on function public.redeem_shop_gift_card(uuid,text,uuid) from public, anon, authenticated;
grant execute on function public.redeem_shop_gift_card(uuid,text,uuid) to authenticated;

revoke all on function public.get_shop_customer_alerts(uuid) from public, anon, authenticated;
grant execute on function public.get_shop_customer_alerts(uuid) to authenticated;
