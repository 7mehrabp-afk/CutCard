-- CUTCARD: reliable customer list for super-admins and assigned barbers
-- Run once in Supabase SQL Editor.

create or replace function public.list_shop_customers(p_shop_id uuid)
returns table (
  id uuid,
  name text,
  phone text,
  stamps integer,
  completed_cards integer,
  card_token uuid,
  profile_display_name text,
  profile_avatar text,
  profile_accent text,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'authentication_required';
  end if;

  if not public.is_super_admin() and not exists (
    select 1
    from public.shop_members m
    where m.shop_id = p_shop_id
      and m.user_id = auth.uid()
  ) then
    raise exception 'shop_access_denied';
  end if;

  return query
  select
    c.id,
    c.name,
    c.phone,
    c.stamps,
    c.completed_cards,
    c.card_token,
    c.profile_display_name,
    c.profile_avatar,
    c.profile_accent,
    c.created_at
  from public.customers c
  where c.shop_id = p_shop_id
  order by c.created_at asc;
end;
$$;

revoke all on function public.list_shop_customers(uuid) from public, anon;
grant execute on function public.list_shop_customers(uuid) to authenticated;
