/* Sluice website: theme, language, and the email + key account flows.
 *
 * The API base URL comes from <meta name="sluice-api" content="https://…">. While it is
 * empty the site runs in demo mode: every call is simulated in this browser, and a banner
 * says so. The real contract is documented in website/AUTH.md.
 */
(function () {
  "use strict";

  // ---------- storage that never throws ----------
  const store = {
    get(k, area = localStorage) { try { return area.getItem(k); } catch { return null; } },
    set(k, v, area = localStorage) { try { area.setItem(k, v); } catch { /* private mode */ } },
    del(k, area = localStorage) { try { area.removeItem(k); } catch { /* ignore */ } },
  };
  const session = { get: (k) => store.get(k, sessionStorage), set: (k, v) => store.set(k, v, sessionStorage), del: (k) => store.del(k, sessionStorage) };

  // ---------- theme ----------
  const THEMES = ["system", "light", "dark"];
  function applyTheme(t) {
    if (t === "system") document.documentElement.removeAttribute("data-theme");
    else document.documentElement.setAttribute("data-theme", t);
    document.querySelectorAll("[data-theme-toggle]").forEach((b) => {
      b.textContent = { system: "◐", light: "☀︎", dark: "☾" }[t];
      b.title = t === "system" ? T("theme.system") : t === "light" ? T("theme.light") : T("theme.dark");
    });
  }

  // ---------- language ----------
  const EN = window.SLUICE_EN || {};
  let lang = store.get("sluice.lang") || ((navigator.language || "zh").toLowerCase().startsWith("zh") ? "zh" : "en");
  const ZH = {};
  function T(key, vars) {
    // English counts: "<key>.one" is the singular, used when {n} is 1 ("1 order", "2 orders").
    const one = lang === "en" && vars && String(vars.n) === "1" ? EN[key + ".one"] : null;
    let s = one ?? (lang === "en" ? EN[key] : null) ?? ZH[key] ?? (window.SLUICE_ZH || {})[key] ?? key;
    if (vars) for (const [k, v] of Object.entries(vars)) s = s.replaceAll(`{${k}}`, v);
    return s;
  }
  function applyLanguage() {
    document.documentElement.lang = lang === "en" ? "en" : "zh-CN";
    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const key = el.dataset.i18n;
      if (!(key in ZH)) ZH[key] = el.innerHTML;
      el.innerHTML = lang === "en" && EN[key] ? EN[key] : ZH[key];
    });
    document.querySelectorAll("[data-i18n-placeholder]").forEach((el) => {
      const key = el.dataset.i18nPlaceholder;
      if (!(key in ZH)) ZH[key] = el.getAttribute("placeholder") || "";
      el.setAttribute("placeholder", lang === "en" && EN[key] ? EN[key] : ZH[key]);
    });
    const titleKey = document.body.dataset.title;
    if (titleKey) {
      if (!(titleKey in ZH)) ZH[titleKey] = document.title;
      document.title = lang === "en" && EN[titleKey] ? EN[titleKey] : ZH[titleKey];
    }
    document.querySelectorAll("[data-lang-toggle]").forEach((b) => { b.textContent = lang === "en" ? "中文" : "EN"; });
    // The help page carries both languages with distinct section ids; point its
    // table of contents at the visible set instead of the first (hidden) match.
    document.querySelectorAll(".help-toc a[data-toc]").forEach((a) => {
      a.setAttribute("href", "#" + a.dataset.toc + (lang === "en" ? "-en" : ""));
    });
    applyTheme(store.get("sluice.theme") || "system");
  }

  // ---------- API ----------
  // An explicit server in the meta tag wins; otherwise use the gateway's /api when it
  // answers, and fall back to demo mode when no account service is reachable.
  let API_BASE = (document.querySelector('meta[name="sluice-api"]')?.content || "").replace(/\/$/, "");
  let DEMO = API_BASE === "";
  async function detectServer() {
    if (!DEMO || location.protocol === "file:") return;
    try {
      const ctl = new AbortController();
      const timer = setTimeout(() => ctl.abort(), 1500);
      const res = await fetch("/api/v1/health", { signal: ctl.signal, cache: "no-store" });
      clearTimeout(timer);
      if (res.ok && (await res.json()).ok) { API_BASE = "/api"; DEMO = false; }
    } catch { /* no server: demo mode */ }
  }
  const DEMO_CODE = "246810";
  const KEY_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"; // Crockford base32: no I, L, O, U

  function newKey() {
    const bytes = new Uint8Array(16);
    crypto.getRandomValues(bytes);
    const chars = Array.from(bytes, (b) => KEY_ALPHABET[b % 32]);
    return "SLC-" + [0, 4, 8, 12].map((i) => chars.slice(i, i + 4).join("")).join("-");
  }
  const normalizeKey = (k) => k.toUpperCase().replace(/[^0-9A-Z]/g, "").replace(/^SLC/, "")
    .replace(/O/g, "0").replace(/[IL]/g, "1");
  const formatKey = (raw) => { const k = normalizeKey(raw).slice(0, 16); return k ? "SLC-" + k.match(/.{1,4}/g).join("-") : ""; };
  const isKey = (k) => /^[0-9A-HJKMNP-TV-Z]{16}$/.test(normalizeKey(k));
  const isEmail = (e) => /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(e.trim());

  class ApiError extends Error { constructor(code, message) { super(message); this.code = code; } }

  // Demo backend: accounts live in localStorage, keys are kept as SHA-256 hashes like the
  // real server would (the plain key is shown once and never stored).
  const demo = {
    async hash(s) { const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)); return Array.from(new Uint8Array(d), (b) => b.toString(16).padStart(2, "0")).join(""); },
    accounts() { try { return JSON.parse(store.get("sluice.demo.accounts") || "{}"); } catch { return {}; } },
    save(a) { store.set("sluice.demo.accounts", JSON.stringify(a)); },
    wait: () => new Promise((r) => setTimeout(r, 450)),
  };

  async function call(method, path, body, token) {
    if (!DEMO) {
      const res = await fetch(API_BASE + path, {
        method, credentials: "include",
        headers: { "Content-Type": "application/json", "Accept-Language": lang === "en" ? "en" : "zh-CN", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
        body: body ? JSON.stringify(body) : undefined,
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        // Server messages follow Accept-Language; prefer the site's own wording when it has one.
        const own = { email_taken: "err.emailTaken", code_invalid: "err.code", code_expired: "err.code", credentials_invalid: "err.credentials", unauthorized: "err.session", email_invalid: "err.email", confirm_mismatch: "err.confirm", human_check: "err.human" }[data.error];
        throw new ApiError(data.error || "server_error", own ? T(own) : (data.message || T("err.server")));
      }
      return data;
    }
    await demo.wait();
    const accounts = demo.accounts();
    const email = (body?.email || "").trim().toLowerCase();
    switch (`${method} ${path}`) {
      case "POST /v1/auth/signup/start":
        if (accounts[email]?.verified) throw new ApiError("email_taken", T("err.emailTaken"));
        return { sent: true, expires_in: 600 };
      case "POST /v1/auth/recover/start":
        return { sent: true, expires_in: 600 }; // same answer whether or not the account exists
      case "POST /v1/auth/signup/verify":
      case "POST /v1/auth/recover/verify": {
        if (body.code !== DEMO_CODE) throw new ApiError("code_invalid", T("err.code"));
        if (path.includes("recover") && !accounts[email]) throw new ApiError("code_invalid", T("err.code"));
        const key = newKey();
        const now = new Date().toISOString();
        const prior = accounts[email];
        accounts[email] = { email, verified: true, created: prior?.created || now, keyHash: await demo.hash(normalizeKey(key)), keyTail: key.slice(-4), keyIssued: now, devices: prior?.devices || [] };
        demo.save(accounts);
        return { key, account: { email, created: accounts[email].created } };
      }
      case "POST /v1/auth/session": {
        const a = accounts[email];
        if (!a || a.keyHash !== await demo.hash(normalizeKey(body.key))) throw new ApiError("credentials_invalid", T("err.credentials"));
        const token = "demo." + crypto.getRandomValues(new Uint32Array(2)).join("");
        if (!a.devices.some((d) => d.name === "Web")) a.devices.push({ id: "web", name: "Web", kind: "browser", last: new Date().toISOString() });
        demo.save(accounts);
        session.set("sluice.demo.email", email);
        return { token, expires_in: 2592000 };
      }
      case "GET /v1/account": {
        const a = accounts[session.get("sluice.demo.email")];
        if (!a) throw new ApiError("unauthorized", T("err.session"));
        const expires = new Date(new Date(a.created).getTime() + 14 * 86400000);
        const left = Math.max(0, Math.ceil((expires - Date.now()) / 86400000));
        return { email: a.email, created: a.created, key: { tail: a.keyTail, issued: a.keyIssued }, devices: a.devices, plan: "beta",
          license: { status: left ? "trial" : "expired", kind: "trial", seats: 1, used: a.devices.filter((d) => d.kind !== "browser").length, expires: expires.toISOString(), days_left: left } };
      }
      case "POST /v1/account/key/rotate": {
        const a = accounts[session.get("sluice.demo.email")];
        if (!a) throw new ApiError("unauthorized", T("err.session"));
        const key = newKey();
        a.keyHash = await demo.hash(normalizeKey(key)); a.keyTail = key.slice(-4); a.keyIssued = new Date().toISOString();
        a.devices = a.devices.filter((d) => d.kind === "browser");
        demo.save(accounts);
        return { key };
      }
      case "DELETE /v1/account": {
        const current = session.get("sluice.demo.email");
        if (!accounts[current]) throw new ApiError("unauthorized", T("err.session"));
        if ((body?.confirm_email || "").trim().toLowerCase() !== current) throw new ApiError("confirm_mismatch", T("err.confirm"));
        delete accounts[current]; demo.save(accounts); session.del("sluice.demo.email");
        return {};
      }
      case "DELETE /v1/auth/session":
        session.del("sluice.demo.email");
        return {};
      case "GET /v1/config":
        return { turnstile_site_key: null };
      case "GET /v1/orders": {
        const a = accounts[session.get("sluice.demo.email")];
        return { orders: a?.orders || [], payment_note: "" };
      }
      case "POST /v1/orders": {
        const a = accounts[session.get("sluice.demo.email")];
        if (!a) throw new ApiError("unauthorized", T("err.session"));
        const plan = body.plan || "year";
        const order = { id: "DEMO" + Date.now().toString(36).toUpperCase(), seats: body.seats, plan, mode: body.mode || "add", amount: PRICES[plan]?.[body.seats], currency: "CNY", status: "pending", created: new Date().toISOString() };
        a.orders = [order, ...(a.orders || [])]; demo.save(accounts);
        return { order, payment_note: "" };
      }
      default:
        if (method === "POST" && /^\/v1\/orders\/[^/]+\/cancel$/.test(path)) {
          const a = accounts[session.get("sluice.demo.email")];
          const o = a?.orders?.find((x) => x.id === path.split("/")[3]);
          if (o) { o.status = "canceled"; demo.save(accounts); }
          return {};
        }
        if (path.startsWith("/v1/admin/")) throw new ApiError("forbidden", T("admin.needServer"));
        if (method === "DELETE" && path.startsWith("/v1/account/devices/")) {
          const a = accounts[session.get("sluice.demo.email")];
          if (a) { a.devices = a.devices.filter((d) => d.id !== path.split("/").pop()); demo.save(accounts); }
          return {};
        }
        throw new ApiError("not_found", T("err.server"));
    }
  }

  const tok = () => session.get("sluice.token");
  const SluiceAPI = {
    config: () => call("GET", "/v1/config"),
    signupStart: (email, captcha) => call("POST", "/v1/auth/signup/start", { email, captcha }),
    signupVerify: (email, code) => call("POST", "/v1/auth/signup/verify", { email, code }),
    recoverStart: (email, captcha) => call("POST", "/v1/auth/recover/start", { email, captcha }),
    recoverVerify: (email, code) => call("POST", "/v1/auth/recover/verify", { email, code }),
    signIn: (email, key) => call("POST", "/v1/auth/session", { email, key: formatKey(key) }),
    signOut: () => call("DELETE", "/v1/auth/session", null, session.get("sluice.token")),
    account: () => call("GET", "/v1/account", null, session.get("sluice.token")),
    rotateKey: () => call("POST", "/v1/account/key/rotate", null, session.get("sluice.token")),
    deleteAccount: (confirmEmail) => call("DELETE", "/v1/account", { confirm_email: confirmEmail }, session.get("sluice.token")),
    revokeDevice: (id) => call("DELETE", `/v1/account/devices/${encodeURIComponent(id)}`, null, session.get("sluice.token")),
    orders: () => call("GET", "/v1/orders", null, tok()),
    createOrder: (seats, plan = "year", mode = "add") => call("POST", "/v1/orders", { seats, plan, mode }, tok()),
    orderOptions: () => call("GET", "/v1/orders/options", null, tok()),
    cancelOrder: (id) => call("POST", `/v1/orders/${encodeURIComponent(id)}/cancel`, null, tok()),
    removeOrder: (id) => call("DELETE", `/v1/orders/${encodeURIComponent(id)}`, null, tok()),
    admin: (method, path, body) => call(method, "/v1/admin" + path, body, tok()),
  };

  // ---------- human check (Cloudflare Turnstile, only when the server enables it) ----------
  async function humanCheck(form) {
    let siteKey = null;
    try { if (!DEMO) siteKey = (await SluiceAPI.config()).turnstile_site_key; } catch { /* off */ }
    if (!siteKey) return { token: () => undefined, fresh: async () => undefined, reset() {} };
    const box = document.createElement("div");
    box.className = "captcha";
    form.querySelector("button[type=submit]").before(box);
    await new Promise((resolve) => {
      const s = document.createElement("script");
      s.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";
      s.onload = resolve; s.onerror = resolve;
      document.head.appendChild(s);
    });
    if (!window.turnstile) return { token: () => undefined, fresh: async () => { throw new ApiError("human_check", T("err.human")); }, reset() {} };
    let pending = null;
    const finish = (token) => { if (pending) { const done = pending; pending = null; done(token); } };
    const id = window.turnstile.render(box, {
      sitekey: siteKey, size: "flexible", language: lang === "en" ? "en" : "zh-cn",
      callback: (token) => finish(token), "error-callback": () => finish(null), "expired-callback": () => finish(null),
    });
    return {
      token: () => window.turnstile.getResponse(id) || undefined,
      reset: () => { form.querySelector("button[type=submit]").before(box); window.turnstile.reset(id); },
      fresh: (anchor) => new Promise((resolve, reject) => {
        // The email step is hidden during a resend. Put any interactive challenge by
        // the resend link, and wait for the new callback rather than reading an old token.
        anchor.before(box);
        const timer = setTimeout(() => finish(null), 120000);
        pending = (token) => { clearTimeout(timer); token ? resolve(token) : reject(new ApiError("human_check", T("err.human"))); };
        try { window.turnstile.reset(id); } catch { finish(null); }
      }),
    };
  }

  /** Prices in fen: yearly and lifetime, by number of Macs. */
  const PRICES = { year: { 1: 3600, 2: 6000, 3: 7200 }, lifetime: { 1: 10800, 2: 18000, 3: 21600 } };
  const planLabel = (plan, seats) => `${T("lic.seatsPlan", { n: seats })} · ${T(plan === "lifetime" ? "price.lifetime" : "price.yearly")}`;
  /** "3 分钟前", "2 天前" — falls back to the date after a month. */
  function ago(iso) {
    const s = Math.max(0, (Date.now() - new Date(iso).getTime()) / 1000);
    const rtf = new Intl.RelativeTimeFormat(lang === "en" ? "en" : "zh-CN", { numeric: "auto" });
    if (s < 60) return rtf.format(0, "minute");
    if (s < 3600) return rtf.format(-Math.round(s / 60), "minute");
    if (s < 86400) return rtf.format(-Math.round(s / 3600), "hour");
    if (s < 30 * 86400) return rtf.format(-Math.round(s / 86400), "day");
    return new Date(iso).toLocaleDateString(lang === "en" ? "en-US" : "zh-CN");
  }
  const money = (fen) => "¥" + (fen / 100).toFixed(fen % 100 ? 2 : 0);
  const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

  /** A filtered list owns its rows, generation and one in-flight page. */
  function pagedList(queryOf, fetchPage, key) {
    let active = null;
    return {
      async load(append = false) {
        const query = queryOf();
        if (!append || !active || active.query !== query) active = { query, rows: [], loading: false, more: true };
        const mine = active;
        if (mine.loading || (append && !mine.more)) return null;
        mine.loading = true;
        try {
          const page = await fetchPage(query, mine.rows.length);
          if (mine !== active || queryOf() !== query) return null;
          mine.rows = mine.rows.concat(page[key]); mine.more = page.more;
          return { ...page, [key]: mine.rows };
        } catch (err) {
          if (mine === active && queryOf() === query) throw err;
          return null;
        } finally { mine.loading = false; }
      },
    };
  }

  function csvCell(value) {
    let text = String(value ?? "");
    if (/^[=+@-]/.test(text)) text = "'" + text;
    return `"${text.replace(/"/g, '""')}"`;
  }

  // ---------- UI helpers ----------
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));

  /** A short confirmation that slides in at the bottom and fades away. */
  function toast(text, kind = "ok") {
    let host = document.querySelector(".toasts");
    if (!host) { host = document.createElement("div"); host.className = "toasts"; host.setAttribute("aria-live", "polite"); document.body.appendChild(host); }
    const t = document.createElement("div");
    t.className = `toast ${kind}`;
    t.textContent = text;
    host.appendChild(t);
    requestAnimationFrame(() => t.classList.add("in"));
    setTimeout(() => { t.classList.remove("in"); setTimeout(() => t.remove(), 300); }, 3200);
  }

  /**
   * A centred dialog. `actions` are buttons [{ label, value, kind }]; resolves with the value
   * of the one pressed, or null when dismissed (Esc, backdrop, ✕).
   */
  function openDialog({ title, body = "", actions = [], wide = false, onOpen }) {
    const d = document.createElement("dialog");
    d.className = `modal${wide ? " wide" : ""}`;
    d.innerHTML = `<form method="dialog"><div class="modal-head"><h3></h3><button class="icon-btn modal-x" value="" aria-label="×">✕</button></div>
      <div class="modal-body">${body}</div><div class="modal-actions"></div></form>`;
    $("h3", d).textContent = title;
    const bar = $(".modal-actions", d);
    document.body.appendChild(d);
    // Resolve from the click itself rather than the dialog's "close" event, which browsers
    // may hold until the next rendering frame.
    return new Promise((resolve) => {
      let done = false;
      const finish = (value) => {
        if (done) return;
        done = true;
        if (d.open) d.close(value ?? "");
        setTimeout(() => d.remove(), 200);
        resolve(value || null);
      };
      for (const a of actions) {
        const b = document.createElement("button");
        b.type = "button";
        b.className = `btn ${a.kind === "primary" ? "btn-primary" : a.kind === "danger" ? "btn-danger" : "btn-secondary"}`;
        b.textContent = a.label;
        b.onclick = () => finish(a.value);
        bar.appendChild(b);
      }
      $(".modal-x", d).type = "button";
      $(".modal-x", d).onclick = () => finish(null);
      d.addEventListener("cancel", (e) => { e.preventDefault(); finish(null); });
      d.addEventListener("click", (e) => { if (e.target === d) finish(null); });
      d.addEventListener("close", () => finish(d.returnValue || null), { once: true });
      d.showModal();
      onOpen?.(d);
    });
  }

  function showAlert(container, kind, title, text) {
    container.innerHTML = "";
    if (!title) return;
    const div = document.createElement("div");
    div.className = `alert ${kind}`;
    div.setAttribute("role", kind === "fail" ? "alert" : "status");
    div.innerHTML = `<span class="dot">${kind === "ok" ? "✓" : kind === "info" ? "i" : "!"}</span><div><strong></strong><p></p></div>`;
    div.querySelector("strong").textContent = title;
    div.querySelector("p").textContent = text || "";
    if (!text) div.querySelector("p").remove();
    container.appendChild(div);
  }
  function setInvalid(field, message) {
    field.classList.toggle("invalid", !!message);
    const err = $(".error", field);
    if (err) err.textContent = message || "";
  }
  async function busy(button, task) {
    const label = button.innerHTML;
    button.disabled = true;
    button.innerHTML = T("common.working");
    try { return await task(); } finally { button.disabled = false; button.innerHTML = label; }
  }
  function goTo(container, name) {
    $$(".step", container).forEach((s) => s.classList.toggle("active", s.dataset.step === name));
    const order = $$(".step", container).map((s) => s.dataset.step);
    $$(".progress i", container).forEach((bar, i) => bar.classList.toggle("on", i <= order.indexOf(name)));
    const focus = $(`.step[data-step="${name}"] input`, container);
    if (focus) setTimeout(() => focus.focus(), 50);
  }

  /** Six single-digit boxes that behave as one field (typing, paste, backspace). */
  function codeBoxes(root) {
    const boxes = $$("input", root);
    boxes.forEach((box, i) => {
      box.addEventListener("input", () => {
        const digits = box.value.replace(/\D/g, "");
        // iOS and password managers may fill the complete OTP into the first box.
        if (digits.length > 1) {
          boxes.forEach((b, j) => { b.value = digits[j] || ""; });
          boxes[Math.min(digits.length, boxes.length) - 1].focus();
        } else {
          box.value = digits;
          if (box.value && boxes[i + 1]) boxes[i + 1].focus();
        }
        root.dispatchEvent(new Event("codechange"));
      });
      box.addEventListener("keydown", (e) => { if (e.key === "Backspace" && !box.value && boxes[i - 1]) boxes[i - 1].focus(); });
      box.addEventListener("paste", (e) => {
        const digits = (e.clipboardData.getData("text") || "").replace(/\D/g, "").slice(0, 6);
        if (!digits) return;
        e.preventDefault();
        boxes.forEach((b, j) => { b.value = digits[j] || ""; });
        boxes[Math.min(digits.length, 5)].focus();
        root.dispatchEvent(new Event("codechange"));
      });
    });
    return { value: () => boxes.map((b) => b.value).join(""), clear: () => { boxes.forEach((b) => (b.value = "")); boxes[0].focus(); } };
  }

  /** A resend link that counts down before it can be used again. */
  function resendTimer(button, seconds, onResend) {
    let left = 0, timer, sending = false;
    const tick = () => {
      button.disabled = left > 0;
      button.textContent = left > 0 ? T("code.resendIn", { s: left }) : T("code.resend");
      if (left-- <= 0) clearInterval(timer);
    };
    button.addEventListener("click", async () => {
      if (left > 0 || sending) return;
      sending = true; button.disabled = true;
      try { if (await onResend()) start(); }
      finally { sending = false; button.disabled = left > 0; }
    });
    function start() { left = seconds; clearInterval(timer); tick(); timer = setInterval(tick, 1000); }
    return { start };
  }

  function keyOutputs(root, key, email) {
    $("[data-key-value]", root).textContent = key;
    $("[data-copy-key]", root).onclick = async (e) => {
      try { await navigator.clipboard.writeText(key); e.target.textContent = T("key.copied"); } catch { e.target.textContent = T("key.copyFailed"); }
      setTimeout(() => (e.target.textContent = T("key.copy")), 1600);
    };
    $("[data-download-key]", root).onclick = () => {
      const text = `${T("key.fileTitle")}\n\n${T("key.fileEmail")}: ${email}\n${T("key.fileKey")}: ${key}\n${T("key.fileDate")}: ${new Date().toLocaleString()}\n\n${T("key.fileNote")}\n`;
      const a = document.createElement("a");
      a.href = URL.createObjectURL(new Blob([text], { type: "text/plain;charset=utf-8" }));
      a.download = "Sluice-Key.txt";
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    };
  }

  // ---------- pages ----------
  function signupPage(root) {
    const alertBox = $("[data-alert]", root);
    const emailField = $("[data-field=email]", root), emailInput = $("input", emailField);
    let email = "";
    const code = codeBoxes($("[data-code]", root));
    const captchaReady = humanCheck($("[data-form=email]", root));
    const resend = resendTimer($("[data-resend]", root), 60, async () => {
      try {
        const captcha = await captchaReady;
        await SluiceAPI.signupStart(email, await captcha.fresh($("[data-resend]", root)));
        showAlert(alertBox, "");
        return true;
      } catch (err) { showAlert(alertBox, "fail", err.message); return false; }
    });

    $("[data-form=email]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      email = emailInput.value.trim();
      if (!isEmail(email)) return setInvalid(emailField, T("err.email"));
      if (!$("[data-terms]", root).checked) return showAlert(alertBox, "warn", T("err.terms"));
      setInvalid(emailField, null);
      await busy(e.submitter || $("button[type=submit]", e.target), async () => {
        try {
          await SluiceAPI.signupStart(email, (await captchaReady).token());
          showAlert(alertBox, "");
          $$("[data-email-echo]", root).forEach((el) => (el.textContent = email));
          goTo(root, "code"); resend.start();
        } catch (err) { (await captchaReady).reset(); showAlert(alertBox, "fail", err.message, err.code === "email_taken" ? T("err.emailTakenHint") : ""); }
      });
    });
    $("[data-code]", root).addEventListener("codechange", () => { if (code.value().length === 6) $("[data-form=code] button[type=submit]", root).click(); });
    $("[data-form=code]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      if (code.value().length !== 6) return showAlert(alertBox, "warn", T("err.codeLength"));
      await busy($("button[type=submit]", e.target), async () => {
        try {
          const { key } = await SluiceAPI.signupVerify(email, code.value());
          showAlert(alertBox, "");
          keyOutputs(root, key, email);
          goTo(root, "key");
        } catch (err) { showAlert(alertBox, "fail", err.message, T("err.codeHint")); code.clear(); }
      });
    });
    $("[data-back]", root).addEventListener("click", () => { goTo(root, "email"); showAlert(alertBox, ""); });
    const saved = $("[data-saved]", root), finish = $("[data-finish]", root);
    saved.addEventListener("change", () => (finish.disabled = !saved.checked));
    finish.addEventListener("click", () => { location.href = "signin.html?email=" + encodeURIComponent(email); });
  }

  function recoverPage(root) {
    const alertBox = $("[data-alert]", root);
    const emailField = $("[data-field=email]", root), emailInput = $("input", emailField);
    let email = "";
    const code = codeBoxes($("[data-code]", root));
    const captchaReady = humanCheck($("[data-form=email]", root));
    const resend = resendTimer($("[data-resend]", root), 60, async () => {
      try {
        const captcha = await captchaReady;
        await SluiceAPI.recoverStart(email, await captcha.fresh($("[data-resend]", root)));
        showAlert(alertBox, "");
        return true;
      } catch (err) { showAlert(alertBox, "fail", err.message); return false; }
    });
    $("[data-form=email]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      email = emailInput.value.trim();
      if (!isEmail(email)) return setInvalid(emailField, T("err.email"));
      setInvalid(emailField, null);
      await busy($("button[type=submit]", e.target), async () => {
        try {
          await SluiceAPI.recoverStart(email, (await captchaReady).token());
          $$("[data-email-echo]", root).forEach((el) => (el.textContent = email));
          showAlert(alertBox, "info", T("recover.sentTitle"), T("recover.sentText"));
          goTo(root, "code"); resend.start();
        } catch (err) { (await captchaReady).reset(); showAlert(alertBox, "fail", err.message); }
      });
    });
    $("[data-code]", root).addEventListener("codechange", () => { if (code.value().length === 6) $("[data-form=code] button[type=submit]", root).click(); });
    $("[data-form=code]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      if (code.value().length !== 6) return showAlert(alertBox, "warn", T("err.codeLength"));
      await busy($("button[type=submit]", e.target), async () => {
        try {
          const { key } = await SluiceAPI.recoverVerify(email, code.value());
          showAlert(alertBox, "ok", T("recover.doneTitle"), T("recover.doneText"));
          keyOutputs(root, key, email);
          goTo(root, "key");
        } catch (err) { showAlert(alertBox, "fail", err.message, T("err.codeHint")); code.clear(); }
      });
    });
    $("[data-back]", root).addEventListener("click", () => { goTo(root, "email"); showAlert(alertBox, ""); });
  }

  function signinPage(root) {
    const alertBox = $("[data-alert]", root);
    const emailField = $("[data-field=email]", root), keyField = $("[data-field=key]", root);
    const emailInput = $("input", emailField), keyInput = $("input", keyField);
    const prefill = new URLSearchParams(location.search).get("email");
    if (prefill) { emailInput.value = prefill; setTimeout(() => keyInput.focus(), 50); }
    const reveal = $("[data-reveal-key]", root);
    if (reveal) reveal.onclick = () => {
      const hidden = keyInput.type === "password";
      keyInput.type = hidden ? "text" : "password";
      reveal.textContent = T(hidden ? "signin.hide" : "signin.show");
      keyInput.focus();
    };
    keyInput.addEventListener("input", () => {
      const caret = keyInput.selectionStart === keyInput.value.length;
      const formatted = formatKey(keyInput.value);
      if (formatted !== keyInput.value && caret) keyInput.value = formatted;
    });
    $("[data-form=signin]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      const email = emailInput.value.trim(), key = keyInput.value;
      setInvalid(emailField, isEmail(email) ? null : T("err.email"));
      setInvalid(keyField, isKey(key) ? null : T("err.keyFormat"));
      if (!isEmail(email) || !isKey(key)) return;
      await busy($("button[type=submit]", e.target), async () => {
        try {
          const { token } = await SluiceAPI.signIn(email, key);
          session.set("sluice.token", token);
          session.set("sluice.email", email.trim().toLowerCase());
          location.href = "account.html";
        } catch (err) { showAlert(alertBox, "fail", err.message, T("err.credentialsHint")); }
      });
    });
  }

  async function accountPage(root) {
    const alertBox = $("[data-alert]", root);
    if (!session.get("sluice.token")) { location.replace("signin.html"); return; }
    let account;
    try { account = await SluiceAPI.account(); } catch { session.del("sluice.token"); location.replace("signin.html"); return; }
    session.set("sluice.email", account.email); session.set("sluice.admin", account.admin ? "1" : "");
    paintAccountChip();
    const date = (iso) => new Date(iso).toLocaleDateString(lang === "en" ? "en-US" : "zh-CN", { year: "numeric", month: "long", day: "numeric" });
    $("[data-account-email]", root).textContent = account.email;
    $("[data-account-created]", root).textContent = date(account.created);
    $("[data-account-plan]", root).textContent = account.license ? licenseText(account.license, date).badge : T("account.plan." + account.plan);
    $("[data-key-tail]", root).textContent = `SLC-…-${account.key.tail}`;
    $("[data-key-issued]", root).textContent = date(account.key.issued);
    const list = $("[data-devices]", root);
    const renderDevices = (devices) => {
      list.innerHTML = "";
      if (!devices.length) { list.innerHTML = `<li><span class="grow" style="color:var(--ink3)">${T("account.noDevices")}</span></li>`; return; }
      for (const d of devices) {
        const li = document.createElement("li");
        li.innerHTML = `<span class="badge ${d.kind === "browser" ? "" : "ok"}"></span><span class="grow"><b></b><small></small></span>`;
        li.querySelector(".badge").textContent = T(d.kind === "browser" ? "account.device.web" : "account.device.mac");
        li.querySelector("b").textContent = d.name;
        li.querySelector("small").textContent = [d.kind !== "browser" ? [macModel(d.model), d.os].filter(Boolean).join(" · ") : "", T("account.lastSeen", { d: date(d.last) })].filter(Boolean).join(" · ");
        if (d.kind !== "browser") {
          const btn = document.createElement("button");
          btn.className = "btn btn-secondary"; btn.textContent = T("account.revoke");
          btn.onclick = async () => {
            if (!confirm(T("account.revokeConfirm", { n: d.name }))) return;
            await busy(btn, async () => {
              try { await SluiceAPI.revokeDevice(d.id); renderDevices(devices.filter((x) => x.id !== d.id)); toast(T("account.revoked"), "ok"); }
              catch (err) { toast(err.message, "fail"); }
            });
          };
          li.appendChild(btn);
        }
        list.appendChild(li);
      }
    };
    renderDevices(account.devices);
    if (account.admin) $("[data-admin-link]", root).hidden = false;
    renderLicense(root, account.license, date, alertBox);
    $("[data-rotate]", root).addEventListener("click", async (e) => {
      if (!confirm(T("account.rotateConfirm"))) return;
      await busy(e.target, async () => {
        try {
          const { key } = await SluiceAPI.rotateKey();
          const box = $("[data-new-key]", root);
          box.hidden = false;
          keyOutputs(box, key, account.email);
          $("[data-key-tail]", root).textContent = `SLC-…-${key.slice(-4)}`;
          $("[data-key-issued]", root).textContent = date(new Date().toISOString());
          showAlert(alertBox, "ok", T("account.rotatedTitle"), T("account.rotatedText"));
          renderDevices(account.devices.filter((d) => d.kind === "browser"));
        } catch (err) { showAlert(alertBox, "fail", err.message); }
      });
    });
    $("[data-form=delete]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      const field = $("[data-field=confirm]", root), value = $("input", field).value.trim();
      if (value.toLowerCase() !== account.email.toLowerCase()) return setInvalid(field, T("err.confirm"));
      setInvalid(field, null);
      const paid = account.license?.status === "active";
      if (!confirm(paid ? T("account.deleteFinalPaid", { d: date(account.license.expires) }) : T("account.deleteFinal"))) return;
      await busy($("button[type=submit]", e.target), async () => {
        try {
          await SluiceAPI.deleteAccount(value);
          session.del("sluice.token");
          location.href = "index.html?deleted=1";
        } catch (err) { showAlert(alertBox, "fail", err.message); }
      });
    });
  }

  function licenseText(l, date) {
    if (!l) return { badge: "", cls: "", text: "—" };
    const seats = T("lic.seats", { used: l.used, seats: l.seats });
    if (l.status === "trial") return { badge: T("lic.trial"), cls: "warn", text: T("lic.trialText", { d: date(l.expires), n: l.days_left }) + " · " + seats };
    if (l.status === "active" && l.lifetime) return { badge: T("lic.lifetimeBadge"), cls: "ok", text: T("lic.lifetimeText") + (l.term?.active && l.term.kind === "paid" ? " · " + T("lic.plusYear", { n: l.term.seats, d: date(l.term.expires) }) : "") + " · " + seats };
    if (l.status === "active") return { badge: T("lic.active"), cls: "ok", text: T("lic.activeText", { d: date(l.expires) }) + " · " + seats };
    return { badge: T("lic.expired"), cls: "fail", text: T("lic.expiredText", { d: date(l.expires) }) };
  }

  function orderStatus(s) { return `<span class="badge ${s === "paid" ? "ok" : s === "pending" ? "warn" : ""}">${esc(T("order." + s))}</span>`; }

  function paintLicense(root, l, date) {
    const info = licenseText(l, date);
    const badge = $("[data-lic-badge]", root);
    badge.textContent = info.badge; badge.className = "badge " + info.cls;
    $("[data-lic-summary]", root).textContent = info.text;
    const total = l?.kind === "trial" ? 14 : 365;
    $("[data-lic-bar]", root).style.width = !l ? "0" : l.lifetime ? "100%" : Math.min(100, (l.days_left / total) * 100) + "%";
    $("[data-lic-days]", root).textContent = !l ? "" : l.lifetime ? T("lic.forever") : T("lic.daysLeft", { n: l.days_left });
    const plan = $("[data-account-plan]", root);
    if (plan && l) plan.textContent = info.badge;
  }

  async function renderLicense(root, l, date, alertBox) {
    paintLicense(root, l, date);
    let current = l, poll = null;
    const want = new URLSearchParams(location.search).get("buy");
    if (want) { const r = $(`[data-plans] input[value="${CSS.escape(want)}"]`, root); if (r) r.checked = true; setTimeout(() => $("#license")?.scrollIntoView({ behavior: "smooth" }), 100); }
    const note = $("[data-pay-note]", root);
    const table = $("[data-my-orders]", root);
    note.hidden = true;
    let paymentNote = "";
    // Orders the buyer said they paid, waiting for an admin; kept in this browser only.
    const claimed = (id) => store.get("sluice.paid." + id) === "1";
    const claim = (id) => store.set("sluice.paid." + id, "1");
    let payDialog = null;
    const showPayment = async (order) => {
      const body = `
        <div class="pay">
          <img class="payment-qr" src="assets/payment-alipay.png?v=4" alt="${esc(T("lic.qrAlt"))}">
          <div class="pay-info">
            <div class="pay-amount">${money(order.amount)}</div>
            <div class="pay-plan">${esc(planLabel(order.plan, order.seats))}</div>
            <div class="pay-id"><span>${esc(T("order.id"))}</span><button type="button" class="mono link-btn" data-copy-id>${esc(order.id)}</button></div>
            <ol class="pay-steps">
              <li>${esc(T("lic.payStep1"))}</li>
              <li>${esc(T("lic.payStep2", { id: order.id }))}</li>
              <li>${esc(T("lic.payStep3"))}</li>
            </ol>
            ${paymentNote ? `<p class="pay-extra">${esc(paymentNote)}</p>` : ""}
          </div>
        </div>`;
      const result = await openDialog({ title: T("lic.payTitle"), wide: true, body,
        actions: [{ label: T("lic.payLater"), value: "later" }, { label: T("lic.paidButton"), value: "paid", kind: "primary" }],
        onOpen: (d) => { payDialog = d; $("[data-copy-id]", d).onclick = async (e) => { e.preventDefault(); try { await navigator.clipboard.writeText(order.id); toast(T("admin.copied", { v: order.id }), "ok"); } catch { /* not allowed */ } }; } });
      payDialog = null;
      if (result === "paid") { claim(order.id); toast(T("lic.claimed"), "ok"); await load(); }
    };
    const load = async () => {
      let data;
      try { data = await SluiceAPI.orders(); } catch (err) { table.innerHTML = `<tr><td class="empty">${esc(err.message)}</td></tr>`; return; }
      if (!data.orders.length) { table.innerHTML = `<tr><td class="empty">${esc(T("lic.noOrders"))}</td></tr>`; return; }
      paymentNote = data.payment_note || "";
      const state = (o) => o.status !== "pending" ? orderStatus(o.status)
        : claimed(o.id) ? `<span class="badge info">${esc(T("order.confirming"))}</span>` : `<span class="badge warn">${esc(T("order.unpaid"))}</span>`;
      table.innerHTML = `<tr><th>${esc(T("order.id"))}</th><th>${esc(T("order.plan"))}</th><th>${esc(T("order.amount"))}</th><th>${esc(T("order.created"))}</th><th>${esc(T("order.status"))}</th><th></th></tr>` +
        data.orders.map((o) => `<tr><td><button class="mono link-btn" data-copy-order="${esc(o.id)}" title="${esc(T("admin.copy"))}">${esc(o.id)}</button></td><td>${esc(planLabel(o.plan, o.seats))}</td><td>${money(o.amount)}</td><td>${esc(date(o.created))}</td><td>${state(o)}</td><td class="actions">${o.status === "pending"
          ? `<button class="btn ${claimed(o.id) ? "btn-secondary" : "btn-primary"}" data-pay="${esc(o.id)}">${esc(T(claimed(o.id) ? "lic.viewQr" : "lic.payNow"))}</button> <button class="btn btn-secondary" data-cancel="${esc(o.id)}">${esc(T("order.cancel"))}</button>`
          : `<button class="btn btn-secondary btn-quiet" data-remove="${esc(o.id)}" data-status="${esc(o.status)}">${esc(T("order.remove"))}</button>`}</td></tr>`).join("");
      $$("[data-remove]", table).forEach((b) => (b.onclick = async () => {
        const id = b.dataset.remove;
        const kept = b.dataset.status === "paid" || b.dataset.status === "refunded";
        const sure = await openDialog({ title: T("order.removeTitle"), body: `<p>${esc(T(kept ? "order.removeKept" : "order.removeText", { id }))}</p>`,
          actions: [{ label: T("lic.keep"), value: "keep" }, { label: T("order.remove"), value: "remove", kind: "danger" }] });
        if (sure !== "remove") return;
        await busy(b, async () => { try { await SluiceAPI.removeOrder(id); toast(T("order.removed"), "ok"); await load(); } catch (err) { toast(err.message, "fail"); } });
      }));
      $$("[data-pay]", table).forEach((b) => (b.onclick = () => showPayment(data.orders.find((o) => o.id === b.dataset.pay))));
      $$("[data-copy-order]", table).forEach((b) => (b.onclick = async () => {
        try { await navigator.clipboard.writeText(b.dataset.copyOrder); toast(T("admin.copied", { v: b.dataset.copyOrder }), "ok"); } catch { /* not allowed */ }
      }));
      $$("[data-cancel]", table).forEach((b) => (b.onclick = async () => {
        const id = b.dataset.cancel;
        const sure = await openDialog({ title: T("lic.cancelTitle"), body: `<p>${esc(T(claimed(id) ? "lic.cancelPaid" : "lic.cancelText", { id }))}</p>`,
          actions: [{ label: T("lic.keep"), value: "keep" }, { label: T("order.cancel"), value: "cancel", kind: "danger" }] });
        if (sure !== "cancel") return;
        await busy(b, async () => { try { await SluiceAPI.cancelOrder(id); toast(T("lic.canceled"), "ok"); await load(); } catch (err) { toast(err.message, "fail"); } });
      }));
      const pending = data.orders.find((o) => o.status === "pending");
      // While an order waits for payment, check every 20 s so the page updates by itself.
      clearInterval(poll); poll = null;
      if (pending) poll = setInterval(async () => {
        if (document.hidden) return;
        try {
          const fresh = (await SluiceAPI.account()).license;
          if (fresh && (fresh.expires !== current?.expires || fresh.seats !== current?.seats)) {
            current = fresh; paintLicense(root, fresh, date); payDialog?.close(""); toast(T("lic.activated"), "ok"); await load();
          }
        } catch { /* try again next time */ }
      }, 20000);
    };
    let plan = new URLSearchParams(location.search).get("plan") === "lifetime" ? "lifetime" : "year";
    const paintPlans = () => {
      $$("[data-plan-switch] [data-plan]", root).forEach((b) => b.setAttribute("aria-selected", String(b.dataset.plan === plan)));
      $$("[data-price]", root).forEach((el) => { el.textContent = `${money(PRICES[plan][el.dataset.price])} ${T(plan === "lifetime" ? "price.once" : "price.year")}`; });
      $("[data-buy-hint]", root)?.remove();
      const ups = options.filter((o) => o.plan === plan && o.upgrade);
      if (current?.lifetime_seats || ups.length) {
        $("[data-plans]", root).insertAdjacentHTML("afterend", `<p class="hint-line" data-buy-hint>${esc(T(plan === "year" ? "lic.yearOnLifetime" : ups.length ? "lic.upgradeHint" : "lic.haveLifetime", { n: current?.lifetime_seats || 0 }))}</p>`);
      }
      for (const o of options.filter((x) => x.plan === plan && x.upgrade)) {
        const el = $(`[data-price="${o.seats}"]`, root);
        if (el) el.textContent += ` · ${T("lic.upgradeFor", { m: money(o.upgrade.amount) })}`;
      }
    };
    let options = [];
    const loadOptions = async () => { try { options = (await SluiceAPI.orderOptions()).options; } catch { options = []; } paintPlans(); };
    $$("[data-plan-switch] [data-plan]", root).forEach((b) => (b.onclick = () => { plan = b.dataset.plan; paintPlans(); }));
    paintPlans();
    loadOptions();
    $("[data-buy]", root).onclick = async (e) => {
      const seats = Number($("[data-plans] input:checked", root)?.value || 1);
      const opt = options.find((o) => o.plan === plan && o.seats === seats) || { add: { amount: PRICES[plan][seats], seats_after: seats }, upgrade: null };
      // Renewing a live yearly license adds the year after its end date; lifetime never ends.
      const term = current?.term;
      const base = term?.active && term.kind === "paid" ? new Date(term.expires) : new Date();
      const until = plan === "lifetime" ? null : new Date(base.getTime() + 365 * 86400000);
      const choice = (mode, o, title, text, checked) => `<label class="choice"><input type="radio" name="mode" value="${mode}"${checked ? " checked" : ""}>
        <span><b>${esc(title)} · ${money(o.amount)}</b><small>${esc(text)}</small><small>${esc(T("lic.seatsAfter", { n: o.seats_after }))}</small></span></label>`;
      const both = !!opt.upgrade;
      const ok = await openDialog({ title: T("lic.confirmTitle"), body: `
        <dl class="kv compact confirm">
          <dt>${esc(T("order.plan"))}</dt><dd>${esc(planLabel(plan, seats))}</dd>
          ${both ? "" : `<dt>${esc(T("order.amount"))}</dt><dd class="price-strong">${money(opt.add.amount)}</dd>
          <dt>${esc(T("lic.seatsAfterLabel"))}</dt><dd>${esc(T("lic.seatsPlan", { n: opt.add.seats_after }))}</dd>`}
          <dt>${esc(T("lic.validUntil"))}</dt><dd>${esc(until ? date(until.toISOString()) : T("lic.forever"))}</dd>
        </dl>
        ${both ? `<div class="choices" data-mode-choices>
          ${choice("upgrade", opt.upgrade, T("lic.modeUpgrade"), T(current?.lifetime_seats ? "lic.modeUpgradeText" : "lic.modeUpgradeYear"), true)}
          ${choice("add", opt.add, T("lic.modeAdd"), T(plan === "lifetime" ? "lic.modeAddText" : "lic.modeAddYear"), false)}
        </div>` : ""}
        <p class="muted">${esc(T("lic.confirmText"))}</p>`,
        actions: [{ label: T("admin.cancel"), value: "no" }, { label: T("lic.confirmButton"), value: "yes", kind: "primary" }] });
      const mode = both ? (document.querySelector("[data-mode-choices] input:checked")?.value || "upgrade") : "add";
      if (ok !== "yes") return;
      await busy(e.target, async () => {
        try { const r = await SluiceAPI.createOrder(seats, plan, mode); paymentNote = r.payment_note || paymentNote; await load(); loadOptions(); showPayment(r.order); }
        catch (err) { toast(err.message, "fail"); }
      });
    };
    await load();
  }

  /** Mac model identifiers to names people know; anything else shows as reported. */
  function macModel(id) {
    if (!id) return "";
    const names = { MacBookAir: "MacBook Air", MacBookPro: "MacBook Pro", iMac: "iMac", Macmini: "Mac mini", MacPro: "Mac Pro", Mac: "Mac" };
    const m = /^([A-Za-z]+)(\d+),(\d+)$/.exec(id);
    return m && names[m[1]] && m[1] !== "Mac" ? `${names[m[1]]} (${id})` : id;
  }

  function pricingPage() {
    const per = { year: { 1: "price.oneText", 2: "price.twoText", 3: "price.threeText" }, lifetime: { 1: "price.oneLife", 2: "price.twoLife", 3: "price.threeLife" } };
    const paint = (plan) => {
      $$("[data-plan-switch] [data-plan]").forEach((b) => b.setAttribute("aria-selected", String(b.dataset.plan === plan)));
      $$("[data-plan-cards] [data-seats]").forEach((card) => {
        const n = card.dataset.seats;
        $("[data-amount]", card).textContent = money(PRICES[plan][n]);
        $("[data-unit]", card).textContent = T(plan === "lifetime" ? "price.once" : "price.year");
        const note = $("[data-per]", card);
        note.dataset.i18n = per[plan][n]; note.textContent = T(per[plan][n]);
        $("[data-buy-link]", card).href = `account.html?buy=${n}${plan === "lifetime" ? "&plan=lifetime" : ""}#license`;
        card.classList.remove("swap"); void card.offsetWidth; card.classList.add("swap");
      });
    };
    $$("[data-plan-switch] [data-plan]").forEach((b) => (b.onclick = () => paint(b.dataset.plan)));
  }

  /** Release notes from the Apple Silicon update feed (shared release metadata), newest first. */
  async function showChangelog() {
    const box = $("[data-changelog]");
    if (!box) return;
    try {
      const res = await fetch("downloads/appcast-arm64.xml", { cache: "no-cache" });
      if (!res.ok) throw new Error();
      const xml = new DOMParser().parseFromString(await res.text(), "application/xml");
      const items = [...xml.querySelectorAll("item")].slice(0, 6);
      if (!items.length) throw new Error();
      box.innerHTML = items.map((item) => {
        const version = item.getElementsByTagNameNS("*", "shortVersionString")[0]?.textContent || item.querySelector("title")?.textContent || "";
        const when = item.querySelector("pubDate")?.textContent;
        const html = item.querySelector("description")?.textContent || "";
        // Notes are authored by us, but render them as text all the same.
        const text = new DOMParser().parseFromString(html, "text/html").body.textContent.trim();
        const lines = text.split(/\n+/).map((l) => l.replace(/^[-·•*\s]+/, "").trim()).filter(Boolean);
        return `<article class="release"><header><b>Sluice ${esc(version)}</b>${when ? `<time>${esc(new Date(when).toLocaleDateString(lang === "en" ? "en-US" : "zh-CN", { year: "numeric", month: "long", day: "numeric" }))}</time>` : ""}</header>
          ${lines.length ? `<ul>${lines.map((l) => `<li>${esc(l)}</li>`).join("")}</ul>` : `<p class="muted">${esc(T("dl.noNotes"))}</p>`}</article>`;
      }).join("");
    } catch { box.innerHTML = `<p class="muted">${esc(T("dl.noChangelog"))}</p>`; }
  }

  /** Marks the download that matches this Mac (Apple silicon or Intel) as recommended. */
  async function recommendBuild() {
    let arch = null;
    try {
      const hints = await navigator.userAgentData?.getHighEntropyValues?.(["architecture"]);
      if (hints?.architecture) arch = hints.architecture === "arm" ? "arm" : "intel";
    } catch { /* not available */ }
    if (!arch) {
      // Safari and Firefox don't say; the GPU name does (Apple M-series vs Intel/AMD).
      try {
        const gl = document.createElement("canvas").getContext("webgl");
        const info = gl?.getExtension("WEBGL_debug_renderer_info");
        const gpu = info ? gl.getParameter(info.UNMASKED_RENDERER_WEBGL) : "";
        if (/apple/i.test(gpu) && !/intel|amd|radeon/i.test(gpu)) arch = "arm";
        else if (/intel|amd|radeon/i.test(gpu)) arch = "intel";
      } catch { /* no WebGL */ }
    }
    if (!arch) return;
    for (const card of $$("[data-arch]")) {
      const mine = card.dataset.arch === arch;
      card.classList.toggle("recommended", mine);
      const tag = $(".tag", card);
      if (tag) { tag.style.visibility = mine ? "visible" : "hidden"; if (mine) tag.textContent = T("dl.forThisMac"); }
      const btn = $(".btn", card);
      if (btn) { btn.classList.toggle("btn-primary", mine); btn.classList.toggle("btn-secondary", !mine); }
    }
  }

  // ---------- signed-in header ----------
  /** Signed in, the header shows who: the email, with the account page, the console for
   *  admins and signing out in its menu, in place of the sign-in and sign-up buttons. */
  function paintAccountChip() {
    const bar = document.querySelector(".site-header .header-actions");
    if (!bar || !session.get("sluice.token")) return;
    const email = session.get("sluice.email") || "";
    bar.querySelectorAll('[data-auth-link], a[href="signup.html"], [data-signout], [data-account-chip]').forEach((el) => el.remove());
    const chip = document.createElement("div");
    chip.className = "account-chip";
    chip.dataset.accountChip = "";
    chip.innerHTML = `<button type="button" class="account-button" aria-haspopup="menu" aria-expanded="false">
        <span class="avatar" aria-hidden="true">${esc((email[0] || "?").toUpperCase())}</span>
        <span class="who">${esc(email || T("nav.account"))}</span><span class="caret" aria-hidden="true">▾</span></button>
      <div class="account-menu" role="menu" hidden>
        <div class="menu-head"><small>${esc(T("nav.signedInAs"))}</small><b>${esc(email)}</b></div>
        <a role="menuitem" href="account.html">${esc(T("nav.account"))}</a>
        <a role="menuitem" href="account.html#license">${esc(T("nav.licenseOrders"))}</a>
        ${session.get("sluice.admin") ? `<a role="menuitem" href="admin.html">${esc(T("nav.admin"))}</a>` : ""}
        <button type="button" role="menuitem" data-chip-signout>${esc(T("account.signout"))}</button>
      </div>`;
    bar.append(chip);
    const button = chip.querySelector(".account-button"), menu = chip.querySelector(".account-menu");
    const open = (on) => { menu.hidden = !on; button.setAttribute("aria-expanded", String(on)); };
    button.onclick = (e) => { e.stopPropagation(); open(menu.hidden); };
    document.addEventListener("click", (e) => { if (!chip.contains(e.target)) open(false); });
    document.addEventListener("keydown", (e) => { if (e.key === "Escape") open(false); });
    chip.querySelector("[data-chip-signout]").onclick = async () => {
      await SluiceAPI.signOut().catch(() => {});
      ["sluice.token", "sluice.email", "sluice.admin"].forEach((k) => session.del(k));
      location.href = "index.html";
    };
  }

  // ---------- boot ----------
  /**
   * One page view per page, and one per click on a download link (server `visits.rs`):
   * first-party, no cookies or storage. The admin console and account pages are not counted.
   */
  function countVisit() {
    if (location.protocol === "file:" || ["admin", "account"].includes(document.body.dataset.page)) return;
    const send = (body) => fetch("/api/v1/visit", { method: "POST", keepalive: true, credentials: "omit",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }).catch(() => {});
    send({ path: location.pathname, referrer: document.referrer });
    document.addEventListener("click", (e) => {
      const link = e.target.closest?.('a[href*="/downloads/"], a[href$=".dmg"]');
      if (link) send({ path: location.pathname, event: "download" });
    }, true);
  }

  document.addEventListener("DOMContentLoaded", async () => {
    document.querySelectorAll("[data-theme-toggle]").forEach((b) => b.addEventListener("click", () => {
      const next = THEMES[(THEMES.indexOf(store.get("sluice.theme") || "system") + 1) % THEMES.length];
      store.set("sluice.theme", next); applyTheme(next);
    }));
    document.querySelectorAll("[data-lang-toggle]").forEach((b) => b.addEventListener("click", () => {
      lang = lang === "en" ? "zh" : "en"; store.set("sluice.lang", lang); applyLanguage();
    }));
    applyLanguage();
    paintAccountChip();
    if (session.get("sluice.token") && !session.get("sluice.email")) {
      if (document.body.dataset.auth === undefined) await detectServer();
      SluiceAPI.account().then((a) => { session.set("sluice.email", a.email); session.set("sluice.admin", a.admin ? "1" : ""); paintAccountChip(); }).catch(() => {});
    }
    if (document.body.dataset.auth !== undefined) await detectServer();
    if (DEMO && document.body.dataset.auth !== undefined) {
      const banner = document.createElement("div");
      banner.className = "demo-banner";
      banner.innerHTML = T("demo.banner", { code: `<b>${DEMO_CODE}</b>` });
      document.body.prepend(banner);
    }
    if (new URLSearchParams(location.search).get("deleted") === "1") {
      const box = document.createElement("div");
      box.className = "wrap"; box.style.paddingTop = "20px";
      document.querySelector("main")?.prepend(box);
      showAlert(box, "ok", T("account.deletedTitle"), T("account.deletedText"));
    }
    document.querySelectorAll("[data-signout]").forEach((b) => b.addEventListener("click", async () => {
      await SluiceAPI.signOut().catch(() => {});
      ["sluice.token", "sluice.email", "sluice.admin"].forEach((k) => session.del(k));
      location.href = "index.html";
    }));
    // Cards rise into place as they scroll into view (skipped when motion is reduced).
    // Proxy-chain demo: the tabs choose which route the animation shows.
    document.querySelectorAll("[data-chain]").forEach((demo) => {
      const tabs = [...demo.querySelectorAll("[data-chain-mode]")];
      const show = (mode) => {
        demo.dataset.mode = mode;
        tabs.forEach((t) => t.setAttribute("aria-selected", String(t.dataset.chainMode === mode)));
      };
      tabs.forEach((t) => (t.onclick = () => show(t.dataset.chainMode)));
    });
    if ("IntersectionObserver" in window && !matchMedia("(prefers-reduced-motion: reduce)").matches) {
      const seen = new IntersectionObserver((entries) => entries.forEach((e) => {
        if (e.isIntersecting) { e.target.classList.add("shown"); seen.unobserve(e.target); }
      }), { rootMargin: "0px 0px -40px 0px" });
      document.querySelectorAll(".feature, .download, .steps li, .help-grid > div, .help-body details, .section-head, .stats > div").forEach((el, i) => {
        el.classList.add("reveal"); el.style.setProperty("--delay", `${(i % 6) * 45}ms`); seen.observe(el);
      });
    }
    if (document.body.dataset.page === "download") { recommendBuild(); showChangelog(); }
    if (document.body.dataset.page === "pricing") pricingPage();
    document.querySelectorAll("[data-faq-toggle]").forEach((btn) => {
      btn.onclick = () => {
        const details = btn.closest("section").querySelectorAll("details");
        const expand = ![...details].every((d) => d.open);
        details.forEach((d) => (d.open = expand));
        btn.textContent = T(expand ? "help.collapseAll" : "help.expandAll");
      };
    });
    countVisit();
    const page = document.body.dataset.page;
    const root = document.querySelector("main");
    ({ signup: signupPage, signin: signinPage, recover: recoverPage, account: accountPage, admin: window.SluiceAdminPage })[page]?.(root);
  });

  window.SluiceAPI = SluiceAPI;
  // What the admin console (assets/admin.js) shares with the site.
  window.SluiceSite = { T, macModel, esc, money, ago, planLabel, PRICES, pagedList, csvCell, isEmail, licenseText, session, store, tok, api: SluiceAPI, THEMES, applyTheme,
    apiBase: () => API_BASE, lang: () => lang, setLang(next) { lang = next; store.set("sluice.lang", next); applyLanguage(); } };
  window.SluiceKey = { newKey, formatKey, isKey, normalizeKey };
})();
