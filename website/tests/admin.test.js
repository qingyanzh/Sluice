const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const deferred = () => { let resolve; const promise = new Promise(yes => { resolve = yes; }); return { promise, resolve }; };

function admin() {
  const elements = new Map(), reportButtons = [];
  const node = () => ({
    innerHTML: '', isConnected: true, disabled: false, dataset: {},
    classList: { add() {}, remove() {} }, setAttribute() {},
    querySelector(selector) {
      if (selector === '[data-triage]' || selector === '[data-delete]' || selector === '.sheet') return node();
      return null;
    },
    querySelectorAll() { return []; },
  });
  for (const key of ['#page', '#detail']) elements.set(key, node());
  const site = {
    T: key => key, esc: value => String(value ?? ''), ago: value => value,
    macModel: value => value, lang: () => 'zh', api: { admin() {} },
  };
  const context = vm.createContext({
    window: { SluiceSite: site }, location: { hash: '' },
    document: {
      querySelector: selector => elements.get(selector) || null,
      querySelectorAll: selector => selector === '[data-report]' ? reportButtons : [],
    },
    IntersectionObserver: class { observe() {} disconnect() {} },
    URLSearchParams, setTimeout, clearTimeout, console,
  });
  const source = fs.readFileSync(require.resolve('../assets/admin.js'), 'utf8');
  vm.runInContext(source.replace('  // ---------- start ----------', `
    window.test = { wireMore, paintReports, route, ui, invalidate: () => generation++ };
    // ---------- start ----------`), context);
  return { ...context.window.test, elements, reportButtons, site, context, node };
}

test('pagination started on an old page cannot paint into another view of that page', async () => {
  const a = admin(), button = a.node(), pending = deferred();
  a.elements.set('[data-more]', button);
  let painted = false, started = false;
  a.wireMore(async current => { started = true; await pending.promise; if (current()) painted = true; });
  const loading = button.onclick();
  assert.equal(started, true);
  // The customer devices view and account view share a page name; generation must win.
  a.invalidate();
  pending.resolve();
  await loading;
  assert.equal(painted, false);
  assert.equal(button.disabled, false);
});

test('a detached load-more control cannot start another request', async () => {
  const a = admin(), button = a.node();
  a.elements.set('[data-more]', button);
  let calls = 0;
  a.wireMore(async () => { calls++; });
  button.isConnected = false;
  await button.onclick();
  assert.equal(calls, 0);
});

test('the first feedback response cannot overwrite the report selected while it loads', async () => {
  const a = admin(), pending = deferred();
  a.ui.page = 'feedback';
  a.site.api.admin = async (_, path) => path === '/reports/first' ? pending.promise : {
    id: 'second', summary: 'SECOND REPORT', kind: 'core', status: 'open', created: '2026-11-29',
  };
  const second = a.node(); second.dataset.report = 'second';
  a.reportButtons.push(second);
  const initial = a.paintReports({ reports: [
    { id: 'first', summary: 'FIRST REPORT', kind: 'core', created: '2026-11-29' },
    { id: 'second', summary: 'SECOND REPORT', kind: 'core', created: '2026-11-29' },
  ], more: false }, null, () => true);
  second.onclick();
  await new Promise(resolve => setImmediate(resolve));
  const detail = a.elements.get('#detail');
  assert.match(detail.innerHTML, /SECOND REPORT/);
  pending.resolve({ id: 'first', summary: 'FIRST REPORT', kind: 'core', status: 'open', created: '2026-11-29' });
  await initial;
  assert.match(detail.innerHTML, /SECOND REPORT/);
  assert.doesNotMatch(detail.innerHTML, /FIRST REPORT/);
});

test('malformed bookmark escaping falls back to the page instead of crashing startup', () => {
  const a = admin();
  a.context.location.hash = '#customers/%E0%A4%A';
  const route = a.route();
  assert.equal(route.page, 'customers');
  assert.equal(route.sub, '');
});

test('admin literal copy has Chinese and English translations after extracting the console', () => {
  const context = vm.createContext({ window: {} });
  vm.runInContext(fs.readFileSync(require.resolve('../assets/i18n.js'), 'utf8'), context);
  const source = fs.readFileSync(require.resolve('../assets/admin.js'), 'utf8');
  const keys = new Set([...source.matchAll(/\bT\("([^\"]+)"\s*[,)]/g)].map(match => match[1]));
  assert.ok(keys.size > 100);
  for (const key of keys) {
    assert.ok(context.window.SLUICE_ZH[key], `missing Chinese: ${key}`);
    assert.ok(context.window.SLUICE_EN[key], `missing English: ${key}`);
  }
});
