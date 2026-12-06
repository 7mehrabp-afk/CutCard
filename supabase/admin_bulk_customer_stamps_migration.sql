-- CUTCARD: superadmin-only bulk add/remove loyalty stamps for testing.
-- Positive p_amount adds stamps; negative p_amount removes stamps.
-- Allow signed history entries for admin test adjustments (negative = removal).
alter table public.stamp_history drop constraint if exists stamp_history_amount_check;
alter table public.stamp_history add constraint stamp_history_amount_check check (amount <> 0);

create or replace function public.admin_add_customer_stamps(p_customer_id uuid,p_amount integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_goal integer; v_old_stamps integer; v_completed integer; v_total integer; v_new_stamps integer; v_new_completed integer;
begin
  if not public.is_super_admin() then raise exception 'admin_only'; end if;
  if p_amount is null or p_amount = 0 or abs(p_amount::bigint) > 10000 then raise exception 'invalid_stamp_amount'; end if;
  select s.stamp_goal,c.stamps,coalesce(c.completed_cards,0) into v_goal,v_old_stamps,v_completed
  from public.customers c join public.shops s on s.id=c.shop_id where c.id=p_customer_id for update of c;
  if not found then raise exception 'customer_not_found'; end if;
  if v_goal is null or v_goal<1 then raise exception 'invalid_stamp_goal'; end if;
  -- completed_cards already includes a card whose visible stamp row is full.
  -- Do not count that visible full row twice when calculating the effective total.
  v_total:=v_completed*v_goal+case when v_old_stamps>=v_goal then 0 else v_old_stamps end+p_amount;
  if v_total<0 then raise exception 'not_enough_stamps_to_remove'; end if;
  if v_total=0 then v_new_completed:=0;v_new_stamps:=0;
  elsif mod(v_total,v_goal)=0 then v_new_completed:=(v_total/v_goal)-1;v_new_stamps:=v_goal;
  else v_new_completed:=v_total/v_goal;v_new_stamps:=mod(v_total,v_goal); end if;
  update public.customers set stamps=v_new_stamps,completed_cards=v_new_completed where id=p_customer_id;
  insert into public.stamp_history(customer_id,amount) values(p_customer_id,p_amount);
  return jsonb_build_object('stamps',v_new_stamps,'completed_cards',v_new_completed,'amount',p_amount);
end; $$;
revoke all on function public.admin_add_customer_stamps(uuid,integer) from public;
grant execute on function public.admin_add_customer_stamps(uuid,integer) to authenticated;
