-- CUTCARD security hardening: enforce tenant isolation on core business tables.
-- Additive and idempotent. Does not delete or modify customer/shop data.
begin;

alter table public.shops enable row level security;
alter table public.customers enable row level security;
alter table public.stamp_history enable row level security;
alter table public.subscription_prices enable row level security;

-- Reassert the intended tenant-scoped read policies.
drop policy if exists "shops member read" on public.shops;
create policy "shops member read" on public.shops
for select to authenticated using (
  public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = shops.id and m.user_id = auth.uid()
  )
);

drop policy if exists "customers member read" on public.customers;
create policy "customers member read" on public.customers
for select to authenticated using (
  public.is_super_admin() or exists (
    select 1 from public.shop_members m
    where m.shop_id = customers.shop_id and m.user_id = auth.uid()
  )
);

drop policy if exists "stamp history member read" on public.stamp_history;
create policy "stamp history member read" on public.stamp_history
for select to authenticated using (
  public.is_super_admin() or exists (
    select 1
    from public.customers c
    join public.shop_members m on m.shop_id = c.shop_id
    where c.id = stamp_history.customer_id
      and m.user_id = auth.uid()
  )
);

drop policy if exists "prices authenticated read" on public.subscription_prices;
create policy "prices authenticated read" on public.subscription_prices
for select to authenticated using (true);

-- Browser clients may read only through the policies above; all writes stay in
-- the authorized SECURITY DEFINER RPCs.
revoke all on public.shops, public.customers, public.stamp_history, public.subscription_prices
from anon, authenticated;
grant select on public.shops, public.customers, public.stamp_history, public.subscription_prices
to authenticated;

commit;
