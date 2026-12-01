/* Sluice admin console. Only admin.html loads this; it uses what site.js shares as
 * window.SluiceSite and styles itself with assets/admin.css alone.
 *
 * Pages follow the administrator's jobs, not the database: 待办 (decide what waits), 订单,
 * 客户 (with devices), 反馈, 守护清单, 数据, 系统. One page header, one content width and one
 * main + side grid (what to decide | who and what it concerns) for every item.
 */
(function () {
  "use strict";
  const S = window.SluiceSite;
  const { T, esc, money, ago, planLabel, PRICES, pagedList, csvCell, isEmail, session, store, macModel } = S;
  const A = (method, path, body) => S.api.admin(method, path, body);
  const enc = encodeURIComponent;
  const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const locale = () => (S.lang() === "en" ? "en-US" : "zh-CN");
  const num = (n) => Number(n || 0).toLocaleString(locale());
  const date = (iso) => (iso ? new Date(iso).toLocaleDateString(locale(), { year: "numeric", month: "short", day: "numeric" }) : "—");
  const time = (iso) => (iso ? new Date(iso).toLocaleString(locale(), { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" }) : "—");
  /** A key's own wording when there is one, else the value as the service sent it. */
  const label = (prefix, key) => { const t = T(prefix + key); return t === prefix + key ? key : t; };
  const sep = () => (S.lang() === "en" ? ", " : "、");
  const DAY = 86400000;

  // ---------- icons, identity, state ----------
  const PATHS = {
    inbox: "M3 13h5l1.5 2.5h5L16 13h5M5 5h14l2 8v6H3v-6z", orders: "M6 3h12v18l-3-2-3 2-3-2-3 2zM9 8h6M9 12h6",
    customers: "M9 11a3.5 3.5 0 1 0 0-7 3.5 3.5 0 0 0 0 7zM3 20c0-3.300 2.7-5.500 6-5.500s6 2.200 6 5.500M16 4.500a3.5 3.500 0 0 1 0 6.500M18 14.800c1.900.700 3 2.500 3 5.200",
    feedback: "M21 12a8 8 0 0 1-11.6 7.100L4 20l1-4.600A8 8 0 1 1 21 12z", guard: "M12 3l8 3v6c0 4.500-3.400 7.800-8 9-4.600-1.200-8-4.500-8-9V6zM9 12l2 2 4-4",
    data: "M4 20V11M10 20V4M16 20v-6M3 20h18", system: "M4 7h10M18 7h2M4 17h4M12 17h8M16 5v4M10 15v4",
    pay: "M3 7h18v11H3zM3 11h18M7 15h4", exp: "M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18zM12 8v4l3 2",
    search: "M11 18a7 7 0 1 0 0-14 7 7 0 0 0 0 14zM21 21l-5-5", check: "M5 12.500l4.500 4.500L19 7.500", plus: "M12 5v14M5 12h14",
    more: "M5 12h.01M12 12h.01M19 12h.01", refresh: "M20 11a8 8 0 1 0-2.300 5.700M20 4v7h-7",
  };
  PATHS.fb = PATHS.feedback;
  const icon = (n) => `<svg class="i" viewBox="0 0 24 24" aria-hidden="true"><path d="${PATHS[n]}"/></svg>`;
  const tile = (type, extra = "", glyph = type) => `<span class="tile ${type} ${extra}">${icon(glyph)}</span>`;
  const avatar = (email, extra = "") => `<span class="av c${[...(email || "?")].reduce((n, c) => n + c.charCodeAt(0), 0) % 5} ${extra}" aria-hidden="true">${esc((email || "?")[0].toUpperCase())}</span>`;
  const who = (email) => `<span class="who-cell">${avatar(email)}<span>${esc(email)}</span></span>`;

  const LICENSE_TONE = { disabled: "bad", none: "", lifetime_year: "ok", lifetime: "ok", year: "ok", trial: "warn", trial_expired: "", paid_expired: "bad" };
  /** A licence's state as the server names it (`store::license_state_sql`). */
  const licState = (a) => (a.disabled ? "disabled" : a.state || "none");
  const tag = (tone, text) => `<span class="tag ${tone}">${esc(text)}</span>`;
  const licTag = (a) => { const s = licState(a); return s === "none" ? '<span class="muted">—</span>' : tag(LICENSE_TONE[s], T("admin.lic." + s)); };
  const ORDER_TONE = { pending: "warn", paid: "ok", refunded: "bad", canceled: "", expired: "" };
  const orderTag = (s) => tag(ORDER_TONE[s] || "", label("order.", s));
  const reportTag = (s) => tag(s === "open" ? "warn" : s === "resolved" ? "ok" : "", label("report.", s));
  const modeBadge = (o) => (o.mode === "upgrade" ? ` <span class="pill">${esc(T("admin.modeUpgrade"))}</span>` : "");
  const methodName = (m) => (m ? label("pay.", m) : "—");
  const bytes = (n) => (n >= 1073741824 ? `${(n / 1073741824).toFixed(2)} GB` : n >= 1048576 ? `${(n / 1048576).toFixed(1)} MB` : n >= 1024 ? `${Math.round(n / 1024)} KB` : n ? `${n} B` : "—");
  // Service names as the app shows them (EgressGuardPreset titles); reports carry only the id.
  const GUARD_SERVICES = { chatgpt: "ChatGPT", claude: "Claude / Duet", gemini: "Gemini", grok: "Grok", muse: "Meta Muse", copilot: "GitHub Copilot", cursor: "Cursor", windsurf: "Windsurf",
    perplexity: "Perplexity", poe: "Poe", midjourney: "Midjourney", mistral: "Mistral", tiktok: "TikTok", netflix: "Netflix", disney: "Disney+", spotify: "Spotify",
    x: "X", discord: "Discord", telegram: "Telegram" };
  const service = (id) => GUARD_SERVICES[id] || id;

  /** What an audit entry was about. Guard entries name "<preset>/<kind>" (guard.rs). */
  const auditTarget = (e) => {
    if (e.action !== "guard") return e.target;
    const [preset, kind] = e.target.split("/");
    return `${service(preset)} · ${label("con.kind.", kind)}`;
  };

  /** An audit entry's detail as people read it. The service writes order details as
      "<order> <amount in fen> <method>" and similar (admin.rs, manage.rs). */
  function auditDetail(e) {
    const [id, ...rest] = (e.detail || "").split(" ");
    const amount = (v) => (/^\d+$/.test(v || "") ? money(Number(v)) : v);
    const join = (...parts) => parts.filter(Boolean).join(" · ");
    switch (e.action) {
      case "order.paid": return join(id, amount(rest[0]), rest[1] && methodName(rest[1]));
      case "order.delete": return join(id, rest[0] && label("order.", rest[0]), amount(rest[1]));
      case "order.note": return join(id, rest[0] && methodName(rest[0]), rest.slice(1).join(" "));
      case "order.cancel": return join(id, rest.join(" "));
      case "guard": return join(T(id === "active" ? "con.published" : "con.rejected"), rest.join(" "));
      // A single report records the status it got, a batch the action that gave it.
      case "report.update": return join(label("report.", { resolve: "resolved", ignore: "ignored" }[id] || id), rest.join(" "));
      case "report.delete": return "";
      case "license.extend": {
        const days = /^\+(\d+)$/.exec(id || "");
        return days ? join(T("admin.b.daysN", { n: Number(days[1]) }), rest.slice(1).join(" ")) : e.detail || "";
      }
      case "license.set": {
        // "<expires> <kind>×<seats> +∞×<lifetime> → <expires> <kind>×<seats> +∞×<lifetime>" (admin.rs).
        const side = (text) => {
          const m = /^(\S+) (\w+)×(\d+) \+∞×(\d+)$/.exec(text.trim());
          if (!m) return text.trim();
          const [, until, kind, seats, lifetime] = m;
          return [Number(lifetime) ? T("admin.lifetimeSeats", { n: lifetime }) : "",
            Number(seats) ? `${T(kind === "trial" ? "lic.trial" : "price.yearly")} ${T("lic.seatsPlan", { n: seats })} ${T("admin.expiresOn", { d: date(until) })}` : ""].filter(Boolean).join(" + ") || T("admin.nil");
        };
        const parts = (e.detail || "").split("→");
        return parts.length === 2 ? `${side(parts[0])} → ${side(parts[1])}` : e.detail || "";
      }
      default: return e.detail || "";
    }
  }

  // ---------- feedback to the administrator ----------
  function toast(text, kind = "ok", action) {
    $$(".toast").forEach((e) => e.remove());
    const el = document.createElement("div");
    el.className = `toast ${kind}`; el.setAttribute("role", kind === "fail" ? "alert" : "status");
    el.innerHTML = `${kind === "ok" ? icon("check") : ""}<span>${esc(text)}</span>${action ? `<button type="button">${esc(action.label)}</button>` : ""}`;
    if (action) $("button", el).onclick = () => { el.remove(); action.run(); };
    document.body.append(el);
    setTimeout(() => el.remove(), action ? 6000 : kind === "fail" ? 5000 : 2600);
  }
  const fail = (err) => toast(err.message || String(err), "fail");
  async function busy(button, work) {
    if (!button || button.disabled) return;
    button.disabled = true; button.classList.add("busy");
    try { await work(); } finally { button.disabled = false; button.classList.remove("busy"); }
  }
  /** A question with optional fields; resolves with their values, or null when dismissed. */
  function ask({ title, text = "", ok, danger = false, fields = [] }) {
    const d = $("#dlg");
    d.innerHTML = `<form method="dialog"><h3>${esc(title)}</h3>${text ? `<p>${esc(text)}</p>` : ""}${fields.map((f) => `<label class="modal-field"><span>${esc(f.label)}</span>${
      f.options ? `<select class="field" name="${f.name}">${f.options.map(([v, l]) => `<option value="${esc(v)}">${esc(l)}</option>`).join("")}</select>`
        : `<input class="field" name="${f.name}" value="${esc(f.value || "")}" placeholder="${esc(f.placeholder || "")}">`}</label>`).join("")}
      <div class="dialog-actions"><button class="btn" value="no" formnovalidate>${esc(T("admin.cancel"))}</button><button class="btn ${danger ? "danger-fill" : "primary"}" value="yes">${esc(ok)}</button></div></form>`;
    d.showModal();
    $("input, select", d)?.focus();
    return new Promise((resolve) => {
      const form = $("form", d);
      const finish = (yes) => { const values = yes ? Object.fromEntries(new FormData(form)) : null; form.onsubmit = null; d.oncancel = null; d.close(); resolve(values); };
      form.onsubmit = (e) => { e.preventDefault(); finish(e.submitter?.value === "yes"); };
      d.oncancel = (e) => { e.preventDefault(); finish(false); };
    });
  }
  /** Money moves on a second press: the button says what will happen, and disarms by itself. */
  function arm(button, text, run) {
    if (button.classList.contains("armed")) { clearTimeout(button.disarm); button.classList.remove("armed"); return run(); }
    const before = button.innerHTML;
    button.classList.add("armed"); button.innerHTML = `${icon("check")}${esc(text)}`;
    button.disarm = setTimeout(() => { button.classList.remove("armed"); button.innerHTML = before; }, 4000);
  }
  async function download(path, fallback) {
    const res = await fetch(`${S.apiBase()}/v1/admin${path}`, { headers: { Authorization: `Bearer ${S.tok()}` }, credentials: "include" });
    if (!res.ok) throw new Error(T("err.server"));
    save(await res.blob(), /filename="([^"]+)"/.exec(res.headers.get("content-disposition") || "")?.[1] || fallback);
  }
  function save(blob, name) {
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob); a.download = name; a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  }
  const today = () => new Date().toISOString().slice(0, 10);
  const copy = async (text) => { try { await navigator.clipboard.writeText(text); toast(T("admin.copied", { v: text })); } catch { /* not allowed */ } };
  const debounce = (fn, ms = 260) => { let t; return (...a) => { clearTimeout(t); t = setTimeout(() => fn(...a), ms); }; };

  // ---------- state and routing ----------
  const PAGES = ["inbox", "orders", "customers", "feedback", "guard", "data", "system"];
  // Old addresses (bookmarks, links in emails) still arrive at the right place.
  const OLD = { overview: "inbox", accounts: "customers", reports: "feedback", devices: "customers/devices", summary: "data/report", audit: "system" };
  const ui = {
    page: "inbox", sub: "", sel: null, done: 0,
    inboxView: "all",
    orders: { status: "pending", q: "", plan: "", period: "", from: "", to: "", sort: null },
    customers: { filter: "", q: "", sort: null }, devices: { q: "", version: "" },
    reports: { status: "open", kind: "", q: "" },
    guard: { view: "due", service: "", q: "" },
    data: { range: "30", metric: null, by: "month", count: "12", tabs: {} },
    system: { q: "" },
  };
  const picked = new Set();
  let stats = {}, openReports = { n: 0, more: false }, me = "";
  /** Each draw gets a number; a slower, older request never paints over a newer page. */
  let generation = 0;
  let pagingObserver = null;

  function route() {
    let hash = location.hash.slice(1);
    hash = OLD[hash] || hash;
    const [page, ...rest] = hash.split("/");
    let sub;
    try { sub = decodeURIComponent(rest.join("/")); } catch { sub = ""; }
    return { page: PAGES.includes(page) ? page : "inbox", sub };
  }
  function go(page, sub = "", prepare) {
    const hash = `#${page}${sub ? "/" + enc(sub) : ""}`;
    try { if (location.hash !== hash) history.pushState(null, "", hash); } catch { /* file:// */ }
    prepare?.();
    show(page, sub);
  }
  function show(page, sub) {
    pagingObserver?.disconnect(); pagingObserver = null;
    ui.page = page; ui.sub = sub; ui.sel = null; picked.clear(); closePanel();
    $("#page").innerHTML = `<div class="loading" aria-busy="true"></div>`;
    $("#bar").innerHTML = `<h1>${esc(T("con.nav." + page))}</h1>`;
    $("#page").scrollTop = 0;
    paintSide();
    draw(true);
  }
  /** Loads and paints the page in view, keeping the reader's place unless `fresh`. */
  async function draw(fresh = false) {
    const mine = ++generation, page = $("#page");
    const keep = { page: page.scrollTop, queue: $(".queue")?.scrollTop || 0, item: $("#page .scroll")?.scrollTop || 0 };
    const current = () => mine === generation;
    try {
      await VIEWS[ui.page](current);
      if (!current()) return;
      if (fresh) page.firstElementChild?.classList.add("enter");
      else {
        page.scrollTop = keep.page;
        const q = $(".queue");
        if (q) { q.scrollTop = keep.queue; $('[aria-selected="true"]', q)?.scrollIntoView({ block: "nearest" }); }
      }
    } catch (err) {
      if (!current()) return;
      if (err.code === "unauthorized") return signedOut();
      page.innerHTML = `<div class="empty"><b>${esc(T("con.loadFailed"))}</b><span>${esc(err.message || "")}</span><button class="btn" type="button" data-retry>${esc(T("con.retry"))}</button></div>`;
      $("[data-retry]").onclick = () => draw(true);
    }
  }
  function signedOut() { session.del("sluice.token"); location.replace("signin.html"); }

  /** What waits on the admin, as the service counts it; the same on every page. */
  async function refreshStats() {
    stats = await A("GET", "/stats");
    try { const r = await A("GET", "/reports?status=open"); openReports = { n: r.reports.length, more: r.more }; } catch { /* keep the last count */ }
    paintSide();
  }

  // ---------- shell ----------
  function paintSide() {
    $("#side").setAttribute("aria-label", T("admin.title"));
    const counts = {
      // One per item of the queue (a service's hosts are one item), less those put off.
      inbox: (stats.orders_pending || 0) + openReports.n + Math.max(0, (stats.expiring_7d || 0) - skipped.get().size) + (stats.guard_services || 0),
      orders: stats.orders_pending || 0, feedback: openReports.n, guard: stats.guard_pending || 0,
    };
    $("#side").innerHTML = `<a class="brand" href="admin.html#inbox" data-brand><span class="mark">${icon("guard")}</span><span><b>Sluice</b><small>${esc(T("admin.title"))}</small></span></a>
      <button type="button" class="find" data-find title="${esc(T("con.find"))} (⌘K)">${icon("search")}<span>${esc(T("con.find"))}</span><kbd>⌘K</kbd></button>
      ${PAGES.map((id) => `<button type="button" class="nav" data-page="${id}" aria-label="${esc(T("con.nav." + id))}" title="${esc(T("con.nav." + id))}"${ui.page === id ? ' aria-current="page"' : ""}>${icon(id)}<span>${esc(T("con.nav." + id))}</span>${counts[id] ? `<b class="${id === "inbox" ? "due" : ""}">${num(counts[id])}${id === "feedback" && openReports.more ? "+" : ""}</b>` : ""}</button>`).join("")}
      <div class="foot"><button type="button" class="me" data-me aria-haspopup="menu" aria-label="${esc(me || T("admin.role"))}">${avatar(me)}<span class="who">${esc(me)}</span>${icon("more")}</button></div>`;
    // Only the sidebar's: <body> carries data-page too.
    $$("#side [data-page]").forEach((b) => (b.onclick = () => go(b.dataset.page)));
    $("[data-brand]").onclick = (e) => { e.preventDefault(); go("inbox"); };
    $("[data-find]").onclick = openFinder;
    $("[data-me]").onclick = (e) => { e.stopPropagation(); openMenu(); };
  }
  let autoTimer = null;
  function openMenu() {
    const menu = $("#menu");
    if (!menu.hidden) { menu.hidden = true; return; }
    const theme = store.get("sluice.theme") || "system";
    menu.innerHTML = `<div class="menu-who"><b>${esc(me)}</b><small>${esc(T("admin.role"))}</small></div>
      <label role="menuitemcheckbox"><span>${esc(T("con.autoRefresh"))}</span><input type="checkbox" data-auto${autoTimer ? " checked" : ""}></label>
      <button type="button" role="menuitem" data-theme-set><span>${esc(T("con.appearance"))}</span><small>${esc(T("con.theme." + theme))}</small></button>
      <button type="button" role="menuitem" data-lang-set><span>${esc(T("con.language"))}</span><small>${S.lang() === "en" ? "English" : "中文"}</small></button>
      <button type="button" role="menuitem" data-keys-show><span>${esc(T("admin.keys"))}</span><kbd>?</kbd></button>
      <hr><a role="menuitem" href="account.html"><span>${esc(T("nav.licenseOrders"))}</span></a><a role="menuitem" href="index.html"><span>${esc(T("admin.backToSite"))}</span></a>
      <hr><button type="button" role="menuitem" class="danger" data-signout-now><span>${esc(T("account.signout"))}</span></button>`;
    menu.hidden = false;
    $("[data-auto]", menu).onchange = (e) => {
      clearInterval(autoTimer); autoTimer = null;
      if (e.target.checked) autoTimer = setInterval(() => { if (!document.hidden && !$("dialog[open]") && !panel) { draw(); refreshStats().catch(() => {}); } }, 60000);
    };
    $("[data-theme-set]", menu).onclick = () => { const next = S.THEMES[(S.THEMES.indexOf(theme) + 1) % S.THEMES.length]; store.set("sluice.theme", next); S.applyTheme(next); menu.hidden = true; openMenu(); };
    $("[data-lang-set]", menu).onclick = () => { menu.hidden = true; S.setLang(S.lang() === "en" ? "zh" : "en"); paintSide(); draw(); };
    $("[data-keys-show]", menu).onclick = () => { menu.hidden = true; showKeys(); };
    $("[data-signout-now]", menu).onclick = async () => {
      await S.api.signOut().catch(() => {});
      ["sluice.token", "sluice.email", "sluice.admin"].forEach((k) => session.del(k));
      location.href = "index.html";
    };
    $("button, input", menu)?.focus({ preventScroll: true });
  }
  function showKeys() {
    const rows = [["⌘K", "con.find"], ["/", "con.k.search"], ["↑ ↓ / J K", "con.k.move"], ["↵", "con.k.act"], ["R", "admin.k.refresh"], ["Esc", "admin.k.close"], ["[", "admin.k.side"],
      ["G I", "con.nav.inbox"], ["G O", "con.nav.orders"], ["G C", "con.nav.customers"], ["G F", "con.nav.feedback"], ["G G", "con.nav.guard"], ["G D", "con.nav.data"], ["G S", "con.nav.system"]];
    const d = $("#dlg");
    d.innerHTML = `<form method="dialog"><h3>${esc(T("admin.keys"))}</h3><dl class="keys">${rows.map(([k, t]) => `<dt><kbd>${k}</kbd></dt><dd>${esc(T(t))}</dd>`).join("")}</dl><div class="dialog-actions"><button class="btn primary">${esc(T("admin.done"))}</button></div></form>`;
    d.showModal();
  }

  /** The one page header: title, views, then search and actions on the right. */
  function header({ title, views, current, onView, extra = "", search, onSearch }) {
    const had = $("#q");
    // The search field survives redraws while it has focus, so typing is never interrupted.
    if (had && document.activeElement === had && had.dataset.of === ui.page) {
      $$("#bar [data-view] i").forEach((i) => { const v = views?.find((x) => x[0] === i.parentElement.dataset.view); if (v && v[2] !== undefined) i.textContent = num(v[2]); });
      return;
    }
    $("#bar").innerHTML = `<h1>${esc(title)}</h1>${views ? `<div class="views" role="tablist">${views.map(([id, name, n]) => `<button type="button" role="tab" aria-selected="${id === current}" data-view="${esc(id)}">${esc(name)}${n === undefined ? "" : `<i>${num(n)}</i>`}</button>`).join("")}</div>` : ""}<span class="grow"></span>${search ? `<label class="search">${icon("search")}<input type="search" id="q" data-of="${ui.page}" placeholder="${esc(search)}" aria-label="${esc(search)}" autocomplete="off"></label>` : ""}${extra}`;
    $$("#bar [data-view]").forEach((b) => (b.onclick = () => { $$("#bar [data-view]").forEach((x) => x.setAttribute("aria-selected", String(x === b))); onView(b.dataset.view); }));
    const q = $("#q");
    if (q) {
      q.value = onSearch.value;
      q.oninput = debounce(() => { onSearch.set(q.value.trim()); draw(); });
    }
  }
  const emptyState = (title, sub = "", glyph = "check") => `<div class="empty">${tile("pay", "lg", glyph)}<b>${esc(title)}</b>${sub ? `<span>${esc(sub)}</span>` : ""}</div>`;
  const card = (title, note, inner) => `<div class="card">${title ? `<header><span>${esc(title)}</span><small>${note || ""}</small></header>` : ""}${inner}</div>`;
  const pad = (inner) => `<div class="pad">${inner}</div>`;
  const facts = (rows) => `<dl class="facts">${rows.filter(Boolean).map(([k, v]) => `<div><dt>${esc(k)}</dt><dd>${v}</dd></div>`).join("")}</dl>`;
  const itemHead = (lead, title, sub, right = "") => `<div class="head">${lead}<div><h2>${title}</h2><div class="sub">${sub}</div></div>${right}</div>`;
  const amount = (fen, note) => `<div class="amount">${money(fen)}<small>${esc(note)}</small></div>`;
  /** What is decided in the main column, who and what it concerns at its side, and the
      decision fixed at the bottom. Narrow places (the side panel) stack to one column. */
  const itemView = (head, main, side, actions) => `<div class="scroll"><div class="sheet">${head}<div class="cols"><div class="stack">${main}</div><div class="stack">${side}</div></div></div></div>${actions ? `<div class="decide"><div class="inner">${actions}</div></div>` : ""}`;
  const customerLink = (email) => `<button type="button" class="link" data-customer="${esc(email)}">${esc(email)}</button>`;
  function wireLinks(scope) {
    $$("[data-customer]", scope).forEach((b) => (b.onclick = (e) => { e.stopPropagation(); go("customers", b.dataset.customer); }));
    $$("[data-copy]", scope).forEach((b) => (b.onclick = (e) => { e.stopPropagation(); copy(b.dataset.copy); }));
    $$("[data-show-order]", scope).forEach((b) => (b.onclick = (e) => { e.stopPropagation(); openPanel("order", b.dataset.showOrder); }));
    $$("[data-show-report]", scope).forEach((b) => (b.onclick = (e) => { e.stopPropagation(); openPanel("report", b.dataset.showReport); }));
  }
  const account = (email) => A("GET", `/accounts/${enc(email)}`).catch((e) => { if (e.code === "unauthorized") throw e; return null; });
  /** The licence as one line: lifetime seats and the running term. */
  function licenceLine(l) {
    if (!l) return "—";
    return [l.lifetime_seats ? T("admin.lifetimeSeats", { n: l.lifetime_seats }) : "",
      l.term && l.term.seats ? `${T(l.term.kind === "trial" ? "lic.trial" : "price.yearly")} ${T("lic.seatsPlan", { n: l.term.seats })} · ${date(l.term.expires)}` : ""].filter(Boolean).join(" + ") || "—";
  }
  const accountExpiry = (a) => (a.license?.lifetime ? T("lic.forever") : date(a.license?.expires));
  /** The same card beside every item that concerns a customer. */
  function personCard(a) {
    if (!a) return "";
    const macs = a.devices.filter((d) => d.kind !== "browser");
    return `<div class="card"><div class="person">${avatar(a.email)}<div><b title="${esc(a.email)}">${esc(a.email)}</b><small>${esc(T("con.registered", { d: date(a.created) }))}</small></div></div>
      ${facts([[T("admin.license"), licTag(a)], [T("admin.expires"), esc(accountExpiry(a))], [T("admin.devices"), `${macs.length} / ${esc(a.license?.seats ?? "—")}`],
        [T("con.paidTotal"), money(a.orders.filter((o) => o.status === "paid").reduce((n, o) => n + o.amount, 0))]])}
      ${pad(`<button type="button" class="btn" data-customer="${esc(a.email)}">${esc(T("con.openCustomer"))}</button>`)}</div>`;
  }
  /** A customer's orders; beside one order, only the others (nothing when there are none). */
  function orderList(orders, except) {
    const rows = orders.filter((o) => o.id !== except);
    if (except && !rows.length) return "";
    return card(T(except ? "con.otherOrders" : "admin.orders"), num(rows.length), rows.length
      ? `<ul class="list">${rows.map((o) => `<li><button type="button" class="row-button" data-show-order="${esc(o.id)}"><span><b>${esc(planLabel(o.plan, o.seats))}</b><span class="muted mono">${esc(o.id)}</span></span>${orderTag(o.status)}<b>${money(o.amount)}</b><span class="muted">${esc(date(o.created))}</span></button></li>`).join("")}</ul>`
      : pad(`<p class="hint">${esc(T("admin.none"))}</p>`));
  }
  const historyList = (entries) => entries.length
    ? `<ul class="list">${entries.map((e) => `<li><span class="stacked"><span><b>${esc(label("audit.", e.action))}</b></span><small class="muted">${esc([auditDetail(e), e.admin].filter(Boolean).join(" · "))}</small></span><span class="muted">${esc(time(e.at))}</span></li>`).join("")}</ul>`
    : pad(`<p class="hint">${esc(T("admin.noHistory"))}</p>`);

  // ---------- one order: confirm it, or read and correct it ----------
  async function orderItem(el, id, after, current = () => true) {
    const d = await A("GET", `/orders/${enc(id)}/detail`);
    const o = d.order, a = await account(o.email);
    if (!current()) return;
    const pending = o.status === "pending";
    const hours = Math.ceil((new Date(o.created).getTime() + DAY - Date.now()) / 3600000);
    const head = itemHead(tile("pay", "lg"), `${esc(planLabel(o.plan, o.seats))}${modeBadge(o)}`,
      `<button type="button" class="link mono" data-copy="${esc(o.id)}" title="${esc(T("admin.copy"))}">${esc(o.id)}</button> · ${esc(ago(o.created))}`,
      amount(o.amount, pending ? T("con.due") : label("order.", o.status)));
    const methods = ["alipay", "wechat", "bank", "other"];
    let main;
    if (pending) {
      const grows = o.mode === "upgrade" ? T("admin.modeUpgradeText") : T("admin.modeAddText");
      main = card(T("con.checkPayment"), hours > 0 ? `<span class="pill ${hours <= 6 ? "warn" : ""}">${esc(T("con.quoteLeft", { n: hours }))}</span>` : "",
        facts([[T("order.method"), `<span class="seg" role="radiogroup">${methods.map((m, i) => `<label><input type="radio" name="method" value="${m}"${i ? "" : " checked"}><span>${esc(T("pay." + m))}</span></label>`).join("")}</span>`],
          [T("admin.note"), `<input class="field wide" name="memo" maxlength="200" placeholder="${esc(T("admin.notePlaceholder"))}">`]]))
        + card(T("con.afterConfirm"), "", facts([[T("con.now"), esc(licenceLine(d.license))], [T("con.adds"), `<b>${esc(planLabel(o.plan, o.seats))}</b>`], [T("admin.mode"), esc(grows)]]));
    } else {
      main = card(T("con.payment"), o.manual_review ? `<span class="pill warn">${esc(T("admin.manualReview"))}</span>` : "",
        facts([[T("order.status"), orderTag(o.status)], [T("admin.paidAt"), esc(o.paid_at ? time(o.paid_at) : "—")], [T("admin.mode"), esc(T(o.mode === "upgrade" ? "admin.modeUpgradeText" : "admin.modeAddText"))],
          [T("admin.licenseNow"), esc(licenceLine(d.license))], d.replaced && [T("admin.licenseBefore"), esc(licenceLine({ lifetime_seats: d.replaced.lifetime_seats, term: d.replaced.seats ? d.replaced : null }))]]));
    }
    // A pending order's method and note are entered when it is confirmed, above.
    if (!pending) main += card(T("admin.orderNote"), "", `<form class="pad inline-form" data-note><select class="field" name="method" aria-label="${esc(T("order.method"))}">${["", ...methods].map((m) => `<option value="${m}"${(o.method || "") === m ? " selected" : ""}>${esc(m ? T("pay." + m) : "—")}</option>`).join("")}</select><input class="field wide" name="note" maxlength="500" value="${esc(o.note || "")}" aria-label="${esc(T("admin.note"))}" placeholder="${esc(T("admin.note"))}"><button class="btn">${esc(T("admin.save"))}</button></form>`)

    if (d.history.length) main += card(T("con.orderHistory"), "", historyList(d.history));
    main += orderList(a?.orders || [], o.id);
    const actions = pending
      ? `<button type="button" class="btn primary big" data-paid>${icon("check")}${esc(T("con.confirm", { a: money(o.amount) }))}<kbd>↵</kbd></button><span class="hint wide-only">${esc(T("con.confirmEffect"))}</span><span class="grow"></span><button type="button" class="btn quiet" data-delete>${esc(T("con.deleteOrder"))}</button><button type="button" class="btn danger quiet" data-cancel>${esc(T("admin.cancelOrder"))}</button>`
      : `<span class="grow"></span>${o.status !== "paid" ? `<button type="button" class="btn danger quiet" data-delete>${esc(T("con.deleteOrder"))}</button>` : ""}${o.status === "paid" && !o.manual_review ? `<button type="button" class="btn danger" data-refund>${esc(T("admin.refund"))}</button>` : ""}`;
    el.innerHTML = itemView(head, main, personCard(a), actions);
    wireLinks(el);
    const done = async (message, action) => { ui.done++; await refreshStats().catch(() => {}); await after(); toast(message, "ok", action); };
    const post = async (path, body) => A("POST", `/orders/${enc(o.id)}/${path}`, body);
    // Refused because the order moved on (paid elsewhere, or its quote expired): show where it is now.
    const refused = (err) => { fail(err); if (err.code === "order_state") after(); };
    const paid = $("[data-paid]", el);
    if (paid) paid.onclick = () => arm(paid, T("con.confirmAgain", { a: money(o.amount) }), () => busy(paid, async () => {
      try {
        await post("paid", { method: $('input[name="method"]:checked', el).value, note: $('[name="memo"]', el).value.trim() });
        await done(T("admin.paidDone", { id: o.id }), { label: T("con.openCustomer"), run: () => go("customers", o.email) });
      } catch (err) { refused(err); }
    }));
    const reason = (kind) => ask({ title: T(kind === "refund" ? "admin.refund" : "admin.cancelOrder"), text: T(kind === "refund" ? "admin.refundConfirm" : "admin.cancelConfirm", { id: o.id }),
      ok: T(kind === "refund" ? "admin.refund" : "admin.cancelOrder"), danger: true, fields: [{ name: "note", label: T("admin.note"), placeholder: T(kind === "refund" ? "admin.refundReason" : "admin.cancelReason") }] });
    for (const kind of ["cancel", "refund"]) {
      const b = $(`[data-${kind}]`, el);
      if (b) b.onclick = async () => {
        const r = await reason(kind);
        if (!r) return;
        await busy(b, async () => { try { await post(kind, r); await done(T(kind === "refund" ? "admin.refundDone" : "admin.canceled")); } catch (err) { refused(err); } });
      };
    }
    const del = $("[data-delete]", el);
    if (del) del.onclick = async () => {
      if (!await ask({ title: T("con.deleteOrder"), text: T("admin.b.confirm.orders.delete", { n: 1 }), ok: T("con.deleteOrder"), danger: true })) return;
      await busy(del, async () => {
        try {
          const res = await A("POST", "/batch", { kind: "orders", action: "delete", ids: [o.id] });
          if (!res.done) throw new Error(label("admin.b.why.", res.skipped[0]?.reason || "bad_request"));
          closePanel(); await done(T("admin.b.done", { n: 1 }));
        } catch (err) { fail(err); }
      });
    };
    const noteForm = $("[data-note]", el);
    if (noteForm) noteForm.onsubmit = async (e) => {
      e.preventDefault();
      try { await post("note", Object.fromEntries(new FormData(e.target))); toast(T("admin.noteSaved")); await after(true); } catch (err) { fail(err); }
    };
  }

  // ---------- one report: read, answer, file away ----------
  async function reportItem(el, id, after, current = () => true) {
    const r = await A("GET", `/reports/${enc(id)}`);
    const a = r.email ? await account(r.email) : null;
    if (!current()) return;
    const contact = r.contact || r.email;
    const head = itemHead(tile("fb", "lg"), esc(r.summary || label("report.", r.kind)), `${esc(label("report.", r.kind))} · <button type="button" class="link mono" data-copy="${esc(r.id)}">${esc(r.id)}</button> · ${esc(ago(r.created))}`, `<div>${reportTag(r.status)}</div>`);
    const main = (r.description ? card(T("admin.userDescription"), "", pad(`<p class="quote">${esc(r.description)}</p>`)) : "")
      + (r.file_size ? card(T("admin.preview"), r.preview_truncated ? esc(T("admin.truncated")) : "", pad(`${r.preview ? `<pre>${esc(r.preview)}</pre>` : `<p class="hint">${esc(T("admin.noPreview"))}</p>`}<button type="button" class="btn" data-file>${esc(T("admin.download"))} · ${esc(bytes(r.file_size))}</button>`)) : "")
      + (r.replies?.length ? card(T("admin.replies"), num(r.replies.length), `<ul class="list">${r.replies.map((x) => `<li><span class="stacked"><small class="muted">${esc(T("admin.replyTo", { e: x.sent_to }))} · ${esc(x.admin)} · ${esc(time(x.at))}</small><span class="quote">${esc(x.message)}</span></span></li>`).join("")}</ul>`) : "")
      + card(T("con.reply"), contact ? esc(contact) : "", contact
        ? pad(`<div class="chips" aria-label="${esc(T("admin.tpl"))}">${["info", "fixed", "more", "sub", "done"].map((t) => `<button type="button" class="btn chip" data-tpl="${t}" title="${esc(T("admin.tpl." + t + ".body"))}">${esc(T("admin.tpl." + t))}</button>`).join("")}</div><textarea name="message" maxlength="5000" aria-label="${esc(T("con.reply"))}" placeholder="${esc(T("admin.replyPlaceholder", { e: contact }))}"></textarea><label class="check-line"><input type="checkbox" name="resolve" checked> ${esc(T("admin.replyResolve"))}</label>`)
        : pad(`<p class="hint">${esc(T("admin.noContactText"))}</p>`))
      + card(T("admin.triage"), "", `<form class="pad inline-form" data-triage><select class="field" name="status" aria-label="${esc(T("order.status"))}">${["open", "resolved", "ignored"].map((s) => `<option value="${s}"${r.status === s ? " selected" : ""}>${esc(label("report.", s))}</option>`).join("")}</select><input class="field wide" name="note" maxlength="1000" value="${esc(r.note || "")}" aria-label="${esc(T("admin.note"))}" placeholder="${esc(T("admin.triageNote"))}"><button class="btn">${esc(T("admin.save"))}</button></form>`);
    const side = card(T("con.environment"), "", facts([[T("admin.appVersion"), `<span class="mono">${esc([r.app_version, r.core_version && `core ${r.core_version}`].filter(Boolean).join(" · ") || "—")}</span>`],
      [T("admin.machine"), esc([macModel(r.model), r.os].filter(Boolean).join(" · ") || "—")], [T("admin.deviceName"), `<span class="mono">${esc(r.device_id || "—")}</span>`],
      r.file_name && [T("con.file"), `<span class="mono">${esc(r.file_name)}</span>`], [T("admin.contact"), r.contact ? `<a href="mailto:${esc(r.contact)}">${esc(r.contact)}</a>` : esc(T("admin.noContact"))]])) + personCard(a);
    const actions = `${contact ? `<button type="button" class="btn primary big" data-send disabled>${esc(T("admin.sendReply"))}</button>` : ""}${r.status === "open" ? `<button type="button" class="btn big" data-resolve>${esc(T("con.resolveNoReply"))}</button>` : ""}<span class="grow"></span><button type="button" class="btn danger quiet" data-delete>${esc(T("admin.deleteReport"))}</button>`;
    el.innerHTML = itemView(head, main, side, actions);
    wireLinks(el);
    const finish = async (message) => { ui.done++; await refreshStats().catch(() => {}); await after(); toast(message); };
    const file = $("[data-file]", el);
    if (file) file.onclick = () => busy(file, async () => { try { await download(`/reports/${enc(r.id)}/file`, `${r.id}.bin`); } catch (err) { fail(err); } });
    const box = $('textarea[name="message"]', el), send = $("[data-send]", el);
    if (box) box.oninput = () => (send.disabled = !box.value.trim());
    $$("[data-tpl]", el).forEach((b) => (b.onclick = () => { box.value = T("admin.tpl." + b.dataset.tpl + ".body"); box.oninput(); box.focus(); }));
    if (send) send.onclick = () => busy(send, async () => {
      try {
        const res = await A("POST", `/reports/${enc(r.id)}/reply`, { message: box.value, status: $('[name="resolve"]', el).checked ? "resolved" : undefined });
        await finish(T("admin.replySent", { e: res.sent_to }));
      } catch (err) { fail(err); }
    });
    const resolve = $("[data-resolve]", el);
    if (resolve) resolve.onclick = () => busy(resolve, async () => { try { await A("POST", `/reports/${enc(r.id)}`, { status: "resolved", note: r.note || "" }); await finish(T("admin.reportSaved")); } catch (err) { fail(err); } });
    $("[data-triage]", el).onsubmit = async (e) => {
      e.preventDefault();
      try { await A("POST", `/reports/${enc(r.id)}`, Object.fromEntries(new FormData(e.target))); await finish(T("admin.reportSaved")); } catch (err) { fail(err); }
    };
    $("[data-delete]", el).onclick = async () => {
      if (!await ask({ title: T("admin.deleteReport"), text: T("admin.deleteReportConfirm", { id: r.id }), ok: T("admin.deleteReport"), danger: true })) return;
      try { await A("DELETE", `/reports/${enc(r.id)}`); closePanel(); await finish(T("admin.reportDeleted")); } catch (err) { fail(err); }
    };
  }

  // ---------- the side panel: an order or report beside the list it came from ----------
  let panel = null;
  function closePanel() {
    panel = null;
    const layer = $("#layer");
    if (layer) layer.innerHTML = "";
    $$("tr[aria-selected]").forEach((r) => r.removeAttribute("aria-selected"));
  }
  /** `list` holds the ids the panel can step through. */
  async function openPanel(kind, id, list) {
    const ids = list?.length ? list : panel?.kind === kind && panel.ids.includes(id) ? panel.ids : [id];
    const open = !!$(".panel");
    panel = { kind, id, ids };
    const at = ids.indexOf(id);
    $("#layer").innerHTML = `<div class="scrim${open ? " still" : ""}"></div><aside class="panel${open ? " still" : ""}" role="dialog" aria-label="${esc(id)}">
      <div class="panel-top">${ids.length > 1 ? `<button type="button" class="btn" data-step="-1" aria-label="${esc(T("con.previous"))}"${at ? "" : " disabled"}>↑</button><button type="button" class="btn" data-step="1" aria-label="${esc(T("con.next"))}"${at < ids.length - 1 ? "" : " disabled"}>↓</button><span>${at + 1} / ${ids.length}</span>` : ""}<span class="grow"></span><button type="button" class="btn" data-close>${esc(T("con.close"))}</button></div>
      <div class="panel-body"><div class="loading" aria-busy="true"></div></div></aside>`;
    $("[data-close]").onclick = $(".scrim").onclick = closePanel;
    $$("[data-step]").forEach((b) => (b.onclick = () => step(Number(b.dataset.step))));
    $$("tr[data-id]").forEach((r) => r.setAttribute("aria-selected", String(r.dataset.id === id)));
    const body = $(".panel-body"), mine = panel;
    const after = async (stay) => { if (!stay && kind === "order") { /* stays open to show the new state */ } await draw(); if (panel === mine) openPanel(kind, id, mine.ids).catch(fail); };
    try { await (kind === "order" ? orderItem : reportItem)(body, id, after, () => panel === mine); }
    catch (err) { if (panel === mine) { closePanel(); fail(err); } }
  }
  function step(by) {
    if (!panel) return;
    const next = panel.ids[panel.ids.indexOf(panel.id) + by];
    if (next) { openPanel(panel.kind, next, panel.ids); $(`tr[data-id="${CSS.escape(next)}"]`)?.scrollIntoView({ block: "nearest" }); }
  }

  // ---------- tables: selection, sorting, paging ----------
  const sortTh = (at, key, name, cls = "") => `<th class="${cls}" data-sort="${key}" tabindex="0"${at?.key === key ? ` aria-sort="${at.asc ? "ascending" : "descending"}"` : ""}>${esc(name)}</th>`;
  const sortQuery = (at) => (at ? `&sort=${at.key}&dir=${at.asc ? "asc" : "desc"}` : "");
  /** Click for ascending, again for descending, again for the list's own order. */
  function wireSort(state) {
    $$("th[data-sort]").forEach((th) => {
      th.onclick = () => { const key = th.dataset.sort, at = state.sort; state.sort = !at || at.key !== key ? { key, asc: true } : at.asc ? { key, asc: false } : null; draw(); };
      th.onkeydown = (e) => { if (e.key === "Enter") th.onclick(); };
    });
  }
  // On a phone a table keeps who, how much and in what state; `extra` columns are on the record.
  const pickCell = (key) => `<td class="pick"><input type="checkbox" data-pick="${esc(key)}"${picked.has(key) ? " checked" : ""} aria-label="${esc(key)}"></td>`;
  const pickHead = (keys) => `<th class="pick"><input type="checkbox" data-pick-all aria-label="${esc(T("admin.b.all"))}"${keys.length && keys.every((k) => picked.has(k)) ? " checked" : ""}${keys.length ? "" : " disabled"}></th>`;
  /** What each list can do to several rows at once; `danger` asks first, `typed` needs a word typed. */
  const BATCH = {
    orders: [["cancel", "admin.b.cancel"], ["delete", "admin.b.deleteOrders", "danger"]],
    reports: [["resolve", "admin.b.resolve"], ["ignore", "admin.b.ignore"], ["open", "admin.b.reopen"], ["delete", "admin.b.deleteReports", "danger"]],
    accounts: [["extend", "admin.b.extend"], ["disable", "admin.b.disable"], ["enable", "admin.b.enable"], ["end_sessions", "admin.b.endSessions"], ["delete", "admin.b.deleteAccounts", "typed"]],
    devices: [["remove", "admin.b.removeDevices", "danger"]],
  };
  function wirePicks(scope, keys, kind) {
    const paint = () => {
      const bar = $("[data-batch]");
      if (!bar) return;
      bar.hidden = !picked.size;
      bar.innerHTML = picked.size ? `<b>${esc(T("admin.b.count", { n: picked.size }))}</b>${BATCH[kind].map(([action, key, tone]) => `<button type="button" class="btn ${tone ? "danger" : ""}" data-action="${action}">${esc(T(key))}</button>`).join("")}<button type="button" class="link" data-clear>${esc(T("admin.b.clear"))}</button>` : "";
      $$("[data-action]", bar).forEach((b) => (b.onclick = () => runBatch(kind, b.dataset.action, b)));
      const clear = $("[data-clear]", bar);
      if (clear) clear.onclick = () => { picked.clear(); $$("[data-pick], [data-pick-all]").forEach((c) => (c.checked = false)); paint(); };
      const all = $("[data-pick-all]", scope);
      if (all) { const n = keys.filter((k) => picked.has(k)).length; all.checked = !!n && n === keys.length; all.indeterminate = n > 0 && n < keys.length; }
    };
    $$("[data-pick]", scope).forEach((c) => {
      c.onclick = (e) => e.stopPropagation();
      c.onchange = () => { c.checked ? picked.add(c.dataset.pick) : picked.delete(c.dataset.pick); paint(); };
    });
    $$(".pick", scope).forEach((cell) => (cell.onclick = (e) => e.stopPropagation()));
    const all = $("[data-pick-all]", scope);
    if (all) all.onchange = () => { keys.forEach((k) => (all.checked ? picked.add(k) : picked.delete(k))); $$("[data-pick]", scope).forEach((c) => (c.checked = all.checked)); paint(); };
    paint();
  }
  async function runBatch(kind, action, button) {
    const [, title, tone] = BATCH[kind].find(([a]) => a === action);
    const ids = [...picked], word = T("admin.b.word");
    const fields = tone === "typed" ? [{ name: "confirm", label: T("admin.b.typeToConfirm", { w: word }), placeholder: word }]
      : kind === "orders" && action === "cancel" ? [{ name: "note", label: T("admin.note"), placeholder: T("admin.cancelReason") }]
        : action === "extend" ? [{ name: "days", label: T("admin.b.days"), options: [14, 30, 90, 365].map((n) => [String(n), T("admin.b.daysN", { n })]) }, { name: "note", label: T("admin.note"), placeholder: T("admin.notePlaceholder") }] : [];
    const r = await ask({ title: T(title), text: T(`admin.b.confirm.${kind}.${action}`, { n: ids.length }), ok: T(title), danger: !!tone, fields });
    if (!r) return;
    if (tone === "typed" && (r.confirm || "").trim() !== word) return fail(new Error(T("admin.b.notConfirmed", { w: word })));
    await busy(button, async () => {
      try {
        const res = await A("POST", "/batch", { kind, action, ids, note: r.note || "", days: Number(r.days || 0) });
        const why = [...new Set(res.skipped.map((x) => label("admin.b.why.", x.reason)))].join(sep());
        picked.clear(); res.skipped.forEach((x) => picked.add(x.id));
        await refreshStats().catch(() => {}); await draw();
        if (res.skipped.length) toast(T("admin.b.partial", { done: res.done, skipped: res.skipped.length, why }), res.done ? "ok" : "fail");
        else toast(T("admin.b.done", { n: res.done }));
      } catch (err) { fail(err); }
    });
  }
  /** One page of a list, and the button (or scrolling to it) that brings the next. */
  function moreRow(list, more, shown) {
    return `<div class="foot-row"><span>${esc(T("admin.shown", { n: num(shown) }))}</span>${more ? `<button type="button" class="btn" data-more>${esc(T("admin.more"))}</button>` : ""}</div>`;
  }
  function wireMore(load) {
    pagingObserver?.disconnect(); pagingObserver = null;
    const button = $("[data-more]");
    if (!button) return;
    const mine = generation;
    const current = () => mine === generation && button.isConnected;
    button.onclick = () => busy(button, async () => {
      if (!current()) return;
      try { await load(current); } catch (err) { if (current()) fail(err); }
    });
    pagingObserver = new IntersectionObserver((entries, io) => {
      if (entries[0].isIntersecting && button.isConnected) {
        io.disconnect();
        if (pagingObserver === io) pagingObserver = null;
        button.click();
      }
    }, { root: $("#page"), rootMargin: "240px" });
    pagingObserver.observe(button);
  }

  // ---------- 待办: what waits, one item at a time ----------
  const skipped = { get: () => { try { return new Set(JSON.parse(sessionStorage.getItem("sluice.admin.skipped") || "[]")); } catch { return new Set(); } },
    add(key) { const s = this.get(); s.add(key); try { sessionStorage.setItem("sluice.admin.skipped", JSON.stringify([...s])); } catch { /* private window */ } } };
  let inbox = [], guardData = null;
  async function inboxItems() {
    const [orders, reports, soon, guard] = await Promise.all([A("GET", "/orders/find?status=pending"), A("GET", "/reports?status=open"), A("GET", "/accounts?status=expiring"), A("GET", "/guard")]);
    guardData = guard;
    const items = [];
    for (const o of orders.orders) items.push({ key: "pay:" + o.id, type: "pay", group: "con.group.pay", title: o.email, sub: `${planLabel(o.plan, o.seats)} · ${o.id}`, side: money(o.amount), time: ago(o.created), id: o.id });
    for (const r of reports.reports) items.push({ key: "fb:" + r.id, type: "fb", group: "con.group.fb", title: r.summary || label("report.", r.kind), sub: `${label("report.", r.kind)} · ${r.contact || r.email || T("admin.anonymous")}`, side: "", time: ago(r.created), id: r.id });
    const later = skipped.get();
    // Paid years only, as the service counts them: a trial ending needs nothing from the admin.
    for (const a of soon.accounts.filter((x) => licState(x) === "year")) {
      if (later.has("exp:" + a.email)) continue;
      const days = Math.max(0, Math.ceil((new Date(a.expires) - Date.now()) / DAY));
      items.push({ key: "exp:" + a.email, type: "exp", group: "con.group.exp", title: a.email, sub: `${T("admin.lic." + licState(a))} · ${date(a.expires)}`, side: "", time: T("admin.desk.daysLeft", { n: days }), id: a.email, days, account: a });
    }
    const due = guard.reported_hosts.filter((h) => h.devices >= guard.quorum);
    for (const preset of [...new Set(due.map((h) => h.preset))]) {
      const hosts = due.filter((h) => h.preset === preset);
      items.push({ key: "guard:" + preset, type: "guard", group: "con.group.guard", title: service(preset), sub: hosts.map((h) => h.host).join(sep()), side: "", time: T("admin.guardHosts", { n: hosts.length }), id: preset });
    }
    return items;
  }
  async function inboxPage(current) {
    const items = await inboxItems();
    if (!current()) return;
    inbox = items;
    const types = ["all", "pay", "fb", "exp", "guard"];
    header({ title: T("con.nav.inbox"), views: types.map((t) => [t, T("con.type." + t), t === "all" ? items.length : items.filter((i) => i.type === t).length]), current: ui.inboxView,
      onView: (v) => { ui.inboxView = v; ui.sel = null; draw(true); },
      extra: `${ui.done ? `<span class="progress">${esc(T("con.done", { n: ui.done }))}</span>` : ""}<span class="hint wide-only">${esc(T("con.inboxKeys"))}</span>` });
    const list = items.filter((i) => ui.inboxView === "all" || i.type === ui.inboxView);
    if (!list.length) {
      $("#page").innerHTML = `<div class="empty">${tile("pay", "lg", "check")}<b>${esc(T("admin.inbox.clear"))}</b><span>${esc(T("con.inboxClearSub"))}</span><button type="button" class="link" data-data>${esc(T("con.seeData"))}</button></div>`;
      $("[data-data]").onclick = () => go("data");
      return;
    }
    if (!list.some((i) => i.key === ui.sel)) ui.sel = list[0].key;
    let group = "";
    $("#page").innerHTML = `<div class="split"><div class="queue" role="listbox" aria-label="${esc(T("con.nav.inbox"))}">${list.map((i) => {
      const head = i.group !== group ? `<div class="q-group"><span>${esc(T((group = i.group)))}</span><span>${list.filter((x) => x.group === i.group).length}</span></div>` : "";
      return head + `<button type="button" class="q" role="option" aria-selected="${i.key === ui.sel}" data-key="${esc(i.key)}">${tile(i.type)}<b>${esc(i.title)}</b><em class="${i.side ? "amt" : ""}">${esc(i.side || i.time)}</em><span class="sub">${esc(i.sub)}</span><em>${esc(i.side ? i.time : "")}</em></button>`;
    }).join("")}</div><div class="detail" id="detail"></div></div>`;
    $$("[data-key]").forEach((b) => (b.onclick = () => select(b.dataset.key)));
    await showItem(list.find((i) => i.key === ui.sel), current);
  }
  /** Choosing an item redraws only the item: the queue stays exactly where it is. */
  function select(key) {
    if (key === ui.sel) return;
    const item = inbox.find((i) => i.key === key);
    if (!item) return;
    ui.sel = key;
    $$("[data-key]").forEach((b) => b.setAttribute("aria-selected", String(b.dataset.key === key)));
    $(`[data-key="${CSS.escape(key)}"]`)?.scrollIntoView({ block: "nearest" });
    showItem(item, () => ui.sel === key && ui.page === "inbox").catch(fail);
  }
  async function showItem(item, current) {
    const el = $("#detail");
    const mine = () => current() && el.isConnected && ui.sel === item.key;
    const list = inbox.filter((i) => ui.inboxView === "all" || i.type === ui.inboxView);
    const at = list.findIndex((i) => i.key === item.key);
    // Done with it: the next one, else the one before.
    const after = async (stay) => { if (!stay) ui.sel = (list[at + 1] || list[at - 1])?.key || null; await draw(); };
    if (item.type === "pay") await orderItem(el, item.id, after, mine);
    else if (item.type === "fb") await reportItem(el, item.id, after, mine);
    else if (item.type === "exp") await expiryItem(el, item, after, mine);
    else guardItem(el, item, after);
    if (mine()) $(".sheet", el)?.classList.add("enter");
  }
  async function expiryItem(el, item, after, current) {
    const a = await account(item.id);
    if (!current() || !a) return;
    el.innerHTML = itemView(
      itemHead(tile("exp", "lg"), esc(T("con.expiringTitle")), `${esc(a.email)} · ${esc(accountExpiry(a))}`, `<div class="amount">${item.days}<small>${esc(T("con.daysToGo"))}</small></div>`),
      // Licence and Macs are on the person card beside it; here is what helps decide.
      card(T("con.usage"), "", facts([[T("con.active30"), esc(T("admin.activeDaysValue", { n: a.active_days_30 ?? 0 }))], [T("admin.lastActive"), esc(lastSeen(a))], [T("admin.license"), esc(licenceLine(a.license))]]))
        + orderList(a.orders) + `<p class="hint">${esc(T("con.noReminder"))}</p>`,
      personCard(a),
      `<button type="button" class="btn primary big" data-open-it>${esc(T("con.openCustomer"))}</button><button type="button" class="btn big" data-extend>${esc(T("admin.plusYear"))}</button><span class="grow"></span><button type="button" class="btn" data-skip>${esc(T("con.notNow"))}</button>`);
    wireLinks(el);
    $("[data-open-it]", el).onclick = () => go("customers", a.email);
    $("[data-skip]", el).onclick = () => { skipped.add(item.key); after(); };
    $("[data-extend]", el).onclick = async () => {
      if (!await ask({ title: T("admin.plusYear"), text: T("con.extendYear", { e: a.email }), ok: T("admin.plusYear") })) return;
      try { await extend(a, 365); ui.done++; await refreshStats().catch(() => {}); await after(); toast(T("admin.saved")); } catch (err) { fail(err); }
    };
  }
  const lastSeen = (a) => { const t = a.devices.map((d) => d.last).sort().at(-1); return t ? ago(t) : "—"; };
  /** Adds days to the running term (or from today), keeping its seats. */
  function extend(a, days) {
    const l = a.license;
    const base = Math.max(Date.now(), l.term ? new Date(l.term.expires).getTime() : 0);
    return A("POST", `/accounts/${enc(a.email)}/license`, { kind: days >= 365 ? "paid" : (l.term?.kind || "trial"), seats: Math.max(1, l.term?.seats || 1), expires: Math.floor(base / 1000) + days * 86400 });
  }
  function guardItem(el, item, after) {
    const hosts = guardData.reported_hosts.filter((h) => h.preset === item.id && h.devices >= guardData.quorum);
    const chosen = () => hosts.filter((h) => picked.has(guardKey(h)));
    const count = (status) => guardData.items.filter((i) => i.preset === item.id && i.source === "admin" && i.status === status && (i.kind === "companion" || i.kind === "domain")).length;
    el.innerHTML = itemView(
      itemHead(tile("guard", "lg"), esc(T("con.guardTitle", { s: service(item.id) })), esc(T("con.guardReached", { n: hosts.length }))),
      card(T("admin.sec.guardPending"), esc(T("con.pickThenAct")), `<ul class="list">${hosts.map((h) => `<li><label class="pick-row"><input type="checkbox" data-host="${esc(guardKey(h))}"${picked.has(guardKey(h)) ? " checked" : ""}><span class="stacked"><span class="mono">${esc(h.host)}</span><small class="muted">${esc(T("con.reportedBy", { n: h.devices }))} · ${esc(ago(h.last_seen))}</small></span></label></li>`).join("")}</ul>`),
      card(T("con.criteria"), "", pad(`<p class="hint">${esc(T("admin.guardHint2"))}</p>`)) + card(T("con.serviceNow", { s: service(item.id) }), "", facts([[T("con.published"), num(count("active"))], [T("con.watching"), num(guardData.reported_hosts.filter((h) => h.preset === item.id && h.devices < guardData.quorum).length)], [T("con.rejected"), num(count("retired"))]])),
      `<button type="button" class="btn primary big" data-ok></button><button type="button" class="btn big" data-no></button><span class="grow"></span><span class="hint wide-only">${esc(T("con.affectsAll"))}</span>`);
    const sync = () => {
      const n = chosen().length;
      $("[data-ok]", el).textContent = n ? T("con.approveN", { n }) : T("con.approveSelected");
      $("[data-no]", el).textContent = n ? T("con.rejectN", { n }) : T("con.rejectSelected");
      $("[data-ok]", el).disabled = $("[data-no]", el).disabled = !n;
    };
    $$("[data-host]", el).forEach((c) => (c.onchange = () => { c.checked ? picked.add(c.dataset.host) : picked.delete(c.dataset.host); sync(); }));
    sync();
    const done = async (all) => { ui.done++; await after(!all); };
    $("[data-ok]", el).onclick = (e) => { const list = chosen(); review(list, "active", e.currentTarget, () => done(list.length === hosts.length)); };
    $("[data-no]", el).onclick = (e) => { const list = chosen(); review(list, "retired", e.currentTarget, () => done(list.length === hosts.length)); };
  }

  // ---------- 订单 ----------
  let orderPages = null;
  const orderQuery = () => { const o = ui.orders; return `${new URLSearchParams({ status: o.status, q: o.q, plan: o.plan, from: o.from, to: o.to })}${sortQuery(o.sort)}`; };
  function setPeriod(v) {
    const now = new Date(), y = now.getFullYear(), m = now.getMonth();
    const ymd = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
    const [from, to] = v === "month" ? [new Date(y, m, 1), new Date(y, m + 1, 0)] : v === "last" ? [new Date(y, m - 1, 1), new Date(y, m, 0)] : v === "year" ? [new Date(y, 0, 1), new Date(y, 11, 31)] : [null, null];
    Object.assign(ui.orders, { period: v, from: from ? ymd(from) : "", to: to ? ymd(to) : "" });
  }
  async function ordersPage(current) {
    const o = ui.orders;
    orderPages ??= pagedList(orderQuery, (q, offset) => A("GET", `/orders/find?${q}&offset=${offset}`), "orders");
    const page = await orderPages.load();
    if (!page || !current()) return;
    header({ title: T("con.nav.orders"), views: ["pending", "paid", "refunded", "canceled", "expired", ""].map((s) => [s, s ? label("order.", s) : T("admin.all")]), current: o.status,
      onView: (v) => { o.status = v; picked.clear(); draw(true); }, search: T("admin.orderSearch"), onSearch: { value: o.q, set: (v) => (o.q = v) },
      extra: `<button type="button" class="btn" data-export>${esc(T("admin.export"))}</button><button type="button" class="btn primary" data-record>${esc(T("admin.newOrder"))}</button>` });
    const exp = $("[data-export]");
    if (exp) exp.onclick = () => busy(exp, async () => { try { await download(`/orders.csv?${orderQuery()}`, `sluice-orders-${today()}.csv`); } catch (err) { fail(err); } });
    const rec = $("[data-record]");
    if (rec) rec.onclick = () => recordPayment();
    paintOrders(page);
  }
  function paintOrders(page) {
    const o = ui.orders, rows = page.orders, t = page.totals, keys = rows.map((r) => r.id);
    const total = (key, value, n) => `<div><small>${esc(T("admin.tot." + key))}</small><b>${esc(value)}</b>${n === undefined ? "" : `<span>${esc(T("admin.kpiOrders", { n: num(n) }))}</span>`}</div>`;
    $("#page").innerHTML = `<div class="table-page">
      <div class="filters"><span class="views">${[["month", "admin.thisMonth"], ["last", "admin.lastMonth"], ["year", "admin.thisYear"], ["", "admin.allTime"]].map(([v, k]) => `<button type="button" aria-selected="${o.period === v && (v || (!o.from && !o.to))}" data-period="${v}">${esc(T(k))}</button>`).join("")}</span>
        <span class="filter-group"><input type="date" class="field" data-from value="${esc(o.from)}" aria-label="${esc(T("con.from"))}"><span class="muted">–</span><input type="date" class="field" data-to value="${esc(o.to)}" aria-label="${esc(T("con.to"))}"></span>
        <select class="field" data-plan aria-label="${esc(T("admin.plan"))}">${[["", "admin.allPlans"], ["year", "price.yearly"], ["lifetime", "price.lifetime"]].map(([v, k]) => `<option value="${v}"${o.plan === v ? " selected" : ""}>${esc(T(k))}</option>`).join("")}</select></div>
      <div class="totals">${total("count", num(t.count))}${total("paid", money(t.paid_amount), t.paid)}${total("pending", money(t.pending_amount), t.pending)}${total("refunded", money(t.refunded_amount), t.refunded)}${total("canceled", num(t.canceled))}${total("net", money(t.paid_amount - t.refunded_amount))}</div>
      <div class="batch" data-batch hidden></div>
      ${rows.length ? `<div class="table-wrap"><table><thead><tr>${pickHead(keys)}${sortTh(o.sort, "email", T("field.email"), "main-col")}<th class="extra">${esc(T("order.id"))}</th><th class="extra">${esc(T("order.plan"))}</th>${sortTh(o.sort, "amount", T("order.amount"), "r")}${sortTh(o.sort, "status", T("order.status"))}<th class="wide-only">${esc(T("order.method"))}</th>${sortTh(o.sort, "created", T("order.created"), "r extra")}</tr></thead>
        <tbody>${rows.map((r) => `<tr class="row" tabindex="0" data-id="${esc(r.id)}">${pickCell(r.id)}<td class="main-col">${who(r.email)}</td><td class="mono muted extra">${esc(r.id)}</td><td class="extra">${esc(planLabel(r.plan, r.seats))}${modeBadge(r)}</td><td class="r strong">${money(r.amount)}</td><td>${orderTag(r.status)}${r.manual_review ? ` <span class="pill warn">${esc(T("admin.manualReview"))}</span>` : ""}</td><td class="muted wide-only">${esc([r.method && methodName(r.method), r.note].filter(Boolean).join(" · ") || "—")}</td><td class="r muted extra">${esc(date(r.created))}</td></tr>`).join("")}</tbody></table></div>${moreRow("orders", page.more, rows.length)}`
      : emptyState(T(o.status === "pending" && !o.q ? "admin.desk.pendingNone" : "admin.none"), o.q ? T("con.tryOtherWords") : "", "orders")}</div>`;
    $$("[data-period]").forEach((b) => (b.onclick = () => { setPeriod(b.dataset.period); draw(); }));
    $("[data-from]").onchange = (e) => { Object.assign(o, { from: e.target.value, period: "custom" }); draw(); };
    $("[data-to]").onchange = (e) => { Object.assign(o, { to: e.target.value, period: "custom" }); draw(); };
    $("[data-plan]").onchange = (e) => { o.plan = e.target.value; draw(); };
    $$("tr.row").forEach((tr) => { tr.onclick = () => openPanel("order", tr.dataset.id, keys); tr.onkeydown = (e) => { if (e.key === "Enter") tr.onclick(); }; });
    wirePicks($("#page"), keys, "orders");
    wireSort(o);
    wireMore(async (current) => { const next = await orderPages.load(true); if (next && current()) paintOrders(next); });
  }
  async function recordPayment(email) {
    const fields = [...(email ? [] : [{ name: "email", label: T("field.email"), placeholder: "name@example.com" }]),
      { name: "plan", label: T("admin.planType"), options: [["year", T("price.yearly")], ["lifetime", T("price.lifetime")]] },
      { name: "seats", label: T("order.plan"), options: [1, 2, 3].map((n) => [String(n), `${T("lic.seatsPlan", { n })} · ${money(PRICES.year[n])} / ${money(PRICES.lifetime[n])}`]) },
      { name: "mode", label: T("admin.mode"), options: [["add", T("admin.modeAddText")], ["upgrade", T("admin.modeUpgradeText")]] },
      { name: "method", label: T("order.method"), options: ["bank", "alipay", "wechat", "other"].map((m) => [m, T("pay." + m)]) },
      { name: "note", label: T("admin.note"), placeholder: T("admin.notePlaceholder") }];
    const r = await ask({ title: T("admin.newOrder"), text: email ? T("admin.recordConfirm", { e: email }) : T("admin.newOrderText"), ok: T("admin.recordButton"), fields });
    if (!r) return;
    const to = (email || r.email || "").trim().toLowerCase();
    if (!isEmail(to)) return fail(new Error(T("err.email")));
    try {
      const res = await A("POST", `/accounts/${enc(to)}/orders`, { plan: r.plan, mode: r.mode, seats: Number(r.seats), method: r.method, note: r.note });
      await refreshStats().catch(() => {}); await draw();
      toast(T("admin.recordDone", { id: res.order_id }));
      openPanel("order", res.order_id);
    } catch (err) { fail(err); }
  }

  // ---------- 客户: accounts and their Macs ----------
  let accountPages = null, devicePages = null;
  const accountQuery = () => `q=${enc(ui.customers.q)}&status=${enc(ui.customers.filter)}${sortQuery(ui.customers.sort)}`;
  const deviceQuery = () => `q=${enc(ui.devices.q)}&version=${enc(ui.devices.version)}`;
  const FILTERS = [["", "admin.all"], ["paid", "lic.active"], ["trial", "lic.trial"], ["expiring", "admin.expiring"], ["expired", "lic.expired"], ["disabled", "admin.disabled"], ["devices", "con.devicesView"]];
  async function customersPage(current) {
    if (ui.sub && ui.sub !== "devices") return customerRecord(ui.sub, current);
    const devices = ui.sub === "devices", c = ui.customers;
    const head = () => header({ title: T("con.nav.customers"), views: FILTERS.map(([v, k]) => [v, T(k)]), current: devices ? "devices" : c.filter,
      onView: (v) => { if (v === "devices") return go("customers", "devices"); c.filter = v; picked.clear(); if (ui.sub) go("customers"); else draw(true); },
      search: T(devices ? "admin.deviceSearch" : "admin.search"), onSearch: devices ? { value: ui.devices.q, set: (v) => (ui.devices.q = v) } : { value: c.q, set: (v) => (c.q = v) },
      extra: devices ? `<input class="field" data-version value="${esc(ui.devices.version)}" placeholder="${esc(T("admin.versionFilter"))}" aria-label="${esc(T("admin.appVersion"))}">` : `<button type="button" class="btn" data-export>${esc(T("admin.export"))}</button>` });
    if (devices) {
      devicePages ??= pagedList(deviceQuery, (q, offset) => A("GET", `/devices?${q}&offset=${offset}`), "devices");
      const page = await devicePages.load();
      if (!page || !current()) return;
      head();
      const version = $("[data-version]");
      if (version) version.oninput = debounce(() => { ui.devices.version = version.value.trim(); draw(); });
      return paintDevices(page);
    }
    accountPages ??= pagedList(accountQuery, (q, offset) => A("GET", `/accounts?${q}&offset=${offset}`), "accounts");
    const page = await accountPages.load();
    if (!page || !current()) return;
    head();
    const exp = $("[data-export]");
    if (exp) exp.onclick = () => busy(exp, exportAccounts);
    paintAccounts(page);
  }
  async function exportAccounts() {
    try {
      const all = [], query = accountQuery();
      for (let offset = 0; offset < 100000;) {
        const page = await A("GET", `/accounts?${query}&offset=${offset}`);
        all.push(...page.accounts); offset += page.accounts.length;
        if (!page.more || !page.accounts.length) break;
      }
      const cols = ["email", "created", "state", "seats", "expires", "devices", "paid", "app_version", "last_seen", "disabled"];
      const csv = [cols.join(",")].concat(all.map((a) => cols.map((col) => csvCell(col === "paid" ? (a.paid / 100).toFixed(2) : a[col])).join(","))).join("\n");
      save(new Blob(["﻿" + csv], { type: "text/csv" }), `sluice-accounts-${today()}.csv`);
      toast(T("admin.exported", { n: all.length }));
    } catch (err) { fail(err); }
  }
  function paintAccounts(page) {
    const c = ui.customers, rows = page.accounts, keys = rows.map((a) => a.email);
    $("#page").innerHTML = `<div class="table-page"><div class="batch" data-batch hidden></div>${rows.length ? `<div class="table-wrap"><table><thead><tr>${pickHead(keys)}${sortTh(c.sort, "email", T("field.email"), "main-col")}${sortTh(c.sort, "state", T("admin.license"))}${sortTh(c.sort, "expires", T("admin.expires"), "extra")}${sortTh(c.sort, "devices", T("admin.devices"), "r extra")}${sortTh(c.sort, "paid", T("con.paidTotal"), "r extra")}<th class="wide-only">${esc(T("admin.appVersion"))}</th>${sortTh(c.sort, "last", T("admin.lastActive"), "r extra")}</tr></thead>
      <tbody>${rows.map((a) => `<tr class="row" tabindex="0" data-id="${esc(a.email)}">${pickCell(a.email)}<td class="main-col">${who(a.email)}</td><td>${licTag(a)}</td><td class="muted extra">${esc(licState(a) === "none" ? "—" : a.lifetime ? T("lic.forever") : date(a.expires))}</td><td class="r extra">${esc(a.devices)} / ${esc(a.seats ?? "—")}</td><td class="r extra">${a.paid ? money(a.paid) : "—"}</td><td class="mono muted wide-only">${esc(a.app_version || "—")}</td><td class="r muted extra">${esc(a.last_seen ? ago(a.last_seen) : "—")}</td></tr>`).join("")}</tbody></table></div>${moreRow("accounts", page.more, rows.length)}`
      : emptyState(T("admin.none"), c.q ? T("con.tryOtherWords") : "", "customers")}</div>`;
    $$("tr.row").forEach((tr) => { tr.onclick = () => go("customers", tr.dataset.id); tr.onkeydown = (e) => { if (e.key === "Enter") tr.onclick(); }; });
    wirePicks($("#page"), keys, "accounts");
    wireSort(c);
    wireMore(async (current) => { const next = await accountPages.load(true); if (next && current()) paintAccounts(next); });
  }
  function paintDevices(page) {
    const rows = page.devices, keys = rows.map((d) => `${d.email}|${d.id}`);
    $("#page").innerHTML = `<div class="table-page"><div class="batch" data-batch hidden></div>${rows.length ? `<div class="table-wrap"><table><thead><tr>${pickHead(keys)}<th class="main-col">${esc(T("field.email"))}</th><th class="extra">${esc(T("admin.deviceName"))}</th><th class="extra">${esc(T("admin.model"))}</th><th class="extra">${esc(T("admin.os"))}</th><th>${esc(T("admin.appVersion"))}</th><th class="wide-only">${esc(T("admin.firstSeen"))}</th><th class="r">${esc(T("admin.lastActive"))}</th></tr></thead>
      <tbody>${rows.map((d, i) => `<tr class="row" tabindex="0" data-id="${esc(d.email)}">${pickCell(keys[i])}<td class="main-col">${who(d.email)}${d.disabled ? ` <span class="pill warn">${esc(T("admin.disabled"))}</span>` : ""}</td><td class="extra">${esc(d.name)}</td><td class="muted extra">${esc(macModel(d.model) || "—")}</td><td class="muted extra">${esc(d.os || "—")}</td><td class="mono">${esc(d.app_version || "—")}</td><td class="muted wide-only">${esc(date(d.created))}</td><td class="r muted">${esc(ago(d.last))}</td></tr>`).join("")}</tbody></table></div>${moreRow("devices", page.more, rows.length)}`
      : emptyState(T("admin.none"), "", "customers")}</div>`;
    $$("tr.row").forEach((tr) => { tr.onclick = () => go("customers", tr.dataset.id); tr.onkeydown = (e) => { if (e.key === "Enter") tr.onclick(); }; });
    wirePicks($("#page"), keys, "devices");
    wireMore(async (current) => { const next = await devicePages.load(true); if (next && current()) paintDevices(next); });
  }
  /** One customer: what happened (main) and what is true now (side). */
  async function customerRecord(email, current) {
    const a = await A("GET", `/accounts/${enc(email)}`);
    if (!current()) return;
    const l = a.license, macs = a.devices.filter((d) => d.kind !== "browser");
    const paid = a.orders.filter((o) => o.status === "paid").reduce((n, o) => n + o.amount, 0);
    $("#bar").innerHTML = `<button type="button" class="btn" data-back>‹ ${esc(T("con.nav.customers"))}</button>${avatar(a.email)}<h1>${esc(a.email)}</h1>${licTag(a)}<span class="grow"></span><button type="button" class="btn" data-record>${esc(T("admin.record"))}</button>`;
    const events = [
      { at: a.created, tile: ["guard", "plus"], text: esc(T("con.ev.registered")) },
      ...a.orders.map((o) => ({ at: o.created, tile: ["pay", "pay"], text: `${esc(T("con.ev.ordered"))} <button type="button" class="link" data-show-order="${esc(o.id)}">${esc(planLabel(o.plan, o.seats))} · ${money(o.amount)}</button> ${orderTag(o.status)}` })),
      ...(a.reports || []).map((r) => ({ at: r.created, tile: ["fb", "fb"], text: `<button type="button" class="link" data-show-report="${esc(r.id)}">${esc(r.summary || label("report.", r.kind))}</button> ${reportTag(r.status)}` })),
      ...(a.history || []).map((e) => ({ at: e.at, tile: ["", "check"], text: `<b>${esc(label("audit.", e.action))}</b> <span class="muted">${esc([auditDetail(e), e.admin].filter(Boolean).join(" · "))}</span>` })),
    ].sort((x, y) => new Date(y.at) - new Date(x.at));
    const end = new Date(l.term ? l.term.expires : Date.now());
    const ymd = new Date(end.getTime() - end.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
    const main = `<div class="card figures"><div><small>${esc(T("con.paidTotal"))}</small><b>${paid ? money(paid) : "—"}</b></div><div><small>${esc(T("account.created"))}</small><b>${esc(date(a.created))}</b></div><div><small>${esc(T("con.active30"))}</small><b>${esc(T("admin.activeDaysValue", { n: a.active_days_30 ?? 0 }))}</b></div></div>`
      + card(T("con.timeline"), num(events.length), `<ul class="timeline">${events.map((e) => `<li>${tile(e.tile[0], "", e.tile[1])}<div>${e.text}</div><time>${esc(date(e.at))}</time></li>`).join("")}</ul>`)
      + card(T("admin.noteLabel"), esc(T("admin.notePrivate")), `<form class="pad" data-note><textarea name="note" maxlength="500" aria-label="${esc(T("admin.noteLabel"))}">${esc(a.note || "")}</textarea><button class="btn">${esc(T("admin.saveNote"))}</button></form>`);
    const side = card(T("admin.license"), "", facts([[T("order.status"), licTag(a)], [T("con.licenceParts"), esc(licenceLine(l))], [T("admin.expires"), esc(accountExpiry(a))]])
      + pad(`<div class="button-row"><button type="button" class="btn" data-plus="365">${esc(T("admin.plusYear"))}</button><button type="button" class="btn" data-plus="14">${esc(T("admin.plusTrial"))}</button><button type="button" class="btn" data-lifetime>${esc(T("admin.makeLifetime"))}</button></div>
        <details class="adjust"><summary>${esc(T("admin.editLicense"))}</summary><form data-licence>
          <fieldset><legend>${esc(T("admin.termPart"))}</legend><label><span>${esc(T("admin.kind"))}</span><select class="field" name="kind"><option value="trial"${l.kind === "trial" ? " selected" : ""}>${esc(T("lic.trial"))}</option><option value="paid"${l.kind === "paid" ? " selected" : ""}>${esc(T("price.yearly"))}</option></select></label>
            <label><span>${esc(T("admin.seats"))}</span><input class="field" name="seats" type="number" min="0" max="20" value="${esc(l.term ? l.term.seats : 0)}"></label>
            <label><span>${esc(T("admin.expires"))}</span><input class="field" name="expires" type="date" value="${esc(ymd)}"></label></fieldset>
          <fieldset><legend>${esc(T("admin.lifetimePart"))}</legend><label><span>${esc(T("admin.seats"))}</span><input class="field" name="lifetime_seats" type="number" min="0" max="50" value="${esc(l.lifetime_seats || 0)}"></label></fieldset>
          <p class="hint">${esc(T("admin.licenseHint"))}</p><button class="btn primary">${esc(T("admin.save"))}</button></form></details>`))
      + card(T("admin.t.devices"), `${macs.length} / ${esc(l.seats)}`, macs.length
        ? `<ul class="list">${macs.map((d) => `<li><span class="stacked"><span>${esc(d.name)}</span><small class="muted">${esc([macModel(d.model), d.os, d.app_version && `Sluice ${d.app_version}`].filter(Boolean).join(" · ") || T("admin.unknownModel"))}</small><small class="muted">${esc(T("admin.deviceDates", { a: date(d.created), b: date(d.last) }))}</small></span><button type="button" class="link" data-device="${esc(d.id)}" data-name="${esc(d.name)}">${esc(T("account.revoke"))}</button></li>`).join("")}</ul>`
        : pad(`<p class="hint">${esc(T("account.noDevices"))}</p>`))
      + card(T("admin.danger"), "", facts([[T("account.current"), `<span class="mono">SLC-…-${esc(a.key.tail)}</span>`]]) + pad(`<div class="button-row"><button type="button" class="btn" data-sessions>${esc(T("admin.endSessions"))}</button><button type="button" class="btn ${a.disabled ? "primary" : "danger"}" data-disable>${esc(T(a.disabled ? "admin.enable" : "admin.disable"))}</button></div>`));
    $("#page").innerHTML = `<div class="record"><div class="sheet"><div class="cols"><div class="stack">${main}</div><div class="stack">${side}</div></div></div></div>`;
    wireLinks($("#page"));
    $("[data-back]").onclick = () => go("customers");
    $("[data-record]").onclick = () => recordPayment(a.email);
    const act = async (work, message) => { try { await work(); await refreshStats().catch(() => {}); await draw(); toast(message); } catch (err) { fail(err); } };
    const licence = (body) => act(() => A("POST", `/accounts/${enc(email)}/license`, body), T("admin.saved"));
    $("[data-note]").onsubmit = (e) => { e.preventDefault(); act(() => A("POST", `/accounts/${enc(email)}/note`, { note: new FormData(e.target).get("note") }), T("admin.accountNoteSaved")); };
    const form = $("[data-licence]");
    form.onsubmit = (e) => {
      e.preventDefault();
      const f = new FormData(form);
      licence({ kind: f.get("kind"), seats: Number(f.get("seats")), expires: Math.floor(new Date(f.get("expires") + "T23:59:59").getTime() / 1000), lifetime_seats: Number(f.get("lifetime_seats")) });
    };
    $$("[data-plus]").forEach((b) => (b.onclick = async () => {
      if (!await ask({ title: b.textContent, text: T("con.extendConfirm", { e: email, what: b.textContent }), ok: b.textContent })) return;
      act(() => extend(a, Number(b.dataset.plus)), T("admin.saved"));
    }));
    $("[data-lifetime]").onclick = async () => {
      if (!await ask({ title: T("admin.makeLifetime"), text: T("admin.makeLifetimeText", { e: email }), ok: T("admin.makeLifetime") })) return;
      const f = new FormData(form);
      licence({ kind: "paid", seats: 0, expires: 0, lifetime_seats: Math.max(1, Number(f.get("lifetime_seats")) + Number(f.get("seats"))) });
    };
    $$("[data-device]").forEach((b) => (b.onclick = async () => {
      if (!await ask({ title: T("admin.removeDevice"), text: b.dataset.name, ok: T("account.revoke"), danger: true })) return;
      act(() => A("DELETE", `/accounts/${enc(email)}/devices/${enc(b.dataset.device)}`), T("admin.deviceRemoved"));
    }));
    $("[data-sessions]").onclick = async () => {
      if (!await ask({ title: T("admin.endSessions"), text: T("admin.endSessionsConfirm", { e: email }), ok: T("admin.endSessions"), danger: true })) return;
      act(() => A("DELETE", `/accounts/${enc(email)}/sessions`), T("admin.endSessionsDone"));
    };
    $("[data-disable]").onclick = async () => {
      if (!a.disabled && !await ask({ title: T("admin.disable"), text: T("admin.disableConfirm", { e: email }), ok: T("admin.disable"), danger: true })) return;
      act(() => A("POST", `/accounts/${enc(email)}/disabled`, { disabled: !a.disabled }).catch((err) => { throw err.code === "bad_request" ? new Error(T("admin.selfDisable")) : err; }),
        T(a.disabled ? "admin.enabledDone" : "admin.disabledDone", { e: email }));
    };
  }

  // ---------- 反馈 ----------
  let reportPages = null, reportRows = [];
  const reportQuery = () => { const r = ui.reports; return `kind=${enc(r.kind)}&status=${enc(r.status)}&q=${enc(r.q)}`; };
  async function feedbackPage(current) {
    const r = ui.reports;
    reportPages ??= pagedList(reportQuery, (q, offset) => A("GET", `/reports?${q}&offset=${offset}`), "reports");
    const [page, compat] = await Promise.all([reportPages.load(), r.kind === "import-compat" ? A("GET", "/import-compat?days=30") : null]);
    if (!page || !current()) return;
    header({ title: T("con.nav.feedback"), views: [["open", T("report.open")], ["resolved", T("report.resolved")], ["ignored", T("report.ignored")], ["", T("admin.all")]], current: r.status,
      onView: (v) => { r.status = v; picked.clear(); ui.sel = null; draw(true); }, search: T("admin.reportSearch"), onSearch: { value: r.q, set: (v) => (r.q = v) },
      extra: `<select class="field" data-kind aria-label="${esc(T("admin.reportKind"))}">${[["", "admin.all"], ["diagnostics", "report.diagnostics"], ["import-compat", "report.import-compat"], ["crash", "report.crash"], ["core", "report.core"]].map(([v, k]) => `<option value="${v}"${r.kind === v ? " selected" : ""}>${esc(v ? T(k) : T("con.allKinds"))}</option>`).join("")}</select>` });
    const kind = $("[data-kind]");
    if (kind) kind.onchange = () => { r.kind = kind.value; picked.clear(); ui.sel = null; draw(); };
    await paintReports(page, compat, current);
  }
  async function paintReports(page, compat, current) {
    reportRows = page.reports;
    const keys = reportRows.map((x) => x.id);
    const compatCard = compat ? card(T("report.import-compat"), esc(T("admin.compatNote")), compat.keys.length
      ? `<div class="table-wrap"><table class="plain"><thead><tr><th>${esc(T("admin.compatKey"))}</th><th class="r">${esc(T("admin.compatReports"))}</th><th class="r">${esc(T("admin.compatDevices"))}</th><th class="r">${esc(T("admin.compatCount"))}</th></tr></thead><tbody>${compat.keys.map((k) => `<tr><td class="mono">${esc(k.key)}</td><td class="r">${num(k.reports)}</td><td class="r">${num(k.devices)}</td><td class="r">${num(k.count)}</td></tr>`).join("")}</tbody></table></div>`
      : pad(`<p class="hint">${esc(T("admin.none"))}</p>`)) : "";
    if (!reportRows.length) {
      // One element: the page stretches its child, so the summary and the empty state share it.
      $("#page").innerHTML = `<div>${compatCard ? `<div class="sheet">${compatCard}</div>` : ""}${emptyState(T(ui.reports.status === "open" && !ui.reports.q ? "admin.desk.reportsNone" : "admin.none"), ui.reports.q ? T("con.tryOtherWords") : "", "feedback")}</div>`;
      return;
    }
    if (!reportRows.some((x) => x.id === ui.sel)) ui.sel = reportRows[0].id;
    $("#page").innerHTML = `<div class="split"><div class="queue">
      <div class="q-group"><label class="pick-all"><input type="checkbox" data-pick-all> ${esc(T("admin.b.all"))}</label><span>${num(reportRows.length)}${page.more ? "+" : ""}</span></div>
      <div class="batch in-queue" data-batch hidden></div>
      ${reportRows.map((x) => `<div class="q-row"><input type="checkbox" data-pick="${esc(x.id)}"${picked.has(x.id) ? " checked" : ""} aria-label="${esc(x.id)}"><button type="button" class="q" aria-selected="${x.id === ui.sel}" data-report="${esc(x.id)}">${tile("fb")}<b>${esc(x.summary || label("report.", x.kind))}</b><em>${esc(ago(x.created))}</em><span class="sub">${esc(label("report.", x.kind))} · ${esc(x.contact || x.email || T("admin.anonymous"))}</span><em class="mono">${esc(x.app_version || "")}</em></button></div>`).join("")}
      ${page.more ? `<button type="button" class="btn queue-more" data-more>${esc(T("admin.more"))}</button>` : ""}</div><div class="detail" id="detail">${compatCard ? "" : ""}</div></div>`;
    const showReport = async (id, mine) => {
      const el = $("#detail");
      const ownsDetail = () => mine() && el.isConnected && ui.sel === id && ui.page === "feedback";
      const at = keys.indexOf(id);
      await reportItem(el, id, async (stay) => { if (!stay) ui.sel = keys[at + 1] || keys[at - 1] || null; await draw(); }, ownsDetail);
      if (ownsDetail()) {
        if (compatCard) $(".sheet", el).insertAdjacentHTML("afterbegin", compatCard);
        $(".sheet", el)?.classList.add("enter");
      }
    };
    $$("[data-report]").forEach((b) => (b.onclick = () => {
      const id = b.dataset.report;
      if (ui.sel === id) return;
      ui.sel = id;
      $$("[data-report]").forEach((x) => x.setAttribute("aria-selected", String(x === b)));
      showReport(id, () => ui.sel === id && ui.page === "feedback").catch(fail);
    }));
    wirePicks($("#page"), keys, "reports");
    wireMore(async (ownsPage) => {
      const next = await reportPages.load(true);
      if (next && ownsPage()) {
        const top = $(".queue").scrollTop;
        await paintReports(next, compat, current);
        if (current()) $(".queue").scrollTop = top;
      }
    });
    await showReport(ui.sel, () => current() && ui.page === "feedback");
  }

  // ---------- 守护清单 ----------
  const guardKey = (h) => `${h.preset}|${h.host}`;
  /** Approving changes routing for every installation, so it asks first; so does a bulk reject. */
  async function review(hosts, status, button, after) {
    const one = hosts.length === 1, approve = status === "active";
    if (approve || !one) {
      const vars = { n: num(hosts.length), h: hosts[0].host, p: [...new Set(hosts.map((h) => service(h.preset)))].join(sep()) };
      const title = T(approve ? "admin.guardApprove" : "admin.guardReject");
      if (!await ask({ title, text: T(`admin.guard${approve ? "Approve" : "Reject"}Confirm${one ? "One" : ""}`, vars), ok: title, danger: !approve })) return;
    }
    await busy(button, async () => {
      try {
        for (const h of hosts) await A("POST", "/guard", { preset: h.preset, kind: h.kind || "companion", value: h.host, status });
        picked.clear();
        toast(one ? T(approve ? "admin.guardApprovedHost" : "admin.guardRejectedHost", { h: hosts[0].host }) : T(approve ? "admin.guardApproved" : "admin.guardRejected", { n: num(hosts.length) }));
      } catch (err) { fail(err); }
      await refreshStats().catch(() => {});
      await after();
    });
  }
  async function guardPage(current) {
    const data = await A("GET", "/guard");
    if (!current()) return;
    const g = ui.guard;
    const decided = (status) => data.items.filter((i) => i.source === "admin" && i.status === status && (i.kind === "companion" || i.kind === "domain"))
      .map((i) => ({ preset: i.preset, host: i.value, kind: i.kind, updated: i.updated }));
    const sets = { due: data.reported_hosts.filter((h) => h.devices >= data.quorum), watch: data.reported_hosts.filter((h) => h.devices < data.quorum), on: decided("active"), off: decided("retired") };
    const services = [...new Set(Object.values(sets).flat().map((h) => h.preset))].sort();
    header({ title: T("con.nav.guard"), views: [["due", T("con.toReview"), sets.due.length], ["watch", T("con.watching"), sets.watch.length], ["on", T("con.published"), sets.on.length], ["off", T("con.rejected"), sets.off.length], ["usage", T("admin.sec.guardUsage")]], current: g.view,
      onView: (v) => { g.view = v; picked.clear(); draw(true); }, search: g.view === "usage" ? "" : T("admin.guardHost"), onSearch: { value: g.q, set: (v) => (g.q = v) },
      extra: g.view === "usage" ? "" : `<select class="field" data-service aria-label="${esc(T("admin.guardPreset"))}"><option value="">${esc(T("con.allServices"))}</option>${services.map((s) => `<option value="${esc(s)}"${g.service === s ? " selected" : ""}>${esc(service(s))}</option>`).join("")}</select>` });
    const select = $("[data-service]");
    if (select) select.onchange = () => { g.service = select.value; picked.clear(); draw(); };
    if (g.view === "usage") {
      const usage = data.usage || [], total = data.installations || 0;
      $("#page").innerHTML = `<div class="table-page"><p class="note-line">${esc(T("admin.guardUsageHint", { n: num(total) }))}</p>${usage.length ? `<div class="table-wrap"><table><thead><tr><th>${esc(T("admin.guardPreset"))}</th><th class="r">${esc(T("admin.guardInstalls"))}</th><th class="r">${esc(T("admin.guardShare"))}</th><th class="r">${esc(T("admin.guardRoute"))}</th></tr></thead><tbody>${usage.map((u) => `<tr><td>${esc(service(u.preset))}</td><td class="r">${num(u.devices)}</td><td class="r">${total ? Math.round(u.devices * 100 / total) + "%" : "—"}</td><td class="r">${num(u.route)}</td></tr>`).join("")}</tbody></table></div>` : emptyState(T("admin.none"), "", "guard")}</div>`;
      return;
    }
    const open = g.view === "due" || g.view === "watch";
    const rows = sets[g.view].filter((h) => (!g.service || h.preset === g.service) && (!g.q || h.host.includes(g.q.toLowerCase())));
    const keys = rows.map(guardKey);
    for (const k of picked) if (!keys.includes(k)) picked.delete(k);
    const chosen = () => rows.filter((h) => picked.has(guardKey(h)));
    const empty = { due: T("admin.guardDueNone", { n: data.quorum }), watch: T("admin.guardWatchingNone"), on: T("con.nonePublished"), off: T("con.noneRejected") }[g.view];
    const actions = (h, i) => g.view === "on" ? `<button type="button" class="link" data-one="${i}" data-status="retired">${esc(T("con.withdraw"))}</button>`
      : g.view === "off" ? `<button type="button" class="link" data-one="${i}" data-status="active">${esc(T("admin.guardApprove"))}</button>`
        : `<button type="button" class="link" data-one="${i}" data-status="active">${esc(T("admin.guardApprove"))}</button><button type="button" class="link" data-one="${i}" data-status="retired">${esc(T("admin.guardReject"))}</button>`;
    $("#page").innerHTML = `<div class="table-page"><p class="note-line">${esc(g.view === "watch" ? T("admin.guardWatchingHint", { n: data.quorum }) : T("admin.guardHint2"))}</p>
      <div class="batch" data-batch hidden></div>
      ${rows.length ? `<div class="table-wrap"><table class="hosts"><thead><tr>${open ? pickHead(keys) : ""}<th>${esc(T("admin.guardHost"))}</th><th>${esc(T("admin.guardPreset"))}</th><th class="r">${esc(T(open ? "admin.guardDevices" : "con.updated"))}</th>${open ? `<th class="r">${esc(T("admin.lastActive"))}</th>` : ""}<th></th></tr></thead>
        <tbody>${rows.map((h, i) => `<tr>${open ? pickCell(keys[i]) : ""}<td class="mono host">${esc(h.host)}</td><td class="svc">${esc(service(h.preset))}</td><td class="r extra ${open ? "" : "muted"}">${open ? num(h.devices) : esc(date(h.updated))}</td>${open ? `<td class="r muted extra">${esc(ago(h.last_seen))}</td>` : ""}<td class="r row-actions">${actions(h, i)}</td></tr>`).join("")}</tbody></table></div>`
      : emptyState(empty, "", "guard")}</div>`;
    $$("[data-one]").forEach((b) => (b.onclick = () => review([rows[Number(b.dataset.one)]], b.dataset.status, b, () => draw())));
    const paintBar = () => {
      const bar = $("[data-batch]"), list = chosen();
      bar.hidden = !list.length;
      bar.innerHTML = list.length ? `<b>${esc(T("admin.b.count", { n: list.length }))}</b><button type="button" class="btn" data-bulk="active">${esc(T("admin.guardApprove"))}</button><button type="button" class="btn danger" data-bulk="retired">${esc(T("admin.guardReject"))}</button><button type="button" class="link" data-clear>${esc(T("admin.b.clear"))}</button>` : "";
      $$("[data-bulk]", bar).forEach((b) => (b.onclick = () => review(chosen(), b.dataset.bulk, b, () => draw())));
      const clear = $("[data-clear]", bar);
      if (clear) clear.onclick = () => { picked.clear(); $$("[data-pick], [data-pick-all]").forEach((c) => (c.checked = false)); paintBar(); };
    };
    $$("[data-pick]").forEach((c) => (c.onchange = () => { c.checked ? picked.add(c.dataset.pick) : picked.delete(c.dataset.pick); paintBar(); }));
    const all = $("[data-pick-all]");
    if (all) all.onchange = () => { keys.forEach((k) => (all.checked ? picked.add(k) : picked.delete(k))); $$("[data-pick]").forEach((c) => (c.checked = all.checked)); paintBar(); };
    paintBar();
  }

  // ---------- 数据 ----------
  /** A rounded scale for an axis: 0 and four steps up to at least `max`. */
  function scale(max) {
    if (max <= 0) return [0, 1, 2, 3, 4];
    const raw = max / 4, mag = 10 ** Math.floor(Math.log10(raw));
    const size = [1, 2, 2.5, 5, 10].map((m) => m * mag).find((s) => s >= raw);
    return [0, 1, 2, 3, 4].map((i) => i * size);
  }
  /** Bars with a zero-based axis, drawn at their box's width; the value shows under the pointer. */
  function barChart(el, points, fmt) {
    const w = Math.max(320, el.clientWidth - 32), h = 220, left = 52, bottom = 22, top = 8;
    const ticks = scale(Math.max(...points.map((p) => p.v)));
    const max = ticks.at(-1) || 1, ih = h - bottom - top, bw = (w - left) / Math.max(1, points.length);
    const y = (v) => top + ih - (v / max) * ih;
    const every = Math.max(1, Math.ceil(points.length / Math.max(4, Math.floor((w - left) / 80))));
    el.innerHTML = `<svg viewBox="0 0 ${w} ${h}" role="img">${ticks.map((t) => `<line x1="${left}" x2="${w}" y1="${y(t)}" y2="${y(t)}"/><text x="${left - 8}" y="${y(t) + 4}" text-anchor="end">${esc(fmt(t))}</text>`).join("")}${points.map((p, i) => {
      const x = left + i * bw, bh = p.v ? Math.max(2, (p.v / max) * ih) : 0, width = Math.max(2, Math.min(24, bw - 2)), cx = x + (bw - width) / 2, r = Math.min(4, bh, width / 2);
      return `<rect class="hit" x="${x}" y="${top}" width="${bw}" height="${ih}" data-i="${i}"/>`
        + (p.v ? `<path class="v" d="M${cx},${y(0)}v${-(bh - r)}q0,${-r} ${r},${-r}h${width - 2 * r}q${r},0 ${r},${r}v${bh - r}z"/>` : "")
        + (i % every === 0 ? `<text x="${x + bw / 2}" y="${h - 6}" text-anchor="middle">${esc(p.label)}</text>` : "");
    }).join("")}</svg><div class="tip" hidden></div>`;
    const tip = $(".tip", el);
    $$(".hit", el).forEach((r) => {
      r.onmouseenter = () => { const p = points[r.dataset.i]; tip.textContent = `${p.label} · ${fmt(p.v)}`; tip.hidden = false; tip.style.left = `${Math.max(4, Math.min(el.clientWidth - tip.offsetWidth - 4, Number(r.getAttribute("x")) + 16))}px`; };
      r.onmouseleave = () => (tip.hidden = true);
    });
  }
  const spark = (values) => { const max = Math.max(1, ...values); return `<svg class="spark" viewBox="0 0 72 28" preserveAspectRatio="none" aria-hidden="true"><polyline points="${values.map((v, i) => `${(i / Math.max(1, values.length - 1)) * 72},${26 - (v / max) * 24}`).join(" ")}"/></svg>`; };
  function delta(now, before) {
    if (!before && !now) return esc(T("admin.m.noChange"));
    if (!before) return `<span class="delta up">${esc(T("admin.m.new"))}</span>`;
    const change = (now - before) / before;
    return `<span class="delta ${change >= 0 ? "up" : "down"}">${change >= 0 ? "↑" : "↓"} ${Math.abs(change * 100).toFixed(Math.abs(change) < 0.1 ? 1 : 0)}%</span>`;
  }
  const shortDay = (day) => { const [, m, d] = day.split("-"); return d ? (S.lang() === "en" ? `${Number(m)}/${Number(d)}` : `${Number(m)}月${Number(d)}日`) : day; };
  const METRICS = ["revenue", "signups", "active_devices", "visitors", "downloads"];
  const TREND = ["revenue", "signups", "active_devices", "visitors", "views", "downloads", "crashes"];
  const metricFmt = (key) => (key === "revenue" ? money : num);
  function breakdown(list, name = (x) => x, note = "") {
    const total = list.reduce((a, b) => a + b.count, 0), max = Math.max(1, ...list.map((b) => b.count));
    return (list.length ? list.map((b) => `<div class="hbar"><span title="${esc(name(b.label))}">${esc(name(b.label))}</span><span class="track"><i style="width:${(b.count / max) * 100}%"></i></span><span class="r">${num(b.count)} <small>${total ? Math.round((b.count / total) * 100) : 0}%</small></span></div>`).join("") : pad(`<p class="hint">${esc(T("admin.noData"))}</p>`))
      + (note ? `<p class="card-note">${esc(note)}</p>` : "");
  }
  function dataHeader(view) {
    header({ title: T("con.nav.data"), views: [["overview", T("con.overview")], ["report", T("admin.summaryTab")]], current: view, onView: (v) => go("data", v === "report" ? "report" : ""),
      extra: view === "report"
        ? `<span class="views">${[["month", "admin.byMonth"], ["year", "admin.byYear"]].map(([v, k]) => `<button type="button" data-by="${v}" aria-selected="${ui.data.by === v}">${esc(T(k))}</button>`).join("")}</span><select class="field" data-count aria-label="${esc(T("con.periods"))}">${["6", "12", "24", "36"].map((n) => `<option${ui.data.count === n ? " selected" : ""}>${n}</option>`).join("")}</select><button type="button" class="btn" data-export>${esc(T("admin.export"))}</button>`
        : `<span class="views">${["7", "30", "90", "180"].map((d) => `<button type="button" data-range="${d}" aria-selected="${ui.data.range === d}">${esc(T("admin.range" + d))}</button>`).join("")}</span>` });
  }
  async function dataPage(current) { return ui.sub === "report" ? reportPage(current) : overviewPage(current); }
  async function overviewPage(current) {
    const o = await A("GET", `/overview?days=${ui.data.range}`);
    if (!current()) return;
    dataHeader("overview");
    $$("[data-range]").forEach((b) => (b.onclick = () => { ui.data.range = b.dataset.range; $$("[data-range]").forEach((x) => x.setAttribute("aria-selected", String(x === b))); draw(); }));
    const sum = (k) => o.series.reduce((a, p) => a + (p[k] || 0), 0), days = o.series.length || 1;
    // Until the admin picks one, the chart opens on the first metric that moved.
    const metric = ui.data.metric || TREND.find((k) => sum(k)) || "revenue";
    const sub = {
      revenue: T("admin.m.revenueSub", { n: num(o.period.orders) }), signups: T("admin.m.signupsSub", { p: num(o.funnel.paying), a: num(o.funnel.accounts) }),
      active_devices: T("admin.m.activeSub", { d: num(o.active.day.devices), m: num(o.active.month.devices) }), visitors: T("admin.m.visitorsSub", { n: num(sum("views")) }), downloads: T("admin.site.downloadsSub"),
    };
    const figure = (key) => {
      const average = key === "active_devices";
      const now = average ? sum(key) / days : sum(key), before = average ? (o.previous[key] || 0) / days : (o.previous[key] || 0);
      return `<button type="button" class="stat" data-metric="${key}" aria-pressed="${metric === key}"><small>${esc(T("admin.m." + key, { n: o.days }))}</small><b>${esc(metricFmt(key)(average ? Math.round(now) : now))}</b><span>${delta(now, before)}</span><span class="stat-sub">${esc(sub[key])}</span>${spark(o.series.map((p) => p[key] || 0))}</button>`;
    };
    const site = o.site || { pages: [], sources: [] };
    const sourceName = (x) => (x === "direct" ? T("admin.site.direct") : x === "other" ? T("admin.site.other") : x);
    const unknown = (f = (k) => k) => (k) => (k === "?" ? T("admin.unknown") : f(k));
    const groups = {
      site: [T("admin.mix.site"), [["sources", T("admin.site.sources"), () => breakdown(site.sources.map((x) => ({ label: x.source, count: x.visits })), sourceName, T("admin.site.note"))], ["pages", T("admin.site.pages"), () => breakdown(site.pages.map((p) => ({ label: p.path, count: p.views })))]]],
      licences: [T("admin.mix.licenses"), [["licenses", T("admin.bd.licenses"), () => breakdown(o.licenses, (k) => label("admin.lic.", k))], ["seats", T("admin.bd.seats"), () => breakdown(o.seats, (k) => T("lic.seatsPlan", { n: k }))], ["orders", T("admin.bd.orders"), () => breakdown(o.funnel.orders, (k) => label("order.", k))]]],
      devices: [T("admin.mix.devices"), [["versions", T("admin.bd.versionsShort"), () => breakdown(o.devices.versions, unknown(), T("admin.bd.last30"))], ["os", "macOS", () => breakdown(o.devices.os, unknown())], ["models", T("admin.bd.modelsShort"), () => breakdown(o.devices.models, unknown(macModel))]]],
      crashes: [T("admin.bd.crashShort"), [["crashes", T("admin.appVersion"), () => breakdown(o.reports.by_version, unknown(), T("admin.bd.reports30"))]]],
    };
    const mix = ([id, [title, tabs]]) => {
      const at = tabs.find((t) => t[0] === ui.data.tabs[id]) || tabs[0];
      return `<section class="card"><header><span>${esc(title)}</span>${tabs.length > 1 ? `<span class="views small">${tabs.map((t) => `<button type="button" data-mix="${id}" data-tab="${t[0]}" aria-selected="${t === at}">${esc(t[1])}</button>`).join("")}</span>` : ""}</header><div class="mix">${at[2]()}</div></section>`;
    };
    const total = sum(metric);
    $("#page").innerHTML = `<div class="on-well"><div class="sheet figures-sheet"><div class="stats">${METRICS.map(figure).join("")}</div>
      <section class="card"><header><span class="views small">${TREND.map((k) => `<button type="button" data-trend="${k}" aria-selected="${k === metric}">${esc(T("admin.t2." + k))}</button>`).join("")}</span><small>${esc(T(metric === "active_devices" ? "admin.trend.avg" : "admin.trend.total", { n: o.days }))} <b>${esc(metricFmt(metric)(metric === "active_devices" ? Math.round(total / days) : total))}</b></small></header><div class="chart" data-chart></div></section>
      <div class="two">${Object.entries(groups).map(mix).join("")}</div></div></div>`;
    const chart = $("[data-chart]");
    if (total) barChart(chart, o.series.map((p) => ({ label: shortDay(p.day), v: p[metric] || 0 })), metricFmt(metric));
    else chart.innerHTML = `<p class="chart-empty">${esc(T("admin.trend.empty", { n: o.days, m: T("admin.t2." + metric) }))}</p>`;
    const pick = (m) => { ui.data.metric = m; draw(); };
    $$("[data-metric]").forEach((b) => (b.onclick = () => pick(b.dataset.metric)));
    $$("[data-trend]").forEach((b) => (b.onclick = () => pick(b.dataset.trend)));
    $$("[data-mix]").forEach((b) => (b.onclick = () => { ui.data.tabs[b.dataset.mix] = b.dataset.tab; draw(); }));
  }
  async function reportPage(current) {
    const d = ui.data;
    const { periods } = await A("GET", `/summary?by=${d.by}&count=${d.count}`);
    if (!current()) return;
    dataHeader("report");
    $$("[data-by]").forEach((b) => (b.onclick = () => { d.by = b.dataset.by; $$("[data-by]").forEach((x) => x.setAttribute("aria-selected", String(x === b))); draw(); }));
    const count = $("[data-count]");
    if (count) count.onchange = () => { d.count = count.value; draw(); };
    const yuan = (c) => c.startsWith("revenue") || c === "refund_amount";
    const exp = $("[data-export]");
    if (exp) exp.onclick = () => {
      const cols = ["period", "revenue", "revenue_year", "revenue_lifetime", "orders", "upgrades", "refunds", "refund_amount", "signups", "new_paying", "active_accounts", "active_devices", "reports", "crashes"];
      const csv = [cols.join(",")].concat(periods.map((p) => cols.map((c) => (yuan(c) ? (p[c] / 100).toFixed(2) : p[c])).join(","))).join("\n");
      save(new Blob(["﻿" + csv], { type: "text/csv" }), `sluice-${d.by}-${today()}.csv`);
    };
    const sum = (k) => periods.reduce((a, p) => a + p[k], 0);
    const cur = periods[0] || {}, prev = periods[1] || {};
    const kpi = (k, v, note) => `<div class="stat"><small>${esc(T("admin.sum." + k))}</small><b>${esc(v)}</b><span class="stat-sub">${note}</span></div>`;
    const cols = ["period", "revenue", "revenue_year", "revenue_lifetime", "orders", "upgrades", "refund_amount", "signups", "new_paying", "active_accounts", "active_devices", "reports", "crashes"];
    $("#page").innerHTML = `<div class="on-well"><div class="sheet figures-sheet"><div class="stats six">${kpi("current", money(cur.revenue || 0), `${esc(cur.period || "")} ${prev.revenue ? delta(cur.revenue, prev.revenue) : ""}`)}${kpi("total", money(sum("revenue")), esc(T("admin.kpiOrders", { n: num(sum("orders")) })))}${kpi("signups", num(sum("signups")), esc(T("admin.sum.thisPeriod", { n: num(cur.signups || 0) })))}${kpi("paying", num(sum("new_paying")), esc(T("admin.sum.thisPeriod", { n: num(cur.new_paying || 0) })))}${kpi("refunds", money(sum("refund_amount")), esc(T("admin.kpiOrders", { n: num(sum("refunds")) })))}${kpi("active", num(cur.active_devices || 0), esc(T("admin.kpiAccounts", { n: num(cur.active_accounts || 0) })))}</div>
      <section class="card"><header><span>${esc(T(d.by === "year" ? "admin.chart.revenueYear" : "admin.chart.revenueMonth"))}</span><small><b>${money(sum("revenue"))}</b></small></header><div class="chart" data-chart></div></section>
      <section class="card"><div class="table-wrap"><table class="plain figures-table"><thead><tr>${cols.map((c) => `<th class="${c === "period" ? "" : "r"}">${esc(T("admin.col." + c))}</th>`).join("")}</tr></thead><tbody>${periods.map((p) => `<tr>${cols.map((c) => c === "period" ? `<td><button type="button" class="link" data-period="${esc(p.period)}">${esc(p.period)}</button></td>` : `<td class="r">${esc(yuan(c) ? money(p[c]) : num(p[c]))}</td>`).join("")}</tr>`).join("")}<tr class="total"><td>${esc(T("admin.col.total"))}</td>${cols.slice(1).map((c) => `<td class="r">${esc(yuan(c) ? money(sum(c)) : c.startsWith("active") ? "—" : num(sum(c)))}</td>`).join("")}</tr></tbody></table></div></section></div></div>`;
    const chart = $("[data-chart]");
    if (sum("revenue")) barChart(chart, periods.slice().reverse().map((p) => ({ label: p.period, v: p.revenue })), money);
    else chart.innerHTML = `<p class="chart-empty">${esc(T("admin.chart.revenueNone"))}</p>`;
    // A period opens its orders.
    $$("[data-period]").forEach((b) => (b.onclick = () => {
      const [y, m] = b.dataset.period.split("-").map(Number);
      const last = m ? new Date(y, m, 0).getDate() : 31;
      go("orders", "", () => Object.assign(ui.orders, { status: "", period: "custom", q: "", plan: "", from: `${y}-${String(m || 1).padStart(2, "0")}-01`, to: `${y}-${String(m || 12).padStart(2, "0")}-${last}` }));
    }));
  }

  // ---------- 系统 ----------
  let auditPages = null;
  async function systemPage(current) {
    const info = ui.sub === "info";
    const head = () => header({ title: T("con.nav.system"), views: [["audit", T("admin.audit")], ["info", T("admin.system")]], current: info ? "info" : "audit", onView: (v) => go("system", v === "info" ? "info" : ""),
      search: info ? "" : T("admin.auditSearch"), onSearch: { value: ui.system.q, set: (v) => (ui.system.q = v) } });
    if (info) {
      const sys = await A("GET", "/system");
      if (!current()) return;
      head();
      const mail = { smtp: T("admin.sys.mailSmtp"), log: T("admin.sys.mailLog"), memory: T("admin.sys.mailMemory") }[sys.mail] || sys.mail;
      const row = (k, v, hint) => [T("admin.sys." + k), `${v}${hint ? `<small class="muted block">${esc(hint)}</small>` : ""}`];
      $("#page").innerHTML = `<div class="on-well"><div class="sheet"><div class="cols even">
        <div class="stack">${card(T("admin.sys.service"), "", facts([row("version", `<span class="mono">${esc(sys.version)}</span>`), row("mail", tag(sys.mail === "smtp" ? "ok" : "warn", mail), sys.mail === "smtp" ? "" : T("admin.sys.mailHint")),
          row("captcha", tag(sys.captcha ? "ok" : "", T(sys.captcha ? "admin.sys.on" : "admin.sys.off")), T("admin.sys.captchaHint")), row("trial", esc(T("admin.sys.days", { n: sys.trial_days })), "TRIAL_DAYS"),
          row("admins", sys.admins.map((x) => `<span class="mono">${esc(x)}</span>`).join("<br>"), "ADMIN_EMAILS"), row("payment", esc(sys.payment_note || "—"), "PAYMENT_INSTRUCTIONS")]) + pad(`<p class="hint">${esc(T("admin.sys.envHint"))}</p>`))}</div>
        <div class="stack">${card(T("admin.sys.data"), "", facts([row("database", esc(bytes(sys.database_bytes))), row("accounts", num(sys.counts.accounts)), row("devices", num(sys.counts.devices)), row("orders", num(sys.counts.orders)),
          row("reports", esc(`${num(sys.counts.reports)} · ${bytes(sys.counts.report_bytes)}`), T("admin.sys.reportsHint")), row("audit", num(sys.counts.audit))]))}</div></div></div></div>`;
      return;
    }
    auditPages ??= pagedList(() => `q=${enc(ui.system.q)}`, (q, offset) => A("GET", `/audit?${q}&offset=${offset}`), "entries");
    const page = await auditPages.load();
    if (!page || !current()) return;
    head();
    paintAudit(page);
  }
  function paintAudit(page) {
    const rows = page.entries;
    $("#page").innerHTML = `<div class="table-page">${rows.length ? `<div class="table-wrap"><table><thead><tr><th>${esc(T("admin.time"))}</th><th>${esc(T("admin.action"))}</th><th>${esc(T("admin.target"))}</th><th>${esc(T("admin.detail"))}</th><th class="wide-only">${esc(T("admin.admin"))}</th></tr></thead>
      <tbody>${rows.map((e) => `<tr><td class="muted">${esc(time(e.at))}</td><td>${esc(label("audit.", e.action))}</td><td>${e.target.includes("@") ? customerLink(e.target) : `<span class="${e.action === "guard" ? "" : "mono"}">${esc(auditTarget(e))}</span>`}</td><td class="muted">${esc(auditDetail(e))}</td><td class="muted wide-only">${esc(e.admin)}</td></tr>`).join("")}</tbody></table></div>${moreRow("audit", page.more, rows.length)}` : emptyState(T("admin.none"), "", "system")}</div>`;
    wireLinks($("#page"));
    wireMore(async (current) => { const next = await auditPages.load(true); if (next && current()) paintAudit(next); });
  }

  const VIEWS = { inbox: inboxPage, orders: ordersPage, customers: customersPage, feedback: feedbackPage, guard: guardPage, data: dataPage, system: systemPage };

  // ---------- find anything ----------
  function openFinder() {
    const d = $("#finder");
    d.innerHTML = `<div class="in">${icon("search")}<input id="fq" placeholder="${esc(T("admin.globalSearch"))}" aria-label="${esc(T("admin.globalSearch"))}" autocomplete="off"><kbd>Esc</kbd></div><div class="out" id="fo"></div>`;
    const input = $("#fq", d), out = $("#fo", d);
    let at = 0, found = [], seq = 0;
    const paint = (empty) => {
      out.innerHTML = found.map((f, i) => `<button type="button" class="hit-row" aria-selected="${i === at}" data-hit="${i}">${f.lead}<span>${esc(f.text)}</span><span>${f.side}</span></button>`).join("") || `<p>${esc(empty)}</p>`;
      $$("[data-hit]", out).forEach((b) => (b.onclick = () => { d.close(); found[b.dataset.hit].run(); }));
    };
    const search = debounce(async () => {
      const q = input.value.trim(), mine = ++seq;
      if (q.length < 2) { found = []; return paint(T("con.findHint")); }
      const [accounts, orders, reports] = await Promise.all([
        A("GET", `/accounts?q=${enc(q)}`).then((r) => r.accounts).catch(() => []),
        A("GET", `/orders/find?status=&q=${enc(q)}`).then((r) => r.orders).catch(() => []),
        A("GET", `/reports?q=${enc(q)}`).then((r) => r.reports).catch(() => []),
      ]);
      if (mine !== seq || input.value.trim() !== q || !d.open) return;
      at = 0;
      found = [
        ...accounts.slice(0, 5).map((a) => ({ lead: avatar(a.email), text: a.email, side: licTag(a), run: () => go("customers", a.email) })),
        ...orders.slice(0, 5).map((o) => ({ lead: tile("pay"), text: `${o.id} · ${o.email}`, side: `${money(o.amount)} ${orderTag(o.status)}`, run: () => openPanel("order", o.id) })),
        ...reports.slice(0, 5).map((r) => ({ lead: tile("fb"), text: `${r.summary || r.id} · ${r.contact || r.email || T("admin.anonymous")}`, side: reportTag(r.status), run: () => openPanel("report", r.id) })),
      ];
      paint(T("admin.none"));
    }, 200);
    input.oninput = search;
    input.onkeydown = (e) => {
      if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); if (found.length) { at = (at + (e.key === "ArrowDown" ? 1 : found.length - 1)) % found.length; paint(""); $(`[data-hit="${at}"]`, out)?.scrollIntoView({ block: "nearest" }); } }
      else if (e.key === "Enter" && found[at]) { e.preventDefault(); d.close(); found[at].run(); }
    };
    d.onclick = (e) => { if (e.target === d) d.close(); };
    paint(T("con.findHint"));
    d.showModal();
    input.focus();
  }

  // ---------- one keyboard model ----------
  let leader = 0;
  function keyboard(e) {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") { e.preventDefault(); if (!$("dialog[open]")) openFinder(); return; }
    if (e.key === "Escape") { $("#menu").hidden = true; if (!$("dialog[open]")) closePanel(); return; }
    if (e.metaKey || e.ctrlKey || e.altKey || $("dialog[open]") || e.target.closest("input, textarea, select, [contenteditable]")) return;
    const key = e.key.toLowerCase();
    const jumps = { i: "inbox", o: "orders", c: "customers", f: "feedback", g: "guard", d: "data", s: "system" };
    if (Date.now() - leader < 1200 && jumps[key]) { e.preventDefault(); leader = 0; return go(jumps[key]); }
    if (key === "g") { leader = Date.now(); return; }
    if (e.key === "?") { e.preventDefault(); return showKeys(); }
    if (e.key === "/") { const q = $("#q"); e.preventDefault(); if (q) { q.focus(); q.select(); } else openFinder(); return; }
    if (key === "r") { e.preventDefault(); draw(); refreshStats().catch(() => {}); return; }
    if (e.key === "[") { e.preventDefault(); toggleRail(); return; }
    const by = { ArrowDown: 1, j: 1, ArrowUp: -1, k: -1 }[e.key];
    if (by) {
      e.preventDefault();
      if (panel) return step(by);
      const queue = $$(".queue .q");
      if (queue.length) {
        const i = queue.findIndex((b) => b.getAttribute("aria-selected") === "true");
        if (queue[i + by]) { queue[i + by].click(); queue[i + by].scrollIntoView({ block: "nearest" }); }
      } else {
        const rows = $$("tbody tr.row"), i = rows.indexOf(document.activeElement);
        (rows[i < 0 ? 0 : i + by] || rows[i])?.focus();
      }
      return;
    }
    if (e.key === "Enter" && !e.target.closest("button, a, tr, th, summary, label")) {
      const main = $(".panel .decide .btn.primary") || $("#detail .decide .btn.primary");
      if (main && !main.disabled) { e.preventDefault(); main.click(); }
    }
  }
  function toggleRail(on) {
    const app = $(".app"), rail = on ?? !app.classList.contains("rail");
    app.classList.toggle("rail", rail);
    store.set("sluice.admin.side", rail ? "0" : "1");
  }

  // ---------- start ----------
  window.SluiceAdminPage = async function (root) {
    if (!session.get("sluice.token")) { location.replace("signin.html"); return; }
    try {
      await refreshStatsQuietly();
    } catch (err) {
      if (err.code === "unauthorized") return signedOut();
      root.innerHTML = `<div class="gate"><b>${esc(err.code === "forbidden" ? T("admin.forbidden") : err.message)}</b><a class="btn" href="account.html">${esc(T("nav.account"))}</a></div>`;
      return;
    }
    async function refreshStatsQuietly() {
      stats = await A("GET", "/stats");
      try { const r = await A("GET", "/reports?status=open"); openReports = { n: r.reports.length, more: r.more }; } catch { /* shown on the next refresh */ }
    }
    me = session.get("sluice.email") || "";
    if (!me) { try { me = (await S.api.account()).email; session.set("sluice.email", me); } catch { /* the menu shows none */ } }
    root.innerHTML = `<div class="app"><nav class="side" id="side" aria-label="${esc(T("admin.title"))}"></nav><div class="main"><header class="bar" id="bar"></header><div class="page" id="page"></div></div></div>
      <div id="menu" class="menu" role="menu" hidden></div><div id="layer"></div><dialog id="dlg"></dialog><dialog id="finder" class="finder"></dialog>`;
    if (store.get("sluice.admin.side") === "0") $(".app").classList.add("rail");
    document.addEventListener("keydown", keyboard);
    document.addEventListener("click", (e) => {
      // A theme change rebuilds the menu during its click handler. The original event path
      // still identifies it as an inside click after the old button has been detached.
      if (!e.composedPath().some((node) => node === $("#menu") || node.hasAttribute?.("data-me"))) $("#menu").hidden = true;
    });
    addEventListener("popstate", () => { const r = route(); show(r.page, r.sub); });
    addEventListener("resize", debounce(() => { if (ui.page === "data") draw(); }));
    const r = route();
    show(r.page, r.sub);
    // Keep the counts fresh while the console is open.
    setInterval(() => { if (!document.hidden) refreshStats().catch(() => {}); }, 60000);
  };
})();
