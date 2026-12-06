-- CUTCARD: barber self-service profile
alter table public.profiles
  add column if not exists barber_display_name text,
  add column if not exists barber_avatar text not null default 'man',
  add column if not exists barber_accent text not null default '#c49a55';

create or replace function public.get_my_barber_profile()
returns table(display_name text, avatar text, accent text)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1 from public.profiles p
    where p.user_id = auth.uid()
      and p.role = 'barber'
      and p.approval_status = 'approved'
  ) then
    raise exception 'barber_only';
  end if;

  return query
  select coalesce(p.barber_display_name, s.manager_name, ''),
         coalesce(p.barber_avatar, 'man'),
         coalesce(p.barber_accent, '#c49a55')
  from public.profiles p
  left join public.shop_members sm on sm.user_id = p.user_id and sm.member_role = 'owner'
  left join public.shops s on s.id = sm.shop_id
  where p.user_id = auth.uid()
  order by s.created_at asc
  limit 1;
end;
$$;

create or replace function public.update_my_barber_profile(
  p_display_name text,
  p_avatar text,
  p_accent text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_allowed_avatars text[] := array[
    'woman1','woman2','girl','boy','youngman','man','beard',
    'oldman','oldwoman','mafia1','mafia2','mafia3',
    'woman3','woman4','youngwoman','grandma','younggirl','womanbusiness','womanhijab'
  ];
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null or not exists (
    select 1 from public.profiles p
    where p.user_id = v_user_id
      and p.role = 'barber'
      and p.approval_status = 'approved'
  ) then
    raise exception 'barber_only';
  end if;

  if length(trim(coalesce(p_display_name,''))) < 2 or length(trim(p_display_name)) > 40 then
    raise exception 'invalid_display_name';
  end if;
  if not (p_avatar = any(v_allowed_avatars)) then
    raise exception 'invalid_avatar';
  end if;
  if p_accent !~ '^#[0-9A-Fa-f]{6}$' then
    raise exception 'invalid_accent';
  end if;

  update public.profiles
  set barber_display_name = trim(p_display_name),
      barber_avatar = p_avatar,
      barber_accent = p_accent
  where user_id = v_user_id;

  update public.shops s
  set manager_name = trim(p_display_name)
  from public.shop_members sm
  where sm.shop_id = s.id
    and sm.user_id = v_user_id
    and sm.member_role = 'owner';
end;
$$;

revoke all on function public.get_my_barber_profile() from public;
revoke all on function public.update_my_barber_profile(text,text,text) from public;
grant execute on function public.get_my_barber_profile() to authenticated;
grant execute on function public.update_my_barber_profile(text,text,text) to authenticated;
