-- CUTCARD: secure customer deletion (shop owner / platform superadmin only)
create or replace function public.delete_customer(p_customer_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop_id uuid;
begin
  select c.shop_id into v_shop_id
  from public.customers c
  where c.id = p_customer_id;

  if v_shop_id is null then
    raise exception 'customer_not_found';
  end if;

  if not (
    public.is_super_admin()
    or exists (
      select 1
      from public.shop_members m
      where m.shop_id = v_shop_id
        and m.user_id = auth.uid()
    )
  ) then
    raise exception 'not_allowed';
  end if;

  delete from public.stamp_history
  where customer_id = p_customer_id;

  delete from public.customers
  where id = p_customer_id
    and shop_id = v_shop_id;
end;
$$;

revoke all on function public.delete_customer(uuid) from public;
grant execute on function public.delete_customer(uuid) to authenticated;
