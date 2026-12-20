-- =====================================================================
--  MILLION — yangilash №5: kilogrammda sotiladigan taomlar
--  Supabase → SQL Editor → New query → shu faylni to'liq qo'ying → RUN
--  Mavjud ma'lumotlar O'CHMAYDI. Qayta ishga tushirsa ham xavfsiz.
--  (Avval update-1 … update-4 ishga tushirilgan bo'lishi kerak)
-- =====================================================================

alter table public.products add column if not exists unit text not null default 'dona';
do $$ begin
  alter table public.products add constraint products_unit_check check (unit in ('dona', 'kg'));
exception when duplicate_object then null; end $$;

-- Miqdor matni: "2" yoki "0.75 kg"
create or replace function public._qty_text(it jsonb) returns text language sql immutable as $$
  select case when it->>'unit' = 'kg'
    then rtrim(rtrim(to_char((it->>'qty')::numeric, 'FM9990.000'), '0'), '.') || ' kg'
    else (it->>'qty') end;
$$;

create or replace function public._line(it jsonb) returns int language sql immutable as $$
  select round((it->>'price')::numeric * (it->>'qty')::numeric)::int;
$$;

create or replace function public._recalc(p_items jsonb) returns int language sql immutable as $$
  select coalesce(sum(public._line(v)), 0)::int from jsonb_array_elements(p_items) v;
$$;

create or replace function public._build_items(p_items jsonb, out items jsonb, out subtotal int)
language plpgsql stable security definer set search_path = public as $$
declare
  it jsonb; p public.products; q numeric;
begin
  items := '[]'::jsonb; subtotal := 0;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Savat bo''sh';
  end if;
  if jsonb_array_length(p_items) > 60 then raise exception 'Juda ko''p mahsulot'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    select * into p from public.products where id = (it->>'id')::uuid and available;
    if not found then raise exception 'Mahsulot topilmadi yoki mavjud emas'; end if;
    q := (it->>'qty')::numeric;
    if p.unit = 'kg' then
      q := round(q, 3);
      if q is null or q < 0.05 or q > 50 then raise exception 'Og''irlik 0.05 kg dan 50 kg gacha bo''lsin'; end if;
    else
      q := floor(q);
      if q is null or q < 1 or q > 99 then raise exception 'Noto''g''ri miqdor'; end if;
    end if;
    items := items || jsonb_build_object('id', p.id, 'name', p.name, 'price', p.price, 'qty', q, 'unit', p.unit);
    subtotal := subtotal + round(p.price * q)::int;
  end loop;
end $$;

-- Oshxona xabari
create or replace function public._order_text(o public.orders) returns text
language plpgsql stable as $$
declare t text; it jsonb;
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
    t := t || '• <b>' || _esc(it->>'name') || '</b> × <b>' || public._qty_text(it) || E'</b>\n';
  end loop;
  if coalesce(o.note, '') <> '' then t := t || E'\n📝 Izoh: ' || _esc(o.note) || E'\n'; end if;
  t := t || E'\n💰 Jami: ' || _money(o.total);
  return t;
end $$;

create or replace function public._change_text(o public.orders, p_title text, p_items jsonb, p_waiter text) returns text
language plpgsql stable as $$
declare t text; it jsonb;
begin
  t := p_title || E'\n' || '🍽 <b>STOL №' || o.table_no || '</b>  ·  Buyurtma #' || o.number || E'\n'
    || '👤 Ofitsiant: ' || _esc(p_waiter) || E'\n'
    || '🕒 ' || to_char(now() at time zone 'Asia/Tashkent', 'HH24:MI') || E'\n\n';
  for it in select * from jsonb_array_elements(p_items) loop
    t := t || '• <b>' || _esc(it->>'name') || '</b> × <b>' || public._qty_text(it) || E'</b>\n';
  end loop;
  return t;
end $$;

create or replace function public._receipt_text(o public.orders) returns text
language plpgsql stable as $$
declare s public.settings; t text; it jsonb;
begin
  select * into s from public.settings where id = 1;
  t := '🧾 <b>' || _esc(s.restaurant_name) || E' — CHEK</b>\n'
    || 'Stol №' || o.table_no || '  ·  #' || o.number || E'\n'
    || 'Ofitsiant: ' || _esc(o.waiter_name) || E'\n'
    || to_char(now() at time zone 'Asia/Tashkent', 'DD.MM.YYYY HH24:MI') || E'\n'
    || E'────────────────\n';
  for it in select * from jsonb_array_elements(o.items) loop
    t := t || _esc(it->>'name') || E'\n   ' || public._qty_text(it) || ' × ' || _money((it->>'price')::int)
      || case when it->>'unit' = 'kg' then '/kg' else '' end
      || ' = ' || _money(public._line(it)) || E'\n';
  end loop;
  t := t || E'────────────────\n'
    || 'Taomlar: ' || _money(o.subtotal) || E'\n'
    || 'Xizmat haqi ' || o.service_percent || '%: ' || _money(o.service_fee) || E'\n'
    || '<b>JAMI: ' || _money(o.total) || '</b>';
  return t;
end $$;

-- Stolga buyurtma (mavjud hisobga qo'shish) — og'irlik bilan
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

  merged := o.items;
  for it in select * from jsonb_array_elements(b.items) loop
    idx := null;
    select (i - 1)::int into idx from jsonb_array_elements(merged) with ordinality e(v, i) where v->>'id' = it->>'id' limit 1;
    if idx is null then merged := merged || it;
    else merged := jsonb_set(merged, array[idx::text, 'qty'],
      to_jsonb((merged->idx->>'qty')::numeric + (it->>'qty')::numeric));
    end if;
  end loop;

  txt := public._change_text(o, '➕ <b>QO''SHIMCHA BUYURTMA</b>', b.items, w.name);
  if coalesce(trim(p_note), '') <> '' then txt := txt || E'\n📝 Izoh: ' || _esc(left(p_note, 300)); end if;

  update public.orders set
    items = merged,
    note = case when coalesce(trim(p_note), '') = '' then note else trim(note || ' | ' || left(p_note, 300)) end,
    status = case when status = 'ready' then 'cooking' else status end,
    telegram_request_id = public._send_telegram(txt),
    updated_at = now()
  where id = o.id returning * into o;

  return jsonb_build_object('id', o.id, 'number', o.number, 'total', o.total, 'added', true,
    'telegram', public._tg_status(o.telegram_request_id));
end $$;

-- Otkaz: dona — 1 tadan, kg — butun og'irligi bilan
drop function if exists public.waiter_cancel_item(text, uuid, uuid, int);
create or replace function public.waiter_cancel_item(p_pin text, p_order uuid, p_product uuid, p_qty numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  w public.waiters; o public.orders; idx int; cur numeric; q numeric; merged jsonb; item jsonb;
begin
  w := public._waiter_by_pin(p_pin);
  select * into o from public.orders
    where id = p_order and type = 'dine-in' and status in ('new', 'cooking', 'ready') for update;
  if not found then raise exception 'Ochiq hisob topilmadi'; end if;
  select (i - 1)::int into idx from jsonb_array_elements(o.items) with ordinality e(v, i) where v->>'id' = p_product::text limit 1;
  if idx is null then raise exception 'Bu mahsulot hisobda yo''q'; end if;
  item := o.items->idx;
  cur := (item->>'qty')::numeric;
  if item->>'unit' = 'kg' then q := cur;
  else q := least(greatest(floor(coalesce(p_qty, 1)), 1), cur);
  end if;

  if q >= cur then merged := o.items - idx;
  else merged := jsonb_set(o.items, array[idx::text, 'qty'], to_jsonb(cur - q));
  end if;

  update public.orders set
    items = merged, subtotal = public._recalc(merged), total = public._recalc(merged),
    status = case when jsonb_array_length(merged) = 0 then 'cancelled' else status end,
    telegram_request_id = public._send_telegram(public._change_text(o, '❌ <b>OTKAZ (BEKOR QILINDI)</b>',
      jsonb_build_array(item || jsonb_build_object('qty', q)), w.name)),
    updated_at = now()
  where id = o.id returning * into o;

  return to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id)) || public._tg_info(o.id);
end $$;

revoke execute on function public._qty_text(jsonb), public._line(jsonb) from public, anon, authenticated;
grant execute on function public.waiter_cancel_item(text, uuid, uuid, numeric) to anon, authenticated;

select 'MILLION yangilandi ✅ (kilogrammli taomlar)' as natija;
