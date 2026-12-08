-- CUTCARD public signup and recovery hardening
-- Applied directly to Supabase project pmyxvzpbcckdiryqdmfy on 2026-12-08.
-- Safe to re-run: these are CREATE OR REPLACE FUNCTION statements.
-- No customer, appointment, stamp, shop, or account rows are deleted or rewritten.

create or replace function public.check_barber_signup_duplicate(p_email text, p_phone text)
returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_phone text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
begin
  if length(v_email) < 3 or length(v_email) > 254
     or position('@' in v_email) < 2
     or length(v_phone) < 8 or length(v_phone) > 15 then
    return 'invalid';
  end if;

  if exists (select 1 from auth.users u where lower(u.email) = v_email)
     or exists (
       select 1
       from auth.users u
       left join public.profiles p on p.user_id = u.id
       where regexp_replace(
         coalesce(nullif(trim(p.phone), ''), nullif(trim(u.raw_user_meta_data->>'phone'), ''), ''),
         '[^0-9]', '', 'g'
       ) = v_phone
     ) then
    return 'unavailable';
  end if;

  return 'available';
end;
$function$;

create or replace function public.record_barber_signup_request(p_email text, p_phone text)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_id uuid;
  v_email text := lower(trim(coalesce(p_email, '')));
  v_phone text := trim(coalesce(p_phone, ''));
  v_phone_digits text;
  v_existing_email text;
  v_existing_phone text;
begin
  v_phone_digits := regexp_replace(v_phone, '[^0-9]', '', 'g');

  if length(v_email) < 3 or length(v_email) > 254
     or position('@' in v_email) < 2
     or length(v_phone) > 32
     or length(v_phone_digits) < 8 or length(v_phone_digits) > 15 then
    raise exception 'invalid_signup_details';
  end if;

  perform pg_advisory_xact_lock(hashtext('cutcard_signup_email'), hashtext(v_email));
  perform pg_advisory_xact_lock(hashtext('cutcard_signup_phone'), hashtext(v_phone_digits));

  select r.id, lower(r.email), regexp_replace(r.phone, '[^0-9]', '', 'g')
    into v_id, v_existing_email, v_existing_phone
  from public.barber_signup_requests r
  where r.status in ('pending', 'email_sent', 'needs_signup_retry')
    and (lower(r.email) = v_email
      or regexp_replace(r.phone, '[^0-9]', '', 'g') = v_phone_digits)
  order by r.created_at desc
  limit 1;

  if found then
    if v_existing_email = v_email and v_existing_phone = v_phone_digits then
      return v_id;
    end if;
    raise exception 'signup_request_already_received';
  end if;

  insert into public.barber_signup_requests(email, phone)
  values(v_email, v_phone)
  returning id into v_id;

  return v_id;
end;
$function$;

create or replace function public.create_password_recovery_request(p_email text, p_phone text)
returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid;
  v_phone text;
  v_email text := lower(trim(coalesce(p_email, '')));
  v_input_phone text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
begin
  -- Same result for unknown/mismatched details prevents account and phone enumeration.
  if length(v_email) < 3 or length(v_email) > 254
     or length(v_input_phone) < 8 or length(v_input_phone) > 15 then
    return true;
  end if;

  select u.id,
    regexp_replace(
      coalesce(nullif(trim(p.phone),''), nullif(trim(u.raw_user_meta_data->>'phone'),''), ''),
      '[^0-9]','','g'
    )
  into v_user,v_phone
  from auth.users u
  left join public.profiles p on p.user_id=u.id
  where lower(u.email)=v_email
  limit 1;

  if v_user is null or length(coalesce(v_phone,'')) < 8 or v_phone <> v_input_phone then
    return true;
  end if;

  update public.password_recovery_requests
  set status='expired',updated_at=now()
  where user_id=v_user
    and status in ('waiting_email','email_sent')
    and created_at < now()-interval '30 minutes';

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
  values(v_user,v_email,v_phone,'waiting_email');

  return true;
end;
$function$;


-- 2026-12-08: route public signup and recovery RPCs through the
-- Cloudflare Turnstile-verified turnstile-gateway Edge Function only.
-- The Edge Function calls these RPCs with the service_role key.
REVOKE ALL ON FUNCTION public.check_barber_signup_duplicate(text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_barber_signup_request(text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_password_recovery_request(text,text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.check_barber_signup_duplicate(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_barber_signup_request(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_password_recovery_request(text,text) TO service_role;


-- 2026-12-08: recovery-email status is also updated only through the
-- Turnstile-verified Edge Function gateway, never through a public RPC.
REVOKE ALL ON FUNCTION public.mark_password_recovery_email_sent(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_password_recovery_email_sent(text,text) TO service_role;
