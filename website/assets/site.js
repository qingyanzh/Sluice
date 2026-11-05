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
    let s = (lang === "en" ? EN[key] : null) ?? ZH[key] ?? (window.SLUICE_ZH || {})[key] ?? key;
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
        const own = { email_taken: "err.emailTaken", code_invalid: "err.code", code_expired: "err.code", credentials_invalid: "err.credentials", unauthorized: "err.session", email_invalid: "err.email", confirm_mismatch: "err.confirm" }[data.error];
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
        return { email: a.email, created: a.created, key: { tail: a.keyTail, issued: a.keyIssued }, devices: a.devices, plan: "beta" };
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
      default:
        if (method === "DELETE" && path.startsWith("/v1/account/devices/")) {
          const a = accounts[session.get("sluice.demo.email")];
          if (a) { a.devices = a.devices.filter((d) => d.id !== path.split("/").pop()); demo.save(accounts); }
          return {};
        }
        throw new ApiError("not_found", T("err.server"));
    }
  }

  const SluiceAPI = {
    signupStart: (email) => call("POST", "/v1/auth/signup/start", { email }),
    signupVerify: (email, code) => call("POST", "/v1/auth/signup/verify", { email, code }),
    recoverStart: (email) => call("POST", "/v1/auth/recover/start", { email }),
    recoverVerify: (email, code) => call("POST", "/v1/auth/recover/verify", { email, code }),
    signIn: (email, key) => call("POST", "/v1/auth/session", { email, key: formatKey(key) }),
    signOut: () => call("DELETE", "/v1/auth/session", null, session.get("sluice.token")),
    account: () => call("GET", "/v1/account", null, session.get("sluice.token")),
    rotateKey: () => call("POST", "/v1/account/key/rotate", null, session.get("sluice.token")),
    deleteAccount: (confirmEmail) => call("DELETE", "/v1/account", { confirm_email: confirmEmail }, session.get("sluice.token")),
    revokeDevice: (id) => call("DELETE", `/v1/account/devices/${encodeURIComponent(id)}`, null, session.get("sluice.token")),
  };

  // ---------- UI helpers ----------
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));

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
        box.value = box.value.replace(/\D/g, "").slice(-1);
        if (box.value && boxes[i + 1]) boxes[i + 1].focus();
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
    let left = 0, timer;
    const tick = () => {
      button.disabled = left > 0;
      button.textContent = left > 0 ? T("code.resendIn", { s: left }) : T("code.resend");
      if (left-- <= 0) clearInterval(timer);
    };
    button.addEventListener("click", async () => { if (left > 0) return; await onResend(); start(); });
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
    const resend = resendTimer($("[data-resend]", root), 60, () => SluiceAPI.signupStart(email).catch(() => {}));

    $("[data-form=email]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      email = emailInput.value.trim();
      if (!isEmail(email)) return setInvalid(emailField, T("err.email"));
      if (!$("[data-terms]", root).checked) return showAlert(alertBox, "warn", T("err.terms"));
      setInvalid(emailField, null);
      await busy(e.submitter || $("button[type=submit]", e.target), async () => {
        try {
          await SluiceAPI.signupStart(email);
          showAlert(alertBox, "");
          $$("[data-email-echo]", root).forEach((el) => (el.textContent = email));
          goTo(root, "code"); resend.start();
        } catch (err) { showAlert(alertBox, "fail", err.message, err.code === "email_taken" ? T("err.emailTakenHint") : ""); }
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
    const resend = resendTimer($("[data-resend]", root), 60, () => SluiceAPI.recoverStart(email).catch(() => {}));
    $("[data-form=email]", root).addEventListener("submit", async (e) => {
      e.preventDefault();
      email = emailInput.value.trim();
      if (!isEmail(email)) return setInvalid(emailField, T("err.email"));
      setInvalid(emailField, null);
      await busy($("button[type=submit]", e.target), async () => {
        try {
          await SluiceAPI.recoverStart(email);
          $$("[data-email-echo]", root).forEach((el) => (el.textContent = email));
          showAlert(alertBox, "info", T("recover.sentTitle"), T("recover.sentText"));
          goTo(root, "code"); resend.start();
        } catch (err) { showAlert(alertBox, "fail", err.message); }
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
    const date = (iso) => new Date(iso).toLocaleDateString(lang === "en" ? "en-US" : "zh-CN", { year: "numeric", month: "long", day: "numeric" });
    $("[data-account-email]", root).textContent = account.email;
    $("[data-account-created]", root).textContent = date(account.created);
    $("[data-account-plan]", root).textContent = T("account.plan." + account.plan);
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
        li.querySelector("small").textContent = T("account.lastSeen", { d: date(d.last) });
        if (d.kind !== "browser") {
          const btn = document.createElement("button");
          btn.className = "btn btn-secondary"; btn.textContent = T("account.revoke");
          btn.onclick = async () => { await SluiceAPI.revokeDevice(d.id); renderDevices(devices.filter((x) => x.id !== d.id)); };
          li.appendChild(btn);
        }
        list.appendChild(li);
      }
    };
    renderDevices(account.devices);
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
      if (!confirm(T("account.deleteFinal"))) return;
      await busy($("button[type=submit]", e.target), async () => {
        try {
          await SluiceAPI.deleteAccount(value);
          session.del("sluice.token");
          location.href = "index.html?deleted=1";
        } catch (err) { showAlert(alertBox, "fail", err.message); }
      });
    });
    $("[data-signout]").addEventListener("click", async () => {
      await SluiceAPI.signOut().catch(() => {});
      session.del("sluice.token");
      location.href = "index.html";
    });
  }

  // ---------- boot ----------
  document.addEventListener("DOMContentLoaded", async () => {
    document.querySelectorAll("[data-theme-toggle]").forEach((b) => b.addEventListener("click", () => {
      const next = THEMES[(THEMES.indexOf(store.get("sluice.theme") || "system") + 1) % THEMES.length];
      store.set("sluice.theme", next); applyTheme(next);
    }));
    document.querySelectorAll("[data-lang-toggle]").forEach((b) => b.addEventListener("click", () => {
      lang = lang === "en" ? "zh" : "en"; store.set("sluice.lang", lang); applyLanguage();
    }));
    const signedIn = !!session.get("sluice.token");
    document.querySelectorAll("[data-auth-link]").forEach((a) => {
      if (signedIn) { a.href = "account.html"; a.dataset.i18n = "nav.account"; }
    });
    applyLanguage();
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
    const page = document.body.dataset.page;
    const root = document.querySelector("main");
    ({ signup: signupPage, signin: signinPage, recover: recoverPage, account: accountPage })[page]?.(root);
  });

  window.SluiceAPI = SluiceAPI;
  window.SluiceKey = { newKey, formatKey, isKey, normalizeKey };
})();
