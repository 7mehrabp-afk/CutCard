-- CUTCARD: fix silent password-recovery logging failures
-- Run this migration once in Supabase SQL Editor.
drop function if exists public.create_password_recovery_request(text,text);

create function public.create_password_recovery_request(p_email text,p_phone text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid;
  v_phone text;
begin
  select
    u.id,
    regexp_replace(
      coalesce(nullif(trim(p.phone),''), nullif(trim(u.raw_user_meta_data->>'phone'),''), ''),
      '[^0-9]','','g'
    )
  into v_user,v_phone
  from auth.users u
  left join public.profiles p on p.user_id=u.id
  where lower(u.email)=lower(trim(p_email))
  limit 1;

  if v_user is null
     or length(coalesce(v_phone,'')) < 8
     or v_phone <> regexp_replace(coalesce(p_phone,''),'[^0-9]','','g') then
    return false;
  end if;

  update public.password_recovery_requests
  set status='expired',updated_at=now()
  where user_id=v_user
    and status in ('waiting_email','email_sent')
    and created_at < now()-interval '30 minutes';

  -- A recent request already in the admin queue counts as recorded.
  if exists (
    select 1
    from public.password_recovery_requests
    where user_id=v_user
      and status in ('waiting_email','email_sent')
      and created_at > now()-interval '10 minutes'
  ) then
    return true;
  end if;

  insert into public.password_recovery_requests(user_id,email,phone,status)
  values(v_user,lower(trim(p_email)),v_phone,'waiting_email');

  return true;
end;
$$;

revoke all on function public.create_password_recovery_request(text,text) from public;
grant execute on function public.create_password_recovery_request(text,text) to anon,authenticated;
