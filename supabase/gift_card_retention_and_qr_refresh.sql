-- Keep redeemed gift cards visible in the barber panel for 24 hours, then hide them from the list.
-- Rows are intentionally retained in the database for history/audit; only the panel listing is filtered.
create or replace function public.list_shop_gift_cards(p_shop_id uuid)
returns table(
  id uuid, code text, gift_type text, amount bigint, service_name text,
  recipient_name text, recipient_phone text, gift_status text,
  expires_at timestamptz, created_at timestamptz, redeemed_at timestamptz,
  customer_id uuid, note text
)
language plpgsql stable security definer
set search_path to ''
as $function$
begin
  if auth.uid() is null or not (
    public.is_super_admin()
    or exists (
      select 1 from public.shop_members m
      where m.shop_id = p_shop_id and m.user_id = auth.uid()
    )
  ) then raise exception 'not_allowed'; end if;

  return query
  select g.id,g.code,g.gift_type,g.amount,g.service_name,g.recipient_name,g.recipient_phone,
    case when g.status='active' and g.expires_at is not null and g.expires_at<=now() then 'expired' else g.status end,
    g.expires_at,g.created_at,g.redeemed_at,g.customer_id,g.note
  from public.gift_cards g
  where g.shop_id=p_shop_id
    and (g.status <> 'redeemed' or g.redeemed_at is null or g.redeemed_at > now()-interval '1 day')
  order by g.created_at desc
  limit 100;
end;
$function$;
