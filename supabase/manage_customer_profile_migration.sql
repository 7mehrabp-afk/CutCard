-- CUTCARD: allow super admins and approved shop barbers to edit customer identity/profile.
-- Run once in Supabase SQL Editor.

create or replace function public.manage_customer_profile(
  p_customer_id uuid,
  p_name text,
  p_profile_display_name text,
  p_profile_avatar text,
  p_profile_accent text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_name text := trim(coalesce(p_name, ''));
  v_display_name text := trim(coalesce(p_profile_display_name, ''));
  v_avatar text := coalesce(p_profile_avatar, '');
  v_accent text := coalesce(p_profile_accent, '');
begin
  if v_user_id is null then
    raise exception 'authentication_required';
  end if;

  if length(v_name) < 1 or length(v_name) > 80 then
    raise exception 'invalid_customer_name';
  end if;

  if length(v_display_name) < 1 or length(v_display_name) > 24 then
    raise exception 'invalid_profile_display_name';
  end if;

  if v_avatar not in (
    'woman1','woman2','girl','younggirl','youngwoman','womanbusiness',
    'womanhijab','boy','youngman','man','beard','oldman','oldwoman',
    'mafia1','mafia2','mafia3','woman3','woman4','grandma'
  ) then
    raise exception 'invalid_avatar';
  end if;

  if v_accent not in ('#c49a55','#87965b','#6f9fa1','#a87991','#7186ad','#bd8060') then
    raise exception 'invalid_profile_color';
  end if;

  update public.customers c
  set name = v_name,
      profile_display_name = v_display_name,
      profile_avatar = v_avatar,
      profile_accent = v_accent,
      profile_completed_at = coalesce(c.profile_completed_at, now())
  where c.id = p_customer_id
    and (
      exists (
        select 1
        from public.profiles admin_profile
        where admin_profile.user_id = v_user_id
          and admin_profile.role = 'super_admin'
      )
      or exists (
        select 1
        from public.profiles barber_profile
        join public.shop_members sm on sm.user_id = barber_profile.user_id
        where barber_profile.user_id = v_user_id
          and barber_profile.role = 'barber'
          and barber_profile.approval_status = 'approved'
          and sm.shop_id = c.shop_id
      )
    );

  if not found then
    raise exception 'customer_not_found_or_access_denied';
  end if;

  return true;
end;
$$;

revoke all on function public.manage_customer_profile(uuid,text,text,text,text) from public;
grant execute on function public.manage_customer_profile(uuid,text,text,text,text) to authenticated;
