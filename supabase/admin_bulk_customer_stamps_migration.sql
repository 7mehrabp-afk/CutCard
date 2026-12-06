-- CUTCARD: superadmin-only bulk loyalty stamps for testing cards.
create or replace function public.admin_add_customer_stamps(
  p_customer_id uuid,
  p_amount integer
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_goal integer;
  v_old_stamps integer;
  v_total integer;
  v_new_stamps integer;
  v_completed_add integer;
  v_new_completed integer;
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  if p_amount is null or p_amount < 1 or p_amount > 10000 then
    raise exception 'invalid_stamp_amount';
  end if;

  select s.stamp_goal, c.stamps into v_goal, v_old_stamps
  from public.customers c
  join public.shops s on s.id = c.shop_id
  where c.id = p_customer_id
  for update of c;

  if not found then raise exception 'customer_not_found'; end if;
  if v_goal is null or v_goal < 1 then raise exception 'invalid_stamp_goal'; end if;

  v_total := (case when v_old_stamps >= v_goal then 0 else v_old_stamps end) + p_amount;
  v_completed_add := v_total / v_goal;
  v_new_stamps := case
    when v_total > 0 and mod(v_total, v_goal) = 0 then v_goal
    else mod(v_total, v_goal)
  end;

  update public.customers
  set stamps = v_new_stamps,
      completed_cards = coalesce(completed_cards, 0) + v_completed_add
  where id = p_customer_id
  returning completed_cards into v_new_completed;

  insert into public.stamp_history(customer_id, amount)
  values (p_customer_id, p_amount);

  return jsonb_build_object('stamps',v_new_stamps,'completed_cards',v_new_completed,'added',p_amount);
end;
$$;

revoke all on function public.admin_add_customer_stamps(uuid, integer) from public;
grant execute on function public.admin_add_customer_stamps(uuid, integer) to authenticated;
