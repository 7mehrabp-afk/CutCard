-- CUTCARD: permanent deletion of a barber account and all account-owned data.
-- Run once in Supabase SQL Editor.

create or replace function public.list_barber_accounts()
returns table(
  user_id uuid,
  email text,
  phone text,
  created_at timestamptz,
  shop_count bigint
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  return query
  select
    u.id,
    coalesce(u.email, ''),
    coalesce(p.phone, u.raw_user_meta_data->>'phone', ''),
    u.created_at,
    count(distinct m.shop_id) filter (where m.member_role = 'owner')
  from auth.users u
  join public.profiles p on p.user_id = u.id
  left join public.shop_members m on m.user_id = u.id
  where p.role = 'barber'
    and p.approval_status = 'approved'
  group by u.id, u.email, p.phone, u.raw_user_meta_data, u.created_at
  order by u.created_at desc;
end;
$$;

create or replace function public.delete_barber_account(p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_email text;
  v_role text;
  v_shop_ids uuid[];
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  select u.email, p.role
    into v_email, v_role
  from auth.users u
  join public.profiles p on p.user_id = u.id
  where u.id = p_user_id
  for update of u;

  if v_role is null then
    raise exception 'barber_account_not_found';
  end if;

  if v_role <> 'barber' then
    raise exception 'cannot_delete_admin_account';
  end if;

  select coalesce(array_agg(m.shop_id), array[]::uuid[])
    into v_shop_ids
  from public.shop_members m
  where m.user_id = p_user_id
    and m.member_role = 'owner';

  -- Remove customer stamp history and customer cards from shops owned by this barber.
  delete from public.stamp_history h
  using public.customers c
  where h.customer_id = c.id
    and c.shop_id = any(v_shop_ids);

  delete from public.customers c
  where c.shop_id = any(v_shop_ids);

  -- Remove the barber's owned shops (shop_members is configured to cascade).
  delete from public.shops s
  where s.id = any(v_shop_ids);

  -- Remove any remaining memberships in shared shops.
  delete from public.shop_members
  where user_id = p_user_id;

  -- Remove signup and recovery request records associated with this identity.
  if to_regclass('public.barber_signup_requests') is not null then
    execute 'delete from public.barber_signup_requests where user_id = $1 or lower(email) = lower($2)'
      using p_user_id, v_email;
  end if;

  if to_regclass('public.password_recovery_requests') is not null then
    execute 'delete from public.password_recovery_requests where user_id = $1'
      using p_user_id;
  end if;

  -- Auth deletion cascades the profile and invalidates every active session.
  delete from auth.users
  where id = p_user_id;

  if not found then
    raise exception 'auth_user_delete_failed';
  end if;
end;
$$;

revoke all on function public.list_barber_accounts() from public;
revoke all on function public.delete_barber_account(uuid) from public;
grant execute on function public.list_barber_accounts() to authenticated;
grant execute on function public.delete_barber_account(uuid) to authenticated;
