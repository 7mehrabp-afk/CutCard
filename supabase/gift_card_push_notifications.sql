alter table public.notification_templates drop constraint notification_templates_key_check;
alter table public.notification_templates add constraint notification_templates_key_check
check (template_key = any (array[
  'barber_new_request','barber_confirmed','barber_reminder','customer_confirmed_online',
  'customer_confirmed_barber','customer_reminder','barber_local_new_request',
  'barber_local_reminder','customer_local_confirmed','customer_local_reminder',
  'customer_gift_received'
]::text[]));

create or replace function public._cutcard_dispatch_push(p_shop_id uuid,p_appointment_id uuid,p_event_type text)
returns void language plpgsql security definer set search_path=''
as $function$
declare v_url text;v_secret text;v_body jsonb;
begin
 select decrypted_secret into v_url from vault.decrypted_secrets where name='cutcard_push_function_url' limit 1;
 select decrypted_secret into v_secret from vault.decrypted_secrets where name='cutcard_push_secret' limit 1;
 if v_url is null or v_secret is null then raise warning 'CUTCARD push Vault secrets are not configured; event was not dispatched.';return;end if;
 if p_event_type='gift_received' then
  v_body:=jsonb_build_object('shop_id',p_shop_id,'gift_card_id',p_appointment_id,'event_type',p_event_type);
 else
  v_body:=jsonb_build_object('shop_id',p_shop_id,'appointment_id',p_appointment_id,'event_type',p_event_type);
 end if;
 perform net.http_post(url:=v_url,headers:=jsonb_build_object('Content-Type','application/json','x-cutcard-push-secret',v_secret),body:=v_body);
end;
$function$;

create or replace function public.create_shop_gift_card(
 p_shop_id uuid,p_gift_type text,p_amount bigint default null,p_service_name text default null,
 p_customer_id uuid default null,p_recipient_name text default null,p_recipient_phone text default null,
 p_expires_at timestamptz default null,p_note text default null
)
returns table(gift_card_id uuid,gift_code text)
language plpgsql security definer set search_path=''
as $function$
declare v_code text;v_id uuid;v_name text:=nullif(trim(coalesce(p_recipient_name,'')),'');v_phone text:=nullif(trim(coalesce(p_recipient_phone,'')),'');v_service text:=nullif(trim(coalesce(p_service_name,'')),'');v_note text:=nullif(trim(coalesce(p_note,'')),'');
begin
 if auth.uid() is null or not(public.is_super_admin() or exists(select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid())) then raise exception 'not_allowed';end if;
 if p_gift_type is null or p_gift_type not in('credit','service') then raise exception 'invalid_gift_type';end if;
 if p_expires_at is not null and p_expires_at<=now() then raise exception 'invalid_expiry';end if;
 if v_name is not null and char_length(v_name)>80 then raise exception 'recipient_name_too_long';end if;
 if v_phone is not null and char_length(v_phone)>30 then raise exception 'recipient_phone_too_long';end if;
 if v_note is not null and char_length(v_note)>250 then raise exception 'gift_note_too_long';end if;
 if p_customer_id is not null then
  select coalesce(v_name,c.name),coalesce(v_phone,c.phone) into v_name,v_phone from public.customers c where c.id=p_customer_id and c.shop_id=p_shop_id;
  if not found then raise exception 'customer_not_in_shop';end if;
 elsif v_name is null then raise exception 'recipient_required';end if;
 if p_gift_type='credit' then
  if p_amount is null or p_amount<1000 or p_amount>1000000000 or v_service is not null then raise exception 'invalid_gift_amount';end if;
 else
  if v_service is null or char_length(v_service)>100 or p_amount is not null then raise exception 'invalid_gift_service';end if;
 end if;
 loop
  v_code:='CUT-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
  exit when not exists(select 1 from public.gift_cards g where g.code=v_code);
 end loop;
 insert into public.gift_cards(shop_id,customer_id,code,gift_type,amount,service_name,recipient_name,recipient_phone,note,expires_at,created_by)
 values(p_shop_id,p_customer_id,v_code,p_gift_type,case when p_gift_type='credit' then p_amount else null end,case when p_gift_type='service' then v_service else null end,v_name,v_phone,v_note,p_expires_at,auth.uid())
 returning id into v_id;
 if p_customer_id is not null then
  begin perform public._cutcard_dispatch_push(p_shop_id,v_id,'gift_received');
  exception when others then raise warning 'Gift card was created, but push dispatch failed: %',sqlerrm;end;
 end if;
 return query select v_id,v_code;
end;
$function$;

insert into public.notification_templates(template_key,title,body,default_title,default_body)
values('customer_gift_received','🎁 وای! یه کارت هدیه برات اومده!','تبریک {{customer_name}}! 🎉 یه هدیه ویژه از {{shop_name}} دریافت کردی؛ هر وقت خواستی می‌تونی ازش استفاده کنی. 🎁✨','🎁 کارت هدیه‌ات رسید!','تبریک {{customer_name}}! یه هدیه ویژه از {{shop_name}} دریافت کردی؛ هر وقت خواستی می‌تونی ازش استفاده کنی. 🎁✨')
on conflict(template_key) do nothing;