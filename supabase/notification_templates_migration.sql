-- CUTCARD: Super-admin-only editable push notification templates.
-- Run once in Supabase SQL Editor. Existing notification subscriptions and appointments are untouched.

create table if not exists public.notification_templates (
  template_key text primary key,
  title text not null,
  body text not null,
  default_title text not null,
  default_body text not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null,
  constraint notification_templates_key_check check (template_key in (
    'barber_new_request',
    'barber_confirmed',
    'barber_reminder',
    'customer_confirmed_online',
    'customer_confirmed_barber',
    'customer_reminder',
    'barber_local_new_request',
    'barber_local_reminder',
    'customer_local_confirmed',
    'customer_local_reminder'
  )),
  constraint notification_templates_title_length check (char_length(title) between 1 and 120),
  constraint notification_templates_body_length check (char_length(body) between 1 and 500)
);

alter table public.notification_templates enable row level security;
revoke all on public.notification_templates from anon, public;
grant select on public.notification_templates to anon, authenticated;
grant insert, update on public.notification_templates to authenticated;

drop policy if exists "notification templates super admin read" on public.notification_templates;
create policy "notification templates super admin read"
  on public.notification_templates for select to authenticated
  using (public.is_super_admin());

drop policy if exists "notification templates public read" on public.notification_templates;
create policy "notification templates public read"
  on public.notification_templates for select to anon, authenticated
  using (true);

drop policy if exists "notification templates super admin insert" on public.notification_templates;
create policy "notification templates super admin insert"
  on public.notification_templates for insert to authenticated
  with check (public.is_super_admin() and (updated_by is null or updated_by = auth.uid()));

drop policy if exists "notification templates super admin update" on public.notification_templates;
create policy "notification templates super admin update"
  on public.notification_templates for update to authenticated
  using (public.is_super_admin())
  with check (public.is_super_admin() and (updated_by is null or updated_by = auth.uid()));

insert into public.notification_templates
  (template_key,title,body,default_title,default_body)
values
 ('barber_new_request','درخواست نوبت جدید','{{customer_name}} برای {{service_name}} درخواست نوبت داده است.','درخواست نوبت جدید','{{customer_name}} برای {{service_name}} درخواست نوبت داده است.'),
 ('barber_confirmed','نوبت ثبت شد','نوبت {{customer_name}} برای {{date_time}} تأیید شد.','نوبت ثبت شد','نوبت {{customer_name}} برای {{date_time}} تأیید شد.'),
 ('barber_reminder','یادآوری نوبت','نوبت {{customer_name}} برای {{date_time}} نزدیک است.','یادآوری نوبت','نوبت {{customer_name}} برای {{date_time}} نزدیک است.'),
 ('customer_confirmed_online','نوبتت تأیید شد ✂️','درخواستت تأیید شد! آرایشگرت منتظرته دیر نکنی😉','نوبتت تأیید شد ✂️','درخواستت تأیید شد! آرایشگرت منتظرته دیر نکنی😉'),
 ('customer_confirmed_barber','یه وقت مخصوص برات ثبت شد ✂️💈','آرایشگرت ساعت {{date_time}} رو برات خالی کرده؛ یادت نره خودت رو سر وقت برسونی ✂️💈','یه وقت مخصوص برات ثبت شد ✂️💈','آرایشگرت ساعت {{date_time}} رو برات خالی کرده؛ یادت نره خودت رو سر وقت برسونی ✂️💈'),
 ('customer_reminder','یادآوری نوبت ✂️','حواست باشه! ✂️ فقط ۱۵ دقیقه تا نوبتت مونده، آرایشگرت منتظرته 😎','یادآوری نوبت ✂️','حواست باشه! ✂️ فقط ۱۵ دقیقه تا نوبتت مونده، آرایشگرت منتظرته 😎'),
 ('barber_local_new_request','درخواست نوبت جدید','{{customer_name}} · {{date_time}}','درخواست نوبت جدید','{{customer_name}} · {{date_time}}'),
 ('barber_local_reminder','یادآوری نوبت آرایشگاه','{{customer_name}} تا ۱۰ دقیقه دیگر نوبت دارد.','یادآوری نوبت آرایشگاه','{{customer_name}} تا ۱۰ دقیقه دیگر نوبت دارد.'),
 ('customer_local_confirmed','درخواستت تأیید شد!','آرایشگرت منتظرته 😉 {{date_time}} · {{service_name}}','درخواستت تأیید شد!','آرایشگرت منتظرته 😉 {{date_time}} · {{service_name}}'),
 ('customer_local_reminder','یادآوری نوبت شما','تا ۱۵ دقیقه دیگر نوبت {{service_name}} داری.','یادآوری نوبت شما','تا ۱۵ دقیقه دیگر نوبت {{service_name}} داری.')
on conflict (template_key) do nothing;
