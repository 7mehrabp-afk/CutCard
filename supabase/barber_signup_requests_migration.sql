-- CUTCARD: retain barber signup attempts even when Supabase confirmation email is rate-limited.
create table if not exists public.barber_signup_requests (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  phone text not null,
  user_id uuid unique references auth.users(id) on delete set null,
  status text not null default 'pending'
    check (status in ('pending','email_sent','approved','rejected','needs_signup_retry')),
  email_attempted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists barber_signup_requests_status_created_idx
  on public.barber_signup_requests(status, created_at desc);

alter table public.barber_signup_requests enable row level security;
revoke all on public.barber_signup_requests from anon, authenticated;

create or replace function public.record_barber_signup_request(p_email text,p_phone text)
returns uuid
language plpgsql security definer set search_path=''
as $$
declare v_id uuid;
begin
  if nullif(trim(p_email),'') is null or nullif(trim(p_phone),'') is null
     or length(regexp_replace(p_phone,'[^0-9]','','g')) < 8 then
    raise exception 'invalid_signup_details';
  end if;
  insert into public.barber_signup_requests(email,phone)
  values(lower(trim(p_email)),trim(p_phone))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.attach_barber_signup_request(p_request_id uuid)
returns void
language plpgsql security definer set search_path=''
as $$
declare v_email text; v_phone text;
begin
  select lower(email),raw_user_meta_data->>'phone' into v_email,v_phone
  from auth.users where id=auth.uid();
  if v_email is null then raise exception 'auth_user_missing'; end if;
  if not exists (
    select 1 from public.profiles p
    where p.user_id=auth.uid()
      and regexp_replace(coalesce(p.phone,''),'[^0-9]','','g') =
          regexp_replace(v_phone,'[^0-9]','','g')
  ) then
    -- Signup trigger may not have populated profile yet; auth metadata is the fallback.
    if not exists (
      select 1 from auth.users u
      where u.id=auth.uid()
        and regexp_replace(coalesce(u.raw_user_meta_data->>'phone',''),'[^0-9]','','g') =
            regexp_replace(v_phone,'[^0-9]','','g')
    ) then raise exception 'signup_phone_mismatch'; end if;
  end if;
  update public.barber_signup_requests
  set user_id=auth.uid(),status='email_sent',email_attempted_at=coalesce(email_attempted_at,now()),updated_at=now()
  where id=p_request_id and email=v_email and user_id is null;
  if not found and not exists(select 1 from public.barber_signup_requests where id=p_request_id and user_id=auth.uid()) then
    raise exception 'signup_request_not_found';
  end if;
end $$;

drop function if exists public.list_pending_barber_requests();
create function public.list_pending_barber_requests()
returns table(user_id uuid,email text,created_at timestamptz,phone text,request_id uuid,status text,email_confirmed boolean)
language plpgsql security definer set search_path=''
as $$
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  return query
  select coalesce(r.user_id,u.id),r.email,r.created_at,r.phone,r.id,r.status,
         coalesce(u.email_confirmed_at is not null,false)
  from public.barber_signup_requests r
  left join auth.users u on (u.id=r.user_id or lower(u.email)=r.email)
  where r.status in ('pending','email_sent','needs_signup_retry')
  order by r.created_at asc;
end $$;

create or replace function public.set_barber_signup_request_status(p_request_id uuid,p_status text)
returns void
language plpgsql security definer set search_path=''
as $$
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  if p_status not in ('rejected') then raise exception 'invalid_status'; end if;
  update public.barber_signup_requests set status=p_status,updated_at=now()
  where id=p_request_id and status in ('pending','email_sent','needs_signup_retry');
  if not found then raise exception 'signup_request_not_found'; end if;
end $$;

grant execute on function public.record_barber_signup_request(text,text) to anon,authenticated;
grant execute on function public.attach_barber_signup_request(uuid) to authenticated;
grant execute on function public.list_pending_barber_requests() to authenticated;
grant execute on function public.set_barber_signup_request_status(uuid,text) to authenticated;
