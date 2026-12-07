-- Remove the optional per-visit thank-you message feature from CUTCARD.
-- Run once in Supabase SQL Editor. Customer cards, stamps and history are preserved.

begin;

-- Restore the normal stamp function without message-queue work.
create or replace function public.add_customer_stamp(p_customer_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop_id uuid;
  v_amount integer;
  v_goal integer;
  v_old_stamps integer;
  v_total integer;
  v_new_stamps integer;
begin
  select c.shop_id, s.stamps_per_visit, s.stamp_goal, c.stamps
    into v_shop_id, v_amount, v_goal, v_old_stamps
  from public.customers c
  join public.shops s on s.id = c.shop_id
  where c.id = p_customer_id
    and s.is_active
    and (s.expires_at is null or s.expires_at > now())
  for update of c;

  if v_shop_id is null then
    raise exception 'subscription_inactive_or_customer_missing';
  end if;

  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = v_shop_id and m.user_id = auth.uid()
  )) then
    raise exception 'not_allowed';
  end if;

  v_total := (case when v_old_stamps >= v_goal then 0 else v_old_stamps end) + v_amount;
  v_new_stamps := case
    when v_total > 0 and mod(v_total, v_goal) = 0 then v_goal
    else mod(v_total, v_goal)
  end;

  update public.customers
  set stamps = v_new_stamps,
      completed_cards = coalesce(completed_cards, 0) + (v_total / v_goal)
  where id = p_customer_id;

  insert into public.stamp_history(customer_id, amount)
  values (p_customer_id, v_amount);

  return v_new_stamps;
end;
$$;

revoke all on function public.add_customer_stamp(uuid) from public;
grant execute on function public.add_customer_stamp(uuid) to authenticated;

drop function if exists public.consume_customer_thank_you_messages(uuid);
drop function if exists public.peek_customer_thank_you_messages(uuid);
drop function if exists public.ack_customer_thank_you_messages(uuid, integer);

alter table public.customers
  drop column if exists thank_you_order,
  drop column if exists thank_you_position,
  drop column if exists thank_you_pending;

commit;
