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
        const order = { id: "DEMO" + Date.now().toString(36).toUpperCase(), seats: body.seats, amount: { 1: 6000, 2: 10000, 3: 12000 }[body.seats], currency: "CNY", status: "pending", created: new Date().toISOString() };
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

  async function adminPage(root) {
    const alertBox = $("[data-alert]", root);
    if (!session.get("sluice.token")) { location.replace("signin.html"); return; }
    const date = (iso) => iso ? new Date(iso).toLocaleDateString(lang === "en" ? "en-US" : "zh-CN", { year: "numeric", month: "short", day: "numeric" }) : "—";
    const time = (iso) => new Date(iso).toLocaleString(lang === "en" ? "en-US" : "zh-CN", { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
    const A = SluiceAPI.admin;
    const fail = (err) => toast(err.message || String(err), "fail");
    const ok = (t) => toast(t, "ok");
    const copy = async (text) => { try { await navigator.clipboard.writeText(text); ok(T("admin.copied", { v: text })); } catch { /* not allowed */ } };
    const empty = (n) => `<tr><td class="empty" colspan="${n}">${esc(T("admin.none"))}</td></tr>`;
    const num = (n) => Number(n || 0).toLocaleString(lang === "en" ? "en-US" : "zh-CN");
    const head = (...keys) => `<tr>${keys.map((k) => `<th>${k ? esc(T(k)) : ""}</th>`).join("")}</tr>`;
    /** A licence's state as the server names it (`store::license_state_sql`), the same in
        the account list and the overview's licence mix; label `admin.lic.<state>`. */
    const licenseState = (a) => a.disabled ? "disabled" : a.state || "none";
    /** An audit entry's detail as people read it. The service writes order details as
        "<order> <amount in fen> <method>" and similar (admin.rs, manage.rs); amounts become
        yuan and payment methods their names. Anything else is shown as written. */
    function auditDetail(e) {
      const [id, ...rest] = (e.detail || "").split(" ");
      const pay = (m) => (m && T("pay." + m) !== "pay." + m ? T("pay." + m) : m);
      const amount = (v) => (/^\d+$/.test(v || "") ? money(Number(v)) : v);
      const join = (...parts) => parts.filter(Boolean).join(" · ");
      switch (e.action) {
        case "order.paid": return join(id, amount(rest[0]), pay(rest[1]));
        case "order.delete": return join(id, rest[0] && label("order.", rest[0]), amount(rest[1]));
        case "order.note": return join(id, pay(rest[0]), rest.slice(1).join(" "));
        case "order.cancel": return join(id, rest.join(" "));
        default: return e.detail || "";
      }
    }
    const LICENSE_TONE = { disabled: "fail", none: "", lifetime_year: "ok", lifetime: "ok", year: "ok", trial: "warn", trial_expired: "fail", paid_expired: "fail" };
    // Service names as the app shows them (EgressGuardPreset titles); reports carry only the id.
    const GUARD_SERVICES = { chatgpt: "ChatGPT", claude: "Claude", gemini: "Gemini", grok: "Grok", copilot: "GitHub Copilot", cursor: "Cursor", windsurf: "Windsurf",
      perplexity: "Perplexity", poe: "Poe", midjourney: "Midjourney", mistral: "Mistral", tiktok: "TikTok", netflix: "Netflix", disney: "Disney+", spotify: "Spotify",
      x: "X", discord: "Discord", telegram: "Telegram" };
    const guardServiceName = (id) => GUARD_SERVICES[id] || id;

    // ----- dialog: replaces prompt() and confirm() -----
    const modal = $("[data-modal]", root);
    function ask({ title, text = "", ok: okLabel, danger = false, fields = [] }) {
      $("[data-modal-title]", modal).textContent = title;
      $("[data-modal-text]", modal).textContent = text;
      $("[data-modal-text]", modal).hidden = !text;
      $("[data-modal-fields]", modal).innerHTML = fields.map((f) => `<label class="modal-field">${esc(f.label)}${
        f.options ? `<select name="${f.name}">${f.options.map(([v, l]) => `<option value="${esc(v)}">${esc(l)}</option>`).join("")}</select>`
                  : `<input name="${f.name}" value="${esc(f.value || "")}" placeholder="${esc(f.placeholder || "")}">`}</label>`).join("");
      const okButton = $("[data-modal-ok]", modal);
      okButton.textContent = okLabel; okButton.className = `btn ${danger ? "btn-danger" : "btn-primary"}`;
      modal.returnValue = "";
      modal.showModal();
      $("input, select", modal)?.focus();
      return new Promise((resolve) => {
        const form = $("[data-modal-form]", modal);
        const finish = (ok) => {
          form.onsubmit = null; modal.oncancel = null;
          const value = ok ? Object.fromEntries(new FormData(form)) : null;
          if (modal.open) modal.close();
          resolve(value);
        };
        form.onsubmit = (e) => { e.preventDefault(); finish(e.submitter?.value === "ok"); };
        modal.oncancel = (e) => { e.preventDefault(); finish(false); };
      });
    }

    // ----- stats (click a card to jump to its list) -----
    let pendingCount = 0, lastStats = null, openReports = 0, guardPending = 0, queue = null;
    /** Everything that waits on the admin, in the order it should be done: the bell and the
        overview's queue both read this, so their counts always agree. Only kinds with
        something waiting are listed. */
    const waitingOn = () => {
      const st = lastStats || {};
      return [["pending", st.orders_pending || 0, "orders", "pending", "warn"], ["reports", openReports || 0, "reports", "open", "info"],
              ["guard", guardPending || 0, "guard", "", "info"], ["expiring", st.expiring_7d || 0, "accounts", "expiring", "warn"]].filter((i) => i[1]);
    };
    /** The top bar's bell: everything waiting on the admin, one click from its list. */
    function paintBell() {
      const items = waitingOn();
      const total = items.reduce((n, item) => n + item[1], 0);
      const badge = $("[data-bell-count]", root);
      badge.hidden = !total; badge.textContent = total > 99 ? "99+" : total;
      $("[data-bell-menu]", root).innerHTML = `<div class="pop-title">${esc(T("admin.sec.todo"))}</div>` + (items.length ? items.map(([key, n, tab, filter, tone]) =>
        `<button type="button" role="menuitem" class="bell-row ${tone}" data-bell-go="${tab}" data-filter="${filter}"><b>${esc(num(n))}</b><span><strong>${esc(T("admin.todo." + key))}</strong><small>${esc(T("admin.todo." + key + "Hint"))}</small></span></button>`).join("")
        : `<p class="pop-empty">${esc(T("admin.inbox.clear"))}</p>`);
      $$("[data-bell-go]", root).forEach((b) => (b.onclick = () => { closePops(); go(b.dataset.bellGo, b.dataset.filter); }));
    }
    const closePops = () => $$(".top-pop", root).forEach((pop) => { $(".pop", pop).hidden = true; $("button", pop).setAttribute("aria-expanded", "false"); });
    async function refreshStats() {
      const st = await A("GET", "/stats");
      pendingCount = st.orders_pending;
      lastStats = st;
      guardPending = st.guard_pending || 0;
      // Open feedback for the sidebar badge and the to-do row, whichever page is in view.
      A("GET", "/reports?status=open").then((r) => {
        openReports = r.reports.length;
        const badge = $("[data-report-count]", root);
        badge.hidden = !openReports; badge.textContent = r.more ? `${openReports}+` : openReports;
        paintTodo();
      }).catch(() => {});
      paintTodo();
      const badge = $("[data-pending-count]", root);
      badge.hidden = !pendingCount; badge.textContent = pendingCount;
      $("[data-updated]", root).textContent = T("admin.updated", { t: new Date().toLocaleTimeString(lang === "en" ? "en-US" : "zh-CN", { hour: "2-digit", minute: "2-digit" }) });
    }
    try { await refreshStats(); } catch (err) {
      if (err.code === "unauthorized") { session.del("sluice.token"); location.replace("signin.html"); return; }
      showAlert(alertBox, "fail", err.code === "forbidden" ? T("admin.forbidden") : err.message);
      return;
    }
    $("[data-admin]", root).hidden = false;

    // ----- tabs and chips -----
    const loaders = { guard: () => loadGuard(), overview: () => loadOverview(), system: () => loadSystem(), summary: () => loadSummary(), orders: () => loadOrders(), accounts: () => loadAccounts(), devices: () => loadDevices(), reports: () => loadReports(), audit: () => loadAudit() };
    let currentTab = "overview";
    function go(tab, filter) {
      currentTab = tab;
      $$("[data-tab]", root).forEach((x) => x.setAttribute("aria-selected", String(x.dataset.tab === tab)));
      $$("[data-pane]", root).forEach((p) => (p.hidden = p.dataset.pane !== tab));
      $("[data-page-title]", root).textContent = $(`[data-tab="${tab}"] span`, root)?.textContent || "";
      $("[data-crumb]", root).textContent = $("[data-page-title]", root).textContent;
      const slot = $("[data-head-actions]", root);
      $$("[data-actions-for]", root).forEach((a) => { if (a.dataset.actionsFor === tab) slot.append(a); else $(`[data-pane="${a.dataset.actionsFor}"]`, root).prepend(a); });
      $("[data-page-sub]", root).textContent = T("admin.sub." + tab);
      // A new page gets its own history entry, so Back returns to the previous one.
      try { if (location.hash !== "#" + tab) history.pushState(null, "", "#" + tab); } catch { /* file:// */ }
      if (filter !== undefined) {
        const chips = $({ orders: "[data-order-chips]", accounts: "[data-account-chips]", reports: "[data-report-status]" }[tab] || "[data-none]", root);
        if (chips) $$(".chip", chips).forEach((c) => c.setAttribute("aria-pressed", String(c.dataset.value === filter)));
      }
      loaders[tab]();
    }
    $$("[data-tab]", root).forEach((t) => (t.onclick = () => go(t.dataset.tab)));
    const chipValue = (sel) => $(`${sel} .chip[aria-pressed="true"]`, root)?.dataset.value ?? "";
    for (const [sel, load] of [["[data-order-chips]", () => loadOrders()], ["[data-account-chips]", () => loadAccounts()], ["[data-range-chips]", () => loadOverview()],
                               ["[data-report-kind]", () => loadReports()], ["[data-report-status]", () => loadReports()],
                               ["[data-summary-by]", () => loadSummary()], ["[data-order-period]", () => { setPeriod(chipValue("[data-order-period]")); loadOrders(); }]]) {
      $$(`${sel} .chip`, root).forEach((c) => (c.onclick = () => {
        $$(`${sel} .chip`, root).forEach((x) => x.setAttribute("aria-pressed", String(x === c))); load();
      }));
    }
    const debounce = (fn) => { let t; return () => { clearTimeout(t); t = setTimeout(fn, 280); }; };

    // ----- overview -----
    // One screen that answers, in order: how the business is doing (metrics against the
    // period before), how it moves (one trend chart, a metric at a time), what is waiting
    // (the inbox), what just happened (recent orders, sign-ups, feedback) and what it is made
    // of (breakdowns, a tab each). Every number opens the list behind it.
    const pct = (a, b) => (b ? `${Math.round((a / b) * 1000) / 10}%` : "—");
    const label = (prefix, key) => { const t = T(prefix + key); return t === prefix + key ? key : t; };
    /** Bars per period with the same y scale and labels as the overview's trend (the revenue
        report); each bar carries its value in a tooltip. */
    function barChart(points, key, fmt = num, width = 960) {
      const w = Math.max(320, Math.round(width)), h = 220, left = 56, right = 8, top = 10, bottom = 24;
      const ticks = scale(Math.max(...points.map((p) => p[key] || 0)));
      const top_ = ticks.at(-1) || 1, iw = w - left - right, ih = h - top - bottom, bw = iw / Math.max(1, points.length);
      const y = (v) => top + ih - (v / top_) * ih;
      const grid = ticks.map((t) => `<line class="grid" x1="${left}" x2="${w - right}" y1="${y(t)}" y2="${y(t)}"/><text class="ylab" x="${left - 8}" y="${y(t) + 4}">${esc(fmt(t))}</text>`).join("");
      const every = Math.max(1, Math.ceil(points.length / 12));
      const bars = points.map((p, i) => {
        const v = p[key] || 0, bh = Math.max(v ? 2 : 0, ih - (y(v) - top)), x = left + i * bw;
        const lab = i % every === 0 ? `<text class="xlab" x="${(x + bw / 2).toFixed(1)}" y="${h - 6}">${esc(p.label || p.day)}</text>` : "";
        return `<rect x="${(x + bw * 0.18).toFixed(1)}" y="${(top + ih - bh).toFixed(1)}" width="${(bw * 0.64).toFixed(1)}" height="${bh.toFixed(1)}" rx="3"><title>${esc(p.label || p.day)} · ${esc(fmt(v))}</title></rect>${lab}`;
      }).join("");
      return `<svg class="trend bars" viewBox="0 0 ${w} ${h}" role="img">${grid}${bars}</svg>`;
    }
    /** Horizontal bars: label, share and count. */
    function breakdown(title, list, labelOf = (x) => x, note = "") {
      const total = list.reduce((a, b) => a + b.count, 0);
      const max = Math.max(1, ...list.map((b) => b.count));
      return `<div class="breakdown">${title ? `<h3>${esc(title)}</h3>` : ""}${note ? `<p class="muted small">${esc(note)}</p>` : ""}${list.length ? `<ul class="hbars">${list.map((b) =>
        `<li><span class="name" title="${esc(labelOf(b.label))}">${esc(labelOf(b.label))}</span><span class="track"><span style="width:${(b.count / max) * 100}%"></span></span><b>${esc(num(b.count))}</b><small>${esc(pct(b.count, total))}</small></li>`).join("")}</ul>`
        : `<p class="empty-note">${esc(T("admin.noData"))}</p>`}</div>`;
    }
    /** A rounded scale for an axis: 0 and four steps up to at least `max`. */
    function scale(max) {
      if (max <= 0) return [0, 1, 2, 3, 4];
      const raw = max / 4, mag = 10 ** Math.floor(Math.log10(raw));
      const step = [1, 2, 2.5, 5, 10].map((m) => m * mag).find((s) => s >= raw);
      return [0, 1, 2, 3, 4].map((i) => i * step);
    }
    const shortDay = (day) => { const [, m, d] = day.split("-"); return lang === "en" ? `${Number(m)}/${Number(d)}` : `${Number(m)}月${Number(d)}日`; };
    /** The main trend: an area line with a y scale, dates and the value under the pointer. */
    function trendChart(points, key, fmt, width = 760) {
      // Drawn at the box's own width so the text keeps its size and the height stays put.
      const w = Math.max(320, Math.round(width)), h = 240, left = 48, right = 12, top = 12, bottom = 26;
      // An empty period still gets a readable axis: up to ¥100, or to 4.
      const ticks = scale(Math.max(key === "revenue" ? 10000 : 4, ...points.map((p) => p[key] || 0)));
      const top_ = ticks.at(-1) || 1, iw = w - left - right, ih = h - top - bottom;
      const x = (i) => left + (points.length > 1 ? (i / (points.length - 1)) * iw : iw / 2);
      const y = (v) => top + ih - (v / top_) * ih;
      const line = points.map((p, i) => `${i ? "L" : "M"}${x(i).toFixed(1)},${y(p[key] || 0).toFixed(1)}`).join("");
      const area = `${line}L${x(points.length - 1).toFixed(1)},${top + ih}L${x(0).toFixed(1)},${top + ih}Z`;
      const grid = ticks.map((t) => `<line class="grid" x1="${left}" x2="${w - right}" y1="${y(t)}" y2="${y(t)}"/><text class="ylab" x="${left - 8}" y="${y(t) + 4}">${esc(fmt(t))}</text>`).join("");
      const every = Math.max(1, Math.ceil(points.length / Math.max(4, Math.floor(iw / 110))));
      const xlabs = points.map((p, i) => (i % every === 0 || i === points.length - 1) && (i === points.length - 1 || points.length - 1 - i >= every / 2)
        ? `<text class="xlab" x="${x(i)}" y="${h - 6}">${esc(shortDay(p.day))}</text>` : "").join("");
      return `<svg class="trend" viewBox="0 0 ${w} ${h}" role="img" data-w="${w}" data-left="${left}" data-iw="${iw}">${grid}${xlabs}
        <path class="area" d="${area}"/><path class="line" d="${line}"/><line class="cursor" x1="0" x2="0" y1="${top}" y2="${top + ih}" hidden/><circle class="dot" r="4" hidden/></svg>
        <div class="tip" hidden></div>`;
    }
    /** A sparkline for a metric card. */
    function spark(points, key) {
      const w = 120, h = 32, max = Math.max(1, ...points.map((p) => p[key] || 0));
      const d = points.map((p, i) => `${i ? "L" : "M"}${((i / Math.max(1, points.length - 1)) * w).toFixed(1)},${(h - 2 - ((p[key] || 0) / max) * (h - 4)).toFixed(1)}`).join("");
      return `<svg class="spark" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none" aria-hidden="true"><path d="${d}"/></svg>`;
    }
    /** The change against the period before, coloured by whether up is good. */
    function delta(now, before, upIsGood = true) {
      if (!before && !now) return `<span class="delta flat">${esc(T("admin.m.noChange"))}</span>`;
      if (!before) return `<span class="delta up${upIsGood ? " good" : " bad"}">${esc(T("admin.m.new"))}</span>`;
      const change = (now - before) / before, up = change >= 0;
      const tone = Math.abs(change) < 0.005 ? "flat" : `${up ? "up" : "down"} ${up === upIsGood ? "good" : "bad"}`;
      return `<span class="delta ${tone}">${up ? "↑" : "↓"} ${Math.abs(change * 100).toFixed(Math.abs(change) < 0.1 ? 1 : 0)}%</span>`;
    }

    let systemCache = null;
    /** The service settings, fetched once per page and refreshed by the system page. */
    const systemInfo = (fresh = false) => (systemCache && !fresh ? systemCache : (systemCache = A("GET", "/system").catch((e) => { systemCache = null; throw e; })));
    let overview = null, trendKey = "revenue", trendPicked = false;
    const METRICS = [
      { key: "revenue", fmt: (v) => money(v), go: ["orders", "paid"] },
      { key: "signups", fmt: num, go: ["accounts", ""] },
      { key: "active_devices", fmt: num, go: ["devices", ""], average: true },
      { key: "visitors", fmt: num, go: null },
      { key: "downloads", fmt: num, go: null },
    ];
    const TREND = ["revenue", "signups", "active_devices", "visitors", "views", "downloads", "crashes"];
    const metricFmt = (key) => key === "revenue" ? (v) => money(v) : num;

    function paintMetrics(o) {
      const sum = (k) => o.series.reduce((a, p) => a + (p[k] || 0), 0);
      const sub = {
        revenue: T("admin.m.revenueSub", { n: num(o.period.orders) }),
        signups: T("admin.m.signupsSub", { p: num(o.funnel.paying), a: num(o.funnel.accounts) }),
        active_devices: T("admin.m.activeSub", { d: num(o.active.day.devices), m: num(o.active.month.devices) }),
        visitors: T("admin.m.visitorsSub", { n: num(sum("views")) }),
        downloads: T("admin.site.downloadsSub"),
      };
      $("[data-metrics]", root).innerHTML = METRICS.map((m) => {
        const days = o.series.length || 1;
        const now = m.average ? sum(m.key) / days : sum(m.key), before = m.average ? (o.previous[m.key] || 0) / days : (o.previous[m.key] || 0);
        const shown = m.average ? num(Math.round(now)) : m.fmt(now);
        return `<button type="button" class="metric${trendKey === m.key ? " on" : ""}" data-metric="${m.key}">
          <span class="metric-label">${esc(T("admin.m." + m.key, { n: o.days }))}</span>
          <span class="metric-value">${esc(shown)}</span>
          <span class="metric-foot">${delta(now, before)}<span class="metric-sub">${esc(sub[m.key])}</span></span>
          ${spark(o.series, m.key)}</button>`;
      }).join("");
      $$("[data-metric]", root).forEach((b) => (b.onclick = () => { trendKey = b.dataset.metric; trendPicked = true; paintTrend(); paintMetrics(o); }));
    }

    function paintTrend() {
      const o = overview; if (!o) return;
      const fmt = metricFmt(trendKey);
      $("[data-trend-tabs]", root).innerHTML = TREND.map((k) => `<button type="button" role="tab" aria-selected="${k === trendKey}" data-trend="${k}">${esc(T("admin.t2." + k))}</button>`).join("");
      $$("[data-trend]", root).forEach((b) => (b.onclick = () => { trendKey = b.dataset.trend; trendPicked = true; paintTrend(); paintMetrics(o); }));
      const total = o.series.reduce((a, p) => a + (p[trendKey] || 0), 0);
      $("[data-trend-total]", root).innerHTML = `<b>${esc(trendKey === "active_devices" ? num(Math.round(total / (o.series.length || 1))) : fmt(total))}</b><small>${esc(T(trendKey === "active_devices" ? "admin.trend.avg" : "admin.trend.total", { n: o.days }))}</small>`;
      const box = $("[data-trend-chart]", root);
      // A flat zero line says nothing a sentence can't; the tabs above still offer the rest.
      box.classList.toggle("is-empty", !total);
      if (!total) { box.innerHTML = `<p class="empty-note">${esc(T("admin.trend.empty", { n: o.days, m: T("admin.t2." + trendKey) }))}</p>`; return; }
      box.innerHTML = trendChart(o.series, trendKey, fmt, box.clientWidth - 28);
      const svg = $("svg", box), tip = $(".tip", box), cursor = $(".cursor", svg), dot = $(".dot", svg);
      const left = Number(svg.dataset.left), iw = Number(svg.dataset.iw), w = Number(svg.dataset.w);
      svg.onmousemove = (e) => {
        const r = svg.getBoundingClientRect(), vx = ((e.clientX - r.left) / r.width) * w;
        const i = Math.max(0, Math.min(o.series.length - 1, Math.round(((vx - left) / iw) * (o.series.length - 1))));
        const p = o.series[i], px = left + (o.series.length > 1 ? (i / (o.series.length - 1)) * iw : iw / 2);
        const ys = $(".line", svg).getAttribute("d").split(/[ML]/).filter(Boolean)[i].split(",")[1];
        cursor.setAttribute("x1", px); cursor.setAttribute("x2", px); cursor.hidden = false;
        dot.setAttribute("cx", px); dot.setAttribute("cy", ys); dot.hidden = false;
        tip.hidden = false;
        tip.innerHTML = `<small>${esc(shortDay(p.day))}</small><b>${esc(fmt(p[trendKey] || 0))}</b>`;
        const tx = (px / w) * r.width;
        tip.style.left = `${Math.min(r.width - tip.offsetWidth - 4, Math.max(4, tx - tip.offsetWidth / 2))}px`;
      };
      svg.onmouseleave = () => { cursor.hidden = true; dot.hidden = true; tip.hidden = true; };
    }

    /** Counts changed (stats, feedback): the bell, and the queue's group counts. */
    function paintTodo() {
      paintBell();
      paintQueue();
    }

    // The overview's queue: the items behind each count, a few per kind, workable in place —
    // confirm a payment, open a report, review a service's hosts, open an expiring account.
    const QUEUE_ROWS = 4;
    async function loadQueue() {
      const get = (path) => A("GET", path).catch(() => null);
      const [orders, reports, guard, expiring] = await Promise.all([get("/orders/find?status=pending"), get("/reports?status=open"), get("/guard"), get("/accounts?status=expiring")]);
      queue = { orders: orders?.orders || [], reports: reports?.reports || [], expiring: expiring?.accounts || [], guard: new Map() };
      for (const h of guard?.reported_hosts || []) queue.guard.set(h.preset, [...(queue.guard.get(h.preset) || []), h]);
      if (guard) guardPending = guard.reported_hosts.length;
      paintTodo();
    }
    function paintQueue() {
      const box = $("[data-queue]", root);
      if (!box || !queue) return;
      const items = waitingOn();
      if (!items.length) { box.innerHTML = `<div class="queue-clear"><span aria-hidden="true">✓</span>${esc(T("admin.inbox.clear"))}</div>`; return; }
      const row = (main, sub, side, attrs) => `<div class="queue-row"><button type="button" class="queue-main" ${attrs}><b>${esc(main)}</b><small>${esc(sub)}</small></button>${side}</div>`;
      const rows = {
        pending: () => queue.orders.slice(0, QUEUE_ROWS).map((o) => row(o.email, `${planLabel(o.plan, o.seats)} · ${ago(o.created)}`,
          `<span class="queue-amount">${esc(money(o.amount))}</span><button type="button" class="btn btn-primary" data-paid="${esc(o.id)}" data-amount="${o.amount}" data-email="${esc(o.email)}">${esc(T("admin.markPaid"))}</button>`,
          `data-q-order="${esc(o.id)}"`)),
        reports: () => queue.reports.slice(0, QUEUE_ROWS).map((r) => row(r.summary || label("report.", r.kind),
          [label("report.", r.kind), r.contact || r.email || T("admin.anonymous"), ago(r.created)].join(" · "), "", `data-q-report="${esc(r.id)}"`)),
        guard: () => [...queue.guard].slice(0, QUEUE_ROWS).map(([preset, hosts]) => row(guardServiceName(preset),
          hosts.map((h) => h.host).join("、"), `<span class="queue-amount">${esc(T("admin.guardHosts", { n: num(hosts.length) }))}</span>`, `data-q-guard`)),
        expiring: () => queue.expiring.slice(0, QUEUE_ROWS).map((a) => row(a.email,
          `${T("admin.lic." + licenseState(a))} · ${date(a.expires)}`, `<span class="queue-amount">${esc(T("admin.desk.daysLeft", { n: Math.max(0, Math.ceil((new Date(a.expires) - Date.now()) / 86400000)) }))}</span>`,
          `data-q-account="${esc(a.email)}"`)),
      };
      const total = items.reduce((n, i) => n + i[1], 0);
      box.innerHTML = `<section class="panel queue-panel"><header class="panel-head"><h3>${esc(T("admin.sec.todo"))}</h3><span class="muted small">${esc(T("admin.queue.total", { n: num(total) }))}</span></header>
        ${items.map(([key, n, tab, filter, tone]) => {
          const list = rows[key]();
          // One group per kind, full width: a heading line (count, what, why), then its items.
          return `<div class="queue-group"><div class="queue-head"><span class="queue-n ${tone}">${esc(num(n))}</span><b>${esc(T("admin.todo." + key))}</b><small>${esc(T("admin.todo." + key + "Hint"))}</small>
            <button type="button" class="link-btn" data-q-all="${tab}" data-filter="${filter}">${esc(T("admin.queue.all", { n: num(n) }))}</button></div>
            ${list.length ? list.join("") : `<p class="empty-note">${esc(T("admin.queue.openList"))}</p>`}</div>`;
        }).join("")}</section>`;
      $$("[data-q-all]", box).forEach((b) => (b.onclick = () => go(b.dataset.qAll, b.dataset.filter)));
      $$("[data-q-order]", box).forEach((b) => (b.onclick = () => openOrder(b.dataset.qOrder)));
      $$("[data-q-report]", box).forEach((b) => (b.onclick = () => openReport(b.dataset.qReport)));
      $$("[data-q-guard]", box).forEach((b) => (b.onclick = () => go("guard")));
      $$("[data-q-account]", box).forEach((b) => (b.onclick = () => openAccount(b.dataset.qAccount)));
      // The whole row is the target (it lights up as one); its own buttons keep their action.
      $$(".queue-row", box).forEach((r) => (r.onclick = (e) => { if (!e.target.closest("button")) $(".queue-main", r).click(); }));
      wireOrderActions(box);
    }

    /** Recent orders (every status) and sign-ups, each row opening its detail. */
    async function loadRecent() {
      const [orders, accounts] = await Promise.all([A("GET", "/orders"), A("GET", "/accounts")].map((p) => p.catch(() => null)));
      const panel = (sel, rows, empty) => { $(sel, root).innerHTML = rows.length ? rows.join("") : `<p class="empty-note">${esc(T(empty))}</p>`; };
      const tone = { paid: "ok", pending: "warn", refunded: "fail", canceled: "" };
      panel("[data-recent-orders]", (orders?.orders || []).slice(0, 5).map((x) =>
        `<button type="button" class="row-link" data-desk-order="${esc(x.id)}"><span class="row-main"><b>${esc(x.email)}</b><small>${esc(planLabel(x.plan, x.seats))} · ${esc(ago(x.created))}</small></span>
         <span class="row-side"><b>${esc(money(x.amount))}</b><span class="badge ${tone[x.status] || ""}">${esc(label("order.", x.status))}</span></span></button>`), "admin.desk.ordersNone");
      panel("[data-recent-signups]", (accounts?.accounts || []).slice(0, 5).map((a) =>
        `<button type="button" class="row-link" data-desk-account="${esc(a.email)}"><span class="avatar sm">${esc((a.email[0] || "?").toUpperCase())}</span><span class="row-main"><b>${esc(a.email)}</b><small>${esc(a.mac || T("admin.desk.noDevice"))}</small></span>
         <span class="row-side muted">${esc(ago(a.created))}</span></button>`), "admin.desk.signupsNone");
      $$("[data-desk-order]", root).forEach((b) => (b.onclick = () => openOrder(b.dataset.deskOrder)));
      $$("[data-desk-account]", root).forEach((b) => (b.onclick = () => openAccount(b.dataset.deskAccount)));
    }

    /** A card whose tabs switch between breakdowns. */
    function tabbedCard(sel, tabs) {
      const box = $(sel, root);
      const keep = box.dataset.tab && tabs.some((t) => t.key === box.dataset.tab) ? box.dataset.tab : tabs[0].key;
      const paint = (key) => {
        box.dataset.tab = key;
        const tab = tabs.find((t) => t.key === key);
        box.innerHTML = `<div class="seg small" role="tablist">${tabs.map((t) => `<button type="button" role="tab" aria-selected="${t.key === key}" data-tab-key="${t.key}">${esc(t.title)}</button>`).join("")}</div>${tab.body()}`;
        $$("[data-tab-key]", box).forEach((b) => (b.onclick = () => paint(b.dataset.tabKey)));
      };
      paint(keep);
    }

    function paintMix(o) {
      const site = o.site || { pages: [], sources: [] };
      const sourceName = (x) => x === "direct" ? T("admin.site.direct") : x === "other" ? T("admin.site.other") : x;
      const unknown = (f = (k) => k) => (k) => k === "?" ? T("admin.unknown") : f(k);
      tabbedCard("[data-mix-site]", [
        { key: "sources", title: T("admin.site.sources"), body: () => breakdown("", site.sources.map((x) => ({ label: x.source, count: x.visits })), sourceName) + `<p class="card-note">${esc(T("admin.site.note"))}</p>` },
        { key: "pages", title: T("admin.site.pages"), body: () => breakdown("", site.pages.map((p) => ({ label: p.path, count: p.views }))) },
      ]);
      tabbedCard("[data-mix-licenses]", [
        { key: "licenses", title: T("admin.bd.licenses"), body: () => breakdown("", o.licenses, (k) => label("admin.lic.", k)) },
        { key: "seats", title: T("admin.bd.seats"), body: () => breakdown("", o.seats, (k) => T("lic.seatsPlan", { n: k })) },
        { key: "orders", title: T("admin.bd.orders"), body: () => breakdown("", o.funnel.orders, (k) => label("order.", k)) },
      ]);
      tabbedCard("[data-mix-devices]", [
        { key: "versions", title: T("admin.bd.versionsShort"), body: () => breakdown("", o.devices.versions, unknown()) + `<p class="card-note">${esc(T("admin.bd.last30"))}</p>` },
        { key: "os", title: "macOS", body: () => breakdown("", o.devices.os, unknown()) },
        { key: "models", title: T("admin.bd.modelsShort"), body: () => breakdown("", o.devices.models, unknown(macModel)) },
        { key: "crashes", title: T("admin.bd.crashShort"), body: () => breakdown("", o.reports.by_version, unknown()) + `<p class="card-note">${esc(T("admin.bd.reports30"))}</p>` },
      ]);
    }

    async function loadOverview() {
      const days = chipValue("[data-range-chips]") || "30";
      loadRecent().catch(() => {});
      loadQueue().catch(() => {});
      try {
        const o = await A("GET", `/overview?days=${days}`);
        overview = o; guardPending = o.guard_pending || 0;
        const reportBadge = $("[data-report-count]", root);
        reportBadge.hidden = !o.reports.open; reportBadge.textContent = o.reports.open;
        openReports = o.reports.open; paintTodo();
        // Until the admin picks a metric, the chart opens on the first one that moved.
        if (!trendPicked) trendKey = TREND.find((k) => o.series.some((p) => p[k])) || "revenue";
        paintMetrics(o);
        paintTrend();
        paintMix(o);
      } catch (err) { fail(err); }
    }
    $$("[data-go-tab]", root).forEach((b) => (b.onclick = () => go(b.dataset.goTab, b.dataset.goFilter || "")));
    // Charts are drawn at their box's width; redraw them when the window changes size.
    window.addEventListener("resize", debounce(() => { if (currentTab === "overview") paintTrend(); else if (currentTab === "summary") loadSummary(); }));

    // ----- the app shell: who is signed in, sidebar, global search, auto refresh -----
    function shell() {
      const me = (email) => {
        $$("[data-me], [data-me2]", root).forEach((el) => (el.textContent = email));
        $$("[data-me-avatar], [data-me-avatar2]", root).forEach((el) => (el.textContent = (email[0] || "?").toUpperCase()));
      };
      if (session.get("sluice.email")) me(session.get("sluice.email"));
      else SluiceAPI.account().then((a) => { session.set("sluice.email", a.email); me(a.email); }).catch(() => {});
      const app = $("[data-admin]", root);
      const collapsed = () => { try { return localStorage.getItem("sluice.admin.side") === "0"; } catch { return false; } };
      app.classList.toggle("side-collapsed", collapsed());
      $("[data-collapse-side]", root).onclick = () => {
        const on = !app.classList.contains("side-collapsed");
        app.classList.toggle("side-collapsed", on);
        try { localStorage.setItem("sluice.admin.side", on ? "0" : "1"); } catch { /* private window */ }
      };
      // Auto refresh: the page in view and the counters, once a minute while the tab is visible.
      let timer = null;
      $("[data-auto-refresh]", root).onchange = (e) => {
        clearInterval(timer); timer = null;
        if (e.target.checked) timer = setInterval(() => { if (!document.hidden && !drawer.classList.contains("open") && !modal.open) { loaders[currentTab](); refreshStats().catch(() => {}); } }, 60000);
      };
      // Global search across accounts, orders and reports.
      const input = $("[data-global-search]", root), box = $("[data-search-results]", root);
      let seq = 0;
      const close = () => { box.hidden = true; };
      const search = debounce(async () => {
        const q = input.value.trim();
        if (q.length < 2) { close(); return; }
        const mine = ++seq;
        const [accounts, orders, reports] = await Promise.all([
          A("GET", `/accounts?q=${encodeURIComponent(q)}`).then((r) => r.accounts).catch(() => []),
          A("GET", `/orders/find?status=&q=${encodeURIComponent(q)}`).then((r) => r.orders).catch(() => []),
          A("GET", `/reports?q=${encodeURIComponent(q)}`).then((r) => r.reports).catch(() => []),
        ]);
        if (mine !== seq) return;
        const group = (title, items, row) => items.length ? `<div class="sr-group"><small>${esc(T(title))}</small>${items.slice(0, 5).map(row).join("")}</div>` : "";
        box.innerHTML = group("admin.accounts", accounts, (a) => `<button type="button" data-sr-account="${esc(a.email)}"><b>${esc(a.email)}</b><span>${esc(date(a.created))}</span></button>`)
          + group("admin.orders", orders, (o) => `<button type="button" data-sr-order="${esc(o.id)}"><b class="mono">${esc(o.id)}</b><span>${esc(o.email)} · ${money(o.amount)} · ${esc(T("order." + o.status))}</span></button>`)
          + group("admin.reports", reports, (r) => `<button type="button" data-sr-report="${esc(r.id)}"><b>${esc(r.summary || r.id)}</b><span>${esc(r.contact || r.email || T("admin.anonymous"))} · ${esc(time(r.created))}</span></button>`)
          || `<p class="sr-empty">${esc(T("admin.none"))}</p>`;
        box.hidden = false;
        $$("[data-sr-account]", box).forEach((b) => (b.onclick = () => { close(); openAccount(b.dataset.srAccount); }));
        $$("[data-sr-order]", box).forEach((b) => (b.onclick = () => { close(); openOrder(b.dataset.srOrder); }));
        $$("[data-sr-report]", box).forEach((b) => (b.onclick = () => { close(); openReport(b.dataset.srReport); }));
      });
      input.oninput = search;
      input.onkeydown = (e) => {
        if (e.key === "Escape") { close(); input.blur(); return; }
        const buttons = box.hidden ? [] : $$("button", box);
        if (!buttons.length) return;
        if (e.key === "Enter") {
          e.preventDefault();
          const idx = buttons.indexOf(document.activeElement);
          (idx >= 0 ? buttons[idx] : buttons[0]).click();
        } else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
          e.preventDefault();
          const idx = buttons.indexOf(document.activeElement);
          const next = idx < 0 ? 0 : e.key === "ArrowDown" ? Math.min(idx + 1, buttons.length - 1) : Math.max(idx - 1, 0);
          buttons[next].focus();
        }
      };
      document.addEventListener("click", (e) => { if (!e.target.closest(".global-search")) close(); });
      document.addEventListener("keydown", (e) => {
        if (e.key === "/" && !e.shiftKey && !e.target.closest("input, textarea, select, [contenteditable]") && !modal.open) { e.preventDefault(); input.focus(); input.select(); }
      });
    }

    // ----- top bar menus, keyboard shortcuts and the sidebar's service status -----
    function extras() {
      const app = $("[data-admin]", root);
      // Two pop-overs in the top bar: the bell and the account menu. One open at a time.
      $$(".top-pop", root).forEach((pop) => {
        const button = $("button", pop), menu = $(".pop", pop);
        button.onclick = (e) => {
          e.stopPropagation();
          const open = menu.hidden;
          closePops();
          menu.hidden = !open; button.setAttribute("aria-expanded", String(open));
          if (open) $("a, button", menu)?.focus({ preventScroll: true });
        };
      });
      document.addEventListener("click", (e) => { if (!e.target.closest(".top-pop")) closePops(); });
      const keys = $("[data-keys]", root);
      const showKeys = () => { closePops(); if (!keys.open) keys.showModal(); };
      $$("[data-show-keys]", root).forEach((b) => (b.onclick = showKeys));
      const refresh = () => { loaders[currentTab](); refreshStats().catch(() => {}); };
      $("[data-refresh-current]", root).onclick = refresh;
      $("[data-brand]", root).onclick = (e) => { e.preventDefault(); go("overview"); };
      // G then a letter jumps to a page; R refreshes; [ folds the sidebar; ? lists all of them.
      const jumps = { o: "overview", d: "orders", s: "summary", a: "accounts", v: "devices", f: "reports", l: "audit", y: "system" };
      let leader = 0;
      document.addEventListener("keydown", (e) => {
        if (e.key === "Escape") closePops();
        if (e.metaKey || e.ctrlKey || e.altKey || modal.open || keys.open || e.target.closest("input, textarea, select, [contenteditable]")) return;
        const key = e.key.toLowerCase();
        if (Date.now() - leader < 1200 && jumps[key]) { e.preventDefault(); leader = 0; if (drawer.classList.contains("open")) closeDrawer(); go(jumps[key]); return; }
        if (key === "g") { leader = Date.now(); return; }
        if (e.key === "?" || (e.key === "/" && e.shiftKey)) { e.preventDefault(); e.stopImmediatePropagation(); showKeys(); }
        else if (key === "r") { e.preventDefault(); refresh(); }
        else if (e.key === "[") { e.preventDefault(); $("[data-collapse-side]", root).click(); }
      });
      // The service's version and mail mode, at the foot of the sidebar.
      systemInfo().then((sys) => {
        const ready = sys.mail === "smtp";
        $("[data-side-status]", root).innerHTML = `<i class="dot ${ready ? "ok" : "warn"}"></i><span>${esc(T("admin.sideStatus", { v: sys.version }))}<small>${esc(T(ready ? "admin.sys.mailSmtp" : "admin.sys.mailLog"))}</small></span>`;
        $("[data-side-status]", root).title = ready ? "" : T("admin.sys.mailHint");
      }).catch(() => { $("[data-side-status]", root).hidden = true; });
      app.classList.add("framed");
    }

    // ----- manual bookkeeping and the system page -----
    $("[data-new-order]", root).onclick = async () => {
      const r = await ask({ title: T("admin.newOrder"), text: T("admin.newOrderText"), ok: T("admin.recordButton"),
        fields: [{ name: "email", label: T("field.email"), placeholder: "name@example.com" },
                 { name: "plan", label: T("admin.planType"), options: [["year", T("price.yearly")], ["lifetime", T("price.lifetime")]] },
                 { name: "seats", label: T("order.plan"), options: [1, 2, 3].map((n) => [String(n), `${T("lic.seatsPlan", { n })} · ${money(PRICES.year[n])} / ${money(PRICES.lifetime[n])}`]) },
                 { name: "mode", label: T("admin.mode"), options: [["add", T("admin.modeAddText")], ["upgrade", T("admin.modeUpgradeText")]] },
                 { name: "method", label: T("order.method"), options: [["bank", T("pay.bank")], ["alipay", T("pay.alipay")], ["wechat", T("pay.wechat")], ["other", T("pay.other")]] },
                 { name: "note", label: T("admin.note"), placeholder: T("admin.notePlaceholder") }] });
      if (!r) return;
      const email = (r.email || "").trim().toLowerCase();
      if (!isEmail(email)) return fail(new Error(T("err.email")));
      try {
        const res = await A("POST", `/accounts/${encodeURIComponent(email)}/orders`, { plan: r.plan, mode: r.mode, seats: Number(r.seats), method: r.method, note: r.note });
        ok(T("admin.recordDone", { id: res.order_id })); loadOrders(); refreshStats().catch(() => {}); openOrder(res.order_id);
      } catch (err) { fail(err); }
    };
    async function loadSystem() {
      const box = $("[data-system]", root);
      let sys;
      try { sys = await systemInfo(true); } catch (err) { return fail(err); }
      const bytes = (n) => n >= 1073741824 ? `${(n / 1073741824).toFixed(2)} GB` : n >= 1048576 ? `${(n / 1048576).toFixed(1)} MB` : `${Math.ceil(n / 1024)} KB`;
      const row = (k, v, hint = "") => `<div class="sys-row"><dt>${esc(T("admin.sys." + k))}</dt><dd>${v}${hint ? `<small>${esc(hint)}</small>` : ""}</dd></div>`;
      const mail = { smtp: T("admin.sys.mailSmtp"), log: T("admin.sys.mailLog"), memory: T("admin.sys.mailMemory") }[sys.mail] || sys.mail;
      box.innerHTML = `
        <div class="card sys-card"><h3>${esc(T("admin.sys.service"))}</h3><dl>
          ${row("version", `<span class="mono">${esc(sys.version)}</span>`)}
          ${row("mail", `<span class="badge ${sys.mail === "smtp" ? "ok" : "warn"}">${esc(mail)}</span>`, sys.mail === "smtp" ? "" : T("admin.sys.mailHint"))}
          ${row("captcha", `<span class="badge ${sys.captcha ? "ok" : ""}">${esc(T(sys.captcha ? "admin.sys.on" : "admin.sys.off"))}</span>`, T("admin.sys.captchaHint"))}
          ${row("trial", esc(T("admin.sys.days", { n: sys.trial_days })), "TRIAL_DAYS")}
          ${row("admins", sys.admins.map((a) => `<span class="mono">${esc(a)}</span>`).join("<br>"), "ADMIN_EMAILS")}
          ${row("payment", esc(sys.payment_note || "—"), "PAYMENT_INSTRUCTIONS")}
        </dl><p class="muted small">${esc(T("admin.sys.envHint"))}</p></div>
        <div class="card sys-card"><h3>${esc(T("admin.sys.data"))}</h3><dl>
          ${row("database", esc(bytes(sys.database_bytes)))}
          ${row("accounts", esc(num(sys.counts.accounts)))}
          ${row("devices", esc(num(sys.counts.devices)))}
          ${row("orders", esc(num(sys.counts.orders)))}
          ${row("reports", esc(`${num(sys.counts.reports)} · ${bytes(sys.counts.report_bytes)}`), T("admin.sys.reportsHint"))}
          ${row("audit", esc(num(sys.counts.audit)))}
        </dl></div>`;
    }

    // ----- selection and batch actions -----
    const picked = { orders: new Set(), reports: new Set(), accounts: new Set(), devices: new Set() };
    const reloadList = { orders: () => loadOrders(), reports: () => loadReports(), accounts: () => loadAccounts(), devices: () => loadDevices() };
    /** What each list can do to several rows at once; `danger` ones ask first, `typed` ones need a word typed. */
    const batchActions = {
      orders: [["cancel", "admin.b.cancel"], ["delete", "admin.b.deleteOrders", "danger"]],
      reports: [["resolve", "admin.b.resolve"], ["ignore", "admin.b.ignore"], ["open", "admin.b.reopen"], ["delete", "admin.b.deleteReports", "danger"]],
      accounts: [["extend", "admin.b.extend"], ["disable", "admin.b.disable"], ["enable", "admin.b.enable"], ["end_sessions", "admin.b.endSessions"], ["delete", "admin.b.deleteAccounts", "typed"]],
      devices: [["remove", "admin.b.removeDevices", "danger"]],
    };
    const rowKey = (tr) => tr.dataset.key || tr.dataset.order || tr.dataset.report || tr.dataset.open;
    /** Adds a checkbox column to a rendered list, remembering choices across reloads and pages. */
    function addPicks(table, kind) {
      const rows = $$("tr", table).filter((tr) => rowKey(tr));
      const count = $(`[data-count="${kind}"]`, root);
      if (count) count.textContent = rows.length ? T("admin.shown", { n: num(rows.length) }) : "";
      const headRow = $("tr", table);
      const cell = (tag, box) => { const c = document.createElement(tag); c.className = "pick"; c.append(box); return c; };
      const box = (key) => { const b = document.createElement("input"); b.type = "checkbox"; if (key) { b.value = key; b.checked = picked[kind].has(key); } return b; };
      const all = box();
      all.setAttribute("aria-label", T("admin.b.all"));
      headRow.prepend(cell("th", all));
      $$("td.empty", table).forEach((td) => (td.colSpan += 1));
      const paint = () => {
        const n = rows.filter((tr) => picked[kind].has(rowKey(tr))).length;
        all.checked = rows.length > 0 && n === rows.length; all.indeterminate = n > 0 && n < rows.length;
        all.disabled = !rows.length;
        paintBar(kind);
      };
      for (const tr of rows) {
        const b = box(rowKey(tr));
        const td = cell("td", b);
        td.onclick = (e) => e.stopPropagation();
        b.onchange = () => { b.checked ? picked[kind].add(b.value) : picked[kind].delete(b.value); tr.classList.toggle("picked", b.checked); paint(); };
        tr.classList.toggle("picked", b.checked);
        tr.prepend(td);
      }
      all.onchange = () => {
        for (const tr of rows) { all.checked ? picked[kind].add(rowKey(tr)) : picked[kind].delete(rowKey(tr)); $(".pick input", tr).checked = all.checked; tr.classList.toggle("picked", all.checked); }
        paint();
      };
      paint();
    }
    function paintBar(kind) {
      const bar = $(`[data-bar="${kind}"]`, root);
      const n = picked[kind].size;
      bar.hidden = !n;
      if (!n) return;
      bar.innerHTML = `<b>${esc(T("admin.b.count", { n }))}</b><button class="link-btn" type="button" data-bar-clear>${esc(T("admin.b.clear"))}</button><span class="grow"></span>`
        + batchActions[kind].map(([action, key, tone]) => `<button class="btn ${tone ? "btn-danger" : "btn-secondary"}" type="button" data-bar-action="${action}">${esc(T(key))}</button>`).join("");
      $("[data-bar-clear]", bar).onclick = () => { picked[kind].clear(); reloadList[kind](); };
      $$("[data-bar-action]", bar).forEach((b) => (b.onclick = () => runBatch(kind, b.dataset.barAction, b)));
    }
    async function runBatch(kind, action, button) {
      const [, title, tone] = batchActions[kind].find(([a]) => a === action);
      const ids = [...picked[kind]];
      const word = T("admin.b.word");
      const fields = tone === "typed" ? [{ name: "confirm", label: T("admin.b.typeToConfirm", { w: word }), placeholder: word }]
        : kind === "orders" && action === "cancel" ? [{ name: "note", label: T("admin.note"), placeholder: T("admin.cancelReason") }]
        : action === "extend" ? [{ name: "days", label: T("admin.b.days"), options: [["14", T("admin.b.daysN", { n: 14 })], ["30", T("admin.b.daysN", { n: 30 })], ["90", T("admin.b.daysN", { n: 90 })], ["365", T("admin.b.daysN", { n: 365 })]] },
                                 { name: "note", label: T("admin.note"), placeholder: T("admin.notePlaceholder") }] : [];
      const r = await ask({ title: T(title), text: T(`admin.b.confirm.${kind}.${action}`, { n: ids.length }), ok: T(title), danger: !!tone, fields });
      if (!r) return;
      if (tone === "typed" && (r.confirm || "").trim() !== word) return fail(new Error(T("admin.b.notConfirmed", { w: word })));
      await busy(button, async () => {
        try {
          const res = await A("POST", "/batch", { kind, action, ids, note: r.note || "", days: Number(r.days || 0) });
          const why = [...new Set(res.skipped.map((x) => label("admin.b.why.", x.reason)))].join(lang === "en" ? ", " : "、");
          if (res.skipped.length) toast(T("admin.b.partial", { done: res.done, skipped: res.skipped.length, why }), res.done ? "ok" : "fail");
          else ok(T("admin.b.done", { n: res.done }));
          picked[kind] = new Set(res.skipped.map((x) => x.id));
          reloadList[kind](); refreshStats().catch(() => {});
        } catch (err) { fail(err); }
      });
    }

    // ----- monthly and yearly report -----
    let summaryRows = [];
    $("[data-summary-count]", root).onchange = () => loadSummary();
    async function loadSummary() {
      const by = chipValue("[data-summary-by]") || "month";
      try {
        const { periods } = await A("GET", `/summary?by=${by}&count=${$("[data-summary-count]", root).value}`);
        summaryRows = periods;
        const sum = (k) => periods.reduce((a, p) => a + p[k], 0);
        const cur = periods[0] || {}, prev = periods[1] || {};
        const delta = (k) => { if (!prev[k]) return ""; const d = Math.round(((cur[k] - prev[k]) / prev[k]) * 100); return T("admin.vsPrev", { d: (d > 0 ? "+" : "") + d + "%" }); };
        const kpi = (k, v, sub = "") => `<div class="kpi"><small>${esc(T("admin.sum." + k))}</small><b>${esc(v)}</b>${sub ? `<span>${esc(sub)}</span>` : ""}</div>`;
        $("[data-summary-kpis]", root).innerHTML = [
          kpi("current", money(cur.revenue || 0), [cur.period, delta("revenue")].filter(Boolean).join(" · ")),
          kpi("total", money(sum("revenue")), T("admin.kpiOrders", { n: num(sum("orders")) })),
          kpi("signups", num(sum("signups")), T("admin.sum.thisPeriod", { n: num(cur.signups || 0) })),
          kpi("paying", num(sum("new_paying")), T("admin.sum.thisPeriod", { n: num(cur.new_paying || 0) })),
          kpi("refunds", money(sum("refund_amount")), T("admin.kpiOrders", { n: num(sum("refunds")) })),
          kpi("active", num(cur.active_devices || 0), T("admin.kpiAccounts", { n: num(cur.active_accounts || 0) })),
        ].join("");
        const pts = periods.slice().reverse().map((p) => ({ ...p, day: p.period }));
        $("[data-summary-chart]", root).innerHTML = `<h3>${esc(T(by === "year" ? "admin.chart.revenueYear" : "admin.chart.revenueMonth"))}<b>${esc(money(sum("revenue")))}</b></h3>`
          + (sum("revenue") ? barChart(pts, "revenue", money, $("[data-summary-chart]", root).clientWidth - 34) : `<p class="empty-note">${esc(T("admin.chart.revenueNone"))}</p>`);
        const cols = ["period", "revenue", "revenue_year", "revenue_lifetime", "orders", "upgrades", "refund_amount", "signups", "new_paying", "active_accounts", "active_devices", "reports", "crashes"];
        const isMoney = (c) => c.startsWith("revenue") || c === "refund_amount";
        $("[data-summary]", root).innerHTML = `<tr>${cols.map((c) => `<th>${esc(T("admin.col." + c))}</th>`).join("")}</tr>` + (periods.length ? periods.map((p) =>
          `<tr>${cols.map((c) => c === "period" ? `<td><button class="link-btn" data-period="${esc(p.period)}">${esc(p.period)}</button></td>` : `<td>${esc(isMoney(c) ? money(p[c]) : num(p[c]))}</td>`).join("")}</tr>`).join("")
          + `<tr class="total"><td>${esc(T("admin.col.total"))}</td>${cols.slice(1).map((c) => `<td>${esc(isMoney(c) ? money(sum(c)) : c.startsWith("active") ? "—" : num(sum(c)))}</td>`).join("")}</tr>` : empty(cols.length));
        $$("[data-period]", root).forEach((b) => (b.onclick = () => {
          const [y, m] = b.dataset.period.split("-").map(Number);
          const last = m ? new Date(y, m, 0).getDate() : 31;
          $("[data-order-from]", root).value = `${y}-${String(m || 1).padStart(2, "0")}-01`;
          $("[data-order-to]", root).value = `${y}-${String(m || 12).padStart(2, "0")}-${last}`;
          $$("[data-order-period] .chip", root).forEach((c) => c.setAttribute("aria-pressed", "false"));
          go("orders");
        }));
      } catch (err) { fail(err); }
    }
    $("[data-summary-export]", root).onclick = () => {
      const cols = ["period", "revenue", "revenue_year", "revenue_lifetime", "orders", "upgrades", "refunds", "refund_amount", "signups", "new_paying", "active_accounts", "active_devices", "reports", "crashes"];
      const yuan = (c) => c.startsWith("revenue") || c === "refund_amount";
      const csv = [cols.join(",")].concat(summaryRows.map((p) => cols.map((c) => yuan(c) ? (p[c] / 100).toFixed(2) : p[c]).join(","))).join("\n");
      const a = document.createElement("a");
      a.href = URL.createObjectURL(new Blob(["\ufeff" + csv], { type: "text/csv" }));
      a.download = `sluice-${chipValue("[data-summary-by]") || "month"}-${new Date().toISOString().slice(0, 10)}.csv`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    };

    // ----- reported guard hosts: explicit approval, never a device-count decision -----
    let guardGeneration = 0;
    async function loadGuard() {
      const mine = ++guardGeneration;
      try {
        const page = await A("GET", "/guard");
        if (mine !== guardGeneration) return;
        const table = $("[data-guard-hosts]", root);
        // Grouped by service, most reported first; each group can be rejected at once.
        const groups = new Map();
        page.reported_hosts.forEach((h, i) => { if (!groups.has(h.preset)) groups.set(h.preset, []); groups.get(h.preset).push(i); });
        const hostRow = (h, i) => `<tr><td class="mono">${esc(h.host)}</td><td>${esc(num(h.devices))}${h.devices >= page.quorum ? ` <span class="badge warn">${esc(T("admin.guardSignal"))}</span>` : ""}</td><td class="nowrap muted">${esc(ago(h.last_seen))}</td>
          <td class="actions"><button class="btn btn-primary" data-guard-review="${i}" data-status="active">${esc(T("admin.guardApprove"))}</button><button class="btn btn-secondary" data-guard-review="${i}" data-status="retired">${esc(T("admin.guardReject"))}</button></td></tr>`;
        table.innerHTML = head("admin.guardHost", "admin.guardDevices", "admin.lastActive", "") + (groups.size ? [...groups].map(([preset, list]) =>
          `<tr class="group"><th colspan="3">${esc(guardServiceName(preset))} <span class="muted">${esc(T("admin.guardHosts", { n: num(list.length) }))}</span></th><th class="actions"><button class="btn btn-secondary" data-guard-reject-all="${esc(preset)}">${esc(T("admin.guardRejectAll"))}</button></th></tr>`
          + list.map((i) => hostRow(page.reported_hosts[i], i)).join("")).join("") : empty(4));
        $$("[data-guard-reject-all]", table).forEach((button) => { button.onclick = async () => {
          const preset = button.dataset.guardRejectAll, hosts = page.reported_hosts.filter((h) => h.preset === preset);
          if (!(await ask({ title: T("admin.guardRejectAll"), text: T("admin.guardRejectAllConfirm", { p: guardServiceName(preset), n: hosts.length }), ok: T("admin.guardRejectAll"), danger: true }))) return;
          await busy(button, async () => {
            try {
              for (const h of hosts) await A("POST", "/guard", { preset, kind: "companion", value: h.host, status: "retired" });
              ok(T("admin.guardRejected", { n: num(hosts.length) })); await loadGuard(); refreshStats().catch(() => {});
            } catch (err) { fail(err); }
          });
        }; });
        const usage = page.usage || [], total = page.installations || 0;
        $("[data-guard-usage-hint]", root).textContent = T("admin.guardUsageHint").replace("{n}", num(total));
        $("[data-guard-usage]", root).innerHTML = head("admin.guardPreset", "admin.guardInstalls", "admin.guardShare", "admin.guardRoute") + (usage.length ? usage.map((u) =>
          `<tr><td>${esc(guardServiceName(u.preset))}</td><td>${esc(num(u.devices))}</td><td>${esc(total ? Math.round(u.devices * 100 / total) + "%" : "—")}</td><td>${esc(num(u.route))}</td></tr>`).join("") : empty(4));
        $$("[data-guard-review]", table).forEach((button) => { button.onclick = async () => {
          const host = page.reported_hosts[Number(button.dataset.guardReview)];
          await busy(button, async () => {
            try {
              await A("POST", "/guard", { preset: host.preset, kind: "companion", value: host.host, status: button.dataset.status });
              ok(T(button.dataset.status === "active" ? "admin.guardApprovedHost" : "admin.guardRejectedHost", { h: host.host })); await loadGuard(); refreshStats().catch(() => {});
            } catch (err) { fail(err); }
          });
        }; });
      } catch (err) { if (mine === guardGeneration) fail(err); }
    }

    // ----- devices -----
    const deviceSearch = $("[data-device-search]", root), deviceVersion = $("[data-device-version]", root);
    let deviceRows = [];
    deviceSearch.oninput = debounce(() => loadDevices());
    deviceVersion.oninput = debounce(() => loadDevices());
    $("[data-more-devices]", root).onclick = () => loadDevices(true);
    const deviceList = pagedList(() => `q=${encodeURIComponent(deviceSearch.value.trim())}&version=${encodeURIComponent(deviceVersion.value.trim())}`, (q, offset) => A("GET", `/devices?${q}&offset=${offset}`), "devices");
    async function loadDevices(append = false) {
      const table = $("[data-devices]", root);
      try {
        const page = await deviceList.load(append);
        if (!page) return;
        deviceRows = page.devices;
        $("[data-more-devices]", root).hidden = !page.more;
        table.innerHTML = head("field.email", "admin.deviceName", "admin.model", "admin.os", "admin.appVersion", "admin.firstSeen", "admin.lastActive") + (deviceRows.length ? deviceRows.map((d) =>
          `<tr class="click" data-open="${esc(d.email)}" data-key="${esc(d.email + "|" + d.id)}"><td>${esc(d.email)}${d.disabled ? ` <span class="badge fail">${esc(T("admin.disabled"))}</span>` : ""}</td><td>${esc(d.name)}</td>
           <td class="muted">${esc(macModel(d.model) || "—")}</td><td class="muted">${esc(d.os || "—")}</td><td class="mono">${esc(d.app_version || "—")}</td>
           <td class="nowrap">${esc(date(d.created))}</td><td class="nowrap muted">${esc(ago(d.last))}</td></tr>`).join("") : empty(7));
        addPicks(table, "devices");
        wireCommon(table);
      } catch (err) { fail(err); }
    }

    // ----- reports -----
    const reportSearch = $("[data-report-search]", root);
    let reportRows = [];
    reportSearch.oninput = debounce(() => loadReports());
    $("[data-more-reports]", root).onclick = () => loadReports(true);
    const size = (n) => n >= 1048576 ? `${(n / 1048576).toFixed(1)} MB` : n >= 1024 ? `${Math.round(n / 1024)} KB` : n ? `${n} B` : "—";
    const reportKind = (k) => `<span class="badge ${["diagnostics", "import-compat"].includes(k) ? "" : "fail"}">${esc(label("report.", k))}</span>`;
    const reportStatus = (st) => `<span class="badge ${st === "open" ? "warn" : st === "resolved" ? "ok" : ""}">${esc(label("report.", st))}</span>`;
    // Import compatibility: counters summed per key, shown while that kind is picked.
    async function loadCompat() {
      const card = $("[data-compat]", root);
      card.hidden = chipValue("[data-report-kind]") !== "import-compat";
      if (card.hidden) return;
      try {
        const { keys } = await A("GET", "/import-compat?days=30");
        $("[data-compat-table]", root).innerHTML = head("admin.compatKey", "admin.compatReports", "admin.compatDevices", "admin.compatCount") + (keys.length ? keys.map((k) =>
          `<tr><td class="mono">${esc(k.key)}</td><td>${esc(String(k.reports))}</td><td>${esc(String(k.devices))}</td><td>${esc(String(k.count))}</td></tr>`).join("") : empty(4));
      } catch (err) { fail(err); }
    }
    const reportList = pagedList(() => `kind=${encodeURIComponent(chipValue("[data-report-kind]"))}&status=${encodeURIComponent(chipValue("[data-report-status]"))}&q=${encodeURIComponent(reportSearch.value.trim())}`, (q, offset) => A("GET", `/reports?${q}&offset=${offset}`), "reports");
    async function loadReports(append = false) {
      if (!append) loadCompat();
      const table = $("[data-reports]", root);
      try {
        const page = await reportList.load(append);
        if (!page) return;
        reportRows = page.reports;
        $("[data-more-reports]", root).hidden = !page.more;
        // Five columns that fit a laptop window: what was reported and its kind; who sent it;
        // the app and Mac it came from; when (and how large); its status.
        table.innerHTML = head("admin.summary", "admin.contact", "admin.machine", "admin.time", "order.status") + (reportRows.length ? reportRows.map((r) =>
          `<tr class="click" data-report="${esc(r.id)}"><td class="stack clip" title="${esc(r.summary)}"><span>${esc(r.summary || label("report.", r.kind))}</span><small>${esc(label("report.", r.kind))}</small></td>
           <td>${r.contact || r.email ? `${r.email ? `<button class="link-btn" data-open="${esc(r.email)}">${esc(r.contact || r.email)}</button>` : esc(r.contact)}` : `<span class="muted">${esc(T("admin.anonymous"))}</span>`}</td>
           <td class="stack"><span class="mono">${esc(r.app_version || "—")}</span><small>${esc([macModel(r.model), r.os].filter(Boolean).join(" · ") || "—")}</small></td>
           <td class="stack"><span class="nowrap">${esc(time(r.created))}</span><small>${esc(size(r.file_size))}</small></td><td>${reportStatus(r.status)}</td></tr>`).join("") : empty(5));
        addPicks(table, "reports");
        wireCommon(table);
        $$("[data-report]", table).forEach((tr) => (tr.onclick = (e) => { if (e.target.closest("[data-open]")) return; openReport(tr.dataset.report); }));
      } catch (err) { fail(err); }
    }
    async function openReport(id) {
      const box = $("[data-detail]", drawer);
      let r;
      try { r = await A("GET", "/reports/" + encodeURIComponent(id)); } catch (err) { return fail(err); }
      $("[data-drawer-title]", drawer).textContent = r.id;
      box.innerHTML = `
        <div class="drawer-summary">${reportKind(r.kind)} ${reportStatus(r.status)}<span>${esc(time(r.created))}</span></div>
        <dl class="kv compact">
          <dt>${esc(T("admin.summary"))}</dt><dd>${esc(r.summary || "—")}</dd>
          <dt>${esc(T("admin.contact"))}</dt><dd>${r.contact ? `<a href="mailto:${esc(r.contact)}">${esc(r.contact)}</a>` : esc(T("admin.noContact"))}</dd>
          <dt>${esc(T("admin.account"))}</dt><dd>${r.email ? `<button class="link-btn" data-open="${esc(r.email)}">${esc(r.email)}</button>` : esc(T("admin.anonymous"))}</dd>
          <dt>${esc(T("admin.appVersion"))}</dt><dd class="mono">${esc([r.app_version, r.core_version && `core ${r.core_version}`].filter(Boolean).join(" · ") || "—")}</dd>
          <dt>${esc(T("admin.machine"))}</dt><dd>${esc([macModel(r.model), r.os].filter(Boolean).join(" · ") || "—")}</dd>
          <dt>${esc(T("admin.deviceName"))}</dt><dd class="mono">${esc(r.device_id || "—")}</dd>
          <dt>${esc(T("admin.size"))}</dt><dd>${esc(size(r.file_size))}${r.file_name ? ` · <span class="mono">${esc(r.file_name)}</span>` : ""}</dd>
        </dl>
        ${r.description ? `<h3 class="sub">${esc(T("admin.userDescription"))}</h3><p class="quote">${esc(r.description)}</p>` : ""}
        ${r.file_size ? `<div class="row-actions"><button class="btn btn-secondary" type="button" data-download>${esc(T("admin.download"))}</button></div>` : ""}
        ${r.preview ? `<h3 class="sub">${esc(T("admin.preview"))}${r.preview_truncated ? ` <small class="muted">${esc(T("admin.truncated"))}</small>` : ""}</h3><pre class="log">${esc(r.preview)}</pre>`
          : r.file_size ? `<p class="muted">${esc(T("admin.noPreview"))}</p>` : ""}
        <h3 class="sub">${esc(T("admin.replies"))}</h3>
        <ul class="history">${(r.replies || []).map((x) => `<li><span class="when">${esc(time(x.at))}</span><b>${esc(T("admin.replyTo", { e: x.sent_to }))}</b><span class="muted">${esc(x.admin)}</span><p class="quote">${esc(x.message)}</p></li>`).join("") || `<li class="muted">${esc(T("admin.noReplies"))}</li>`}</ul>
        ${r.contact || r.email ? `<form class="reply-form" data-reply-form>
          <div class="chips reply-templates"><span class="tpl-label">${esc(T("admin.tpl"))}</span>${["info", "fixed", "more", "sub", "done"].map((t) => `<button type="button" class="chip" data-tpl="${t}" title="${esc(T("admin.tpl." + t + ".body"))}">${esc(T("admin.tpl." + t))}</button>`).join("")}</div>
          <textarea name="message" rows="4" maxlength="5000" required placeholder="${esc(T("admin.replyPlaceholder", { e: r.contact || r.email }))}"></textarea>
          <div class="row-actions"><label class="check"><input type="checkbox" name="resolve" checked> ${esc(T("admin.replyResolve"))}</label><button class="btn btn-primary" type="submit">${esc(T("admin.sendReply"))}</button></div>
        </form>` : `<p class="muted">${esc(T("admin.noContactText"))}</p>`}
        <h3 class="sub">${esc(T("admin.triage"))}</h3>
        <form class="detail-form" data-report-form>
          <label>${esc(T("order.status"))}<select name="status">${["open", "resolved", "ignored"].map((st) => `<option value="${st}"${r.status === st ? " selected" : ""}>${esc(label("report.", st))}</option>`).join("")}</select></label>
          <label class="grow">${esc(T("admin.note"))}<input name="note" maxlength="1000" value="${esc(r.note || "")}" placeholder="${esc(T("admin.triageNote"))}"></label>
          <button class="btn btn-primary" type="submit">${esc(T("admin.save"))}</button>
        </form>
        <h3 class="sub danger-title">${esc(T("admin.reportDanger"))}</h3>
        <div class="row-actions"><button class="btn btn-danger" type="button" data-delete-report>${esc(T("admin.deleteReport"))}</button></div>`;
      drawer.classList.add("open"); drawer.setAttribute("aria-hidden", "false"); scrim.hidden = false; drawer.focus();
      wireCommon(box);
      const dl = $("[data-download]", box);
      if (dl) dl.onclick = async (e) => {
        await busy(e.target, async () => {
          try {
            const res = await fetch(`${API_BASE}/v1/admin/reports/${encodeURIComponent(id)}/file`, { headers: { Authorization: `Bearer ${tok()}` }, credentials: "include" });
            if (!res.ok) throw new Error(T("err.server"));
            const a = document.createElement("a");
            a.href = URL.createObjectURL(await res.blob());
            a.download = /filename="([^"]+)"/.exec(res.headers.get("content-disposition") || "")?.[1] || `${id}.bin`;
            a.click();
            setTimeout(() => URL.revokeObjectURL(a.href), 1000);
          } catch (err) { fail(err); }
        });
      };
      const reply = $("[data-reply-form]", box);
      $$("[data-tpl]", box).forEach((b) => (b.onclick = () => {
        const ta = reply?.querySelector("textarea[name=message]");
        if (ta) { ta.value = T("admin.tpl." + b.dataset.tpl + ".body"); ta.focus(); }
      }));
      if (reply) reply.onsubmit = async (e) => {
        e.preventDefault();
        const f = new FormData(reply);
        await busy(e.submitter, async () => {
          try {
            const res = await A("POST", `/reports/${encodeURIComponent(id)}/reply`, { message: f.get("message"), status: f.get("resolve") ? "resolved" : undefined });
            ok(T("admin.replySent", { e: res.sent_to })); await openReport(id); loadReports();
          } catch (err) { fail(err); }
        });
      };
      $("[data-report-form]", box).onsubmit = async (e) => {
        e.preventDefault();
        try { await A("POST", `/reports/${encodeURIComponent(id)}`, Object.fromEntries(new FormData(e.target))); ok(T("admin.reportSaved")); await openReport(id); loadReports(); loadOverview(); } catch (err) { fail(err); }
      };
      $("[data-delete-report]", box).onclick = async () => {
        if (!await ask({ title: T("admin.deleteReport"), text: T("admin.deleteReportConfirm", { id }), ok: T("admin.deleteReport"), danger: true })) return;
        try { await A("DELETE", `/reports/${encodeURIComponent(id)}`); ok(T("admin.reportDeleted")); closeDrawer(); loadReports(); loadOverview(); } catch (err) { fail(err); }
      };
    }

    // ----- orders -----
    const orderSearch = $("[data-order-search]", root);
    let orderRows = [];
    orderSearch.oninput = debounce(() => loadOrders());
    $("[data-more-orders]", root).onclick = () => loadOrders(true);
    $("[data-export]", root).onclick = async (e) => {
      await busy(e.target, async () => {
        try {
          const res = await fetch(`${API_BASE}/v1/admin/orders.csv?${orderQuery()}`,
            { headers: { Authorization: `Bearer ${tok()}` }, credentials: "include" });
          if (!res.ok) throw new Error(T("err.server"));
          const a = document.createElement("a");
          a.href = URL.createObjectURL(await res.blob());
          a.download = `sluice-orders-${new Date().toISOString().slice(0, 10)}.csv`;
          a.click();
          setTimeout(() => URL.revokeObjectURL(a.href), 1000);
        } catch (err) { fail(err); }
      });
    };
    const ymd = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
    /** Fills the date inputs for a preset: this month, last month, this year or all time. */
    function setPeriod(v) {
      const now = new Date(), y = now.getFullYear(), m = now.getMonth();
      const [from, to] = v === "month" ? [new Date(y, m, 1), new Date(y, m + 1, 0)] : v === "last" ? [new Date(y, m - 1, 1), new Date(y, m, 0)]
        : v === "year" ? [new Date(y, 0, 1), new Date(y, 11, 31)] : [null, null];
      $("[data-order-from]", root).value = from ? ymd(from) : "";
      $("[data-order-to]", root).value = to ? ymd(to) : "";
    }
    for (const sel of ["[data-order-from]", "[data-order-to]", "[data-order-plan]"]) $(sel, root).onchange = () => {
      if (sel !== "[data-order-plan]") $$("[data-order-period] .chip", root).forEach((c) => c.setAttribute("aria-pressed", "false"));
      loadOrders();
    };
    const orderQuery = () => new URLSearchParams({ status: chipValue("[data-order-chips]"), q: orderSearch.value.trim(), plan: $("[data-order-plan]", root).value,
      from: $("[data-order-from]", root).value, to: $("[data-order-to]", root).value }).toString();
    const modeBadge = (o) => o.mode === "upgrade" ? ` <span class="badge">${esc(T("admin.modeUpgrade"))}</span>` : "";
    const orderList = pagedList(() => orderQuery(), (q, offset) => A("GET", `/orders/find?${q}&offset=${offset}`), "orders");
    async function loadOrders(append = false) {
      const table = $("[data-orders]", root);
      try {
        const page = await orderList.load(append);
        if (!page) return;
        const { more, totals } = page;
        orderRows = page.orders;
        $("[data-more-orders]", root).hidden = !more;
        // Each total: the amount, and how many orders make it up.
        const t = (k, v, n, cls = "") => `<div class="total-item ${cls}"><small>${esc(T("admin.tot." + k))}</small><b>${esc(v)}</b>${n === undefined ? "" : `<span>${esc(T("admin.kpiOrders", { n: num(n) }))}</span>`}</div>`;
        $("[data-order-totals]", root).innerHTML = t("count", num(totals.count)) + t("paid", money(totals.paid_amount), totals.paid, "ok")
          + t("pending", money(totals.pending_amount), totals.pending, totals.pending ? "warn" : "") + t("refunded", money(totals.refunded_amount), totals.refunded)
          + t("canceled", num(totals.canceled)) + t("net", money(totals.paid_amount - totals.refunded_amount));
        // Five columns that fit a laptop window: the order and who placed it; the plan and when;
        // the amount; the status and how it was paid; the one action.
        table.innerHTML = head("order.id", "order.plan", "order.amount", "order.status", "") + (orderRows.length ? orderRows.map((o) =>
          `<tr class="click" data-order="${esc(o.id)}"><td class="stack"><button class="mono link-btn" data-copy="${esc(o.id)}" title="${esc(T("admin.copy"))}">${esc(o.id)}</button>
             <button class="link-btn quiet" data-open="${esc(o.email)}">${esc(o.email)}</button></td>
           <td class="stack"><span>${esc(planLabel(o.plan, o.seats))}${modeBadge(o)}</span><small>${esc(date(o.created))}</small></td>
           <td class="nowrap">${money(o.amount)}</td>
           <td class="stack">${orderStatus(o.status)}${[o.method && label("pay.", o.method), o.note].filter(Boolean).length ? `<small>${esc([o.method && label("pay.", o.method), o.note].filter(Boolean).join(" · "))}</small>` : ""}</td>
           <td class="actions">${o.status === "pending" ? `<button class="btn btn-primary" data-paid="${esc(o.id)}">${esc(T("admin.markPaid"))}</button>`
             : o.status === "paid" && !o.manual_review ? `<button class="btn btn-secondary" data-refund="${esc(o.id)}">${esc(T("admin.refund"))}</button>` : ""}</td></tr>`).join("") : empty(5));
        addPicks(table, "orders");
        wireCommon(table);
        $$("[data-order]", table).forEach((tr) => (tr.onclick = (e) => { if (e.target.closest("button")) return; openOrder(tr.dataset.order); }));
        wireOrderActions(table);
      } catch (err) { fail(err); }
    }
    const afterOrder = async (id) => { await (currentTab === "overview" ? loadOverview() : loadOrders()); refreshStats().catch(() => {}); if (drawer.classList.contains("open") && $("[data-drawer-title]", drawer).textContent === id) openOrder(id); };
    function wireOrderActions(scope) {
        $$("[data-paid]", scope).forEach((b) => (b.onclick = async () => {
          const order = orderRows.find((o) => o.id === b.dataset.paid) || { id: b.dataset.paid, amount: Number(b.dataset.amount), email: b.dataset.email };
          const r = await ask({ title: T("admin.markPaid"), text: T("admin.paidText", { id: order.id, amount: money(order.amount), e: order.email }), ok: T("admin.markPaid"),
            fields: [{ name: "method", label: T("order.method"), options: [["alipay", T("pay.alipay")], ["wechat", T("pay.wechat")], ["bank", T("pay.bank")], ["other", T("pay.other")]] },
                     { name: "note", label: T("admin.note"), placeholder: T("admin.notePlaceholder") }] });
          if (!r) return;
          await busy(b, async () => { try { await A("POST", `/orders/${encodeURIComponent(order.id)}/paid`, r); ok(T("admin.paidDone", { id: order.id })); await afterOrder(order.id); }
            // Refused because the order moved on (paid elsewhere, or its quote expired): show where it is now.
            catch (err) { fail(err); if (err.code === "order_state") afterOrder(order.id).catch(() => {}); } });
        }));
        $$("[data-refund]", scope).forEach((b) => (b.onclick = async () => {
          const r = await ask({ title: T("admin.refund"), text: T("admin.refundConfirm", { id: b.dataset.refund }), ok: T("admin.refund"), danger: true,
            fields: [{ name: "note", label: T("admin.note"), placeholder: T("admin.refundReason") }] });
          if (!r) return;
          await busy(b, async () => { try { await A("POST", `/orders/${encodeURIComponent(b.dataset.refund)}/refund`, r); ok(T("admin.refundDone")); await afterOrder(b.dataset.refund); } catch (err) { fail(err); } });
        }));
        $$("[data-cancel]", scope).forEach((b) => (b.onclick = async () => {
          const r = await ask({ title: T("admin.cancelOrder"), text: T("admin.cancelConfirm", { id: b.dataset.cancel }), ok: T("admin.cancelOrder"), danger: true,
            fields: [{ name: "note", label: T("admin.note"), placeholder: T("admin.cancelReason") }] });
          if (!r) return;
          await busy(b, async () => { try { await A("POST", `/orders/${encodeURIComponent(b.dataset.cancel)}/cancel`, r); ok(T("admin.canceled")); await afterOrder(b.dataset.cancel); } catch (err) { fail(err); } });
        }));
    }
    const licSummary = (l) => !l ? "—" : [l.lifetime_seats ? T("admin.lifetimeSeats", { n: l.lifetime_seats }) : "", l.term && l.term.seats ? `${T(l.term.kind === "trial" ? "lic.trial" : "price.yearly")} ${T("lic.seatsPlan", { n: l.term.seats })} · ${date(l.term.expires)}` : ""].filter(Boolean).join(" + ") || "—";
    async function openOrder(id) {
      const box = $("[data-detail]", drawer);
      let d;
      try { d = await A("GET", `/orders/${encodeURIComponent(id)}/detail`); } catch (err) { return fail(err); }
      const o = d.order;
      $("[data-drawer-title]", drawer).textContent = o.id;
      box.innerHTML = `
        <div class="drawer-summary">${orderStatus(o.status)}${o.manual_review ? `<span class="badge warn">${esc(T("admin.manualReview"))}</span>` : ""}${modeBadge(o)}<span>${esc(planLabel(o.plan, o.seats))} · <b>${money(o.amount)}</b></span></div>
        <dl class="kv compact">
          <dt>${esc(T("field.email"))}</dt><dd><button class="link-btn" data-open="${esc(o.email)}">${esc(o.email)}</button></dd>
          <dt>${esc(T("order.created"))}</dt><dd>${esc(time(o.created))}</dd>
          <dt>${esc(T("admin.paidAt"))}</dt><dd>${esc(o.paid_at ? time(o.paid_at) : "—")}</dd>
          <dt>${esc(T("admin.mode"))}</dt><dd>${esc(T(o.mode === "upgrade" ? "admin.modeUpgradeText" : "admin.modeAddText"))}</dd>
          <dt>${esc(T("admin.licenseNow"))}</dt><dd>${esc(licSummary(d.license))}</dd>
          ${d.replaced ? `<dt>${esc(T("admin.licenseBefore"))}</dt><dd>${esc(licSummary({ lifetime_seats: d.replaced.lifetime_seats, term: d.replaced.seats ? d.replaced : null }))}</dd>` : ""}
        </dl>
        <div class="row-actions">${o.status === "pending" ? `<button class="btn btn-primary" data-paid="${esc(o.id)}" data-amount="${o.amount}" data-email="${esc(o.email)}">${esc(T("admin.markPaid"))}</button><button class="btn btn-secondary" data-cancel="${esc(o.id)}">${esc(T("admin.cancelOrder"))}</button>`
          : o.status === "paid" && !o.manual_review ? `<button class="btn btn-secondary" data-refund="${esc(o.id)}">${esc(T("admin.refund"))}</button>` : ""}
          ${o.status !== "paid" ? `<button class="btn btn-danger" type="button" data-delete-order>${esc(T("admin.b.deleteOrders"))}</button>` : ""}</div>
        <h3 class="sub">${esc(T("admin.orderNote"))}</h3>
        <form class="detail-form" data-order-note>
          <label>${esc(T("order.method"))}<select name="method">${["", "alipay", "wechat", "bank", "other"].map((m) => `<option value="${m}"${(o.method || "") === m ? " selected" : ""}>${esc(m ? T("pay." + m) : "—")}</option>`).join("")}</select></label>
          <label class="grow">${esc(T("admin.note"))}<input name="note" maxlength="500" value="${esc(o.note || "")}"></label>
          <button class="btn btn-primary" type="submit">${esc(T("admin.save"))}</button>
        </form>
        <h3 class="sub">${esc(T("admin.history"))}</h3>
        <ul class="history">${d.history.map((e) => `<li><span class="when">${esc(time(e.at))}</span><b>${esc(label("audit.", e.action))}</b><span class="muted">${esc([auditDetail(e), e.admin].filter(Boolean).join(" · "))}</span></li>`).join("") || `<li class="muted">${esc(T("admin.noHistory"))}</li>`}</ul>`;
      drawer.classList.add("open"); drawer.setAttribute("aria-hidden", "false"); scrim.hidden = false; drawer.focus();
      wireCommon(box); wireOrderActions(box);
      const del = $("[data-delete-order]", box);
      if (del) del.onclick = async () => {
        if (!await ask({ title: T("admin.b.deleteOrders"), text: T("admin.b.confirm.orders.delete", { n: 1 }), ok: T("admin.b.deleteOrders"), danger: true })) return;
        await busy(del, async () => {
          try {
            const res = await A("POST", "/batch", { kind: "orders", action: "delete", ids: [id] });
            if (!res.done) throw new Error(label("admin.b.why.", res.skipped[0]?.reason || "bad_request"));
            ok(T("admin.b.done", { n: 1 })); closeDrawer(); loadOrders(); refreshStats().catch(() => {});
          } catch (err) { fail(err); }
        });
      };
      $("[data-order-note]", box).onsubmit = async (e) => {
        e.preventDefault();
        try { await A("POST", `/orders/${encodeURIComponent(id)}/note`, Object.fromEntries(new FormData(e.target))); ok(T("admin.noteSaved")); await openOrder(id); loadOrders(); } catch (err) { fail(err); }
      };
    }

    // ----- accounts -----
    const accountSearch = $("[data-search]", root);
    let accountRows = [];
    accountSearch.oninput = debounce(() => loadAccounts());
    $("[data-more-accounts]", root).onclick = () => loadAccounts(true);
    $("[data-export-accounts]", root).onclick = async (e) => {
      await busy(e.target, async () => {
        try {
          const all = [];
          for (let offset = 0; offset < 100000;) {
            const page = await A("GET", `/accounts?q=${encodeURIComponent(accountSearch.value.trim())}&status=${encodeURIComponent(chipValue("[data-account-chips]"))}&offset=${offset}`);
            all.push(...page.accounts); offset += page.accounts.length;
            if (!page.more || !page.accounts.length) break;
          }
          const cols = ["email", "created", "kind", "seats", "lifetime_seats", "expires", "devices", "last_seen", "disabled"];
          const csv = [cols.join(",")].concat(all.map((a) => cols.map((c) => csvCell(a[c])).join(","))).join("\n");
          const link = document.createElement("a");
          link.href = URL.createObjectURL(new Blob(["\ufeff" + csv], { type: "text/csv" }));
          link.download = `sluice-accounts-${new Date().toISOString().slice(0, 10)}.csv`;
          link.click();
          setTimeout(() => URL.revokeObjectURL(link.href), 1000);
          ok(T("admin.exported", { n: all.length }));
        } catch (err) { fail(err); }
      });
    };
    const accountList = pagedList(() => `q=${encodeURIComponent(accountSearch.value.trim())}&status=${encodeURIComponent(chipValue("[data-account-chips]"))}`, (q, offset) => A("GET", `/accounts?${q}&offset=${offset}`), "accounts");
    async function loadAccounts(append = false) {
      const table = $("[data-accounts]", root);
      try {
        const page = await accountList.load(append);
        if (!page) return;
        accountRows = page.accounts;
        $("[data-more-accounts]", root).hidden = !page.more;
        table.innerHTML = head("field.email", "account.created", "admin.license", "admin.devices", "admin.lastMac", "admin.lastActive") + (accountRows.length ? accountRows.map((a) => {
          const state = licenseState(a);
          const [label, cls] = state === "none" ? ["—", ""] : [T("admin.lic." + state), LICENSE_TONE[state]];
          const [model, os] = (a.mac || "").split(" · ");
          return `<tr class="click" data-open="${esc(a.email)}"><td>${esc(a.email)}</td><td class="nowrap">${esc(date(a.created))}</td><td class="stack"><span class="badge ${cls}">${esc(label)}</span><small>${esc(state === "none" ? "" : a.lifetime ? T("lic.forever") : T("admin.expiresOn", { d: date(a.expires) }))}</small></td><td>${esc(a.devices)} / ${esc(a.seats ?? "—")}</td>
            <td class="muted">${esc([macModel(model), os].filter(Boolean).join(" · ") || "—")}</td><td class="nowrap muted">${esc(a.last_seen ? ago(a.last_seen) : "—")}</td></tr>`;
        }).join("") : empty(6));
        addPicks(table, "accounts");
        wireCommon(table);
      } catch (err) { fail(err); }
    }

    // ----- account drawer -----
    const drawer = $("[data-drawer]", root), scrim = $("[data-scrim]", root);
    // Overlays live on <body> so no page container's stacking context can bury them.
    document.body.append(drawer, scrim);
    const closeDrawer = () => { drawer.classList.remove("open"); drawer.setAttribute("aria-hidden", "true"); scrim.hidden = true; };
    $("[data-drawer-close]", drawer).onclick = closeDrawer;
    scrim.onclick = closeDrawer;
    document.addEventListener("keydown", (e) => { if (e.key === "Escape" && drawer.classList.contains("open") && !modal.open) closeDrawer(); });

    function wireCommon(scope) {
      $$("[data-open]", scope).forEach((el) => (el.onclick = (e) => { if (e.target.closest("[data-copy], [data-paid], [data-refund]")) return; openAccount(el.dataset.open); }));
      $$("[data-copy]", scope).forEach((el) => (el.onclick = (e) => { e.stopPropagation(); copy(el.dataset.copy); }));
    }

    async function openAccount(email) {
      const box = $("[data-detail]", drawer);
      let a;
      try { a = await A("GET", "/accounts/" + encodeURIComponent(email)); } catch (err) { return fail(err); }
      const l = a.license;
      const exp = new Date(l.term ? l.term.expires : Date.now());
      const ymd = new Date(exp.getTime() - exp.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
      const info = licenseText(l, date);
      $("[data-drawer-title]", drawer).textContent = a.email;
      const macs = a.devices.filter((d) => d.kind !== "browser");
      const tabs = [["summary", "admin.t.summary"], ["license", "admin.t.license"], ["devices", "admin.t.devices", macs.length], ["orders", "admin.t.orders", a.orders.length],
        ["reports", "admin.t.reports", (a.reports || []).length], ["history", "admin.t.history"]];
      const termText = l.term && l.term.seats ? `${T(l.term.kind === "trial" ? "lic.trial" : "price.yearly")} · ${T("lic.seatsPlan", { n: l.term.seats })} · ${date(l.term.expires)}${l.term.active ? "" : " · " + T("lic.expired")}` : T("admin.nil");
      box.innerHTML = `
        <div class="drawer-summary">
          <span class="badge ${a.disabled ? "fail" : info.cls}">${esc(a.disabled ? T("admin.disabled") : info.badge)}</span>
          <span>${esc(info.text)}</span>
        </div>
        <div class="dtabs" role="tablist">${tabs.map(([k, label, n], i) => `<button type="button" role="tab" data-dtab="${k}" aria-selected="${i === 0}">${esc(T(label))}${n ? `<span class="count">${n}</span>` : ""}</button>`).join("")}</div>
        <section data-dsec="summary">
          <dl class="kv">
            <dt>${esc(T("account.created"))}</dt><dd>${esc(date(a.created))}</dd>
            <dt>${esc(T("account.current"))}</dt><dd class="mono">SLC-…-${esc(a.key.tail)}</dd>
            <dt>${esc(T("admin.devices"))}</dt><dd>${esc(l.used)} / ${esc(l.seats)}</dd>
            <dt>${esc(T("admin.activeDays"))}</dt><dd>${esc(T("admin.activeDaysValue", { n: a.active_days_30 ?? 0 }))}</dd>
          </dl>
          <form class="note-form" data-note-form>
            <label for="admin-note">${esc(T("admin.noteLabel"))}</label>
            <textarea id="admin-note" name="note" rows="3" maxlength="500" placeholder="${esc(T("admin.notePrivate"))}">${esc(a.note || "")}</textarea>
            <div class="row-actions"><button class="btn btn-secondary" type="submit">${esc(T("admin.saveNote"))}</button></div>
          </form>
          <div class="danger-zone">
            <h3>${esc(T("admin.danger"))}</h3>
            <div class="row-actions">
              <button class="btn btn-secondary" type="button" data-end-sessions>${esc(T("admin.endSessions"))}</button>
              <button class="btn ${a.disabled ? "btn-primary" : "btn-danger"}" type="button" data-toggle-disabled>${esc(T(a.disabled ? "admin.enable" : "admin.disable"))}</button>
            </div>
          </div>
        </section>
        <section data-dsec="license" hidden>
          <div class="lic-now">
            <div><small>${esc(T("admin.lifetimeSeatsField"))}</small><b>${esc(l.lifetime_seats ? T("lic.seatsPlan", { n: l.lifetime_seats }) : T("admin.nil"))}</b></div>
            <div><small>${esc(T("admin.termNow"))}</small><b>${esc(termText)}</b></div>
          </div>
          <h3 class="sub">${esc(T("admin.quick"))}</h3>
          <div class="row-actions">
            <button class="btn btn-secondary" type="button" data-plus="365">${esc(T("admin.plusYear"))}</button>
            <button class="btn btn-secondary" type="button" data-plus="14">${esc(T("admin.plusTrial"))}</button>
            <button class="btn btn-secondary" type="button" data-lifetime>${esc(T("admin.makeLifetime"))}</button>
            <button class="btn btn-primary" type="button" data-record>${esc(T("admin.record"))}</button>
          </div>
          <h3 class="sub">${esc(T("admin.editLicense"))}</h3>
          <form class="lic-form" data-lic-form>
            <fieldset>
              <legend>${esc(T("admin.termPart"))}</legend>
              <label>${esc(T("admin.kind"))}<select name="kind"><option value="trial"${l.kind === "trial" ? " selected" : ""}>${esc(T("lic.trial"))}</option><option value="paid"${l.kind === "paid" ? " selected" : ""}>${esc(T("price.yearly"))}</option></select></label>
              <label>${esc(T("admin.seats"))}<input name="seats" type="number" min="0" max="20" value="${esc(l.term ? l.term.seats : 0)}"></label>
              <label>${esc(T("admin.expires"))}<input name="expires" type="date" value="${esc(ymd)}"></label>
            </fieldset>
            <fieldset>
              <legend>${esc(T("admin.lifetimePart"))}</legend>
              <label>${esc(T("admin.seats"))}<input name="lifetime_seats" type="number" min="0" max="50" value="${esc(l.lifetime_seats || 0)}"></label>
            </fieldset>
            <p class="muted small">${esc(T("admin.licenseHint"))}</p>
            <div class="row-actions"><button class="btn btn-primary" type="submit">${esc(T("admin.save"))}</button></div>
          </form>
        </section>
        <section data-dsec="devices" hidden>
          <ul class="devices">${macs.map((d) => `<li><span class="badge ok">Mac</span><span class="grow"><b>${esc(d.name)}</b><small>${esc([macModel(d.model), d.os, d.app_version && `Sluice ${d.app_version}`].filter(Boolean).join(" · ") || T("admin.unknownModel"))}</small><small>${esc(T("admin.deviceDates", { a: date(d.created), b: date(d.last) }))}</small></span><button class="btn btn-secondary" data-device="${esc(d.id)}" data-name="${esc(d.name)}">${esc(T("account.revoke"))}</button></li>`).join("") || `<li><span class="grow muted">${esc(T("account.noDevices"))}</span></li>`}</ul>
        </section>
        <section data-dsec="orders" hidden>
          <div class="table-wrap"><table class="table">${a.orders.map((o) => `<tr class="click" data-order="${esc(o.id)}"><td class="mono">${esc(o.id)}</td><td>${esc(planLabel(o.plan, o.seats))}</td><td>${money(o.amount)}</td><td>${esc(date(o.created))}</td><td>${orderStatus(o.status)}</td></tr>`).join("") || empty(5)}</table></div>
        </section>
        <section data-dsec="reports" hidden>
          <div class="table-wrap"><table class="table">${(a.reports || []).map((r) => `<tr class="click" data-report="${esc(r.id)}"><td class="nowrap">${esc(time(r.created))}</td><td>${reportKind(r.kind)}</td><td class="clip">${esc(r.summary || "—")}</td><td>${reportStatus(r.status)}</td></tr>`).join("") || empty(4)}</table></div>
        </section>
        <section data-dsec="history" hidden>
          <ul class="history" data-history><li class="muted">${esc(T("dl.loading"))}</li></ul>
        </section>`;
      $$("[data-dtab]", box).forEach((t) => (t.onclick = () => {
        $$("[data-dtab]", box).forEach((x) => x.setAttribute("aria-selected", String(x === t)));
        $$("[data-dsec]", box).forEach((sec) => (sec.hidden = sec.dataset.dsec !== t.dataset.dtab));
      }));
      $$("[data-order]", box).forEach((tr) => (tr.onclick = () => openOrder(tr.dataset.order)));
      drawer.classList.add("open"); drawer.setAttribute("aria-hidden", "false"); scrim.hidden = false; drawer.focus();
      wireCommon(box);
      $$("[data-report]", box).forEach((tr) => (tr.onclick = () => openReport(tr.dataset.report)));
      A("GET", "/audit?q=" + encodeURIComponent(email)).then(({ entries }) => {
        const list = $("[data-history]", box);
        if (!list) return;
        const mine = entries.filter((e) => e.target === email).slice(0, 12);
        list.innerHTML = mine.length ? mine.map((e) => `<li><span class="when">${esc(time(e.at))}</span><b>${esc(T("audit." + e.action) === "audit." + e.action ? e.action : T("audit." + e.action))}</b><span class="muted">${esc([auditDetail(e), e.admin].filter(Boolean).join(" · "))}</span></li>`).join("")
          : `<li class="muted">${esc(T("admin.noHistory"))}</li>`;
      }).catch(() => {});
      const refreshAll = async () => { await openAccount(email); loadAccounts(); refreshStats().catch(() => {}); };
      $("[data-note-form]", box).onsubmit = async (e) => {
        e.preventDefault();
        try { await A("POST", `/accounts/${encodeURIComponent(email)}/note`, { note: new FormData(e.target).get("note") }); ok(T("admin.accountNoteSaved")); } catch (err) { fail(err); }
      };
      const form = $("[data-lic-form]", box);
      const save = async (body) => { try { await A("POST", `/accounts/${encodeURIComponent(email)}/license`, body); ok(T("admin.saved")); await refreshAll(); } catch (err) { fail(err); } };
      form.onsubmit = (e) => {
        e.preventDefault();
        const f = new FormData(form);
        save({ kind: f.get("kind"), seats: Number(f.get("seats")), expires: Math.floor(new Date(f.get("expires") + "T23:59:59").getTime() / 1000), lifetime_seats: Number(f.get("lifetime_seats")) });
      };
      $$("[data-plus]", box).forEach((b) => (b.onclick = () => {
        const base = Math.max(Date.now(), l.term ? new Date(l.term.expires).getTime() : 0);
        const days = Number(b.dataset.plus);
        save({ kind: days >= 365 ? "paid" : (l.term?.kind || "trial"), seats: Math.max(1, Number(new FormData(form).get("seats"))), expires: Math.floor(base / 1000) + days * 86400 });
      }));
      $("[data-lifetime]", box).onclick = async () => {
        if (!await ask({ title: T("admin.makeLifetime"), text: T("admin.makeLifetimeText", { e: email }), ok: T("admin.makeLifetime") })) return;
        const f = new FormData(form);
        save({ kind: "paid", seats: 0, expires: 0, lifetime_seats: Math.max(1, Number(f.get("lifetime_seats")) + Number(f.get("seats"))) });
      };
      $("[data-record]", box).onclick = async () => {
        const r = await ask({ title: T("admin.record"), text: T("admin.recordConfirm", { e: email }), ok: T("admin.recordButton"),
          fields: [{ name: "plan", label: T("admin.planType"), options: [["year", T("price.yearly")], ["lifetime", T("price.lifetime")]] },
                   { name: "mode", label: T("admin.mode"), options: [["add", T("admin.modeAddText")], ["upgrade", T("admin.modeUpgradeText")]] },
                   { name: "seats", label: T("order.plan"), options: [1, 2, 3].map((n) => [String(n), `${T("lic.seatsPlan", { n })} · ${money(PRICES.year[n])} / ${money(PRICES.lifetime[n])}`]) },
                   { name: "method", label: T("order.method"), options: [["bank", T("pay.bank")], ["alipay", T("pay.alipay")], ["wechat", T("pay.wechat")], ["other", T("pay.other")]] },
                   { name: "note", label: T("admin.note"), placeholder: T("admin.notePlaceholder") }] });
        if (!r) return;
        try { const res = await A("POST", `/accounts/${encodeURIComponent(email)}/orders`, { ...r, seats: Number(r.seats) }); ok(T("admin.recordDone", { id: res.order_id })); await refreshAll(); } catch (err) { fail(err); }
      };
      $$("[data-device]", box).forEach((b) => (b.onclick = async () => {
        if (!await ask({ title: T("admin.removeDevice"), text: b.dataset.name, ok: T("account.revoke"), danger: true })) return;
        try { await A("DELETE", `/accounts/${encodeURIComponent(email)}/devices/${encodeURIComponent(b.dataset.device)}`); ok(T("admin.deviceRemoved")); await refreshAll(); } catch (err) { fail(err); }
      }));
      $("[data-end-sessions]", box).onclick = async () => {
        if (!await ask({ title: T("admin.endSessions"), text: T("admin.endSessionsConfirm", { e: email }), ok: T("admin.endSessions"), danger: true })) return;
        try { await A("DELETE", `/accounts/${encodeURIComponent(email)}/sessions`); ok(T("admin.endSessionsDone")); } catch (err) { fail(err); }
      };
      $("[data-toggle-disabled]", box).onclick = async () => {
        if (!a.disabled && !await ask({ title: T("admin.disable"), text: T("admin.disableConfirm", { e: email }), ok: T("admin.disable"), danger: true })) return;
        try {
          await A("POST", `/accounts/${encodeURIComponent(email)}/disabled`, { disabled: !a.disabled });
          ok(T(a.disabled ? "admin.enabledDone" : "admin.disabledDone", { e: email })); await refreshAll();
        } catch (err) { fail(err.code === "bad_request" ? new Error(T("admin.selfDisable")) : err); }
      };
    }

    // ----- audit -----
    const auditSearch = $("[data-audit-search]", root);
    let auditRows = [];
    auditSearch.oninput = debounce(() => loadAudit());
    $("[data-more-audit]", root).onclick = () => loadAudit(true);
    const auditList = pagedList(() => `q=${encodeURIComponent(auditSearch.value.trim())}`, (q, offset) => A("GET", `/audit?${q}&offset=${offset}`), "entries");
    async function loadAudit(append = false) {
      const table = $("[data-audit]", root);
      try {
        const page = await auditList.load(append);
        if (!page) return;
        auditRows = page.entries;
        $("[data-more-audit]", root).hidden = !page.more;
        table.innerHTML = head("admin.time", "admin.admin", "admin.action", "admin.target", "admin.detail") + (auditRows.length ? auditRows.map((e) =>
          `<tr><td class="nowrap">${esc(time(e.at))}</td><td>${esc(e.admin)}</td><td><span class="badge">${esc(T("audit." + e.action) === "audit." + e.action ? e.action : T("audit." + e.action))}</span></td><td><button class="link-btn" data-open="${esc(e.target)}">${esc(e.target)}</button></td><td class="muted">${esc(auditDetail(e))}</td></tr>`).join("") : empty(5));
        wireCommon(table);
      } catch (err) { fail(err); }
    }

    document.addEventListener("keydown", (e) => {
      if (e.key !== "/" || e.shiftKey || e.metaKey || e.ctrlKey || /input|textarea|select/i.test(document.activeElement?.tagName || "") || modal.open) return;
      const pane = $$("[data-pane]", root).find((p) => !p.hidden);
      const field = pane && $("input[type=search]", pane);
      if (field) { e.preventDefault(); field.focus(); field.select(); }
    });
    shell();
    extras();
    addEventListener("popstate", () => { const tab = location.hash.slice(1); if (loaders[tab] && tab !== currentTab) go(tab); });
    go(loaders[location.hash.slice(1)] ? location.hash.slice(1) : "overview");
    // Keep the numbers fresh while the console is open.
    setInterval(() => { if (!document.hidden) refreshStats().catch(() => {}); }, 60000);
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

  /** Release notes from the update feed (downloads/appcast.xml), newest first. */
  async function showChangelog() {
    const box = $("[data-changelog]");
    if (!box) return;
    try {
      const res = await fetch("downloads/appcast.xml", { cache: "no-cache" });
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
    ({ signup: signupPage, signin: signinPage, recover: recoverPage, account: accountPage, admin: adminPage })[page]?.(root);
  });

  window.SluiceAPI = SluiceAPI;
  window.SluiceKey = { newKey, formatKey, isKey, normalizeKey };
})();
