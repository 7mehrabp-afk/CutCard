-- CUTCARD barber application and manual approval
-- New email-verified accounts remain pending until the super admin approves them.
alter table public.profiles
  add column if not exists approval_status text not null default 'pending'
  check (approval_status in ('pending','approved','rejected'));

-- Preserve access for the existing super admin and barbers who already have a shop.
update public.profiles p
set approval_status = 'approved'
where p.role = 'super_admin'
   or exists (select 1 from public.shop_members m where m.user_id = p.user_id);

create or replace function public.my_barber_approval_status()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select p.approval_status from public.profiles p where p.user_id = auth.uid()),
    'pending'
  );
$$;

create or replace function public.list_pending_barber_requests()
returns table(user_id uuid, email text, created_at timestamptz)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  return query
  select u.id, u.email::text, u.created_at
  from auth.users u
  join public.profiles p on p.user_id = u.id
  where p.role = 'barber'
    and p.approval_status = 'pending'
    and u.email_confirmed_at is not null
  order by u.created_at asc;
end;
$$;

create or replace function public.approve_barber_request(p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  if not exists (
    select 1 from auth.users u
    where u.id = p_user_id and u.email_confirmed_at is not null
  ) then
    raise exception 'email_not_verified';
  end if;

  update public.profiles
  set approval_status = 'approved'
  where user_id = p_user_id and role = 'barber';

  if not found then
    raise exception 'barber_request_not_found';
  end if;
end;
$$;

-- Only an approved barber can be assigned a new shop/subscription.
create or replace function public.create_shop(
  p_name text,
  p_manager text,
  p_phone text,
  p_plan_months integer,
  p_price bigint,
  p_barber_email text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop_id uuid;
  v_user_id uuid;
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  if p_plan_months not in (1,2,3,6,12) then
    raise exception 'invalid_plan';
  end if;

  select u.id into v_user_id
  from auth.users u
  join public.profiles p on p.user_id = u.id
  where lower(u.email) = lower(trim(p_barber_email))
    and u.email_confirmed_at is not null
    and p.role = 'barber'
    and p.approval_status = 'approved'
  limit 1;

  if v_user_id is null then
    raise exception 'barber_not_approved_or_email_unverified';
  end if;

  insert into public.shops(name,manager_name,phone,plan_months,price,expires_at)
  values (
    trim(p_name),
    nullif(trim(p_manager),''),
    nullif(trim(p_phone),''),
    p_plan_months,
    p_price,
    now() + make_interval(days => p_plan_months * 30)
  )
  returning id into v_shop_id;

  insert into public.shop_members(shop_id,user_id,member_role)
  values(v_shop_id,v_user_id,'owner');

  return v_shop_id;
end;
$$;

revoke all on function public.my_barber_approval_status() from public;
revoke all on function public.list_pending_barber_requests() from public;
revoke all on function public.approve_barber_request(uuid) from public;
grant execute on function public.my_barber_approval_status() to authenticated;
grant execute on function public.list_pending_barber_requests() to authenticated;
grant execute on function public.approve_barber_request(uuid) to authenticated;
