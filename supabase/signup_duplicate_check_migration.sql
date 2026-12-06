-- CUTCARD: block duplicate barber registrations before creating another request or sending email.
create or replace function public.check_barber_signup_duplicate(p_email text, p_phone text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_phone text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
begin
  if v_email = '' or length(v_phone) < 8 then
    raise exception 'invalid_signup_details';
  end if;

  if exists (
    select 1
    from auth.users u
    where lower(u.email) = v_email
  ) then
    return 'email_exists';
  end if;

  if exists (
    select 1
    from auth.users u
    left join public.profiles p on p.user_id = u.id
    where regexp_replace(
      coalesce(nullif(trim(p.phone), ''), nullif(trim(u.raw_user_meta_data->>'phone'), ''), ''),
      '[^0-9]', '', 'g'
    ) = v_phone
  ) then
    return 'phone_exists';
  end if;

  return 'available';
end;
$$;

revoke all on function public.check_barber_signup_duplicate(text, text) from public;
grant execute on function public.check_barber_signup_duplicate(text, text) to anon, authenticated;
