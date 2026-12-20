-- =====================================================================
--  MILLION — restoran ilovasi uchun Supabase bazasi
--  Supabase → SQL Editor → New query → shu faylni to'liq qo'ying → RUN
--  (Qayta ishga tushirsa ham xavfsiz: mavjud ma'lumotlar o'chmaydi)
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_net;

-- ---------- Jadvallar ----------
create table if not exists public.settings (
  id int primary key default 1 check (id = 1),
  restaurant_name text not null default 'MILLION',
  phone text not null default '+998 90 000 00 00',
  address text not null default 'Toshkent shahri',
  tables int not null default 20 check (tables between 1 and 200),
  delivery_fee int not null default 15000 check (delivery_fee >= 0)
);
insert into public.settings (id) values (1) on conflict do nothing;

create table if not exists public.categories (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 40),
  emoji text not null default '🍴',
  sort int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  category_id uuid not null references public.categories(id) on delete restrict,
  name text not null check (length(name) between 1 and 80),
  description text not null default '',
  price int not null check (price >= 0),
  image_url text not null default '',
  available boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.admins (
  user_id uuid primary key
);

create table if not exists public.waiters (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 40),
  pin_hash text not null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.telegram_settings (
  id int primary key default 1 check (id = 1),
  bot_token text not null default '',
  chat_id text not null default ''
);
insert into public.telegram_settings (id) values (1) on conflict do nothing;

create sequence if not exists public.order_number_seq;
create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  number int not null default nextval('public.order_number_seq'),
  type text not null check (type in ('dine-in', 'delivery')),
  status text not null default 'new' check (status in ('new','cooking','ready','done','cancelled')),
  table_no int,
  waiter_id uuid references public.waiters(id) on delete set null,
  waiter_name text,
  customer_name text,
  customer_phone text,
  customer_address text,
  note text not null default '',
  items jsonb not null,
  subtotal int not null,
  delivery_fee int not null default 0,
  total int not null,
  telegram_request_id bigint,
  created_at timestamptz not null default now()
);
create index if not exists orders_created_idx on public.orders (created_at desc);

-- ---------- Ruxsatlar (RLS) ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid());
$$;

alter table public.settings enable row level security;
alter table public.categories enable row level security;
alter table public.products enable row level security;
alter table public.admins enable row level security;
alter table public.waiters enable row level security;
alter table public.telegram_settings enable row level security;
alter table public.orders enable row level security;

drop policy if exists "read settings" on public.settings;
create policy "read settings" on public.settings for select using (true);
drop policy if exists "admin settings" on public.settings;
create policy "admin settings" on public.settings for update using (public.is_admin()) with check (public.is_admin());

drop policy if exists "read categories" on public.categories;
create policy "read categories" on public.categories for select using (true);
drop policy if exists "admin categories" on public.categories;
create policy "admin categories" on public.categories for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "read products" on public.products;
create policy "read products" on public.products for select using (available or public.is_admin());
drop policy if exists "admin products" on public.products;
create policy "admin products" on public.products for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "admin self" on public.admins;
create policy "admin self" on public.admins for select using (user_id = auth.uid());

drop policy if exists "admin waiters" on public.waiters;
create policy "admin waiters" on public.waiters for select using (public.is_admin());
drop policy if exists "admin waiters delete" on public.waiters;
create policy "admin waiters delete" on public.waiters for delete using (public.is_admin());
drop policy if exists "admin waiters update" on public.waiters;
create policy "admin waiters update" on public.waiters for update using (public.is_admin()) with check (public.is_admin());

drop policy if exists "admin telegram" on public.telegram_settings;
create policy "admin telegram" on public.telegram_settings for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "admin orders" on public.orders;
create policy "admin orders" on public.orders for select using (public.is_admin());
drop policy if exists "admin orders update" on public.orders;
create policy "admin orders update" on public.orders for update using (public.is_admin()) with check (public.is_admin());

-- Jadvallarga to'g'ridan-to'g'ri yozishni faqat RLS orqali qoldiramiz
revoke all on public.waiters, public.telegram_settings, public.admins from anon;
grant select, insert, update, delete on public.settings, public.categories, public.products, public.waiters,
  public.telegram_settings, public.orders to authenticated;
grant select on public.admins to authenticated;
grant select on public.settings, public.categories, public.products to anon;

-- ---------- Telegram ----------
create or replace function public._esc(t text) returns text language sql immutable as $$
  select replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
$$;

create or replace function public._money(n int) returns text language sql immutable as $$
  select trim(replace(to_char(n, 'FM999G999G999'), ',', ' ')) || ' so''m';
$$;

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

create or replace function public._send_telegram(p_text text) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare
  s public.telegram_settings;
begin
  select * into s from public.telegram_settings where id = 1;
  if coalesce(s.bot_token, '') = '' or coalesce(s.chat_id, '') = '' then return null; end if;
  return net.http_post(
    url := 'https://api.telegram.org/bot' || s.bot_token || '/sendMessage',
    body := jsonb_build_object('chat_id', s.chat_id, 'text', p_text, 'parse_mode', 'HTML'),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );
end $$;

create or replace function public._order_to_telegram() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.orders set telegram_request_id = public._send_telegram(public._order_text(new)) where id = new.id;
  return null;
end $$;

drop trigger if exists order_to_telegram on public.orders;
create trigger order_to_telegram after insert on public.orders
  for each row execute function public._order_to_telegram();

-- Telegram yuborilganini tekshirish: 'sent' | 'pending' | 'off' | xato matni
create or replace function public._tg_status(p_req bigint) returns text
language plpgsql stable security definer set search_path = public as $$
declare r record;
begin
  if p_req is null then return 'off'; end if;
  select status_code, content, error_msg into r from net._http_response where id = p_req;
  if not found then return 'pending'; end if;
  if r.status_code = 200 then return 'sent'; end if;
  return coalesce((r.content::jsonb)->>'description', r.error_msg, 'HTTP ' || r.status_code);
exception when others then
  return coalesce(r.error_msg, 'xato');
end $$;

-- ---------- Buyurtma yaratish ----------
create or replace function public._build_items(p_items jsonb, out items jsonb, out subtotal int)
language plpgsql stable security definer set search_path = public as $$
declare
  it jsonb; p public.products; q int;
begin
  items := '[]'::jsonb; subtotal := 0;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Savat bo''sh';
  end if;
  if jsonb_array_length(p_items) > 60 then raise exception 'Juda ko''p mahsulot'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    select * into p from public.products where id = (it->>'id')::uuid and available;
    if not found then raise exception 'Mahsulot topilmadi yoki mavjud emas'; end if;
    q := floor((it->>'qty')::numeric);
    if q is null or q < 1 or q > 99 then raise exception 'Noto''g''ri miqdor'; end if;
    items := items || jsonb_build_object('id', p.id, 'name', p.name, 'price', p.price, 'qty', q);
    subtotal := subtotal + p.price * q;
  end loop;
end $$;

create or replace function public.place_delivery_order(p_name text, p_phone text, p_address text, p_note text, p_items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  b record; fee int; o public.orders;
begin
  p_name := left(trim(coalesce(p_name, '')), 60);
  p_phone := left(trim(coalesce(p_phone, '')), 30);
  p_address := left(trim(coalesce(p_address, '')), 200);
  if p_name = '' or p_phone = '' or p_address = '' then raise exception 'Ism, telefon va manzilni kiriting'; end if;
  select * into b from public._build_items(p_items);
  select delivery_fee into fee from public.settings where id = 1;
  insert into public.orders (type, customer_name, customer_phone, customer_address, note, items, subtotal, delivery_fee, total)
  values ('delivery', p_name, p_phone, p_address, left(coalesce(p_note, ''), 300), b.items, b.subtotal, fee, b.subtotal + fee)
  returning * into o;
  return jsonb_build_object('number', o.number, 'total', o.total);
end $$;

create or replace function public._waiter_by_pin(p_pin text) returns public.waiters
language plpgsql security definer set search_path = public, extensions as $$
declare w public.waiters;
begin
  select * into w from public.waiters where active and pin_hash = crypt(coalesce(p_pin, ''), pin_hash) limit 1;
  if not found then
    perform pg_sleep(0.7);
    raise exception 'PIN kod noto''g''ri';
  end if;
  return w;
end $$;

create or replace function public.waiter_login(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return jsonb_build_object('id', w.id, 'name', w.name);
end $$;

create or replace function public.waiter_place_order(p_pin text, p_table int, p_note text, p_items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  w public.waiters; b record; n int; o public.orders;
begin
  w := public._waiter_by_pin(p_pin);
  select tables into n from public.settings where id = 1;
  if p_table is null or p_table < 1 or p_table > n then raise exception 'Stolni tanlang'; end if;
  select * into b from public._build_items(p_items);
  insert into public.orders (type, table_no, waiter_id, waiter_name, note, items, subtotal, total)
  values ('dine-in', p_table, w.id, w.name, left(coalesce(p_note, ''), 300), b.items, b.subtotal, b.subtotal)
  returning * into o;
  return jsonb_build_object('id', o.id, 'number', o.number, 'total', o.total, 'telegram', public._tg_status(
    (select telegram_request_id from public.orders where id = o.id)));
end $$;

create or replace function public.waiter_orders(p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.waiters;
begin
  w := public._waiter_by_pin(p_pin);
  return coalesce((
    select jsonb_agg(to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id)) order by o.created_at desc)
    from public.orders o
    where o.waiter_id = w.id
      and (o.created_at at time zone 'Asia/Tashkent')::date = (now() at time zone 'Asia/Tashkent')::date
  ), '[]'::jsonb);
end $$;

-- ---------- Admin funksiyalari ----------
-- Birinchi kirgan foydalanuvchi admin bo'ladi (keyingilar bo'lmaydi)
create or replace function public.claim_admin() returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return false; end if;
  if exists (select 1 from public.admins where user_id = auth.uid()) then return true; end if;
  if exists (select 1 from public.admins) then return false; end if;
  insert into public.admins (user_id) values (auth.uid());
  return true;
end $$;

create or replace function public.admin_orders(p_date date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(o) || jsonb_build_object('telegram', public._tg_status(o.telegram_request_id)) order by o.created_at desc)
    from public.orders o
    where p_date is null or (o.created_at at time zone 'Asia/Tashkent')::date = p_date
  ), '[]'::jsonb);
end $$;

create or replace function public.admin_resend(p_order uuid) returns bigint
language plpgsql security definer set search_path = public as $$
declare o public.orders; r bigint;
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  select * into o from public.orders where id = p_order;
  r := public._send_telegram(public._order_text(o));
  update public.orders set telegram_request_id = r where id = p_order;
  return r;
end $$;

create or replace function public.admin_telegram_test() returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  return public._send_telegram('✅ <b>' || _esc((select restaurant_name from public.settings where id = 1))
    || E'</b> oshxona boti ulandi!\nBuyurtmalar shu yerga keladi.');
end $$;

create or replace function public.admin_telegram_status(p_req bigint) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  return public._tg_status(p_req);
end $$;

create or replace function public.admin_add_waiter(p_name text, p_pin text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare r uuid;
begin
  if not public.is_admin() then raise exception 'Ruxsat yo''q'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Ismini kiriting'; end if;
  if p_pin !~ '^\d{4,6}$' then raise exception 'PIN 4-6 ta raqam bo''lsin'; end if;
  if exists (select 1 from public.waiters where pin_hash = crypt(p_pin, pin_hash)) then raise exception 'Bu PIN band'; end if;
  insert into public.waiters (name, pin_hash) values (left(trim(p_name), 40), crypt(p_pin, gen_salt('bf'))) returning id into r;
  return r;
end $$;

-- Funksiyalarga ruxsatlar
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_admin() to anon, authenticated;
grant execute on function public.place_delivery_order(text, text, text, text, jsonb) to anon, authenticated;
grant execute on function public.waiter_login(text) to anon, authenticated;
grant execute on function public.waiter_place_order(text, int, text, jsonb) to anon, authenticated;
grant execute on function public.waiter_orders(text) to anon, authenticated;
grant execute on function public.claim_admin() to authenticated;
grant execute on function public.admin_orders(date) to authenticated;
grant execute on function public.admin_resend(uuid) to authenticated;
grant execute on function public.admin_telegram_test() to authenticated;
grant execute on function public.admin_telegram_status(bigint) to authenticated;
grant execute on function public.admin_add_waiter(text, text) to authenticated;

-- ---------- Rasmlar uchun ombor (Storage) ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('products', 'products', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists "million admin upload" on storage.objects;
create policy "million admin upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'products' and public.is_admin());
drop policy if exists "million admin update" on storage.objects;
create policy "million admin update" on storage.objects for update to authenticated
  using (bucket_id = 'products' and public.is_admin());
drop policy if exists "million admin delete" on storage.objects;
create policy "million admin delete" on storage.objects for delete to authenticated
  using (bucket_id = 'products' and public.is_admin());

-- ---------- Boshlang'ich menyu (faqat baza bo'sh bo'lsa) ----------
do $$
declare c1 uuid; c2 uuid; c3 uuid; c4 uuid; c5 uuid;
begin
  if exists (select 1 from public.categories) then return; end if;
  insert into public.categories (name, emoji, sort) values ('Milliy taomlar', '🍛', 1) returning id into c1;
  insert into public.categories (name, emoji, sort) values ('Fast food', '🍔', 2) returning id into c2;
  insert into public.categories (name, emoji, sort) values ('Salatlar', '🥗', 3) returning id into c3;
  insert into public.categories (name, emoji, sort) values ('Ichimliklar', '🥤', 4) returning id into c4;
  insert into public.categories (name, emoji, sort) values ('Shirinliklar', '🍰', 5) returning id into c5;
  insert into public.products (category_id, name, price, description) values
    (c1, 'Palov', 45000, 'Devzira guruch, qo''y go''shti, sabzi'),
    (c1, 'Lag''mon', 38000, 'Qo''lda cho''zilgan xamir, go''sht va sabzavot'),
    (c1, 'Manti', 32000, '5 dona, qo''y go''shti va piyoz'),
    (c1, 'Shashlik', 22000, '1 six, mol go''shti'),
    (c2, 'Burger MILLION', 42000, 'Ikki qavat kotlet, pishloq, maxsus sous'),
    (c2, 'Lavash', 30000, 'Tovuq go''shti, fri, sous'),
    (c3, 'Achchiq-chuchuk', 15000, 'Pomidor, bodring, piyoz'),
    (c3, 'Sezar', 35000, 'Tovuq, parmezan, kruton'),
    (c4, 'Choy (choynak)', 8000, 'Ko''k yoki qora'),
    (c4, 'Limonad', 18000, '1 litr, uy usulida'),
    (c5, 'Napoleon', 20000, 'Qatlamli tort, 1 bo''lak');
end $$;

-- Ofitsiant: PIN 1111 (admin panelda o'zgartiring)
insert into public.waiters (name, pin_hash)
select 'Ofitsiant 1', extensions.crypt('1111', extensions.gen_salt('bf'))
where not exists (select 1 from public.waiters);

select 'MILLION bazasi tayyor ✅' as natija;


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
