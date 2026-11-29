// No browser, dependencies, network or real timers. Execute the shipping functions in a VM.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

function site() {
  const timeouts = new Map(), intervals = new Map();
  let sequence = 0;
  const storage = () => ({ getItem: () => null, setItem() {}, removeItem() {} });
  const context = vm.createContext({
    window: {}, localStorage: storage(), sessionStorage: storage(), navigator: { language: 'zh' },
    location: { protocol: 'http:', search: '' }, URLSearchParams, console,
    document: { querySelector: () => ({ content: '/api' }), addEventListener() {} },
    setTimeout: (fn) => { timeouts.set(++sequence, fn); return sequence; },
    clearTimeout: (id) => timeouts.delete(id),
    setInterval: (fn) => { intervals.set(++sequence, fn); return sequence; },
    clearInterval: (id) => intervals.delete(id),
  });
  const source = fs.readFileSync(require.resolve('../assets/site.js'), 'utf8');
  vm.runInContext(source.replace('window.SluiceAPI = SluiceAPI;',
    'window.test = { pagedList, csvCell, humanCheck, resendTimer, signupPage, recoverPage }; window.SluiceAPI = SluiceAPI;'), context);
  return { context, ...context.window.test, api: context.window.SluiceAPI, timeouts, intervals };
}
const deferred = () => { let resolve, reject; const promise = new Promise((yes, no) => { resolve = yes; reject = no; }); return { promise, resolve, reject }; };

for (const key of ['devices', 'reports', 'orders', 'accounts', 'entries']) {
  test(`${key}: obsolete filters and refresh/page races cannot change rows or pagination`, async () => {
    const { pagedList } = site();
    let query = 'OLD';
    const requests = [];
    const list = pagedList(() => query, (q, offset) => { const d = deferred(); requests.push({ q, offset, ...d }); return d.promise; }, key);
    const old = list.load();
    query = 'NEW';
    const fresh = list.load();
    requests[1].resolve({ [key]: ['NEW'], more: true, totals: { count: 2 } });
    const current = await fresh;
    assert.deepEqual(Array.from(current[key]), ['NEW']);
    requests[0].resolve({ [key]: ['OLD'], more: false, totals: { count: 999 } });
    assert.equal(await old, null);
    const next = list.load(true);
    assert.equal(requests[2].offset, 1);
    assert.equal(await list.load(true), null, 'duplicate pagination is ignored');
    assert.equal(requests.length, 3);
    const refresh = list.load();
    assert.equal(await list.load(true), null, 'pagination cannot race the initial refresh');
    requests[3].resolve({ [key]: ['REFRESH'], more: false, totals: { count: 1 } });
    assert.deepEqual(Array.from((await refresh)[key]), ['REFRESH']);
    requests[2].resolve({ [key]: ['OBSOLETE PAGE'], more: true });
    assert.equal(await next, null);
    assert.equal(await list.load(true), null, 'refresh more=false wins');
    assert.equal(requests.length, 4);
    const stale = list.load();
    query = 'TYPED BEFORE DEBOUNCE';
    requests[4].reject(new Error('obsolete failure'));
    assert.equal(await stale, null, 'stale failures stay hidden too');
  });
}

test('CSV account-controlled formula prefixes are text, with quotes still escaped', () => {
  const { csvCell } = site();
  for (const prefix of ['=', '+', '-', '@']) assert.equal(csvCell(`${prefix}billing@example.com`), `"'${prefix}billing@example.com"`);
  assert.equal(csvCell('a"b@example.com'), '"a""b@example.com"');
  assert.equal(csvCell('ordinary@example.com'), '"ordinary@example.com"');
  assert.equal(csvCell(null), '""');
});

test('Turnstile resend resets, waits for a fresh single-use response, and stays visible', async () => {
  const runtime = site();
  const { context, humanCheck, api } = runtime;
  const box = {};
  const submit = { before: (node) => { assert.equal(node, box); box.where = 'email'; } };
  const resend = { before: (node) => { assert.equal(node, box); box.where = 'code'; } };
  context.document.createElement = (tag) => tag === 'div' ? box : {};
  context.document.head = { appendChild: (script) => script.onload() };
  api.config = async () => ({ turnstile_site_key: 'site-key' });
  let callbacks, current = 'used-token', reset = 0;
  context.window.turnstile = {
    render: (_, options) => { callbacks = options; return 'widget'; },
    getResponse: () => current,
    reset: () => { reset++; current = ''; },
  };
  const captcha = await humanCheck({ querySelector: () => submit });
  const used = new Set();
  const send = async (token) => { assert.ok(token); assert.ok(!used.has(token)); used.add(token); };
  await send(captcha.token());
  const fresh = captcha.fresh(resend);
  assert.equal(reset, 1);
  assert.equal(box.where, 'code');
  callbacks.callback('fresh-token');
  await send(await fresh);
  assert.deepEqual([...used], ['used-token', 'fresh-token']);
  const failed = captcha.fresh(resend);
  callbacks['error-callback']();
  await assert.rejects(failed, (err) => err.code === 'human_check');
  captcha.reset();
  assert.equal(box.where, 'email');
});

test('resend counts down only on success, exposes failure, and deduplicates clicks', async () => {
  const { resendTimer, intervals } = site();
  let click, attempts = 0, visibleError = '';
  const button = { addEventListener: (_, fn) => { click = fn; } };
  let outcome = deferred();
  const resend = resendTimer(button, 60, async () => {
    attempts++;
    try { await outcome.promise; return true; }
    catch (error) { visibleError = error.message; return false; }
  });
  resend.start();
  for (let i = 0; i < 60; i++) for (const tick of [...intervals.values()]) tick();
  const failed = click();
  await click();
  assert.equal(attempts, 1);
  outcome.reject(new Error('Delivery failed'));
  await failed;
  assert.equal(visibleError, 'Delivery failed');
  assert.equal(button.disabled, false);
  assert.equal(intervals.size, 0);
  outcome = deferred();
  const success = click(); outcome.resolve(); await success;
  assert.equal(button.disabled, true);
  assert.equal(intervals.size, 1);
});

class Element {
  constructor() { this.handlers = {}; this.nodes = new Map(); this.children = []; this.value = ''; this.dataset = {}; this.checked = true; this.classList = { toggle() {} }; this._html = ''; }
  set innerHTML(value) { this._html = value; this.children = []; }
  get innerHTML() { return this._html; }
  querySelector(selector) { if (!this.nodes.has(selector)) this.nodes.set(selector, new Element()); return this.nodes.get(selector); }
  querySelectorAll() { return []; }
  addEventListener(name, fn) { this.handlers[name] = fn; }
  setAttribute() {}
  appendChild(node) { this.children.push(node); }
  before() {}
  remove() {}
  focus() {}
}

for (const mode of ['signup', 'recover']) {
  test(`${mode} page resends with a fresh token and shows delivery failures without a countdown`, async () => {
    const runtime = site();
    const { context, api, intervals } = runtime;
    const root = new Element();
    const form = root.querySelector('[data-form=email]');
    root.querySelector('[data-field=email]').querySelector('input').value = 'person@example.com';
    let callbacks, current = 'initial-token', resets = 0;
    context.document.createElement = () => new Element();
    context.document.head = { appendChild: (script) => script.onload() };
    context.window.turnstile = {
      render: (_, options) => { callbacks = options; return 'widget'; },
      getResponse: () => current,
      reset: () => { resets++; current = ''; },
    };
    api.config = async () => ({ turnstile_site_key: 'key' });
    const tokens = [];
    const used = new Set();
    let fail = false;
    api[mode + 'Start'] = async (email, token) => {
      assert.equal(email, 'person@example.com');
      assert.ok(token && !used.has(token), 'a consumed token must never be reused');
      used.add(token); tokens.push(token);
      if (fail) throw new Error('Email delivery failed');
      return { sent: true };
    };
    runtime[mode + 'Page'](root);
    await form.handlers.submit({ preventDefault() {}, submitter: form.querySelector('button[type=submit]'), target: form });
    assert.deepEqual(tokens, ['initial-token']);
    for (let i = 0; i < 60; i++) for (const tick of [...intervals.values()]) tick();
    fail = true;
    const resend = root.querySelector('[data-resend]');
    const pending = resend.handlers.click();
    await Promise.resolve();
    assert.equal(resets, 1);
    callbacks.callback('new-token');
    await pending;
    assert.deepEqual(tokens, ['initial-token', 'new-token']);
    assert.equal(root.querySelector('[data-alert]').children[0].querySelector('strong').textContent, 'Email delivery failed');
    assert.equal(resend.disabled, false);
    assert.equal(intervals.size, 0);
    fail = false;
    const retry = resend.handlers.click();
    await Promise.resolve();
    callbacks.callback('retry-token');
    await retry;
    assert.deepEqual(tokens, ['initial-token', 'new-token', 'retry-token']);
    assert.equal(resend.disabled, true);
    assert.equal(intervals.size, 1);
  });
}

test('downloads offer only native packages and release notes use a native feed', () => {
  const html = fs.readFileSync('website/download.html', 'utf8');
  assert.deepEqual([...html.matchAll(/data-arch="([^"]+)"/g)].map(m => m[1]), ['arm', 'intel']);
  assert.equal(/universal\.dmg|dl\.universal|选择通用版本/.test(html), false);
  assert.match(html, /关于本机/);
  const js = fs.readFileSync('website/assets/site.js', 'utf8');
  assert.match(js, /fetch\("downloads\/appcast-arm64\.xml"/);
  assert.equal(js.includes('fetch("downloads/appcast.xml"'), false);
});
