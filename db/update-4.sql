-- =====================================================================
--  MILLION — yangilash №4: bot xabarlari xavfsiz o'chiriladi
--  "Stolga yetkazdim" bosilgandan 5 daqiqa keyin o'chadi (shu vaqt ichida
--  "Bekor qilish" mumkin). Hisob yopilganda esa darhol o'chadi.
--  Supabase → SQL Editor → New query → shu faylni to'liq qo'ying → RUN
--  Mavjud ma'lumotlar O'CHMAYDI. Qayta ishga tushirsa ham xavfsiz.
--  (Avval update-3.sql ishga tushirilgan bo'lishi kerak)
-- =====================================================================

alter table public.tg_messages add column if not exists delete_after timestamptz;

create or replace function public._tg_process(p_order uuid default null) returns int
language plpgsql security definer set search_path = public as $$
declare m record; mid bigint; n int := 0;
begin
  for m in select * from public.tg_messages
           where (p_order is null or order_id = p_order) and (message_id is null or delete_requested)
  loop
    mid := m.message_id;
    if mid is null then
      begin
        select ((content::jsonb)->'result'->>'message_id')::bigint into mid
          from net._http_response where id = m.request_id and status_code = 200;
      exception when others then mid := null;
      end;
      if mid is not null then update public.tg_messages set message_id = mid where id = m.id; end if;
    end if;
    -- O'chirish vaqti kelganlarini o'chiramiz
    if m.delete_requested and (m.delete_after is null or m.delete_after <= now()) then
      if mid is not null then
        perform net.http_post(
          url := 'https://api.telegram.org/bot' || m.bot_token || '/deleteMessage',
          body := jsonb_build_object('chat_id', m.chat_id, 'message_id', mid),
          headers := '{"Content-Type": "application/json"}'::jsonb);
        delete from public.tg_messages where id = m.id;
        n := n + 1;
      elsif m.created_at < now() - interval '2 days' then
        delete from public.tg_messages where id = m.id;
      end if;
    end if;
  end loop;
  return n;
end $$;

-- "Stolga yetkazdim": 5 daqiqadan keyin o'chirishga belgilash
create or replace function public._tg_schedule_order(p_order uuid, p_minutes int default 5) returns timestamptz
language plpgsql security definer set search_path = public as $$
declare t timestamptz := now() + make_interval(mins => p_minutes);
begin
  update public.tg_messages set delete_requested = true, delete_after = t
    where order_id = p_order and not delete_requested;
  return t;
end $$;

drop function if exists public.waiter_picked_up(text, uuid);
create or replace function public.waiter_picked_up(p_pin text, p_order uuid) returns timestamptz
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  if not exists (select 1 from public.orders where id = p_order) then raise exception 'Hisob topilmadi'; end if;
  return public._tg_schedule_order(p_order);
end $$;

-- Hisob yopilganda / bekor qilinganda — darhol o'chirish
create or replace function public._tg_clear_order(p_order uuid) returns int
language plpgsql security definer set search_path = public as $$
begin
  update public.tg_messages set delete_requested = true, delete_after = null where order_id = p_order;
  return public._tg_process(p_order);
end $$;

-- Xato bosilgan bo'lsa — bekor qilish (hali o'chmagan xabarlar qaytadi)
create or replace function public.waiter_undo_picked_up(p_pin text, p_order uuid) returns int
language plpgsql security definer set search_path = public as $$
declare w public.waiters; n int;
begin
  w := public._waiter_by_pin(p_pin);
  update public.tg_messages set delete_requested = false, delete_after = null
    where order_id = p_order and delete_requested and delete_after > now();
  get diagnostics n = row_count;
  return n;
end $$;

drop function if exists public.admin_picked_up(uuid);
create or replace function public.admin_picked_up(p_order uuid) returns timestamptz
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  return public._tg_schedule_order(p_order);
end $$;

create or replace function public.admin_undo_picked_up(p_order uuid) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  update public.tg_messages set delete_requested = false, delete_after = null
    where order_id = p_order and delete_requested and delete_after > now();
  get diagnostics n = row_count;
  return n;
end $$;

-- Hisob holati: oshxonada turgan va o'chishi kutilayotgan xabarlar
create or replace function public._tg_info(p_order uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'kitchen_msgs', count(*) filter (where not delete_requested),
    'pending_delete', count(*) filter (where delete_requested and delete_after > now()),
    'delete_at', max(delete_after) filter (where delete_requested and delete_after > now()))
  from public.tg_messages where order_id = p_order;
$$;

create or replace function public.waiter_table_order(p_pin text, p_table int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return (select to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id)) || public._tg_info(o.id)
    from public.orders o
    where o.type = 'dine-in' and o.table_no = p_table and o.status in ('new', 'cooking', 'ready'));
end $$;

-- Ilovalar so'rov yuborganda ham vaqti kelgan xabarlar o'chiriladi (pg_cron bo'lmasa ham ishlaydi)
create or replace function public.waiter_open_tables(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  perform public._tg_process();
  return coalesce((select jsonb_agg(jsonb_build_object('table_no', table_no, 'total', total, 'waiter_name', waiter_name))
    from public.orders where type = 'dine-in' and status in ('new', 'cooking', 'ready')), '[]'::jsonb);
end $$;

create or replace function public.admin_orders(p_date date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  perform public._tg_process();
  return coalesce((
    select jsonb_agg(to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id)) || public._tg_info(o.id)
      order by o.created_at desc)
    from public.orders o
    where p_date is null or (o.created_at at time zone 'Asia/Tashkent')::date = p_date
  ), '[]'::jsonb);
end $$;

revoke execute on function public._tg_schedule_order(uuid, int), public._tg_info(uuid), public._tg_process(uuid) from public, anon, authenticated;
grant execute on function public.waiter_picked_up(text, uuid) to anon, authenticated;
grant execute on function public.waiter_undo_picked_up(text, uuid) to anon, authenticated;
grant execute on function public.admin_picked_up(uuid) to authenticated;
grant execute on function public.admin_undo_picked_up(uuid) to authenticated;

select 'MILLION yangilandi ✅ (xabarlar 5 daqiqadan keyin o''chadi)' as natija;
