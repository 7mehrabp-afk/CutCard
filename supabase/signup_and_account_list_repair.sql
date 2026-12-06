-- CUTCARD repair: recover pending signup requests and keep pending accounts out of the deletion list.
-- Run once in Supabase SQL Editor.

create or replace function public.list_pending_barber_requests()
returns table(
  user_id uuid,
  email text,
  created_at timestamptz,
  phone text,
  request_id uuid,
  status text,
  email_confirmed boolean
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_super_admin() then
    raise exception 'admin_only';
  end if;

  -- Recover a pending barber account if signup succeeded but its request row was missing.
  insert into public.barber_signup_requests(email, phone, user_id, status, created_at, updated_at)
  select
    lower(u.email),
    coalesce(nullif(trim(p.phone), ''), nullif(trim(u.raw_user_meta_data->>'phone'), ''), 'ثبت نشده'),
    u.id,
    'pending',
    coalesce(u.created_at, now()),
    now()
  from auth.users u
  join public.profiles p on p.user_id = u.id
  where p.role = 'barber'
    and coalesce(p.approval_status, 'pending') = 'pending'
    and u.email is not null
    and not exists (
      select 1
      from public.barber_signup_requests r
      where lower(r.email) = lower(u.email)
    )
  on conflict do nothing;

  return query
  select
    coalesce(r.user_id, u.id)::uuid,
    r.email::text,
    r.created_at::timestamptz,
    r.phone::text,
    r.id::uuid,
    r.status::text,
    coalesce(u.email_confirmed_at is not null, false)::boolean
  from public.barber_signup_requests r
  left join auth.users u on (u.id = r.user_id or lower(u.email) = lower(r.email))
  where r.status in ('pending', 'email_sent', 'needs_signup_retry')
  order by r.created_at asc;
end;
$$;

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
    u.id::uuid,
    coalesce(u.email, '')::text,
    coalesce(p.phone, u.raw_user_meta_data->>'phone', '')::text,
    u.created_at::timestamptz,
    count(distinct m.shop_id) filter (where m.member_role = 'owner')::bigint
  from auth.users u
  join public.profiles p on p.user_id = u.id
  left join public.shop_members m on m.user_id = u.id
  where p.role = 'barber'
    and p.approval_status = 'approved'
  group by u.id, u.email, p.phone, u.raw_user_meta_data, u.created_at
  order by u.created_at desc;
end;
$$;

revoke all on function public.list_pending_barber_requests() from public;
revoke all on function public.list_barber_accounts() from public;
grant execute on function public.list_pending_barber_requests() to authenticated;
grant execute on function public.list_barber_accounts() to authenticated;
