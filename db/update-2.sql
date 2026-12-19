-- =====================================================================
--  MILLION — yangilash №2: 10% xizmat haqi, ofitsiant savdosi, chek
--  Supabase → SQL Editor → New query → shu faylni to'liq qo'ying → RUN
--  Mavjud ma'lumotlar O'CHMAYDI. Qayta ishga tushirsa ham xavfsiz.
--  (Avval update-1.sql ishga tushirilgan bo'lishi kerak)
-- =====================================================================

alter table public.settings add column if not exists service_percent int not null default 10
  check (service_percent between 0 and 50);
alter table public.orders add column if not exists service_percent int not null default 0;
alter table public.orders add column if not exists service_fee int not null default 0;

-- Stol buyurtmalarida summani avtomatik hisoblash: taomlar + xizmat haqi
create or replace function public._order_totals() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.type = 'dine-in' and new.status in ('new', 'cooking', 'ready') then
    new.subtotal := public._recalc(new.items);
    new.service_percent := coalesce((select service_percent from public.settings where id = 1), 0);
    new.service_fee := round(new.subtotal * new.service_percent / 100.0)::int;
    new.total := new.subtotal + new.service_fee;
  end if;
  return new;
end $$;

drop trigger if exists orders_totals on public.orders;
create trigger orders_totals before insert or update on public.orders
  for each row execute function public._order_totals();

-- Hozir ochiq turgan stol hisoblariga xizmat haqini qo'shish (yopilganlariga tegmaydi)
update public.orders set updated_at = now()
  where type = 'dine-in' and status in ('new', 'cooking', 'ready');

-- Oshxona xabarida xizmat haqini ko'rsatish
create or replace function public._order_text(o public.orders) returns text
language plpgsql stable as $$
declare
  t text;
  it jsonb;
begin
  if o.type = 'dine-in' then
    t := '🍽 <b>STOL №' || o.table_no || '</b>  ·  Buyurtma #' || o.number || E'\n'
      || '👤 Ofitsiant: ' || _esc(o.waiter_name) || E'\n';
  else
    t := '🛵 <b>YETKAZIB BERISH</b>  ·  Buyurtma #' || o.number || E'\n'
      || '👤 ' || _esc(o.customer_name) || '  📞 ' || _esc(o.customer_phone) || E'\n'
      || '📍 ' || _esc(o.customer_address) || E'\n';
  end if;
  t := t || '🕒 ' || to_char(o.created_at at time zone 'Asia/Tashkent', 'HH24:MI') || E'\n\n';
  for it in select * from jsonb_array_elements(o.items) loop
    t := t || '• <b>' || _esc(it->>'name') || '</b> × <b>' || (it->>'qty') || E'</b>\n';
  end loop;
  if coalesce(o.note, '') <> '' then t := t || E'\n📝 Izoh: ' || _esc(o.note) || E'\n'; end if;
  t := t || E'\n💰 Jami: ' || _money(o.total);
  return t;
end $$;

-- Chek matni (Telegram uchun)
create or replace function public._receipt_text(o public.orders) returns text
language plpgsql stable as $$
declare
  s public.settings; t text; it jsonb;
begin
  select * into s from public.settings where id = 1;
  t := '🧾 <b>' || _esc(s.restaurant_name) || E' — CHEK</b>\n'
    || 'Stol №' || o.table_no || '  ·  #' || o.number || E'\n'
    || 'Ofitsiant: ' || _esc(o.waiter_name) || E'\n'
    || to_char(now() at time zone 'Asia/Tashkent', 'DD.MM.YYYY HH24:MI') || E'\n'
    || E'────────────────\n';
  for it in select * from jsonb_array_elements(o.items) loop
    t := t || _esc(it->>'name') || E'\n   ' || (it->>'qty') || ' × ' || _money((it->>'price')::int)
      || ' = ' || _money((it->>'price')::int * (it->>'qty')::int) || E'\n';
  end loop;
  t := t || E'────────────────\n'
    || 'Taomlar: ' || _money(o.subtotal) || E'\n'
    || 'Xizmat haqi ' || o.service_percent || '%: ' || _money(o.service_fee) || E'\n'
    || '<b>JAMI: ' || _money(o.total) || '</b>';
  return t;
end $$;

create or replace function public.waiter_send_receipt(p_pin text, p_order uuid) returns bigint
language plpgsql security definer set search_path = public as $$
declare w public.waiters; o public.orders;
begin
  w := public._waiter_by_pin(p_pin);
  select * into o from public.orders where id = p_order and type = 'dine-in';
  if not found then raise exception 'Hisob topilmadi'; end if;
  return public._send_telegram(public._receipt_text(o));
end $$;

-- Ofitsiantning bugungi savdosi
create or replace function public.waiter_sales(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return (
    select jsonb_build_object(
      'closed_count', count(*) filter (where status = 'done'),
      'closed_total', coalesce(sum(total) filter (where status = 'done'), 0),
      'service_total', coalesce(sum(service_fee) filter (where status = 'done'), 0),
      'open_count', count(*) filter (where status in ('new', 'cooking', 'ready')),
      'open_total', coalesce(sum(total) filter (where status in ('new', 'cooking', 'ready')), 0))
    from public.orders
    where waiter_id = w.id and type = 'dine-in'
      and (created_at at time zone 'Asia/Tashkent')::date = (now() at time zone 'Asia/Tashkent')::date
  );
end $$;

revoke execute on function public._order_totals(), public._receipt_text(public.orders) from public, anon, authenticated;
grant execute on function public.waiter_send_receipt(text, uuid) to anon, authenticated;
grant execute on function public.waiter_sales(text) to anon, authenticated;

select 'MILLION yangilandi ✅ (xizmat haqi va chek)' as natija;
