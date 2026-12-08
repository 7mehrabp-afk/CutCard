-- CUTCARD salon analytics RPC. Additive only; no existing data is modified.
create or replace function public.get_shop_analytics(p_shop_id uuid,p_period text default 'month')
returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare
 v_timezone text := 'UTC'; v_today date; v_start_date date; v_end_date date;
 v_from timestamptz; v_to timestamptz; v_total integer:=0; v_completed integer:=0;
 v_confirmed integer:=0; v_pending integer:=0; v_cancelled integer:=0; v_no_show integer:=0;
 v_unique_customers integer:=0; v_new_customers integer:=0; v_returning_customers integer:=0;
 v_total_customers integer:=0; v_services jsonb:='[]'::jsonb; v_weekdays jsonb:='[]'::jsonb; v_hours jsonb:='[]'::jsonb;
begin
 if auth.uid() is null or not (public.is_super_admin() or exists(select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=auth.uid())) then raise exception 'not_allowed'; end if;
 if p_period is null or p_period not in ('today','week','month','year') then raise exception 'invalid_period'; end if;
 select coalesce((select z.name from public.appointment_settings s join pg_catalog.pg_timezone_names z on z.name=s.timezone where s.shop_id=p_shop_id limit 1),'UTC') into v_timezone;
 v_today:=(now() at time zone v_timezone)::date;
 if p_period='today' then v_start_date:=v_today;v_end_date:=v_today+1;
 elsif p_period='week' then v_start_date:=date_trunc('week',v_today::timestamp)::date;v_end_date:=v_start_date+7;
 elsif p_period='month' then v_start_date:=date_trunc('month',v_today::timestamp)::date;v_end_date:=(v_start_date+interval '1 month')::date;
 else v_start_date:=date_trunc('year',v_today::timestamp)::date;v_end_date:=(v_start_date+interval '1 year')::date; end if;
 v_from:=v_start_date::timestamp at time zone v_timezone;v_to:=v_end_date::timestamp at time zone v_timezone;
 select count(*)::integer,count(*) filter(where a.status='completed')::integer,count(*) filter(where a.status='confirmed')::integer,count(*) filter(where a.status='pending')::integer,count(*) filter(where a.status='cancelled')::integer,count(*) filter(where a.status='no_show')::integer
 into v_total,v_completed,v_confirmed,v_pending,v_cancelled,v_no_show
 from public.appointments a where a.shop_id=p_shop_id and a.starts_at>=v_from and a.starts_at<v_to;
 select count(*)::integer into v_total_customers from public.customers c where c.shop_id=p_shop_id;
 with period_visitors as (
  select distinct a.customer_id from public.appointments a where a.shop_id=p_shop_id and a.status='completed' and a.starts_at>=v_from and a.starts_at<v_to
 ), first_visits as (
  select a.customer_id,min(a.starts_at) first_visit from public.appointments a where a.shop_id=p_shop_id and a.status='completed' group by a.customer_id
 )
 select count(*)::integer,count(*) filter(where f.first_visit>=v_from and f.first_visit<v_to)::integer,count(*) filter(where f.first_visit<v_from)::integer
 into v_unique_customers,v_new_customers,v_returning_customers from period_visitors p join first_visits f on f.customer_id=p.customer_id;
 select coalesce(jsonb_agg(jsonb_build_object('name',x.service_name,'count',x.total) order by x.total desc),'[]'::jsonb) into v_services
 from (select coalesce(nullif(trim(a.service_name),''),'سایر') service_name,count(*)::integer total from public.appointments a where a.shop_id=p_shop_id and a.status='completed' and a.starts_at>=v_from and a.starts_at<v_to group by 1 order by 2 desc limit 5) x;
 select coalesce(jsonb_agg(jsonb_build_object('day',x.weekday_num,'count',x.total) order by x.weekday_num),'[]'::jsonb) into v_weekdays
 from (select extract(isodow from (a.starts_at at time zone v_timezone))::integer weekday_num,count(*)::integer total from public.appointments a where a.shop_id=p_shop_id and a.status='completed' and a.starts_at>=v_from and a.starts_at<v_to group by 1) x;
 select coalesce(jsonb_agg(jsonb_build_object('hour',x.hour_num,'count',x.total) order by x.hour_num),'[]'::jsonb) into v_hours
 from (select extract(hour from (a.starts_at at time zone v_timezone))::integer hour_num,count(*)::integer total from public.appointments a where a.shop_id=p_shop_id and a.status='completed' and a.starts_at>=v_from and a.starts_at<v_to group by 1) x;
 return jsonb_build_object('period',p_period,'timezone',v_timezone,'from_at',v_from,'to_at',v_to,'total_appointments',v_total,'completed',v_completed,'confirmed',v_confirmed,'pending',v_pending,'cancelled',v_cancelled,'no_show',v_no_show,'unique_customers',v_unique_customers,'new_customers',v_new_customers,'returning_customers',v_returning_customers,'total_customers',v_total_customers,'completion_rate',case when v_total>0 then round((v_completed::numeric/v_total::numeric)*100,1) else 0 end,'services',v_services,'weekdays',v_weekdays,'hours',v_hours);
end;
$function$;
revoke all on function public.get_shop_analytics(uuid,text) from public,anon,authenticated;
grant execute on function public.get_shop_analytics(uuid,text) to authenticated;