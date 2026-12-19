// MILLION — umumiy yordamchi funksiyalar va bulut (Supabase) bilan aloqa
const $ = (s, el = document) => el.querySelector(s);
const $$ = (s, el = document) => [...el.querySelectorAll(s)];
const money = n => Number(n || 0).toLocaleString('ru-RU').replace(/\s|,/g, ' ') + " so'm";
const escapeHtml = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const STATUS_LABEL = { new: 'Yangi', cooking: 'Tayyorlanmoqda', ready: 'Tayyor', done: 'Yakunlandi', cancelled: 'Bekor qilindi' };
const timeOf = iso => new Date(iso).toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' });

function toast(msg, type = 'ok') {
  let t = $('.toast');
  if (!t) { t = document.createElement('div'); t.className = 'toast'; document.body.appendChild(t); }
  t.textContent = msg;
  t.className = 'toast show ' + type;
  clearTimeout(t._h);
  t._h = setTimeout(() => t.classList.remove('show'), 3200);
}

function productImage(p, cats) {
  if (p.image_url) return `<img src="${escapeHtml(p.image_url)}" alt="${escapeHtml(p.name)}" loading="lazy">`;
  const c = cats.find(c => c.id === p.category_id);
  return `<span>${c ? escapeHtml(c.emoji) : '🍴'}</span>`;
}

function tgLabel(s) {
  if (s === 'sent') return { ok: true, text: '✓ Oshxonaga yetkazildi' };
  if (s === 'pending') return { ok: true, text: '⏳ Oshxonaga yuborilmoqda' };
  if (s === 'off') return { ok: false, text: '⚠ Telegram bot sozlanmagan' };
  return { ok: false, text: '⚠ Telegram: ' + s };
}

// ---------------- Bulut ----------------
const CFG = window.MILLION_CONFIG;
const SESSION_KEY = 'million_admin_session';

function friendlyError(data, status) {
  const m = (data && (data.message || data.msg || data.error_description || data.error)) || '';
  if (/Invalid login credentials/i.test(m)) return "Email yoki parol noto'g'ri";
  if (/Failed to fetch|NetworkError/i.test(m)) return "Internetga ulanib bo'lmadi";
  if (/violates foreign key/i.test(m)) return "Bu kategoriyada mahsulotlar bor. Avval ularni o'chiring";
  if (/JWT expired/i.test(m)) return 'Sessiya tugadi, qayta kiring';
  return m || 'Xatolik (' + status + ')';
}

async function request(path, { method = 'GET', body, headers = {}, auth = false, raw = false } = {}) {
  const h = { apikey: CFG.key, ...headers };
  if (!raw && body !== undefined) h['Content-Type'] = 'application/json';
  if (auth) {
    const s = await adminSession();
    if (!s) throw Object.assign(new Error('Avval tizimga kiring'), { status: 401 });
    h.Authorization = 'Bearer ' + s.access_token;
  }
  let r;
  try {
    r = await fetch(CFG.url + path, { method, headers: h, body: raw ? body : body !== undefined ? JSON.stringify(body) : undefined });
  } catch (e) {
    throw new Error("Internetga ulanib bo'lmadi");
  }
  const text = await r.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  if (!r.ok) {
    if (r.status === 401 && auth) localStorage.removeItem(SESSION_KEY);
    throw Object.assign(new Error(friendlyError(data, r.status)), { status: r.status });
  }
  return data;
}

const db = {
  select: (table, query = '', auth = false) => request(`/rest/v1/${table}?${query}`, { auth }),
  insert: (table, row) => request(`/rest/v1/${table}`, { method: 'POST', body: row, auth: true, headers: { Prefer: 'return=representation' } }),
  update: (table, match, row) => request(`/rest/v1/${table}?${match}`, { method: 'PATCH', body: row, auth: true, headers: { Prefer: 'return=representation' } }),
  remove: (table, match) => request(`/rest/v1/${table}?${match}`, { method: 'DELETE', auth: true }),
  rpc: (fn, args = {}, auth = false) => request(`/rest/v1/rpc/${fn}`, { method: 'POST', body: args, auth }),
};

async function loadMenu(includeHidden = false) {
  const [settings, categories, products] = await Promise.all([
    db.select('settings', 'id=eq.1'),
    db.select('categories', 'order=sort.asc,created_at.asc'),
    db.select('products', 'order=created_at.asc,name.asc', includeHidden),
  ]);
  return { settings: settings[0] || {}, categories, products };
}

// ---- Admin sessiyasi ----
async function adminLogin(email, password) {
  const s = await request('/auth/v1/token?grant_type=password', { method: 'POST', body: { email, password } });
  localStorage.setItem(SESSION_KEY, JSON.stringify(s));
  return s;
}
async function adminSession() {
  let s = JSON.parse(localStorage.getItem(SESSION_KEY) || 'null');
  if (!s) return null;
  if (s.expires_at && s.expires_at * 1000 - Date.now() < 60000) {
    try {
      s = await request('/auth/v1/token?grant_type=refresh_token', { method: 'POST', body: { refresh_token: s.refresh_token } });
      localStorage.setItem(SESSION_KEY, JSON.stringify(s));
    } catch {
      localStorage.removeItem(SESSION_KEY);
      return null;
    }
  }
  return s;
}
function adminLogout() { localStorage.removeItem(SESSION_KEY); }

// ---- Rasm yuklash (telefonda kichraytirib, keyin bulutga) ----
async function shrinkImage(file, max = 1000, quality = 0.82) {
  const url = URL.createObjectURL(file);
  const img = await new Promise((res, rej) => { const i = new Image(); i.onload = () => res(i); i.onerror = rej; i.src = url; });
  const k = Math.min(1, max / Math.max(img.width, img.height));
  const c = document.createElement('canvas');
  c.width = Math.round(img.width * k); c.height = Math.round(img.height * k);
  c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
  URL.revokeObjectURL(url);
  return new Promise(res => c.toBlob(res, 'image/jpeg', quality));
}
async function uploadImage(file) {
  const blob = await shrinkImage(file);
  const name = Date.now().toString(36) + Math.random().toString(36).slice(2, 8) + '.jpg';
  await request(`/storage/v1/object/products/${name}`, { method: 'POST', body: blob, raw: true, auth: true, headers: { 'Content-Type': 'image/jpeg', 'cache-control': '31536000' } });
  return `${CFG.url}/storage/v1/object/public/products/${name}`;
}
async function deleteImage(url) {
  const prefix = `${CFG.url}/storage/v1/object/public/products/`;
  if (!url || !url.startsWith(prefix)) return;
  try { await request(`/storage/v1/object/products/${url.slice(prefix.length)}`, { method: 'DELETE', auth: true }); } catch {}
}

// "Rejimni almashtirish" — boshlang'ich sahifaga qaytish
function goHome() { localStorage.removeItem('million_mode'); location.href = 'start.html'; }

// ---- Chek ----
const RECEIPT_CSS = `
.receipt { background: #fff; color: #111; font-family: 'Courier New', ui-monospace, monospace; font-size: 13px; line-height: 1.45;
  max-width: 330px; margin: 0 auto; padding: 18px 16px 22px; border-radius: 6px; box-shadow: 0 8px 30px rgba(0,0,0,.4); }
.receipt .c { text-align: center; }
.receipt .brand { font-family: 'Playfair Display', Georgia, serif; font-size: 26px; font-weight: 800; letter-spacing: .2em; }
.receipt .muted { color: #555; font-size: 12px; }
.receipt hr { border: 0; border-top: 1px dashed #999; margin: 10px 0; }
.receipt .row { display: flex; justify-content: space-between; gap: 8px; }
.receipt .item { margin-bottom: 4px; }
.receipt .item .q { color: #444; padding-left: 10px; }
.receipt .total { font-size: 17px; font-weight: 700; }
#printArea { display: none; }
@media print {
  html, body { background: #fff !important; }
  body > *:not(#printArea) { display: none !important; }
  #printArea { display: block !important; }
  #printArea .receipt { width: 72mm; max-width: none; box-shadow: none; padding: 0; margin: 0; border-radius: 0; }
  @page { margin: 4mm; }
}`;
(() => { const st = document.createElement('style'); st.textContent = RECEIPT_CSS; document.head.appendChild(st); })();

function receiptHtml(o, s) {
  const d = new Date();
  const dt = d.toLocaleDateString('ru-RU') + ' ' + d.toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' });
  return `
  <div class="receipt">
    <div class="c brand">${escapeHtml(s.restaurant_name || 'MILLION')}</div>
    <div class="c muted">${escapeHtml(s.address || '')}<br>${escapeHtml(s.phone || '')}</div>
    <hr>
    <div class="row"><span>Stol №${o.table_no}</span><span>Chek #${o.number}</span></div>
    <div class="row"><span>Ofitsiant:</span><span>${escapeHtml(o.waiter_name || '')}</span></div>
    <div class="row"><span>Sana:</span><span>${dt}</span></div>
    <hr>
    ${o.items.map(i => `
      <div class="item">${escapeHtml(i.name)}
        <div class="row q"><span>${i.qty} × ${money(i.price)}</span><span>${money(i.price * i.qty)}</span></div>
      </div>`).join('')}
    <hr>
    <div class="row"><span>Taomlar:</span><span>${money(o.subtotal)}</span></div>
    <div class="row"><span>Xizmat haqi ${o.service_percent || 0}%:</span><span>${money(o.service_fee || 0)}</span></div>
    <hr>
    <div class="row total"><span>JAMI:</span><span>${money(o.total)}</span></div>
    <hr>
    <div class="c muted">Tashrifingiz uchun rahmat!<br>Yana kutib qolamiz ✦</div>
  </div>`;
}

function printReceipt() {
  const src = document.querySelector('#sheet .receipt') || document.querySelector('.receipt');
  let area = document.getElementById('printArea');
  if (!area) { area = document.createElement('div'); area.id = 'printArea'; document.body.appendChild(area); }
  area.innerHTML = src ? src.outerHTML : '';
  // Android ilovada chop etish ko'prigi bo'lsa — o'shani, aks holda brauzer chop etishini ishlatamiz
  if (window.MillionAndroid && window.MillionAndroid.print) window.MillionAndroid.print();
  else window.print();
}
