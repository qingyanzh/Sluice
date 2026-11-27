/* Sluice homepage demos (index.html only).
 *
 * Each demo runs only while it is on screen, and shows one still, complete frame when the
 * visitor prefers reduced motion. Static text is translated through data-i18n like the rest
 * of the site; the few strings a demo generates come from `L(zh, en)`, read again on every
 * frame so a language switch takes effect on the next one. */
// site.js applies the visitor's language on DOMContentLoaded; start after it so the first
// frames are already in the right language.
addEventListener("DOMContentLoaded", () => {
  "use strict";
  const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const L = (zh, en) => (document.documentElement.lang === "en" ? en : zh);
  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
  const esc = (v) => String(v).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const STOP = Symbol("stop");

  /** Calls `show` when `el` scrolls into view and `hide` when it leaves. */
  function watch(el, show, hide, threshold = 0.2) {
    if (!("IntersectionObserver" in window)) { show(); return; }
    new IntersectionObserver((entries) => entries.forEach((e) => (e.isIntersecting ? show() : hide && hide())), { threshold }).observe(el);
  }

  /** Runs `play(wait)` in a loop while `el` is on screen. `wait(ms)` throws STOP once the
   *  demo leaves the screen, so a paused demo never keeps timers running. With reduced
   *  motion, `still()` draws one finished frame instead. */
  function scene(el, play, still) {
    if (!el) return;
    if (reduce) { still(); return; }
    let generation = 0;
    watch(el, () => {
      const mine = ++generation;
      const wait = async (ms) => { await sleep(ms); if (mine !== generation) throw STOP; };
      (async () => {
        try { for (;;) await play(wait); }
        catch (error) { if (error !== STOP) console.error(error); }
      })();
    }, () => { generation++; });
  }

  /* ---------- Hero: a live window ---------- */
  const live = $("[data-live]");
  if (live) {
    const spark = $("[data-live-spark]", live);
    const rate = $("[data-live-rate]", live);
    const feed = $("[data-live-feed]", live);
    const node = $("[data-live-node]", live);
    const levels = [1.2, 1.6, 1.4, 2.2, 1.9, 2.8, 2.4, 3.1, 2.6, 2.1, 2.9, 3.4, 2.7, 2.2, 2.6, 3.0, 2.5, 2.4];
    spark.innerHTML = levels.map(() => "<i></i>").join("");
    const bars = $$("i", spark);
    const draw = () => bars.forEach((bar, i) => { bar.style.height = `${Math.round((levels[i] / 4.2) * 100)}%`; bar.classList.toggle("now", i === bars.length - 1); });
    const requests = [
      ["api.github.com", "FINAL", "Tokyo 02", "proxy"],
      ["www.apple.com", "DOMAIN-SUFFIX", "DIRECT", "direct"],
      ["chatgpt.com", "GEOSITE", "US 01", "proxy"],
      ["ads.doubleclick.net", "RULE-SET", "REJECT", "reject"],
      ["i.ytimg.com", "FINAL", "Tokyo 02", "proxy"],
      ["www.baidu.com", "GEOIP", "DIRECT", "direct"],
      ["149.154.167.51", "PROCESS-NAME", "HK 01", "proxy"],
      ["cdn.jsdelivr.net", "DOMAIN-SUFFIX", "DIRECT", "direct"],
    ];
    let next = 0;
    const row = ([host, rule, out, kind]) => {
      const el = document.createElement("div");
      el.className = "feed-row";
      el.innerHTML = `<i class="dot ${kind}"></i><span class="h">${esc(host)}</span><code>${esc(rule)}</code><b>${esc(subscriptionLabel(out))}</b>`;
      return el;
    };
    const subscriptionLabel = (name) => (name === "DIRECT" ? L("直连", "Direct") : name === "REJECT" ? L("拒绝", "Reject") : name);
    const push = () => {
      const el = row(requests[next++ % requests.length]);
      feed.prepend(el);
      requestAnimationFrame(() => el.classList.add("in"));
      while (feed.children.length > 4) feed.lastElementChild.remove();
    };
    const fill = () => { feed.innerHTML = ""; for (let i = 0; i < 4; i++) push(); $$(".feed-row", feed).forEach((r) => r.classList.add("in")); };
    draw(); fill();
    let tick = 0;
    scene(live, async (wait) => {
      await wait(1000);
      const last = levels[levels.length - 1];
      levels.push(Math.min(4, Math.max(0.6, last + (Math.random() - 0.48) * 0.9)));
      levels.shift();
      draw();
      rate.textContent = levels[levels.length - 1].toFixed(1);
      if (++tick % 2 === 0) push();
      if (tick % 9 === 0) {
        node.classList.add("swap");
        await wait(220);
        node.textContent = node.textContent === "Tokyo 02" ? "Tokyo 03" : "Tokyo 02";
        node.classList.remove("swap");
      }
    }, () => {});
  }

  /* ---------- Facts: count up once ---------- */
  $$("[data-count]").forEach((el) => {
    if (reduce) return;
    const target = Number(el.dataset.count);
    let done = false;
    watch(el, () => {
      if (done) return; done = true;
      const start = performance.now();
      const step = (now) => {
        const t = Math.min(1, (now - start) / 900);
        el.textContent = Math.round(target * (1 - Math.pow(1 - t, 3)));
        if (t < 1) requestAnimationFrame(step);
      };
      requestAnimationFrame(step);
    });
  });

  /* ---------- Journey: the step in the middle of the screen drives the stage ---------- */
  const journey = $("[data-journey]");
  if (journey) {
    const set = (n) => {
      journey.dataset.step = n;
      $$("[data-go]", journey).forEach((b) => b.setAttribute("aria-selected", String(b.dataset.go === String(n))));
    };
    set(1);
    // Narrow screens have no room for a sticky stage: each step carries its own panel.
    $$(".journey-steps [data-step]", journey).forEach((li) => {
      const panel = $(`[data-panel="${li.dataset.step}"]`, journey);
      if (!panel) return;
      const copy = panel.cloneNode(true);
      copy.className = "jp-inline"; copy.removeAttribute("data-panel"); copy.setAttribute("aria-hidden", "true");
      li.querySelector("h3").after(copy);
    });
    $$("[data-go]", journey).forEach((b) => (b.onclick = () => {
      const target = $(`.journey-steps [data-step="${b.dataset.go}"]`, journey);
      set(b.dataset.go);
      target?.scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "center" });
    }));
    // The step whose heading is nearest the middle of the screen is the current one: tall
    // steps overlap the middle band, so asking which one crosses it lagged a step behind.
    const steps = $$(".journey-steps [data-step]", journey);
    let pending = false;
    const pick = () => {
      pending = false;
      const middle = innerHeight / 2;
      let best = null, distance = Infinity;
      steps.forEach((li) => {
        const box = (li.querySelector("h3") || li).getBoundingClientRect();
        const d = Math.abs(box.top + box.height / 2 - middle);
        if (d < distance) { distance = d; best = li; }
      });
      if (best && journey.dataset.step !== best.dataset.step) set(best.dataset.step);
    };
    addEventListener("scroll", () => { if (!pending) { pending = true; requestAnimationFrame(pick); } }, { passive: true });
    addEventListener("resize", pick);
    pick();
  }

  /* ---------- Rule engine ---------- */
  const engine = $("[data-engine]");
  if (engine) {
    const rules = $$("[data-rule]", engine);
    const policyOf = ["DIRECT", "Proxy", "REJECT", "AI", "DIRECT", "Proxy"];
    const card = $("[data-engine-req]", engine);
    const log = $("[data-engine-log]", engine);
    const counts = { DIRECT: 0, Proxy: 0, AI: 0, REJECT: 0 };
    const out = (name) => $(`[data-out="${name}"]`, engine);
    const flows = [
      ["www.apple.com:443", "Safari", 0],
      ["api.openai.com:443", "ChatGPT", 3],
      ["ads.tracker.net:443", "Chrome", 2],
      ["149.154.167.51:443", "Telegram", 1],
      ["www.baidu.com:443", "Safari", 4],
      ["github.com:443", "Xcode", 5],
    ];
    const clear = () => { rules.forEach((r) => r.classList.remove("scan", "miss", "hit")); $$("[data-out]", engine).forEach((o) => o.classList.remove("flash")); };
    const note = (host, policy, rule) => {
      const line = document.createElement("div");
      line.innerHTML = `<span>${esc(host)}</span><b>→ ${esc(policy === "DIRECT" ? L("直连", "Direct") : policy === "REJECT" ? L("拒绝", "Reject") : policy)}</b><small>${esc(rule)}</small>`;
      log.prepend(line);
      while (log.children.length > 3) log.lastElementChild.remove();
    };
    let index = 0;
    scene(engine, async (wait) => {
      const [host, app, hit] = flows[index++ % flows.length];
      clear();
      card.classList.remove("in");
      await wait(160);
      card.innerHTML = `<b>${esc(host)}</b><small>${esc(app)} · TCP</small>`;
      card.classList.add("in");
      await wait(520);
      for (let i = 0; i < hit; i++) {
        rules[i].classList.add("scan");
        await wait(230);
        rules[i].classList.replace("scan", "miss");
      }
      rules[hit].classList.add("hit");
      await wait(380);
      const policy = policyOf[hit];
      counts[policy]++;
      const box = out(policy);
      box.classList.add("flash");
      $("[data-n]", box).textContent = counts[policy];
      note(host, policy, rules[hit].querySelector("code").textContent);
      await wait(1500);
    }, () => {
      rules[3].classList.add("hit");
      note("api.openai.com:443", "AI", "GEOSITE");
    });
  }

  /* ---------- Request inspector tour ---------- */
  const insp = $("[data-insp]");
  if (insp) {
    const win = $(".insp-win", insp);
    const list = $("[data-insp-list]", insp);
    const detail = $("[data-insp-detail]", insp);
    const menu = $("[data-insp-menu]", insp);
    const sub = $("[data-insp-sub]", insp);
    const toast = $("[data-insp-toast]", insp);
    const cursor = $("[data-insp-cursor]", insp);
    const rows = [
      { host: "api.github.com", port: 443, app: "Xcode", proto: "HTTPS", rule: "FINAL", out: "Tokyo 02", kind: "proxy", up: "2.1 KB", down: "48 KB", chain: "Proxy → Auto → Tokyo 02",
        method: "GET", status: 200, ms: 142, path: "/repos/sluice/releases/latest", body: '{\n  "tag_name" : "v0.2.1",\n  "draft" : false\n}' },
      { host: "api.example.com", port: 443, app: "Safari", proto: "HTTPS", rule: "FINAL", out: "HK 01", kind: "proxy", up: "1.4 KB", down: "6.2 KB", chain: "Proxy → HK 01",
        method: "POST", status: 201, ms: 96, path: "/v1/items", body: '{\n  "id" : 42,\n  "ok" : true\n}' },
      { host: "www.apple.com", port: 443, app: "Safari", proto: "TCP", rule: "DOMAIN-SUFFIX", out: "DIRECT", kind: "direct", up: "3.0 KB", down: "212 KB" },
      { host: "ads.tracker.net", port: 443, app: "Chrome", proto: "TCP", rule: "RULE-SET", out: "REJECT", kind: "reject", up: "0 B", down: "0 B" },
      { host: "chatgpt.com", port: 443, app: "ChatGPT", proto: "TCP", rule: "GEOSITE", out: "US 01", kind: "proxy", up: "18 KB", down: "1.2 MB" },
    ];
    const label = (out) => (out === "DIRECT" ? L("直连", "Direct") : out === "REJECT" ? L("拒绝", "Reject") : out);
    const renderList = (selected) => {
      list.innerHTML = rows.map((r, i) => `<div class="ir${i === selected ? " on" : ""}" data-i="${i}">
        <div class="ir1"><span class="h">${esc(r.host)}<em>:${r.port}</em></span><span class="tag-out ${r.kind}"><i></i>${esc(label(r.out))}</span></div>
        <div class="ir2"><code>${esc(r.proto)}</code><span class="rl">${esc(r.rule)}</span><span class="b">↑ ${esc(r.up)}</span><span class="b dn">↓ ${esc(r.down)}</span></div></div>`).join("");
    };
    const renderDetail = (i, curl) => {
      const r = rows[i];
      const http = r.method ? `<div class="sec"><h5><i class="hue magenta"></i>HTTP</h5><div class="well">
          <div class="http-top"><code class="m">${r.method}</code><span class="st ok">${r.status}</span><small>${r.ms} ms</small></div>
          <div class="url">https://${esc(r.host)}${esc(r.path)}</div>
          <div class="acts"><span class="btn-mini" data-curl>${L("复制为 cURL", "Copy as cURL")}</span><span class="btn-mini">${L("重放", "Replay")}</span></div>
          ${curl ? `<pre class="term">curl -X ${r.method} \\\n  'https://${esc(r.host)}${esc(r.path)}' \\\n  -H 'content-type: application/json' \\\n  --data-raw '{"name":"demo"}'</pre>` : ""}
          <div class="body-h">${L("响应正文", "Response body")} · ${r.body.length} B</div><pre class="json">${esc(r.body)}</pre></div></div>` : "";
      detail.innerHTML = `<div class="dh"><span class="app">${esc(r.app[0])}</span><div><b>${esc(r.host)}<em>:${r.port}</em></b><small>${esc(r.app)} · ${esc(r.proto)}</small></div></div>
        <div class="dbtns"><span>${L("复制", "Copy")} ▾</span><span>${L("新建规则", "New rule")} ▾</span><span>${L("筛选", "Filter")} ▾</span></div>
        <div class="sec"><h5><i class="hue sapphire"></i>${L("路由", "Routing")}</h5><div class="well kv">
          <span>${L("出站", "Outbound")}</span><b>${esc(label(r.out))}</b><span>${L("策略链", "Chain")}</span><b>${esc(r.chain || r.out)}</b><span>${L("规则", "Rule")}</span><code>${esc(r.rule)}</code></div></div>
        ${http}`;
    };
    const point = (el, dx = 0.5, dy = 0.5) => {
      const box = win.getBoundingClientRect(), r = el.getBoundingClientRect();
      return [r.left - box.left + r.width * dx, r.top - box.top + r.height * dy];
    };
    const move = (x, y) => { cursor.style.transform = `translate(${x}px, ${y}px)`; };
    const click = async (wait) => { cursor.classList.add("down"); await wait(140); cursor.classList.remove("down"); };
    const say = (box, text) => { box.textContent = text; box.hidden = false; requestAnimationFrame(() => box.classList.add("in")); };
    const unsay = (box) => { box.classList.remove("in"); box.hidden = true; };
    const reset = () => { renderList(0); renderDetail(0, false); menu.hidden = true; sub.hidden = true; unsay(toast); $$(".ctx-item", menu).forEach((m) => m.classList.remove("hover")); };

    reset();
    scene(insp, async (wait) => {
      reset();
      const box = win.getBoundingClientRect();
      move(box.width - 40, box.height - 30);
      await wait(900);
      const target = $('[data-i="1"]', list);
      move(...point(target, 0.35, 0.45));
      await wait(800);
      await click(wait);
      renderList(1);
      detail.classList.add("swap"); renderDetail(1, false); requestAnimationFrame(() => detail.classList.remove("swap"));
      await wait(1100);
      // Right-click: the menu opens at the pointer, kept inside the window.
      const [x, y] = point($('[data-i="1"]', list), 0.35, 0.45);
      await click(wait);
      menu.hidden = false;
      menu.style.left = `${Math.min(x + 4, win.clientWidth - menu.offsetWidth - 8)}px`;
      menu.style.top = `${Math.min(y + 4, win.clientHeight - menu.offsetHeight - 8)}px`;
      await wait(600);
      const ruleItem = $("[data-insp-rule]", menu);
      move(...point(ruleItem, 0.4, 0.5));
      await wait(600);
      ruleItem.classList.add("hover");
      sub.hidden = false;
      const fitsRight = menu.offsetLeft + menu.offsetWidth + sub.offsetWidth + 4 < win.clientWidth;
      sub.style.left = fitsRight ? `${menu.offsetWidth - 6}px` : `${-sub.offsetWidth + 6}px`;
      sub.style.top = `${ruleItem.offsetTop - 6}px`;
      await wait(500);
      const direct = $("[data-insp-direct]", sub);
      move(...point(direct, 0.3, 0.5));
      await wait(650);
      direct.classList.add("hover");
      await wait(250);
      await click(wait);
      menu.hidden = true; sub.hidden = true; ruleItem.classList.remove("hover"); direct.classList.remove("hover");
      say(toast, L("已新建规则：DOMAIN-SUFFIX,example.com,DIRECT", "New rule added: DOMAIN-SUFFIX,example.com,DIRECT"));
      await wait(1700);
      unsay(toast);
      const curl = $("[data-curl]", detail);
      if (curl) {
        move(...point(curl, 0.5, 0.55));
        await wait(800);
        await click(wait);
        renderDetail(1, true);
        $("[data-curl]", detail)?.classList.add("done");
        await wait(2600);
      }
    }, () => { renderList(1); renderDetail(1, true); cursor.style.display = "none"; });
  }

  /* ---------- Command palette ---------- */
  const pal = $("[data-pal]");
  if (pal) {
    const query = $("[data-pal-query]", pal);
    const ph = $("[data-pal-ph]", pal);
    const results = $("[data-pal-results]", pal);
    const toast = $("[data-pal-toast]", pal);
    const commands = () => [
      { t: L("开启系统代理", "Turn on system proxy"), s: L("自动启动代理服务", "Starts the proxy service"), sec: L("操作", "Actions"), icon: "⏻", k: "proxy daili 代理" },
      { t: L("测试全部节点", "Test all nodes"), s: L("测量每个节点的延迟", "Measure every node's latency"), sec: L("操作", "Actions"), icon: "◔", k: "test cesu 测速" },
      { t: L("重载配置", "Reload profile"), s: L("重新读取配置并应用", "Read and apply the profile again"), sec: L("操作", "Actions"), icon: "↻", k: "reload" },
      { t: L("日志", "Logs"), s: L("内核输出", "Core output"), sec: L("前往", "Go to"), icon: "≡", k: "logs rizhi" },
      { t: L("请求", "Requests"), s: L("每条连接的去向", "Where each connection went"), sec: L("前往", "Go to"), icon: "⇅", k: "requests" },
      { t: L("全局代理", "Global"), s: L("切换出站模式", "Switch outbound mode"), sec: L("出站模式", "Outbound mode"), icon: "◍", k: "global mode quanju" },
      { t: L("工作", "Work"), s: L("切换到这套配置", "Switch to this profile"), sec: L("切换配置", "Profiles"), icon: "❐", k: "work profile" },
      { t: L("JP 东京", "JP Tokyo"), s: L("Proxy · 当前 HK 01", "Proxy · now HK 01"), sec: L("切换节点", "Nodes"), icon: "⇄", k: "jp tokyo dongjing", node: true },
      { t: L("JP 大阪", "JP Osaka"), s: L("Proxy · 当前 HK 01", "Proxy · now HK 01"), sec: L("切换节点", "Nodes"), icon: "⇄", k: "jp osaka", node: true },
      { t: L("US 洛杉矶", "US Los Angeles"), s: L("Proxy · 当前 HK 01", "Proxy · now HK 01"), sec: L("切换节点", "Nodes"), icon: "⇄", k: "us la", node: true },
    ];
    const matches = (q) => {
      const words = q.toLowerCase().split(/\s+/).filter(Boolean);
      const all = commands();
      if (!words.length) return all.filter((c) => !c.node).slice(0, 5);
      return all.filter((c) => words.every((w) => `${c.t} ${c.s} ${c.k}`.toLowerCase().includes(w))).slice(0, 5);
    };
    const render = (q, highlighted = 0) => {
      const found = matches(q);
      let last = "";
      results.innerHTML = found.length ? found.map((c, i) => {
        const head = c.sec !== last ? `<div class="sec">${esc((last = c.sec))}</div>` : "";
        return `${head}<div class="pr${i === highlighted ? " on" : ""}"><span class="ic">${c.icon}</span><div><b>${esc(c.t)}</b><small>${esc(c.s)}</small></div>${i === highlighted ? "<kbd>↩</kbd>" : ""}</div>`;
      }).join("") : `<div class="none">${L("没有匹配的结果", "No matches")}</div>`;
      return found;
    };
    const type = async (wait, text) => {
      for (const ch of text) { query.textContent += ch; ph.hidden = true; render(query.textContent); await wait(170); }
    };
    const say = (text) => { toast.textContent = text; toast.hidden = false; requestAnimationFrame(() => toast.classList.add("in")); };
    const unsay = () => { toast.classList.remove("in"); toast.hidden = true; };
    const run = async (wait, text, done) => {
      query.textContent = ""; ph.hidden = false; render(""); unsay();
      pal.classList.add("open");
      await wait(900);
      await type(wait, text);
      await wait(500);
      render(query.textContent, 1); await wait(380);
      render(query.textContent, 0); await wait(420);
      pal.classList.remove("open");
      say(done);
      await wait(1700);
    };
    render("");
    scene(pal, async (wait) => {
      await run(wait, "jp", L("已切换到 JP 东京", "Switched to JP Tokyo"));
      await run(wait, L("日志", "logs"), L("已前往 日志", "Opened Logs"));
      await run(wait, L("全局", "global"), L("出站模式：全局代理", "Outbound mode: Global"));
    }, () => { query.textContent = "jp"; ph.hidden = true; render("jp"); pal.classList.add("open"); });
  }

  /* ---------- Network-aware switching ---------- */
  const net = $("[data-net]");
  if (net) {
    const places = () => [
      { name: L("家里", "Home"), ssid: "Home-5G", type: "Wi-Fi", exit: L("直接连接", "Direct"), dns: L("路由器 192.168.1.1", "Router 192.168.1.1"), vpn: L("未使用", "Not used"), tone: "ok" },
      { name: L("公司", "Office"), ssid: "Office-Corp", type: "Wi-Fi", exit: L("内网走公司 VPN，其余走 Proxy", "Intranet via VPN, the rest via Proxy"), dns: "10.0.0.53", vpn: L("内网域名与 10.0.0.0/8", "Intranet names and 10.0.0.0/8"), tone: "accent" },
      { name: L("咖啡店", "Café"), ssid: "Cafe-Free", type: "Wi-Fi", exit: L("全部走 Proxy", "Everything via Proxy"), dns: L("加密 DNS（DoH）", "Encrypted DNS (DoH)"), vpn: L("未使用", "Not used"), tone: "violet" },
      { name: L("网线", "Wired"), ssid: "Ethernet", type: L("有线", "Wired"), exit: L("直接连接", "Direct"), dns: "10.0.0.53", vpn: L("未使用", "Not used"), tone: "ok" },
    ];
    const chips = $(".net-chips", net);
    const show = (i) => {
      const list = places();
      chips.innerHTML = list.map((p, j) => `<span class="${j === i ? "on" : ""}">${esc(p.name)}</span>`).join("");
      const p = list[i];
      net.dataset.tone = p.tone;
      net.classList.add("swap");
      setTimeout(() => {
        $("[data-net-ssid]", net).textContent = p.ssid;
        $("[data-net-type]", net).textContent = p.type;
        $("[data-net-exit]", net).textContent = p.exit;
        $("[data-net-dns]", net).textContent = p.dns;
        $("[data-net-vpn]", net).textContent = p.vpn;
        net.classList.remove("swap");
      }, reduce ? 0 : 200);
    };
    let at = 0;
    show(0);
    scene(net, async (wait) => { await wait(2800); at = (at + 1) % 4; show(at); }, () => show(1));
  }

  /* ---------- Getting started: the line fills as you read ---------- */
  const timeline = $("[data-timeline]");
  if (timeline) {
    const items = $$("li", timeline);
    let pending = false;
    const update = () => {
      pending = false;
      const box = timeline.getBoundingClientRect();
      const mid = innerHeight * 0.6;
      const progress = Math.max(0, Math.min(1, (mid - box.top) / box.height));
      timeline.style.setProperty("--p", progress.toFixed(3));
      items.forEach((li) => li.classList.toggle("done", li.getBoundingClientRect().top + 24 < mid));
    };
    if (reduce) { timeline.style.setProperty("--p", "1"); items.forEach((li) => li.classList.add("done")); }
    else {
      addEventListener("scroll", () => { if (!pending) { pending = true; requestAnimationFrame(update); } }, { passive: true });
      addEventListener("resize", update);
      update();
    }
  }
});
