-- CUTCARD: barber last-seen tracking
alter table public.profiles
  add column if not exists last_seen_at timestamptz;

create or replace function public.touch_barber_last_seen()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  update public.profiles
  set last_seen_at = now()
  where user_id = auth.uid()
    and role = 'barber'
    and approval_status = 'approved';
end;
$$;

create or replace function public.list_barber_accounts()
returns table(
  user_id uuid,
  email text,
  phone text,
  created_at timestamptz,
  shop_count bigint,
  last_seen_at timestamptz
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
    count(distinct m.shop_id) filter (where m.member_role = 'owner')::bigint,
    p.last_seen_at::timestamptz
  from auth.users u
  join public.profiles p on p.user_id = u.id
  left join public.shop_members m on m.user_id = u.id
  where p.role = 'barber'
    and p.approval_status = 'approved'
  group by u.id, u.email, p.phone, u.raw_user_meta_data, u.created_at, p.last_seen_at
  order by u.created_at desc;
end;
$$;

revoke all on function public.touch_barber_last_seen() from public;
grant execute on function public.touch_barber_last_seen() to authenticated;
revoke all on function public.list_barber_accounts() from public;
grant execute on function public.list_barber_accounts() to authenticated;
