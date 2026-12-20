-- =====================================================================
--  MILLION — yangilash №3: olingan buyurtmalar Telegram botdan o'chadi
--  Supabase → SQL Editor → New query → shu faylni to'liq qo'ying → RUN
--  Mavjud ma'lumotlar O'CHMAYDI. Qayta ishga tushirsa ham xavfsiz.
--  (Avval update-1.sql va update-2.sql ishga tushirilgan bo'lishi kerak)
-- =====================================================================

-- Oshxonaga yuborilgan har bir xabarni eslab qolamiz (keyin o'chirish uchun)
create table if not exists public.tg_messages (
  id bigserial primary key,
  order_id uuid not null references public.orders(id) on delete cascade,
  request_id bigint not null,
  chat_id text not null,
  bot_token text not null,
  message_id bigint,
  delete_requested boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists tg_messages_order_idx on public.tg_messages (order_id);
alter table public.tg_messages enable row level security;
revoke all on public.tg_messages from anon, authenticated;

-- Xabarlarni qayta ishlash: message_id ni topish va o'chirish so'ralganlarini o'chirish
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
    if m.delete_requested then
      if mid is not null then
        perform net.http_post(
          url := 'https://api.telegram.org/bot' || m.bot_token || '/deleteMessage',
          body := jsonb_build_object('chat_id', m.chat_id, 'message_id', mid),
          headers := '{"Content-Type": "application/json"}'::jsonb);
        delete from public.tg_messages where id = m.id;
        n := n + 1;
      elsif m.created_at < now() - interval '2 days' then
        delete from public.tg_messages where id = m.id;  -- Telegram 48 soatdan keyin o'chirishga ruxsat bermaydi
      end if;
    end if;
  end loop;
  return n;
end $$;

-- Buyurtmaning oshxonadagi barcha xabarlarini o'chirish
create or replace function public._tg_clear_order(p_order uuid) returns int
language plpgsql security definer set search_path = public as $$
begin
  update public.tg_messages set delete_requested = true where order_id = p_order;
  return public._tg_process(p_order);
end $$;

-- Buyurtmalar jadvalini kuzatish:
--  * yangi xabar yuborilsa — eslab qolamiz
--  * buyurtma yakunlansa yoki bekor qilinsa — botdagi xabarlari o'chadi
create or replace function public._orders_tg_watch() returns trigger
language plpgsql security definer set search_path = public as $$
declare s public.telegram_settings;
begin
  if new.telegram_request_id is not null
     and new.telegram_request_id is distinct from old.telegram_request_id then
    select * into s from public.telegram_settings where id = 1;
    insert into public.tg_messages (order_id, request_id, chat_id, bot_token)
    values (new.id, new.telegram_request_id, s.chat_id, s.bot_token);
  end if;
  if new.status in ('done', 'cancelled') and old.status not in ('done', 'cancelled') then
    perform public._tg_clear_order(new.id);
  end if;
  return null;
end $$;

drop trigger if exists orders_tg_watch on public.orders;
create trigger orders_tg_watch after update on public.orders
  for each row execute function public._orders_tg_watch();

-- Ofitsiant: "Oshxonadan oldim" — shu stol buyurtmasining oshxonadagi xabarlari o'chadi
create or replace function public.waiter_picked_up(p_pin text, p_order uuid) returns int
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  if not exists (select 1 from public.orders where id = p_order) then raise exception 'Hisob topilmadi'; end if;
  return public._tg_clear_order(p_order);
end $$;

-- Admin: yetkazib berish buyurtmasi kuryerga berilganda ham xuddi shunday
create or replace function public.admin_picked_up(p_order uuid) returns int
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  return public._tg_clear_order(p_order);
end $$;

-- Stol hisobida oshxonada nechta xabar turganini ham qaytaramiz
create or replace function public.waiter_table_order(p_pin text, p_table int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return (select to_jsonb(o) || jsonb_build_object(
      'telegram', public._tg_status(o.telegram_request_id),
      'kitchen_msgs', (select count(*) from public.tg_messages m where m.order_id = o.id and not m.delete_requested))
    from public.orders o
    where o.type = 'dine-in' and o.table_no = p_table and o.status in ('new', 'cooking', 'ready'));
end $$;

create or replace function public.admin_orders(p_date date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(o) || jsonb_build_object(
        'telegram', public._tg_status(o.telegram_request_id),
        'kitchen_msgs', (select count(*) from public.tg_messages m where m.order_id = o.id and not m.delete_requested))
      order by o.created_at desc)
    from public.orders o
    where p_date is null or (o.created_at at time zone 'Asia/Tashkent')::date = p_date
  ), '[]'::jsonb);
end $$;

revoke execute on function public._tg_process(uuid), public._tg_clear_order(uuid), public._orders_tg_watch() from public, anon, authenticated;
grant execute on function public.waiter_picked_up(text, uuid) to anon, authenticated;
grant execute on function public.admin_picked_up(uuid) to authenticated;

-- Har daqiqada xabar raqamlarini saqlab borish (Supabase'da pg_cron bo'lsa)
do $$
begin
  create extension if not exists pg_cron;
  perform cron.schedule('million-telegram', '* * * * *', 'select public._tg_process()');
exception when others then
  raise notice 'pg_cron yoqilmadi (%), bu muhim emas', sqlerrm;
end $$;

select 'MILLION yangilandi ✅ (Telegram xabarlarini o''chirish)' as natija;
