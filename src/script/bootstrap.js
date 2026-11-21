// Each run receives a fresh realm. The host bridge is deliberately small and private.
(() => {
  const done = globalThis.__done, log = globalThis.__log, store = globalThis.__store, http = globalThis.__http;
  delete globalThis.__done; delete globalThis.__log; delete globalThis.__store; delete globalThis.__http;
  let finished = false, next = 0;
  const callbacks = new Map(), timers = new Map();
  globalThis.$done = (value = {}) => { if (!finished) { done(JSON.stringify(value, (_, v) => ArrayBuffer.isView(v) ? Array.from(new Uint8Array(v.buffer, v.byteOffset, v.byteLength)) : v)); finished = true; } };
  globalThis.console = Object.fromEntries(['log','info','warn','error'].map(level => [level, (...args) => log(level, args.map(v => typeof v === 'string' ? v : JSON.stringify(v)).join(' '))]));
  globalThis.$persistentStore = { read: (key = '') => JSON.parse(store('read', String(key), 'null')), write: (value, key = '') => JSON.parse(store('write', String(key), JSON.stringify(value))) };
  globalThis.setTimeout = (fn, delay = 0, ...args) => { if (timers.size >= 64) throw Error('too many timers'); const id = ++next; timers.set(id, {at: Date.now() + Math.max(0, Number(delay)||0), fn: () => fn(...args)}); return id; };
  globalThis.clearTimeout = id => timers.delete(id);
  globalThis.__tick = () => { for (const [id, t] of timers) if (Date.now() >= t.at) { timers.delete(id); t.fn(); if (finished) break; } };
  globalThis.__reply = (id, result) => { const cb = callbacks.get(id); callbacks.delete(id); if (cb) cb(result.error, result.response, result.binary ? new Uint8Array(result.data) : result.data); };
  globalThis.$httpClient = Object.fromEntries(['get','post','put','delete','head','options','patch'].map(method => [method, (options, cb) => {
    if (callbacks.size >= 20) throw Error('too many HTTP requests');
    options = typeof options === 'string' ? {url: options} : {...options};
    if (ArrayBuffer.isView(options.body)) options.body = Array.from(new Uint8Array(options.body.buffer, options.body.byteOffset, options.body.byteLength));
    else if (options.body && typeof options.body === 'object') { options.body = JSON.stringify(options.body); options.headers = {'Content-Type':'application/json', ...options.headers}; }
    const id = ++next; callbacks.set(id, cb); http(id, method.toUpperCase(), JSON.stringify(options));
  }]));
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  globalThis.btoa = s => { let out = ''; s = String(s); for (let i=0;i<s.length;i+=3) { const a=s.charCodeAt(i), b=s.charCodeAt(i+1), c=s.charCodeAt(i+2); if(a>255||b>255||c>255) throw Error('invalid base64 input'); const n=(a<<16)|((b||0)<<8)|(c||0); out+=alphabet[(n>>>18)&63]+alphabet[(n>>>12)&63]+(i+1<s.length?alphabet[(n>>>6)&63]:'=')+(i+2<s.length?alphabet[n&63]:'='); } return out; };
  globalThis.atob = s => { let out='', bits=0, n=0; s=String(s).replace(/\s/g,'').replace(/=+$/,''); for(const c of s) { const v=alphabet.indexOf(c); if(v<0) throw Error('invalid base64'); n=(n<<6)|v; bits+=6; if(bits>=8) { bits-=8; out+=String.fromCharCode((n>>bits)&255); } } return out; };
  globalThis.TextEncoder = class { encode(s='') { const bytes=unescape(encodeURIComponent(String(s))); return Uint8Array.from(bytes, c=>c.charCodeAt(0)); } };
  globalThis.TextDecoder = class { decode(v=new Uint8Array()) { let s=''; for(const b of v) s+=String.fromCharCode(b); try { return decodeURIComponent(escape(s)); } catch { return s; } } };
  for (const obj of [globalThis.$request, globalThis.$response]) if (obj && Array.isArray(obj.body)) obj.body = new Uint8Array(obj.body);
})();
