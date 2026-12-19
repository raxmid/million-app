-- =====================================================================
--  MILLION — yangilash №1: bitta stol = bitta hisob, qo'shimcha va otkaz
--  Supabase → SQL Editor → New query → shu faylni to'liq qo'ying → RUN
--  Mavjud menyu, rasmlar, ofitsiantlar va buyurtmalar O'CHMAYDI.
--  Qayta ishga tushirsa ham xavfsiz.
-- =====================================================================

alter table public.orders add column if not exists updated_at timestamptz not null default now();

-- 1) Bir stoldagi bir nechta ochiq buyurtmani bittaga birlashtirish
do $$
declare
  t int; main public.orders; o public.orders; merged jsonb; it jsonb; found_idx int;
begin
  for t in
    select table_no from public.orders
    where type = 'dine-in' and status in ('new', 'cooking', 'ready')
    group by table_no having count(*) > 1
  loop
    select * into main from public.orders
      where type = 'dine-in' and status in ('new', 'cooking', 'ready') and table_no = t
      order by created_at limit 1;
    merged := main.items;
    for o in
      select * from public.orders
      where type = 'dine-in' and status in ('new', 'cooking', 'ready') and table_no = t and id <> main.id
      order by created_at
    loop
      for it in select * from jsonb_array_elements(o.items) loop
        select (idx - 1)::int into found_idx from jsonb_array_elements(merged) with ordinality e(v, idx)
          where v->>'id' = it->>'id' limit 1;
        if found_idx is null then
          merged := merged || it;
        else
          merged := jsonb_set(merged, array[found_idx::text, 'qty'],
            to_jsonb((merged->found_idx->>'qty')::int + (it->>'qty')::int));
        end if;
      end loop;
      update public.orders
        set status = 'cancelled', note = trim(note || ' [#' || main.number || ' ga qo''shildi]'), updated_at = now()
        where id = o.id;
    end loop;
    update public.orders set items = merged,
      subtotal = (select coalesce(sum((v->>'price')::int * (v->>'qty')::int), 0) from jsonb_array_elements(merged) v),
      total = (select coalesce(sum((v->>'price')::int * (v->>'qty')::int), 0) from jsonb_array_elements(merged) v),
      updated_at = now()
      where id = main.id;
  end loop;
end $$;

-- Bundan keyin bir stolda faqat bitta ochiq hisob bo'ladi
create unique index if not exists one_open_order_per_table on public.orders (table_no)
  where type = 'dine-in' and status in ('new', 'cooking', 'ready');

-- 2) Telegram matni: faqat o'zgargan mahsulotlar uchun
create or replace function public._change_text(o public.orders, p_title text, p_items jsonb, p_waiter text) returns text
language plpgsql stable as $$
declare t text; it jsonb;
begin
  t := p_title || E'\n' || '🍽 <b>STOL №' || o.table_no || '</b>  ·  Buyurtma #' || o.number || E'\n'
    || '👤 Ofitsiant: ' || _esc(p_waiter) || E'\n'
    || '🕒 ' || to_char(now() at time zone 'Asia/Tashkent', 'HH24:MI') || E'\n\n';
  for it in select * from jsonb_array_elements(p_items) loop
    t := t || '• <b>' || _esc(it->>'name') || '</b> × <b>' || (it->>'qty') || E'</b>\n';
  end loop;
  return t;
end $$;

create or replace function public._recalc(p_items jsonb) returns int language sql immutable as $$
  select coalesce(sum((v->>'price')::int * (v->>'qty')::int), 0)::int from jsonb_array_elements(p_items) v;
$$;

-- 3) Ofitsiant buyurtmasi: stolda ochiq hisob bo'lsa, unga qo'shiladi
create or replace function public.waiter_place_order(p_pin text, p_table int, p_note text, p_items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  w public.waiters; b record; n int; o public.orders; merged jsonb; it jsonb; idx int; txt text;
begin
  w := public._waiter_by_pin(p_pin);
  select tables into n from public.settings where id = 1;
  if p_table is null or p_table < 1 or p_table > n then raise exception 'Stolni tanlang'; end if;
  select * into b from public._build_items(p_items);

  select * into o from public.orders
    where type = 'dine-in' and table_no = p_table and status in ('new', 'cooking', 'ready')
    for update;

  if not found then
    insert into public.orders (type, table_no, waiter_id, waiter_name, note, items, subtotal, total)
    values ('dine-in', p_table, w.id, w.name, left(coalesce(p_note, ''), 300), b.items, b.subtotal, b.subtotal)
    returning * into o;
    return jsonb_build_object('id', o.id, 'number', o.number, 'total', o.total, 'added', false,
      'telegram', public._tg_status((select telegram_request_id from public.orders where id = o.id)));
  end if;

  -- Mavjud hisobga qo'shish
  merged := o.items;
  for it in select * from jsonb_array_elements(b.items) loop
    select (i - 1)::int into idx from jsonb_array_elements(merged) with ordinality e(v, i) where v->>'id' = it->>'id' limit 1;
    if idx is null then merged := merged || it;
    else merged := jsonb_set(merged, array[idx::text, 'qty'], to_jsonb((merged->idx->>'qty')::int + (it->>'qty')::int));
    end if;
    idx := null;
  end loop;

  txt := public._change_text(o, '➕ <b>QO''SHIMCHA BUYURTMA</b>', b.items, w.name);
  if coalesce(trim(p_note), '') <> '' then txt := txt || E'\n📝 Izoh: ' || _esc(left(p_note, 300)); end if;

  update public.orders set
    items = merged, subtotal = public._recalc(merged), total = public._recalc(merged),
    note = case when coalesce(trim(p_note), '') = '' then note else trim(note || ' | ' || left(p_note, 300)) end,
    status = case when status = 'ready' then 'cooking' else status end,
    telegram_request_id = public._send_telegram(txt),
    updated_at = now()
  where id = o.id returning * into o;

  return jsonb_build_object('id', o.id, 'number', o.number, 'total', o.total, 'added', true,
    'telegram', public._tg_status(o.telegram_request_id));
end $$;

-- 4) Stolning ochiq hisobi
create or replace function public.waiter_table_order(p_pin text, p_table int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return (select to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id))
    from public.orders o
    where o.type = 'dine-in' and o.table_no = p_table and o.status in ('new', 'cooking', 'ready'));
end $$;

-- 5) Band stollar ro'yxati (barcha ofitsiantlar uchun)
create or replace function public.waiter_open_tables(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return coalesce((select jsonb_agg(jsonb_build_object('table_no', table_no, 'total', total, 'waiter_name', waiter_name))
    from public.orders where type = 'dine-in' and status in ('new', 'cooking', 'ready')), '[]'::jsonb);
end $$;

-- 6) Otkaz: mahsulotni (yoki bir qismini) bekor qilish
create or replace function public.waiter_cancel_item(p_pin text, p_order uuid, p_product uuid, p_qty int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  w public.waiters; o public.orders; idx int; cur int; q int; merged jsonb; item jsonb;
begin
  w := public._waiter_by_pin(p_pin);
  select * into o from public.orders
    where id = p_order and type = 'dine-in' and status in ('new', 'cooking', 'ready') for update;
  if not found then raise exception 'Ochiq hisob topilmadi'; end if;
  select (i - 1)::int into idx from jsonb_array_elements(o.items) with ordinality e(v, i) where v->>'id' = p_product::text limit 1;
  if idx is null then raise exception 'Bu mahsulot hisobda yo''q'; end if;
  item := o.items->idx;
  cur := (item->>'qty')::int;
  q := least(greatest(coalesce(p_qty, 1), 1), cur);

  if q = cur then merged := o.items - idx;
  else merged := jsonb_set(o.items, array[idx::text, 'qty'], to_jsonb(cur - q));
  end if;

  update public.orders set
    items = merged, subtotal = public._recalc(merged), total = public._recalc(merged),
    status = case when jsonb_array_length(merged) = 0 then 'cancelled' else status end,
    telegram_request_id = public._send_telegram(public._change_text(o, '❌ <b>OTKAZ (BEKOR QILINDI)</b>',
      jsonb_build_array(item || jsonb_build_object('qty', q)), w.name)),
    updated_at = now()
  where id = o.id returning * into o;

  return to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id));
end $$;

-- 7) Hisobni yopish (mijoz to'ladi)
create or replace function public.waiter_close_order(p_pin text, p_order uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  update public.orders set status = 'done', updated_at = now()
    where id = p_order and type = 'dine-in' and status in ('new', 'cooking', 'ready');
  return found;
end $$;

-- Admin holatni o'zgartirganda vaqtni yangilash
create or replace function public._touch() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists orders_touch on public.orders;
create trigger orders_touch before update on public.orders for each row execute function public._touch();

revoke execute on function public._change_text(public.orders, text, jsonb, text), public._recalc(jsonb), public._touch() from public, anon, authenticated;
grant execute on function public.waiter_table_order(text, int) to anon, authenticated;
grant execute on function public.waiter_open_tables(text) to anon, authenticated;
grant execute on function public.waiter_cancel_item(text, uuid, uuid, int) to anon, authenticated;
grant execute on function public.waiter_close_order(text, uuid) to anon, authenticated;
grant execute on function public.waiter_place_order(text, int, text, jsonb) to anon, authenticated;

select 'MILLION yangilandi ✅ (ma''lumotlar saqlandi)' as natija;
