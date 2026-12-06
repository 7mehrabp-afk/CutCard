-- CUTCARD secure password recovery + required barber phone
alter table public.profiles add column if not exists phone text;

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.profiles(user_id,role,phone)
  values(new.id,'barber',nullif(trim(new.raw_user_meta_data->>'phone'),''))
  on conflict(user_id) do update
    set phone = coalesce(public.profiles.phone, excluded.phone);
  return new;
end;
$$;

create table if not exists public.password_recovery_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  email text not null,
  phone text not null,
  status text not null default 'waiting_email'
    check(status in ('waiting_email','email_sent','email_completed','manual_approved','manual_consumed','denied','expired')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  manual_code text,
  manual_code_expires_at timestamptz,
  manual_used_at timestamptz
);
create index if not exists password_recovery_requests_status_created_idx
  on public.password_recovery_requests(status,created_at desc);
alter table public.password_recovery_requests enable row level security;
revoke all on public.password_recovery_requests from anon, authenticated;

create or replace function public.create_password_recovery_request(p_email text,p_phone text)
returns void language plpgsql security definer set search_path = ''
as $$
declare v_user uuid; v_phone text;
begin
  select u.id, regexp_replace(coalesce(p.phone,''),'[^0-9]','','g')
    into v_user,v_phone
  from auth.users u join public.profiles p on p.user_id=u.id
  where lower(u.email)=lower(trim(p_email))
    and regexp_replace(coalesce(p.phone,''),'[^0-9]','','g') =
        regexp_replace(coalesce(p_phone,''),'[^0-9]','','g')
  limit 1;
  if v_user is null or length(v_phone)<8 then return; end if;
  update public.password_recovery_requests
    set status='expired',updated_at=now()
    where user_id=v_user and status in ('waiting_email','email_sent')
      and created_at < now()-interval '30 minutes';
  if exists(select 1 from public.password_recovery_requests
    where user_id=v_user and status in ('waiting_email','email_sent')
      and created_at > now()-interval '10 minutes') then return; end if;
  insert into public.password_recovery_requests(user_id,email,phone,status)
    values(v_user,lower(trim(p_email)),v_phone,'waiting_email');
end;
$$;

create or replace function public.mark_password_recovery_email_sent(p_email text,p_phone text)
returns void language plpgsql security definer set search_path = ''
as $$
begin
  update public.password_recovery_requests r
  set status='email_sent',updated_at=now()
  from auth.users u
  where r.user_id=u.id and lower(r.email)=lower(trim(p_email))
    and r.phone=regexp_replace(coalesce(p_phone,''),'[^0-9]','','g')
    and r.status='waiting_email' and r.created_at>now()-interval '15 minutes';
end;
$$;

create or replace function public.complete_password_recovery_email()
returns void language plpgsql security definer set search_path = ''
as $$
begin
  update public.password_recovery_requests
  set status='email_completed',updated_at=now()
  where user_id=auth.uid() and status='email_sent'
    and created_at>now()-interval '2 hours';
end;
$$;

create or replace function public.list_password_recovery_requests()
returns table(request_id uuid,user_id uuid,email text,phone text,status text,created_at timestamptz)
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  update public.password_recovery_requests r set status='expired',updated_at=now()
  where r.status in ('waiting_email','email_sent','manual_approved')
    and ((r.status='manual_approved' and r.manual_code_expires_at<now())
      or (r.status<>'manual_approved' and r.created_at<now()-interval '2 hours'));
  return query select r.id,r.user_id,r.email,r.phone,r.status,r.created_at
    from public.password_recovery_requests r
    where r.status in ('waiting_email','email_sent','email_completed','manual_approved','denied','expired')
    order by r.created_at desc limit 100;
end;
$$;

create or replace function public.approve_password_recovery_manual(p_request_id uuid)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_code text;
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  v_code=replace(gen_random_uuid()::text,'-','');
  update public.password_recovery_requests
    set status='manual_approved',manual_code=v_code,
        manual_code_expires_at=now()+interval '15 minutes',
        manual_used_at=null,updated_at=now()
    where id=p_request_id and status in ('waiting_email','email_sent');
  if not found then raise exception 'request_not_approvable'; end if;
  return v_code;
end;
$$;

create or replace function public.deny_password_recovery(p_request_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  update public.password_recovery_requests set status='denied',manual_code=null,updated_at=now()
    where id=p_request_id and status in ('waiting_email','email_sent','manual_approved');
end;
$$;

create or replace function public.consume_password_recovery_code(p_email text,p_phone text,p_code text)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare v_user uuid;
begin
  select r.user_id into v_user
  from public.password_recovery_requests r
  where lower(r.email)=lower(trim(p_email))
    and r.phone=regexp_replace(coalesce(p_phone,''),'[^0-9]','','g')
    and r.manual_code=p_code
    and r.status='manual_approved'
    and r.manual_code_expires_at>now()
    and r.manual_used_at is null
  for update;
  if v_user is null then raise exception 'invalid_or_expired_recovery_code'; end if;
  update public.password_recovery_requests
    set manual_used_at=now(),status='manual_consumed',manual_code=null,updated_at=now()
    where user_id=v_user and manual_code=p_code;
  return v_user;
end;
$$;

revoke all on function public.create_password_recovery_request(text,text) from public;
revoke all on function public.mark_password_recovery_email_sent(text,text) from public;
revoke all on function public.complete_password_recovery_email() from public;
revoke all on function public.list_password_recovery_requests() from public;
revoke all on function public.approve_password_recovery_manual(uuid) from public;
revoke all on function public.deny_password_recovery(uuid) from public;
revoke all on function public.consume_password_recovery_code(text,text,text) from public;
grant execute on function public.create_password_recovery_request(text,text) to anon,authenticated;
grant execute on function public.mark_password_recovery_email_sent(text,text) to anon,authenticated;
grant execute on function public.complete_password_recovery_email() to authenticated;
grant execute on function public.list_password_recovery_requests() to authenticated;
grant execute on function public.approve_password_recovery_manual(uuid) to authenticated;
grant execute on function public.deny_password_recovery(uuid) to authenticated;
grant execute on function public.consume_password_recovery_code(text,text,text) to service_role;
