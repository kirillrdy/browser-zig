(function (host) {
  "use strict";
  const window = globalThis;
  const define = (name, value) => Object.defineProperty(window, name, { value, writable: true, configurable: true, enumerable: false });
  const tag = (c) => { Object.defineProperty(c.prototype, Symbol.toStringTag, { value: c.name, configurable: true }); define(c.name, c); return c; };
  const handler = (c, ...names) => {
    for (const name of names) {
      const slot = Symbol(name);
      Object.defineProperty(c.prototype, "on" + name, {
        configurable: true, enumerable: true,
        get() { return this[slot]?.f ?? null; },
        set(f) {
          if (this[slot]) { this[slot].f = f; return; }
          const entry = { f };
          this[slot] = entry;
          this.addEventListener(name, (e) => { if (typeof entry.f === "function") entry.f.call(this, e); });
        },
      });
    }
  };

  const codes = { IndexSizeError: 1, HierarchyRequestError: 3, WrongDocumentError: 4, InvalidCharacterError: 5, NotFoundError: 8, NotSupportedError: 9, InvalidStateError: 11, SyntaxError: 12, InvalidModificationError: 13, NamespaceError: 14, SecurityError: 18, NetworkError: 19, AbortError: 20, QuotaExceededError: 22, TimeoutError: 23, DataCloneError: 25 };
  class DOMException extends Error {
    #name;
    constructor(message = "", name = "Error") { super(message); this.#name = String(typeof name === "object" ? name?.name ?? "Error" : name); }
    get name() { return this.#name; }
    get code() { return codes[this.#name] ?? 0; }
  }
  tag(DOMException);

  const encodeForm = (s) => encodeURIComponent(s).replace(/%20/g, "+").replace(/[!'()~]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
  const decodeForm = (s) => { s = s.replace(/\+/g, " "); try { return decodeURIComponent(s); } catch { return s; } };
  class URLSearchParams {
    #list = []; #owner = null;
    constructor(init = "") {
      if (init && typeof init === "object") {
        if (typeof init[Symbol.iterator] === "function") for (const [k, v] of init) this.#list.push([String(k), String(v)]);
        else for (const k of Object.keys(init)) this.#list.push([k, String(init[k])]);
      } else this.#parse(String(init));
    }
    static _own(url, text) { const p = new URLSearchParams(text); p.#owner = url; return p; }
    static _reset(p, text) { p.#list = []; p.#parse(text); }
    #parse(s) {
      if (s[0] === "?") s = s.slice(1);
      for (const part of s.split("&")) {
        if (!part) continue;
        const i = part.indexOf("=");
        this.#list.push(i < 0 ? [decodeForm(part), ""] : [decodeForm(part.slice(0, i)), decodeForm(part.slice(i + 1))]);
      }
    }
    #changed() { if (this.#owner) this.#owner(this.toString()); }
    get size() { return this.#list.length; }
    append(k, v) { this.#list.push([String(k), String(v)]); this.#changed(); }
    delete(k, v) { this.#list = this.#list.filter((e) => e[0] !== String(k) || (v !== undefined && e[1] !== String(v))); this.#changed(); }
    get(k) { return this.#list.find((e) => e[0] === String(k))?.[1] ?? null; }
    getAll(k) { return this.#list.filter((e) => e[0] === String(k)).map((e) => e[1]); }
    has(k, v) { return this.#list.some((e) => e[0] === String(k) && (v === undefined || e[1] === String(v))); }
    set(k, v) {
      const i = this.#list.findIndex((e) => e[0] === String(k));
      if (i < 0) this.#list.push([String(k), String(v)]);
      else { this.#list[i][1] = String(v); this.#list = this.#list.filter((e, n) => n <= i || e[0] !== String(k)); }
      this.#changed();
    }
    sort() { this.#list.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)); this.#changed(); }
    forEach(f, self) { for (const [k, v] of this.#list) f.call(self, v, k, this); }
    *entries() { for (const [k, v] of this.#list) yield [k, v]; }
    *keys() { for (const [k] of this.#list) yield k; }
    *values() { for (const [, v] of this.#list) yield v; }
    [Symbol.iterator]() { return this.entries(); }
    toString() { return this.#list.map(([k, v]) => encodeForm(k) + "=" + encodeForm(v)).join("&"); }
  }
  tag(URLSearchParams);

  const names = ["protocol", "username", "password", "hostname", "port", "pathname", "search", "hash", "origin", "href"];
  const blobs = new Map();
  class URL {
    #parts; #params;
    constructor(url, base) {
      const parts = host.parseUrl(String(url), base === undefined ? undefined : String(base));
      if (!parts) throw new TypeError(`Failed to construct 'URL': Invalid URL`);
      this.#parts = parts;
    }
    static canParse(url, base) { return host.parseUrl(String(url), base === undefined ? undefined : String(base)) !== null; }
    static parse(url, base) { return URL.canParse(url, base) ? new URL(url, base) : null; }
    static createObjectURL(blob) { const url = host.registerBlob(blob._bytes, blob.type); blobs.set(url, blob); return url; }
    static revokeObjectURL(url) { blobs.delete(url); host.revokeBlob(String(url)); }
    #assign(i, value) {
      const p = this.#parts.slice();
      p[i] = value;
      const auth = p[1] ? p[1] + (p[2] ? ":" + p[2] : "") + "@" : "";
      const slashes = p[3] || p[0] === "file:" ? "//" : "";
      const parts = host.parseUrl(p[0] + slashes + auth + p[3] + (p[4] ? ":" + p[4] : "") + p[5] + p[6] + p[7]);
      if (!parts) return;
      this.#parts = parts;
      if (this.#params && i !== 6) URLSearchParams._reset(this.#params, parts[6]);
    }
    get host() { const p = this.#parts; return p[3] + (p[4] ? ":" + p[4] : ""); }
    set host(v) { const [h, port] = String(v).split(":"); this.#assign(3, h); if (port !== undefined) this.#assign(4, port); }
    get searchParams() { return (this.#params ??= URLSearchParams._own((s) => this.#assign(6, s ? "?" + s : ""), this.#parts[6])); }
    toString() { return this.#parts[9]; }
    toJSON() { return this.#parts[9]; }
    static _define(name, i) {
      Object.defineProperty(URL.prototype, name, {
        configurable: true, enumerable: true,
        get() { return this.#parts[i]; },
        set: i === 8 ? undefined : function (v) {
          v = String(v);
          if (i === 9) { const parts = host.parseUrl(v); if (!parts) throw new TypeError("Invalid URL"); this.#parts = parts; this.#params = undefined; return; }
          if (i === 0 && !v.endsWith(":")) v += ":";
          if (i === 6 && v && v[0] !== "?") v = "?" + v;
          if (i === 7 && v && v[0] !== "#") v = "#" + v;
          if (i === 5 && v[0] !== "/") v = "/" + v;
          this.#assign(i, v);
          if (i === 6 && this.#params) URLSearchParams._reset(this.#params, this.#parts[6]);
        },
      });
    }
  }
  names.forEach((name, i) => URL._define(name, i));
  delete URL._define;
  tag(URL);
  define("webkitURL", URL);

  class Location {
    get href() { return host.url(); }
    set href(v) { host.navigate(String(v), false); }
    get ancestorOrigins() { return []; }
    assign(v) { host.navigate(String(v), false); }
    replace(v) { host.navigate(String(v), true); }
    reload() { host.reload(); }
    toString() { return host.url(); }
  }
  for (const name of ["protocol", "host", "hostname", "port", "pathname", "search", "hash", "origin"]) {
    Object.defineProperty(Location.prototype, name, {
      configurable: true, enumerable: true,
      get() { return new URL(host.url())[name]; },
      set(v) { const u = new URL(host.url()); u[name] = v; if (u.href !== host.url()) host.navigate(u.href, false); },
    });
  }
  tag(Location);
  const location = new Location();
  for (const o of [window, Document.prototype]) Object.defineProperty(o, "location", { configurable: false, enumerable: true, get() { return o === window || this.defaultView === window ? location : this.defaultView ? this.defaultView.location : null; }, set(v) { location.href = v; } });

  class History {
    get length() { return host.historyLength(this); }
    get state() { return host.historyState(this); }
    get scrollRestoration() { return "auto"; }
    set scrollRestoration(v) {}
    pushState(state, title, url) { host.historyPush(this, clone(state), url, false); }
    replaceState(state, title, url) { host.historyPush(this, clone(state), url, true); }
    go(n = 0) { n ? host.historyGo(this, n) : host.reload(this); }
    back() { host.historyGo(this, -1); }
    forward() { host.historyGo(this, 1); }
  }
  tag(History);
  const history = new History();
  define("history", history);

  const isA = (v, name) => v instanceof window[name] || (Object.prototype.toString.call(v) === `[object ${name}]` && v.constructor !== Object && v.constructor?.name === name);
  const clone = (value, options) => {
    const seen = new Map();
    const fail = (v) => { throw new DOMException(`${String(v)} could not be cloned.`, "DataCloneError"); };
    const copy = (v) => {
      if (typeof v === "function" || typeof v === "symbol") fail(v);
      if (typeof v !== "object" || v === null) return v;
      if (seen.has(v)) return seen.get(v);
      let out;
      const keep = (o) => { seen.set(v, o); return o; };
      if (Array.isArray(v)) { out = keep(new Array(v.length)); for (const k of Object.keys(v)) out[k] = copy(v[k]); return out; }
      if (isA(v, "Date")) return keep(new Date(v.getTime()));
      if (isA(v, "RegExp")) return keep(new RegExp(v.source, v.flags));
      if (isA(v, "Map")) { out = keep(new Map()); for (const [a, b] of [...v]) out.set(copy(a), copy(b)); return out; }
      if (isA(v, "Set")) { out = keep(new Set()); for (const a of [...v]) out.add(copy(a)); return out; }
      if (isA(v, "ArrayBuffer")) return keep(new Uint8Array(new Uint8Array(v)).buffer);
      if (ArrayBuffer.isView(v)) { const buffer = copy(v.buffer); return keep(new (window[v.constructor.name] ?? v.constructor)(buffer, v.byteOffset, v instanceof DataView ? v.byteLength : v.length)); }
      if (v instanceof Error) { out = keep(new (window[v.name] ?? Error)(v.message)); out.stack = v.stack; return out; }
      if (v instanceof Boolean || v instanceof Number || v instanceof String) return keep(Object(v.valueOf()));
      if (isA(v, "Blob") || isA(v, "File")) return keep(v);
      if (v instanceof MessagePort) return keep(v);
      if (v instanceof EventTarget) fail(Object.prototype.toString.call(v));
      out = keep({});
      for (const k of Object.keys(v)) out[k] = copy(v[k]);
      return out;
    };
    return copy(value);
  };
  define("structuredClone", clone);

  class AbortSignal extends EventTarget {
    aborted = false; reason = undefined;
    throwIfAborted() { if (this.aborted) throw this.reason; }
    static abort(reason) { const c = new AbortController(); c.abort(reason); return c.signal; }
    static timeout(ms) { const c = new AbortController(); setTimeout(() => c.abort(new DOMException("signal timed out", "TimeoutError")), ms); return c.signal; }
    static any(list) { const c = new AbortController(); for (const s of list) { if (s.aborted) { c.abort(s.reason); break; } s.addEventListener("abort", () => c.abort(s.reason), { once: true }); } return c.signal; }
  }
  handler(AbortSignal, "abort");
  tag(AbortSignal);
  class AbortController {
    signal = new AbortSignal();
    abort(reason) {
      const s = this.signal;
      if (s.aborted) return;
      s.aborted = true;
      s.reason = reason === undefined ? new DOMException("signal is aborted without reason", "AbortError") : reason;
      s.dispatchEvent(new Event("abort"));
    }
  }
  tag(AbortController);

  const bytesOf = (part) => {
    if (part instanceof Blob) return part._bytes;
    if (part instanceof ArrayBuffer) return new Uint8Array(part);
    if (ArrayBuffer.isView(part)) return new Uint8Array(part.buffer, part.byteOffset, part.byteLength);
    return host.encode(String(part));
  };
  class Blob {
    constructor(parts = [], options = {}) {
      const list = [...parts].map(bytesOf);
      const all = new Uint8Array(list.reduce((n, p) => n + p.length, 0));
      let at = 0;
      for (const p of list) { all.set(p, at); at += p.length; }
      Object.defineProperty(this, "_bytes", { value: all });
      Object.defineProperty(this, "type", { value: String(options?.type ?? "").toLowerCase(), enumerable: true });
    }
    get size() { return this._bytes.length; }
    slice(start, end, type) { return new Blob([this._bytes.slice(start, end)], { type }); }
    async text() { return host.decode(this._bytes); }
    async arrayBuffer() { return this._bytes.slice().buffer; }
    async bytes() { return this._bytes.slice(); }
  }
  tag(Blob);
  class File extends Blob {
    constructor(parts, name, options = {}) { super(parts, options); this.name = String(name); this.lastModified = options.lastModified ?? Date.now(); }
  }
  tag(File);
  class FileReader extends EventTarget {
    readyState = 0; result = null; error = null;
    #read(blob, f) {
      this.readyState = 1;
      host.task(() => { this.readyState = 2; this.result = f(blob); for (const t of ["load", "loadend"]) this.dispatchEvent(new ProgressEvent(t)); });
    }
    readAsText(blob) { this.#read(blob, (b) => host.decode(b._bytes)); }
    readAsArrayBuffer(blob) { this.#read(blob, (b) => b._bytes.slice().buffer); }
    readAsDataURL(blob) { this.#read(blob, (b) => { let s = ""; for (const x of b._bytes) s += String.fromCharCode(x); return `data:${b.type || "application/octet-stream"};base64,${btoa(s)}`; }); }
    abort() {}
  }
  handler(FileReader, "load", "loadend", "error", "progress", "loadstart", "abort");
  tag(FileReader);

  class Headers {
    #map = new Map();
    constructor(init) {
      if (!init) return;
      if (typeof init[Symbol.iterator] === "function") for (const [k, v] of init) this.append(k, v);
      else for (const k of Object.keys(init)) this.append(k, init[k]);
    }
    append(k, v) { k = String(k).toLowerCase(); v = String(v).trim(); this.#map.set(k, this.#map.has(k) ? this.#map.get(k) + ", " + v : v); }
    delete(k) { this.#map.delete(String(k).toLowerCase()); }
    get(k) { return this.#map.get(String(k).toLowerCase()) ?? null; }
    has(k) { return this.#map.has(String(k).toLowerCase()); }
    set(k, v) { this.#map.set(String(k).toLowerCase(), String(v).trim()); }
    getSetCookie() { return []; }
    #sorted() { return [...this.#map].sort((a, b) => (a[0] < b[0] ? -1 : 1)); }
    forEach(f, self) { for (const [k, v] of this.#sorted()) f.call(self, v, k, this); }
    entries() { return this.#sorted()[Symbol.iterator](); }
    keys() { return this.#sorted().map((e) => e[0])[Symbol.iterator](); }
    values() { return this.#sorted().map((e) => e[1])[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
  }
  tag(Headers);

  class FormData {
    #list = [];
    constructor(form) { if (form) { const e = host.submitForm(form); for (let i = 0; i < e.length; i += 2) this.#list.push([e[i], e[i + 1]]); } }
    append(k, v, name) { this.#list.push([String(k), v instanceof Blob ? v : String(v)]); }
    delete(k) { this.#list = this.#list.filter((e) => e[0] !== k); }
    get(k) { return this.#list.find((e) => e[0] === k)?.[1] ?? null; }
    getAll(k) { return this.#list.filter((e) => e[0] === k).map((e) => e[1]); }
    has(k) { return this.#list.some((e) => e[0] === k); }
    set(k, v) { this.delete(k); this.append(k, v); }
    forEach(f, self) { for (const [k, v] of this.#list) f.call(self, v, k, this); }
    entries() { return this.#list.map((e) => [...e])[Symbol.iterator](); }
    keys() { return this.#list.map((e) => e[0])[Symbol.iterator](); }
    values() { return this.#list.map((e) => e[1])[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
  }
  tag(FormData);

  const encodeBody = (body, headers) => {
    if (body === null || body === undefined) return null;
    const type = (t) => { if (!headers.has("content-type")) headers.set("content-type", t); };
    if (body instanceof URLSearchParams) { type("application/x-www-form-urlencoded;charset=UTF-8"); return body.toString(); }
    if (body instanceof FormData) {
      const boundary = "----form" + Math.random().toString(16).slice(2);
      type("multipart/form-data; boundary=" + boundary);
      const parts = [];
      for (const [k, v] of body) parts.push(`--${boundary}\r\nContent-Disposition: form-data; name="${k}"${v instanceof Blob ? `; filename="${v.name ?? "blob"}"\r\nContent-Type: ${v.type || "application/octet-stream"}` : ""}\r\n\r\n`, v, "\r\n");
      return new Blob([...parts, `--${boundary}--\r\n`])._bytes;
    }
    if (body instanceof Blob) { if (body.type) type(body.type); return body._bytes; }
    if (body instanceof ArrayBuffer || ArrayBuffer.isView(body)) return bytesOf(body);
    type("text/plain;charset=UTF-8");
    return String(body);
  };
  const flatten = (headers) => [...headers].flat();
  let bodyOf, setBody, requestState;
  class Body {
    #used = false;
    #body = null;
    static {
      bodyOf = (b) => b.#body;
      setBody = (b, body) => { b.#body = body; };
    }
    get bodyUsed() { return this.#used; }
    get body() { return null; }
    async #take() { if (this.#used) throw new TypeError("body stream already read"); this.#used = true; return this.#body === null ? new Uint8Array(0) : bytesOf(this.#body); }
    async text() { return host.decode(await this.#take()); }
    async json() { return JSON.parse(host.decode(await this.#take())); }
    async arrayBuffer() { return (await this.#take()).slice().buffer; }
    async bytes() { return (await this.#take()).slice(); }
    async blob() { return new Blob([await this.#take()], { type: this.headers.get("content-type") ?? "" }); }
  }
  class Request extends Body {
    #state;
    static { requestState = (r) => r.#state; }
    constructor(input, init = {}) {
      super();
      const from = typeof input === "object" && input !== null && #state in input ? input : null;
      const old = from?.#state;
      const headers = new Headers(init.headers ?? old?.headers);
      this.#state = {
        url: old ? old.url : new URL(String(input), host.baseUrl()).href,
        method: String(init.method ?? old?.method ?? "GET").toUpperCase(),
        headers,
        signal: init.signal ?? old?.signal ?? new AbortSignal(),
        credentials: init.credentials ?? old?.credentials ?? "same-origin",
        mode: init.mode ?? old?.mode ?? "cors",
        cache: init.cache ?? old?.cache ?? "default",
        redirect: init.redirect ?? old?.redirect ?? "follow",
        referrer: "about:client",
        integrity: init.integrity ?? old?.integrity ?? "",
      };
      setBody(this, init.body !== undefined ? encodeBody(init.body, headers) : from ? bodyOf(from) : null);
    }
    get url() { return this.#state.url; }
    get method() { return this.#state.method; }
    get headers() { return this.#state.headers; }
    get signal() { return this.#state.signal; }
    get credentials() { return this.#state.credentials; }
    get mode() { return this.#state.mode; }
    get cache() { return this.#state.cache; }
    get redirect() { return this.#state.redirect; }
    get referrer() { return this.#state.referrer; }
    get integrity() { return this.#state.integrity; }
    clone() { return new Request(this); }
  }
  tag(Request);
  class Response extends Body {
    constructor(body = null, init = {}) {
      super();
      this.status = init.status ?? 200; this.statusText = init.statusText ?? ""; this.headers = new Headers(init.headers);
      this.type = "default"; this.url = ""; this.redirected = false;
      setBody(this, encodeBody(body, this.headers));
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    clone() { const r = new Response(null, this); setBody(r, bodyOf(this)); r.url = this.url; return r; }
    static json(data, init) { const r = new Response(JSON.stringify(data), init); r.headers.set("content-type", "application/json"); return r; }
    static error() { return new Response(null, { status: 0 }); }
  }
  tag(Response);
  const parseHeaders = (text) => text.split("\r\n").filter(Boolean).map((l) => { const i = l.indexOf(": "); return [l.slice(0, i), l.slice(i + 2)]; });
  define("fetch", function fetch(input, init) {
    return new Promise((resolve, reject) => {
      const request = new Request(input, init);
      const r = requestState(request);
      if (r.signal.aborted) return reject(r.signal.reason);
      r.signal.addEventListener("abort", () => reject(r.signal.reason));
      host.request(r.method, r.url, flatten(r.headers), bodyOf(request), (result) => {
        if (!result[0]) return reject(new TypeError("Failed to fetch"));
        const out = new Response(null, { status: result[1] || 200, headers: parseHeaders(result[3]) });
        if (!out.headers.has("content-type") && result[4]) out.headers.set("content-type", result[4]);
        setBody(out, result[5]); out.url = result[2]; out.type = "basic";
        resolve(out);
      }, r.credentials, r.mode);
    });
  });

  const wasmSource = async (source) => {
    const r = await source;
    if (!(r instanceof Response)) throw new TypeError("WebAssembly: Argument 0 must be a Response or a Promise resolving to one");
    if (!r.ok) throw new TypeError("WebAssembly: HTTP status code is not ok");
    if ((r.headers.get("content-type") ?? "").trim().toLowerCase() !== "application/wasm") throw new TypeError("WebAssembly: Incorrect response MIME type. Expected 'application/wasm'.");
    return r.arrayBuffer();
  };
  const { compile, instantiate } = WebAssembly;
  for (const f of [
    async function compileStreaming(source) { return compile(await wasmSource(source)); },
    async function instantiateStreaming(source, imports) { return instantiate(await wasmSource(source), imports); },
  ]) Object.defineProperty(WebAssembly, f.name, { value: f, writable: true, configurable: true, enumerable: false });

  class XMLHttpRequestEventTarget extends EventTarget {}
  handler(XMLHttpRequestEventTarget, "load", "loadend", "loadstart", "error", "abort", "progress", "timeout");
  tag(XMLHttpRequestEventTarget);
  class XMLHttpRequest extends XMLHttpRequestEventTarget {
    #method; #url; #headers; #response = null; #aborted = false; #type = "";
    readyState = 0; status = 0; statusText = ""; responseType = ""; responseURL = ""; timeout = 0; withCredentials = false;
    upload = new XMLHttpRequestEventTarget();
    #state(n) { this.readyState = n; this.dispatchEvent(new Event("readystatechange")); }
    open(method, url) { this.#method = String(method).toUpperCase(); this.#url = new URL(String(url), host.baseUrl()).href; this.#headers = new Headers(); this.#aborted = false; this.#response = null; this.#state(1); }
    setRequestHeader(k, v) { this.#headers.append(k, v); }
    overrideMimeType(t) { this.#type = t; }
    send(body = null) {
      const data = this.#method === "GET" || this.#method === "HEAD" ? null : encodeBody(body, this.#headers);
      this.dispatchEvent(new ProgressEvent("loadstart"));
      host.request(this.#method, this.#url, flatten(this.#headers), data, (result) => {
        if (this.#aborted) return;
        if (!result[0]) { this.#state(4); this.dispatchEvent(new ProgressEvent("error")); this.dispatchEvent(new ProgressEvent("loadend")); return; }
        this.status = result[1] || 200; this.responseURL = result[2]; this.#headers = new Headers(parseHeaders(result[3]));
        if (!this.#headers.has("content-type") && result[4]) this.#headers.set("content-type", result[4]);
        this.#response = result[5];
        this.#state(2); this.#state(3); this.#state(4);
        const init = { lengthComputable: true, loaded: result[5].length, total: result[5].length };
        for (const t of ["progress", "load", "loadend"]) this.dispatchEvent(new ProgressEvent(t, init));
      }, this.withCredentials ? "include" : "same-origin", "cors");
    }
    abort() { if (this.readyState > 0 && this.readyState < 4) { this.#aborted = true; this.#state(4); this.dispatchEvent(new ProgressEvent("abort")); this.dispatchEvent(new ProgressEvent("loadend")); this.readyState = 0; } }
    getResponseHeader(k) { return this.readyState > 1 ? this.#headers.get(k) : null; }
    getAllResponseHeaders() { return this.readyState > 1 ? [...this.#headers].map(([k, v]) => `${k}: ${v}\r\n`).join("") : ""; }
    get responseText() { return this.#response ? host.decode(this.#response) : ""; }
    get responseXML() { return this.#response ? new DOMParser().parseFromString(this.responseText, "text/xml") : null; }
    get response() {
      const r = this.#response;
      if (this.responseType === "" || this.responseType === "text") return this.responseText;
      if (!r) return null;
      if (this.responseType === "json") { try { return JSON.parse(host.decode(r)); } catch { return null; } }
      if (this.responseType === "arraybuffer") return r.slice().buffer;
      if (this.responseType === "blob") return new Blob([r], { type: this.#headers.get("content-type") ?? "" });
      return this.responseXML;
    }
  }
  ["UNSENT", "OPENED", "HEADERS_RECEIVED", "LOADING", "DONE"].forEach((n, i) => { XMLHttpRequest[n] = i; XMLHttpRequest.prototype[n] = i; });
  handler(XMLHttpRequest, "readystatechange");
  tag(XMLHttpRequest);

  class MessagePort extends EventTarget {
    _other = null; _started = false; _queue = []; #handler = null;
    postMessage(data, transfer) { const to = this._other; if (to) { data = clone(data); host.task(deliver, [to, data]); } }
    start() { if (this._started) return; this._started = true; const q = this._queue; this._queue = []; for (const d of q) host.task(deliver, [this, d]); }
    close() { this._other = null; }
    get onmessage() { return this.#handler; }
    set onmessage(f) { this.#handler = f; this.start(); }
    _receive(data) {
      if (!this._started) { this._queue.push(data); return; }
      const e = new MessageEvent("message", { data, ports: [] });
      if (typeof this.#handler === "function") this.#handler.call(this, e);
      this.dispatchEvent(e);
    }
  }
  const deliver = ([port, data]) => port._receive(data);
  tag(MessagePort);
  class MessageChannel {
    port1 = new MessagePort(); port2 = new MessagePort();
    constructor() { this.port1._other = this.port2; this.port2._other = this.port1; }
  }
  tag(MessageChannel);
  const channels = new Set();
  class BroadcastChannel extends EventTarget {
    constructor(name) { super(); this.name = String(name); channels.add(this); }
    postMessage(data) { for (const c of channels) if (c !== this && c.name === this.name) host.task(() => c.dispatchEvent(new MessageEvent("message", { data: clone(data) }))); }
    close() { channels.delete(this); }
  }
  handler(BroadcastChannel, "message");
  tag(BroadcastChannel);
  class Worker extends EventTarget { constructor() { super(); host.task(() => this.dispatchEvent(new Event("error"))); } postMessage() {} terminate() {} }
  handler(Worker, "message", "error");
  tag(Worker);
  class WebSocket extends EventTarget { constructor(url) { super(); this.url = String(url); this.readyState = 3; host.task(() => { this.dispatchEvent(new Event("error")); this.dispatchEvent(new CloseEvent("close")); }); } send() {} close() {} }
  handler(WebSocket, "open", "message", "error", "close");
  tag(WebSocket);
  class EventSource extends EventTarget { constructor(url) { super(); this.url = String(url); this.readyState = 2; } close() {} }
  handler(EventSource, "open", "message", "error");
  tag(EventSource);

  class Storage {
    constructor() {}
  }
  const storageMethods = {
    getItem(k) { const m = maps.get(this); k = String(k); return m.has(k) ? m.get(k) : null; },
    setItem(k, v) { maps.get(this).set(String(k), String(v)); },
    removeItem(k) { maps.get(this).delete(String(k)); },
    clear() { maps.get(this).clear(); },
    key(i) { return [...maps.get(this).keys()][i] ?? null; },
  };
  for (const k in storageMethods) Object.defineProperty(Storage.prototype, k, { value: storageMethods[k], writable: true, configurable: true, enumerable: true });
  Object.defineProperty(Storage.prototype, "length", { configurable: true, enumerable: true, get() { return maps.get(this).size; } });
  tag(Storage);
  const maps = new WeakMap();
  const makeStorage = (map) => {
    const target = Object.create(Storage.prototype);
    const proxy = new Proxy(target, {
      get(t, k, r) { return typeof k === "symbol" || k in Storage.prototype ? Reflect.get(t, k, r) : map.get(k); },
      set(t, k, v) { map.set(k, String(v)); return true; },
      has(t, k) { return map.has(k) || k in t; },
      deleteProperty(t, k) { map.delete(k); return true; },
      ownKeys() { return [...map.keys()]; },
      getOwnPropertyDescriptor(t, k) { return map.has(k) ? { value: map.get(k), writable: true, enumerable: true, configurable: true } : undefined; },
    });
    maps.set(proxy, map);
    return proxy;
  };
  for (const name of ["localStorage", "sessionStorage"]) {
    let storage;
    Object.defineProperty(window, name, { configurable: true, enumerable: true, get() { return (storage ??= makeStorage(host[name]())); } });
  }

  class PerformanceEntry {
    constructor(name, type, start, duration) { this.name = name; this.entryType = type; this.startTime = start; this.duration = duration; }
    toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration }; }
  }
  tag(PerformanceEntry);
  class PerformanceMark extends PerformanceEntry { constructor(name, options) { super(String(name), "mark", options?.startTime ?? host.now(), 0); this.detail = options?.detail ?? null; } }
  tag(PerformanceMark);
  class PerformanceMeasure extends PerformanceEntry { constructor(name, start, end, detail) { super(String(name), "measure", start, end - start); this.detail = detail ?? null; } }
  tag(PerformanceMeasure);
  const loaded = host.now(), origin = Date.now() - loaded;
  let entries = [];
  const observers = new Set();
  const record = (e) => { entries.push(e); for (const o of observers) o._add(e); return e; };
  class Performance extends EventTarget {
    get timeOrigin() { return origin; }
    get timing() { return { navigationStart: origin, fetchStart: origin, domLoading: origin, domInteractive: origin, domContentLoadedEventStart: origin, domContentLoadedEventEnd: origin, domComplete: origin, loadEventStart: origin, loadEventEnd: origin, responseStart: origin, responseEnd: origin, requestStart: origin }; }
    get navigation() { return { type: 0, redirectCount: 0 }; }
    mark(name, options) { return record(new PerformanceMark(name, options)); }
    measure(name, start, end) {
      const at = (v, fallback) => {
        if (v === undefined) return fallback;
        if (typeof v === "number") return v;
        for (let i = entries.length - 1; i >= 0; i--) if (entries[i].entryType === "mark" && entries[i].name === String(v)) return entries[i].startTime;
        const timing = performance.timing[v];
        if (timing !== undefined) return timing - origin;
        throw new DOMException(`The mark '${v}' does not exist.`, "SyntaxError");
      };
      let detail;
      if (start && typeof start === "object") { ({ detail } = start); const d = start.duration; end = start.end ?? (d === undefined ? undefined : at(start.start, 0) + d); start = start.start ?? (d === undefined ? undefined : at(end, 0) - d); }
      return record(new PerformanceMeasure(name, at(start, 0), at(end, host.now()), detail));
    }
    clearMarks(name) { entries = entries.filter((e) => e.entryType !== "mark" || (name !== undefined && e.name !== name)); }
    clearMeasures(name) { entries = entries.filter((e) => e.entryType !== "measure" || (name !== undefined && e.name !== name)); }
    clearResourceTimings() {}
    getEntries() { return [...entries]; }
    getEntriesByType(type) { return entries.filter((e) => e.entryType === type); }
    getEntriesByName(name, type) { return entries.filter((e) => e.name === name && (type === undefined || e.entryType === type)); }
    toJSON() { return { timeOrigin: origin }; }
  }
  Object.defineProperty(Performance.prototype, "now", { value: host.now, writable: true, configurable: true, enumerable: true });
  tag(Performance);
  const navEntry = {
    name: location.href, entryType: "navigation", startTime: 0, duration: 0, initiatorType: "navigation",
    nextHopProtocol: "h2", workerStart: 0, redirectStart: 0, redirectEnd: 0, fetchStart: 0,
    domainLookupStart: 0, domainLookupEnd: 0, connectStart: 0, connectEnd: 0, secureConnectionStart: 0,
    requestStart: 0, responseStart: 0, responseEnd: 0, transferSize: 0, encodedBodySize: 0, decodedBodySize: 0,
    unloadEventStart: 0, unloadEventEnd: 0, domInteractive: 0, domContentLoadedEventStart: 0,
    domContentLoadedEventEnd: 0, domComplete: 0, loadEventStart: 0, loadEventEnd: 0, type: "navigate", redirectCount: 0,
    toJSON() { return { ...this }; },
  };
  class PerformanceNavigationTiming { constructor() {} }
  Object.setPrototypeOf(navEntry, PerformanceNavigationTiming.prototype);
  tag(PerformanceNavigationTiming);
  entries.push(navEntry);
  define("performance", new Performance());
  class PerformanceObserver {
    #callback; #types = []; #list = [];
    constructor(callback) { this.#callback = callback; }
    static get supportedEntryTypes() { return ["mark", "measure"]; }
    observe(o) { this.#types = o.entryTypes ?? [o.type]; observers.add(this); }
    disconnect() { observers.delete(this); }
    takeRecords() { const l = this.#list; this.#list = []; return l; }
    _add(e) {
      if (!this.#types.includes(e.entryType)) return;
      this.#list.push(e);
      if (this.#list.length === 1) host.task(() => { const l = this.takeRecords(); if (l.length) this.#callback({ getEntries: () => l, getEntriesByType: (t) => l.filter((x) => x.entryType === t), getEntriesByName: (n) => l.filter((x) => x.name === n) }, this); });
    }
  }
  tag(PerformanceObserver);

  const watchers = new Set();
  const refresh = () => host.needGeometry(watchers.size > 0);
  const contentRect = (el) => {
    const s = getComputedStyle(el), n = (k) => parseFloat(s[k]) || 0;
    if (el instanceof SVGElement && !(el instanceof SVGSVGElement)) { const r = el.getBBox(); return new DOMRect(0, 0, r.width, r.height); }
    const r = { width: el.offsetWidth ?? el.getBoundingClientRect().width, height: el.offsetHeight ?? el.getBoundingClientRect().height };
    const left = n("paddingLeft"), top = n("paddingTop");
    return new DOMRect(left, top, Math.max(0, r.width - left - n("paddingRight") - n("borderLeftWidth") - n("borderRightWidth")), Math.max(0, r.height - top - n("paddingBottom") - n("borderTopWidth") - n("borderBottomWidth")));
  };
  class ResizeObserverEntry { constructor(target, rect) { this.target = target; this.contentRect = rect; const size = Object.freeze([{ inlineSize: rect.width, blockSize: rect.height }]); this.contentBoxSize = size; this.borderBoxSize = size; this.devicePixelContentBoxSize = size; } }
  tag(ResizeObserverEntry);
  class ResizeObserver {
    #callback; #targets = new Map();
    constructor(callback) { this.#callback = callback; }
    observe(el) { this.#targets.set(el, [0, 0, true]); watchers.add(this); refresh(); }
    unobserve(el) { this.#targets.delete(el); if (!this.#targets.size) watchers.delete(this); refresh(); }
    disconnect() { this.#targets.clear(); watchers.delete(this); refresh(); }
    _check() {
      const list = [];
      for (const [el, last] of this.#targets) {
        const r = contentRect(el);
        if (!last[2] && r.width === last[0] && r.height === last[1]) continue;
        last[0] = r.width; last[1] = r.height; last[2] = false;
        list.push(new ResizeObserverEntry(el, r));
      }
      if (list.length) this.#callback.call(this, list, this);
    }
  }
  tag(ResizeObserver);
  class IntersectionObserver {
    #callback; #targets = new Map(); #thresholds; #margin;
    constructor(callback, options = {}) { this.#callback = callback; this.root = options.root ?? null; this.rootMargin = options.rootMargin ?? "0px"; this.#margin = parseFloat(this.rootMargin) || 0; this.#thresholds = [options.threshold ?? 0].flat(); this.thresholds = this.#thresholds; }
    observe(el) { this.#targets.set(el, null); watchers.add(this); refresh(); }
    unobserve(el) { this.#targets.delete(el); if (!this.#targets.size) watchers.delete(this); refresh(); }
    disconnect() { this.#targets.clear(); watchers.delete(this); refresh(); }
    takeRecords() { return []; }
    _check() {
      const list = [], m = this.#margin;
      const root = this.root instanceof Element ? this.root.getBoundingClientRect() : new DOMRect(0, 0, innerWidth, innerHeight);
      for (const [el, last] of this.#targets) {
        const r = el.getBoundingClientRect();
        const left = Math.max(r.left, root.left - m), top = Math.max(r.top, root.top - m), right = Math.min(r.right, root.right + m), bottom = Math.min(r.bottom, root.bottom + m);
        const isIntersecting = el.isConnected && right >= left && bottom >= top && (r.width > 0 || r.height > 0 || el.getClientRects().length > 0);
        const area = r.width * r.height;
        const ratio = isIntersecting ? (area ? ((right - left) * (bottom - top)) / area : 1) : 0;
        const step = isIntersecting ? 1 + this.#thresholds.filter((t) => ratio >= t).length : 0;
        if (step === last) continue;
        this.#targets.set(el, step);
        list.push({ target: el, isIntersecting, intersectionRatio: ratio, boundingClientRect: r, rootBounds: root, intersectionRect: isIntersecting ? new DOMRect(left, top, right - left, bottom - top) : new DOMRect(), time: host.now() });
      }
      if (list.length) this.#callback.call(this, list, this);
    }
  }
  tag(IntersectionObserver);
  host.watchGeometry(() => { for (const w of [...watchers]) w._check(); });

  const queries = [];
  class MediaQueryList extends EventTarget {
    constructor(media) { super(); this.media = media; this._last = this.matches; queries.push(this); }
    get matches() { return host.matchMedia(this.media); }
    addListener(f) { this.addEventListener("change", f); }
    removeListener(f) { this.removeEventListener("change", f); }
  }
  handler(MediaQueryList, "change");
  tag(MediaQueryList);
  define("matchMedia", (q) => new MediaQueryList(String(q)));
  window.addEventListener("resize", () => { for (const q of queries) { const m = q.matches; if (m !== q._last) { q._last = m; q.dispatchEvent(new MediaQueryListEvent("change", { media: q.media, matches: m })); } } });

  class PluginArray {
    get length() { return 0; }
    item() { return null; }
    namedItem() { return null; }
    refresh() {}
    *[Symbol.iterator]() {}
  }
  class MimeTypeArray {
    get length() { return 0; }
    item() { return null; }
    namedItem() { return null; }
    *[Symbol.iterator]() {}
  }
  tag(PluginArray); tag(MimeTypeArray);
  const pluginArray = new PluginArray();
  const mimeTypeArray = new MimeTypeArray();

  const single = (c, name) => {
    tag(c);
    const object = new c();
    for (const [key, d] of Object.entries(Object.getOwnPropertyDescriptors(c.prototype))) {
      if (!d.get) continue;
      const { get } = d;
      Object.defineProperty(c.prototype, key, { ...d, enumerable: true, get: Object.getOwnPropertyDescriptor({ get [key]() { if (this !== object) throw new TypeError("Illegal invocation"); return get.call(this); } }, key).get });
    }
    define(name, object);
    return object;
  };
  class PermissionStatus extends EventTarget {
    #name; #state;
    constructor(name, state) { if (!mayMakeStatus) throw new TypeError("Illegal constructor"); super(); this.#name = name; this.#state = state; }
    get name() { return this.#name; }
    get state() { return this.#state; }
  }
  handler(PermissionStatus, "change");
  tag(PermissionStatus);
  let mayMakeStatus = false, permissions = null;
  class Permissions {
    constructor() { if (permissions) throw new TypeError("Illegal constructor"); }
    async query(descriptor) {
      const name = String(descriptor?.name);
      if (!["camera", "geolocation", "microphone", "notifications", "persistent-storage", "push", "screen-wake-lock"].includes(name)) throw new TypeError(`Failed to execute 'query' on 'Permissions': The provided value '${name}' is not a valid enum value of type PermissionName.`);
      mayMakeStatus = true;
      const status = new PermissionStatus(name, "denied");
      mayMakeStatus = false;
      return status;
    }
  }
  tag(Permissions);
  permissions = new Permissions();
  class Navigator {
    constructor() { if ("navigator" in window) throw new TypeError("Illegal constructor"); }
    get userAgent() { return "Mozilla/5.0 (X11; Linux x86_64) BrowserZig/1.0 Chrome/153.0.0.0 AppleWebKit/537.36 Safari/537.36"; }
    get appVersion() { return this.userAgent.slice("Mozilla/".length); }
    get appName() { return "Netscape"; }
    get appCodeName() { return "Mozilla"; }
    get product() { return "Gecko"; }
    get productSub() { return "20030107"; }
    get platform() { return "Linux x86_64"; }
    get vendor() { return "Google Inc."; }
    get language() { return "en-US"; }
    get languages() { return ["en-US", "en"]; }
    get onLine() { return true; }
    get cookieEnabled() { return true; }
    get pdfViewerEnabled() { return false; }
    get hardwareConcurrency() { return host.processors(); }
    get permissions() { return permissions; }
    get maxTouchPoints() { return 0; }
    get plugins() { return pluginArray; }
    get mimeTypes() { return mimeTypeArray; }
    get doNotTrack() { return null; }
    get webdriver() { return false; }
    get clipboard() { return { writeText: async () => {}, readText: async () => "" }; }
    sendBeacon(url, body) { fetch(url, { method: "POST", body, credentials: "include" }).catch(() => {}); return true; }
    javaEnabled() { return false; }
    vibrate() { return false; }
  }
  single(Navigator, "navigator");
  define("clientInformation", navigator);
  const orientation = { type: "landscape-primary", angle: 0, addEventListener() {}, removeEventListener() {} };
  class Screen {
    constructor() { if ("screen" in window) throw new TypeError("Illegal constructor"); }
    get width() { return top.innerWidth; }
    get height() { return top.innerHeight; }
    get availWidth() { return top.innerWidth; }
    get availHeight() { return top.innerHeight; }
    get availLeft() { return 0; }
    get availTop() { return 0; }
    get colorDepth() { return 24; }
    get pixelDepth() { return 24; }
    get orientation() { return orientation; }
  }
  single(Screen, "screen");
  define("visualViewport", Object.assign(new EventTarget(), { offsetLeft: 0, offsetTop: 0, pageLeft: 0, pageTop: 0, scale: 1 }));
  for (const [k, from] of [["width", "innerWidth"], ["height", "innerHeight"]]) Object.defineProperty(visualViewport, k, { get: () => window[from] });
  define("name", ""); define("status", ""); define("closed", false); define("isSecureContext", true); define("crossOriginIsolated", false); define("event", undefined);
  Object.defineProperty(window, "origin", { configurable: true, get: () => location.origin });
  const bar = () => ({ visible: true });
  for (const n of ["locationbar", "menubar", "personalbar", "scrollbars", "statusbar", "toolbar"]) define(n, bar());

  const digits = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));
  const b64url = (u8) => btoa(String.fromCharCode(...u8)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  let subtleCrypto = null;
  const fromB64url = (s) => Uint8Array.from(atob(String(s).replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
  const material = new WeakMap();
  let mayMakeKey = false;
  class CryptoKey {
    #type; #extractable; #algorithm; #usages;
    constructor(type, extractable, algorithm, usages) {
      if (!mayMakeKey) throw new TypeError("Illegal constructor");
      this.#type = type; this.#extractable = extractable; this.#algorithm = algorithm; this.#usages = usages;
    }
    get type() { return this.#type; }
    get extractable() { return this.#extractable; }
    get algorithm() { return this.#algorithm; }
    get usages() { return this.#usages; }
  }
  tag(CryptoKey);
  const fail = (name, message) => { throw new DOMException(message, name); };
  const makeKey = (type, extractable, algorithm, usages, raw) => {
    if (type !== "public" && !usages.length) fail("SyntaxError", "Usages cannot be empty when creating a key.");
    mayMakeKey = true;
    const key = new CryptoKey(type, !!extractable, algorithm, usages);
    mayMakeKey = false;
    material.set(key, raw);
    return key;
  };
  const algorithmOf = (alg) => {
    const given = typeof alg === "string" ? { name: alg } : alg ?? {};
    return { ...given, name: String(given.name).toUpperCase() };
  };
  const hashOf = (alg) => {
    const { name } = algorithmOf(alg);
    if (!["SHA-1", "SHA-256", "SHA-384", "SHA-512"].includes(name)) fail("NotSupportedError", "Unrecognized hash");
    return name;
  };
  const copyOf = (data) => {
    if (!(data instanceof ArrayBuffer) && !ArrayBuffer.isView(data)) throw new TypeError("The provided value is not of type '(ArrayBuffer or ArrayBufferView)'.");
    return bytesOf(data).slice();
  };
  const usable = (key, name, usage) => {
    if (!material.has(key)) throw new TypeError("parameter is not of type 'CryptoKey'.");
    if (key.algorithm.name !== name) fail("InvalidAccessError", "key.algorithm does not match that of operation");
    if (usage && !key.usages.includes(usage)) fail("InvalidAccessError", "key.usages does not permit this operation");
    return material.get(key);
  };
  const usagesFor = (given, allowed) => {
    const list = [...new Set(given)];
    if (list.some((u) => !allowed.includes(u))) fail("SyntaxError", "Cannot create a key using the specified key usages.");
    return list;
  };
  const curveOf = (alg) => alg.namedCurve === "P-256" ? { name: alg.name, namedCurve: "P-256" } : fail("NotSupportedError", "Unsupported named curve");
  const privateUses = { ECDSA: ["sign"], ECDH: ["deriveKey", "deriveBits"] }, publicUses = { ECDSA: ["verify"], ECDH: [] };
  const aesUses = ["encrypt", "decrypt", "wrapKey", "unwrapKey"], hmacUses = ["sign", "verify"];
  const checkSignature = (hash) => { if (hashOf(hash) !== "SHA-256") fail("NotSupportedError", "Only SHA-256 is supported with ECDSA"); };
  const gcm = (encrypts, alg, key, data) => {
    const raw = usable(key, "AES-GCM", encrypts ? "encrypt" : "decrypt");
    const iv = copyOf(alg.iv);
    if (iv.length !== 12 || (alg.tagLength ?? 128) !== 128) fail("NotSupportedError", "Only 96-bit IVs and 128-bit tags are supported");
    return (host.aesGcm(encrypts, raw, iv, alg.additionalData ? copyOf(alg.additionalData) : new Uint8Array(0), copyOf(data)) ?? fail("OperationError", "The operation failed for an operation-specific reason")).buffer;
  };
  class SubtleCrypto {
    constructor() { if (subtleCrypto) throw new TypeError("Illegal constructor"); }
    async digest(alg, data) { return host.digest(hashOf(alg), copyOf(data)).buffer; }
    async generateKey(alg, extractable, usages) {
      const a = algorithmOf(alg);
      if (a.name === "ECDH" || a.name === "ECDSA") {
        const algorithm = curveOf(a);
        const list = usagesFor(usages, [...privateUses[a.name], ...publicUses[a.name]]);
        const buf = host.ecGenerateP256(), priv = buf.slice(0, 32), pub = buf.slice(32, 97);
        return {
          publicKey: makeKey("public", true, algorithm, list.filter((u) => publicUses[a.name].includes(u)), { pub }),
          privateKey: makeKey("private", extractable, algorithm, list.filter((u) => privateUses[a.name].includes(u)), { priv, pub }),
        };
      }
      if (a.name === "AES-GCM") {
        if (a.length !== 128 && a.length !== 256) fail(a.length === 192 ? "NotSupportedError" : "OperationError", "AES key length must be 128 or 256 bits");
        return makeKey("secret", extractable, { name: a.name, length: a.length }, usagesFor(usages, aesUses), host.random(new Uint8Array(a.length / 8)));
      }
      if (a.name === "HMAC") {
        const hash = hashOf(a.hash), length = a.length ?? (hash === "SHA-384" || hash === "SHA-512" ? 1024 : 512);
        if (!length || length % 8) fail("NotSupportedError", "HMAC key length must be a multiple of 8 bits");
        return makeKey("secret", extractable, { name: a.name, hash: { name: hash }, length }, usagesFor(usages, hmacUses), host.random(new Uint8Array(length / 8)));
      }
      fail("NotSupportedError", "Unrecognized name");
    }
    async importKey(format, data, alg, extractable, usages) {
      const a = algorithmOf(alg), isJwk = format === "jwk";
      if (!isJwk && format !== "raw") fail("NotSupportedError", "Unsupported import key format");
      if (isJwk && data.ext === false && extractable) fail("DataError", "The JWK \"ext\" member was inconsistent with that specified by the Web Crypto call");
      if (a.name === "ECDH" || a.name === "ECDSA") {
        const algorithm = curveOf(a);
        if (isJwk && (data.kty !== "EC" || data.crv !== "P-256")) fail("DataError", "The JWK is not a P-256 key");
        const isPrivate = isJwk && data.d !== undefined;
        const given = isJwk ? Uint8Array.of(4, ...fromB64url(data.x), ...fromB64url(data.y)) : copyOf(data);
        const pub = host.ecPublic(given) ?? fail("DataError", "The key is not a point on the curve");
        const list = usagesFor(usages, (isPrivate ? privateUses : publicUses)[a.name]);
        if (!isPrivate) return makeKey("public", extractable, algorithm, list, { pub });
        const priv = fromB64url(data.d), own = priv.length === 32 ? host.ecPublic(priv) : null;
        if (!own || own.some((x, i) => x !== pub[i])) fail("DataError", "The private key does not match the public key");
        return makeKey("private", extractable, algorithm, list, { priv, pub });
      }
      if (a.name !== "AES-GCM" && a.name !== "HMAC") fail("NotSupportedError", "Unrecognized name");
      if (isJwk && data.kty !== "oct") fail("DataError", "The JWK \"kty\" member was not \"oct\"");
      const raw = isJwk ? fromB64url(data.k) : copyOf(data);
      if (a.name === "HMAC") {
        if (!raw.length) fail("DataError", "HMAC key data must not be empty");
        return makeKey("secret", extractable, { name: a.name, hash: { name: hashOf(a.hash) }, length: raw.length * 8 }, usagesFor(usages, hmacUses), raw);
      }
      if (raw.length === 24) fail("NotSupportedError", "192-bit AES keys are not supported");
      if (raw.length !== 16 && raw.length !== 32) fail("DataError", "AES key data must be 128 or 256 bits");
      return makeKey("secret", extractable, { name: a.name, length: raw.length * 8 }, usagesFor(usages, aesUses), raw);
    }
    async exportKey(format, key) {
      const raw = usable(key, key?.algorithm?.name);
      if (!key.extractable) fail("InvalidAccessError", "key is not extractable");
      if (format === "raw") {
        if (key.type === "private") fail("InvalidAccessError", "Cannot export a private key as raw");
        return (key.type === "public" ? raw.pub : raw).slice().buffer;
      }
      if (format !== "jwk") fail("NotSupportedError", "Unsupported export key format");
      const common = { ext: true, key_ops: [...key.usages] };
      if (key.type === "secret") return { kty: "oct", k: b64url(raw), alg: key.algorithm.name === "HMAC" ? "HS" + key.algorithm.hash.name.slice(4) : `A${key.algorithm.length}GCM`, ...common };
      const jwk = { kty: "EC", crv: "P-256", x: b64url(raw.pub.slice(1, 33)), y: b64url(raw.pub.slice(33, 65)), ...common };
      if (key.type === "private") jwk.d = b64url(raw.priv);
      return jwk;
    }
    async sign(alg, key, data) {
      const a = algorithmOf(alg);
      const raw = usable(key, a.name, "sign");
      if (a.name === "HMAC") return host.hmac(key.algorithm.hash.name, raw, copyOf(data)).buffer;
      checkSignature(a.hash);
      return (host.ecSign(raw.priv, copyOf(data)) ?? fail("OperationError", "Signing failed")).buffer;
    }
    async verify(alg, key, signature, data) {
      const a = algorithmOf(alg);
      const raw = usable(key, a.name, "verify"), given = copyOf(signature);
      if (a.name === "HMAC") {
        const wanted = host.hmac(key.algorithm.hash.name, raw, copyOf(data));
        return wanted.length === given.length && wanted.reduce((d, x, i) => d | (x ^ given[i]), 0) === 0;
      }
      checkSignature(a.hash);
      return host.ecVerify(raw.pub, given, copyOf(data));
    }
    async encrypt(alg, key, data) { const a = algorithmOf(alg); return a.name === "AES-GCM" ? gcm(true, a, key, data) : fail("NotSupportedError", "Unrecognized name"); }
    async decrypt(alg, key, data) { const a = algorithmOf(alg); return a.name === "AES-GCM" ? gcm(false, a, key, data) : fail("NotSupportedError", "Unrecognized name"); }
    async deriveBits(alg, key, length = null) {
      const a = algorithmOf(alg);
      if (a.name !== "ECDH") fail("NotSupportedError", "Unrecognized name");
      const raw = usable(key, "ECDH", "deriveBits"), other = usable(a.public, "ECDH");
      if (a.public.type !== "public") fail("InvalidAccessError", "The public key is not a public key");
      if (length !== null && (length > 256 || length % 8)) fail("OperationError", "The length is not supported");
      return (host.ecShared(raw.priv, other.pub) ?? fail("OperationError", "Key agreement failed")).slice(0, length === null ? 32 : length / 8).buffer;
    }
  }
  tag(SubtleCrypto);
  class Crypto {
    get subtle() { return subtleCrypto; }
    getRandomValues(a) { return host.random(a); }
    randomUUID() { const b = host.random(new Uint8Array(16)); b[6] = (b[6] & 15) | 64; b[8] = (b[8] & 63) | 128; const h = [...b].map((x) => digits[x]).join(""); return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`; }
  }
  tag(Crypto);
  subtleCrypto = new SubtleCrypto();
  define("crypto", new Crypto());

  tag(class TextEncoder { get encoding() { return "utf-8"; } encode(s = "") { return host.encode(String(s)); } encodeInto(s, to) { const b = host.encode(String(s)).subarray(0, to.length); to.set(b); return { read: s.length, written: b.length }; } });
  tag(class TextDecoder { constructor(label = "utf-8", options = {}) { this.encoding = String(label).toLowerCase(); this.fatal = !!options.fatal; this.ignoreBOM = !!options.ignoreBOM; } decode(v) { return v === undefined ? "" : host.decode(bytesOf(v)); } });
  tag(class DOMParser { parseFromString(text, type) { return host.parseDocument(String(text), String(type)); } });
  tag(class XMLSerializer { serializeToString(node) { return host.serialize(node); } });
  define("CSS", {
    supports: (...a) => host.supports(...a.map(String)),
    escape: (s) => String(s).replace(/[\0]/g, "\ufffd").replace(/^-?\d|^-$|[^\w\u0080-\uffff-]/g, (c) => (/\d$/.test(c) ? (c[0] === "-" ? "-" : "") + "\\" + c.charCodeAt(c.length - 1).toString(16) + " " : "\\" + c)),
    px: (v) => ({ value: v, unit: "px", toString: () => v + "px" }),
  });

  class DOMPoint {
    constructor(x = 0, y = 0, z = 0, w = 1) { this.x = +x; this.y = +y; this.z = +z; this.w = +w; }
    matrixTransform(m) { return new DOMPoint(m.a * this.x + m.c * this.y + m.e, m.b * this.x + m.d * this.y + m.f); }
    static fromPoint(p) { return new DOMPoint(p.x, p.y, p.z, p.w); }
  }
  tag(DOMPoint); define("SVGPoint", DOMPoint); define("DOMPointReadOnly", DOMPoint);
  class DOMMatrix {
    constructor(v) {
      let m = [1, 0, 0, 1, 0, 0];
      if (typeof v === "string" && v && v !== "none") { const n = /matrix\(([^)]*)\)/.exec(v); if (n) m = n[1].split(",").map(Number); }
      else if (Array.isArray(v) || ArrayBuffer.isView(v)) m = v.length === 16 ? [v[0], v[1], v[4], v[5], v[12], v[13]] : [...v];
      [this.a, this.b, this.c, this.d, this.e, this.f] = m;
      this.is2D = true;
    }
    multiply(o) { return new DOMMatrix([this.a * o.a + this.c * o.b, this.b * o.a + this.d * o.b, this.a * o.c + this.c * o.d, this.b * o.c + this.d * o.d, this.a * o.e + this.c * o.f + this.e, this.b * o.e + this.d * o.f + this.f]); }
    translate(x = 0, y = 0) { return this.multiply(new DOMMatrix([1, 0, 0, 1, x, y])); }
    scale(x = 1, y = x) { return this.multiply(new DOMMatrix([x, 0, 0, y, 0, 0])); }
    rotate(d = 0) { const r = (d * Math.PI) / 180, c = Math.cos(r), s = Math.sin(r); return this.multiply(new DOMMatrix([c, s, -s, c, 0, 0])); }
    inverse() { const { a, b, c, d, e, f } = this, k = a * d - b * c; return new DOMMatrix([d / k, -b / k, -c / k, a / k, (c * f - d * e) / k, (b * e - a * f) / k]); }
    transformPoint(p = {}) { return new DOMPoint(p.x, p.y).matrixTransform(this); }
    get isIdentity() { return this.a === 1 && !this.b && !this.c && this.d === 1 && !this.e && !this.f; }
    toString() { return `matrix(${this.a}, ${this.b}, ${this.c}, ${this.d}, ${this.e}, ${this.f})`; }
    static fromMatrix(m) { return new DOMMatrix([m.a ?? 1, m.b ?? 0, m.c ?? 0, m.d ?? 1, m.e ?? 0, m.f ?? 0]); }
  }
  for (const [k, n] of [["m11", "a"], ["m12", "b"], ["m21", "c"], ["m22", "d"], ["m41", "e"], ["m42", "f"]]) Object.defineProperty(DOMMatrix.prototype, k, { get() { return this[n]; }, set(v) { this[n] = v; } });
  tag(DOMMatrix); define("WebKitCSSMatrix", DOMMatrix); define("SVGMatrix", DOMMatrix); define("DOMMatrixReadOnly", DOMMatrix);
  define("DOMRectReadOnly", DOMRect); define("ClientRect", DOMRect);
  DOMRect.fromRect = (r = {}) => new DOMRect(r.x, r.y, r.width, r.height);
  Object.defineProperty(DOMRect.prototype, "toJSON", { value() { return { ...this }; }, configurable: true, writable: true });

  const idle = new Map(); let idleId = 0;
  define("requestIdleCallback", (f, o) => { const id = ++idleId; idle.set(id, setTimeout(() => { idle.delete(id); const start = host.now(); f({ didTimeout: false, timeRemaining: () => Math.max(0, 12 - (host.now() - start)) }); }, 1)); return id; });
  define("cancelIdleCallback", (id) => { clearTimeout(idle.get(id)); idle.delete(id); });

  const NodeFilter = { FILTER_ACCEPT: 1, FILTER_REJECT: 2, FILTER_SKIP: 3, SHOW_ALL: 0xffffffff, SHOW_ELEMENT: 1, SHOW_ATTRIBUTE: 2, SHOW_TEXT: 4, SHOW_CDATA_SECTION: 8, SHOW_PROCESSING_INSTRUCTION: 64, SHOW_COMMENT: 128, SHOW_DOCUMENT: 256, SHOW_DOCUMENT_TYPE: 512, SHOW_DOCUMENT_FRAGMENT: 1024 };
  define("NodeFilter", NodeFilter);
  class Walker {
    constructor(root, what, filter) { this.root = root; this.whatToShow = what === undefined || what === null ? 0xffffffff : what >>> 0; this.filter = filter ?? null; this._accept = !filter ? null : typeof filter === "function" ? filter : (n) => filter.acceptNode(n); }
    _test(n) { if (!((this.whatToShow >>> (n.nodeType - 1)) & 1)) return 3; return this._accept ? Number(this._accept(n)) : 1; }
  }
  class TreeWalkerImpl extends Walker {
    constructor(root, what, filter) { super(root, what, filter); this.currentNode = root; }
    parentNode() { let n = this.currentNode; while (n && n !== this.root) { n = n.parentNode; if (n && this._test(n) === 1) return (this.currentNode = n); } return null; }
    #child(first) {
      let n = first ? this.currentNode.firstChild : this.currentNode.lastChild;
      while (n) {
        const r = this._test(n);
        if (r === 1) return (this.currentNode = n);
        if (r === 3) { const c = first ? n.firstChild : n.lastChild; if (c) { n = c; continue; } }
        while (n) {
          const s = first ? n.nextSibling : n.previousSibling;
          if (s) { n = s; break; }
          const p = n.parentNode;
          if (!p || p === this.root || p === this.currentNode) return null;
          n = p;
        }
      }
      return null;
    }
    firstChild() { return this.#child(true); }
    lastChild() { return this.#child(false); }
    #sibling(next) {
      let n = this.currentNode;
      if (n === this.root) return null;
      while (true) {
        let s = next ? n.nextSibling : n.previousSibling;
        while (s) {
          n = s;
          const r = this._test(n);
          if (r === 1) return (this.currentNode = n);
          s = next ? n.firstChild : n.lastChild;
          if (r === 2 || !s) s = next ? n.nextSibling : n.previousSibling;
        }
        n = n.parentNode;
        if (!n || n === this.root || this._test(n) === 1) return null;
      }
    }
    nextSibling() { return this.#sibling(true); }
    previousSibling() { return this.#sibling(false); }
    nextNode() {
      let n = this.currentNode, r = 1;
      while (true) {
        while (r !== 2 && n.firstChild) { n = n.firstChild; r = this._test(n); if (r === 1) return (this.currentNode = n); }
        let s = null, t = n;
        while (t) { if (t === this.root) return null; s = t.nextSibling; if (s) break; t = t.parentNode; }
        if (!s) return null;
        n = s; r = this._test(n);
        if (r === 1) return (this.currentNode = n);
      }
    }
    previousNode() {
      let n = this.currentNode;
      while (n !== this.root) {
        let s = n.previousSibling;
        while (s) {
          n = s;
          let r = this._test(n);
          while (r !== 2 && n.lastChild) { n = n.lastChild; r = this._test(n); }
          if (r === 1) return (this.currentNode = n);
          s = n.previousSibling;
        }
        if (n === this.root || !n.parentNode) return null;
        n = n.parentNode;
        if (this._test(n) === 1) return (this.currentNode = n);
      }
      return null;
    }
  }
  class NodeIteratorImpl extends Walker {
    constructor(root, what, filter) { super(root, what, filter); this.referenceNode = root; this.pointerBeforeReferenceNode = true; }
    nextNode() {
      let n = this.referenceNode, before = this.pointerBeforeReferenceNode;
      while (true) {
        if (before) before = false;
        else {
          let s = n.firstChild;
          for (let t = n; !s; t = t.parentNode) { if (!t || t === this.root) return null; s = t.nextSibling; }
          n = s;
        }
        if (this._test(n) === 1) { this.referenceNode = n; this.pointerBeforeReferenceNode = false; return n; }
      }
    }
    previousNode() {
      let n = this.referenceNode, before = this.pointerBeforeReferenceNode;
      while (true) {
        if (!before) before = true;
        else {
          if (n === this.root) return null;
          let s = n.previousSibling;
          if (s) { while (s.lastChild) s = s.lastChild; n = s; } else n = n.parentNode;
          if (!n) return null;
        }
        if (this._test(n) === 1) { this.referenceNode = n; this.pointerBeforeReferenceNode = true; return n; }
      }
    }
    detach() {}
  }
  Object.setPrototypeOf(TreeWalkerImpl.prototype, TreeWalker.prototype);
  Object.setPrototypeOf(NodeIteratorImpl.prototype, NodeIterator.prototype);
  Object.defineProperty(TreeWalkerImpl.prototype, "_test", { value: Walker.prototype._test });
  Object.defineProperty(NodeIteratorImpl.prototype, "_test", { value: Walker.prototype._test });
  Object.defineProperties(Document.prototype, {
    createTreeWalker: { value(root, what, filter) { return new TreeWalkerImpl(root, what, filter); }, writable: true, configurable: true, enumerable: true },
    createNodeIterator: { value(root, what, filter) { return new NodeIteratorImpl(root, what, filter); }, writable: true, configurable: true, enumerable: true },
    fonts: { configurable: true, value: Object.assign(new EventTarget(), { ready: Promise.resolve(), status: "loaded", load: async () => [], check: () => true, add() {}, delete() {}, forEach() {} }) },
  });
  define("Image", function Image(w, h) { const i = document.createElement("img"); if (w !== undefined) i.width = w; if (h !== undefined) i.height = h; return i; });
  define("Option", function Option(text = "", value, selected) { const o = document.createElement("option"); o.textContent = text; if (value !== undefined) o.value = value; if (selected) o.setAttribute("selected", ""); return o; });
  class MediaError { constructor(code, message) { this.code = code; this.message = message; } }
  for (const [i, k] of ["MEDIA_ERR_ABORTED", "MEDIA_ERR_NETWORK", "MEDIA_ERR_DECODE", "MEDIA_ERR_SRC_NOT_SUPPORTED"].entries()) for (const o of [MediaError, MediaError.prototype]) Object.defineProperty(o, k, { value: i + 1, enumerable: true });
  tag(MediaError);
  const rangeLists = new WeakMap();
  class TimeRanges {
    get length() { return (rangeLists.get(this)?.length ?? 0) / 2; }
    start(i) { return rangeAt(this, i, 0); }
    end(i) { return rangeAt(this, i, 1); }
  }
  tag(TimeRanges);
  const rangeAt = (r, i, side) => {
    if (!(i >= 0 && i < r.length)) throw new DOMException(`The index provided (${i}) is greater than or equal to the maximum bound (${r.length}).`, "IndexSizeError");
    return rangeLists.get(r)[2 * Math.trunc(i) + side];
  };
  const timeRanges = (list) => { const r = new TimeRanges(); rangeLists.set(r, list); return r; };

  const mediaContainer = (type) => {
    const mime = String(type).split(";", 1)[0].trim().toLowerCase();
    if (mime === "video/webm" || mime === "audio/webm") return "webm";
    if (mime === "video/mp4" || mime === "audio/mp4") return "mp4";
    return null;
  };
  const mediaSupport = (type) => {
    const [mime, ...rest] = String(type).split(";").map((s) => s.trim());
    if (!/^(video|audio)\/(webm|mp4)$/i.test(mime)) return "";
    let codecs = null;
    for (const part of rest) {
      if (!part) continue;
      const [, k, v] = /^([\w-]+)\s*=\s*"?([^"]*)"?$/.exec(part) ?? [];
      if (k === undefined) return "";
      const n = Number(v);
      switch (k.toLowerCase()) {
        case "codecs": codecs = v.split(",").map((s) => s.trim()).filter(Boolean); if (!codecs.length) return ""; break;
        case "width": case "height": if (!(n > 0 && n <= 8192)) return ""; break;
        case "framerate": if (!(n > 0 && n <= 240)) return ""; break;
        case "bitrate": if (!(n > 0 && n <= 1e9)) return ""; break;
        case "channels": if (!(n > 0 && n <= 8)) return ""; break;
        case "eotf": if (v !== "bt709") return ""; break;
        default: return "";
      }
    }
    if (!codecs) return "maybe";
    const isVideo = /^video/i.test(mime), isMp4 = /mp4$/i.test(mime);
    const known = (c) => /^opus$/i.test(c) || (isMp4 && /^mp4a\.40\.0?2$/i.test(c)) || (isVideo && (/^vp9(\.0)?$|^vp09\.00\.\d\d\.08(\.|$)/.test(c) || (isMp4 && /^avc[13]\.(42|4d|64)[0-9a-f]{4}$/i.test(c))));
    return codecs.every(known) ? "probably" : "";
  };
  const mseSupport = (type) => {
    const s = mediaSupport(type);
    return mediaContainer(type) === "mp4" ? s === "probably" : s !== "";
  };

  const media = new WeakMap();
  const mediaSources = new Map();
  const mediaOf = (e) => {
    if (!(e instanceof HTMLMediaElement)) throw new TypeError("Illegal invocation");
    let m = media.get(e);
    if (!m) media.set(e, (m = {
      player: null, error: null, networkState: 0, readyState: 0, currentSrc: "", volume: 1, muted: e.hasAttribute("muted"), playbackRate: 1, defaultPlaybackRate: 1, preservesPitch: true,
      srcObject: null, loads: 0, source: null, paused: true, ended: false, seeking: false, autoplaying: true, duration: NaN, info: null, start: 0, promises: [], played: [], from: null, told: 0, progress: 0, connected: false, stalled: false, size: [0, 0],
    }));
    return m;
  };
  const fire = (e, ...names) => { for (const n of names) host.task(() => e.dispatchEvent(new Event(n))); };
  const settle = (m, error) => { const list = m.promises; m.promises = []; if (list.length) host.task(() => { for (const p of list) error ? p.reject(error) : p.resolve(); }); };
  const timeOf = (m) => m.info ? (m.ended ? m.duration : m.player.time()) : m.start;
  const isOver = (m, t) => m.complete && t >= m.duration - 0.001;
  const rangeOf = (m, t) => { const r = m.player.ranges(-1); for (let i = 0; i < r.length; i += 2) if (r[i] - 0.1 <= t && t < r[i + 1]) return r[i + 1]; return null; };
  const countPlayed = (m, t) => {
    if (m.from === null || t <= m.from) return;
    const all = [], add = [m.from, t];
    for (let i = 0; i < m.played.length; i += 2) {
      const [s, end] = [m.played[i], m.played[i + 1]];
      if (end < add[0] || s > add[1]) all.push([s, end]); else { add[0] = Math.min(add[0], s); add[1] = Math.max(add[1], end); }
    }
    m.played = [...all, add].sort((a, b) => a[0] - b[0]).flat();
    m.from = t;
  };
  const failMedia = (e, code, message) => {
    const m = mediaOf(e);
    if (m.error) return;
    m.error = new MediaError(code, message);
    m.networkState = code === 4 ? 3 : 1;
    m.player?.run(false, 0);
    settle(m, code === 4 ? new DOMException("Failed to load because no supported source was found.", "NotSupportedError") : new DOMException("The media could not be played.", "AbortError"));
    fire(e, "error");
  };
  const setDuration = (e, d) => { const m = mediaOf(e); if (!Object.is(m.duration, d)) { m.duration = d; if (m.readyState > 0) fire(e, "durationchange"); } };
  const updateMedia = (e) => {
    const m = mediaOf(e), p = m.player;
    if (!p || m.error || !m.info) return;
    const [picture, width, height, , , failed] = p.state();
    if (failed) return failMedia(e, 3, "PIPELINE_ERROR_DECODE: the video could not be decoded");
    if (e.isConnected) m.connected = true; else if (m.connected) { m.connected = false; if (!m.paused) { pauseMedia(e); return; } }
    const t = p.time(), end = rangeOf(m, t), over = isOver(m, t) && !m.seeking, before = m.readyState;
    let state;
    if (m.info[1] && !picture) state = 1;
    else if (over || (end !== null && m.complete && end >= m.duration - 0.1)) state = 4;
    else if (end === null || end - t < 0.05) state = 2;
    else if (end - t < (m.stalled || m.seeking ? 0.5 : 0.06)) state = 2;
    else state = end - t >= 1 ? 4 : 3;
    if (m.seeking && end === null && !over) state = 1;
    m.readyState = state;
    const [w, h] = width ? [width, height] : m.info.slice(3);
    if (m.info[1] && (w !== m.size[0] || h !== m.size[1])) { m.size = [w, h]; if (before > 0) fire(e, "resize"); }
    if (before === 0) { fire(e, "durationchange", "loadedmetadata"); if (m.info[1]) fire(e, "resize"); }
    if (state >= 2 && !m.loadedData) { m.loadedData = true; fire(e, "loadeddata"); }
    if (m.seeking && state >= 2) { m.seeking = false; fire(e, "timeupdate", "seeked"); }
    if (state >= 3 && before < 3) { m.stalled = false; fire(e, "canplay"); if (!m.paused) { fire(e, "playing"); settle(m); } }
    if (state === 4 && before < 4) {
      fire(e, "canplaythrough");
      if (m.autoplaying && m.paused && e.hasAttribute("autoplay")) { m.paused = false; fire(e, "play", "playing"); }
    }
    if (state < 3 && before >= 3 && !m.paused && !m.seeking) { m.stalled = true; fire(e, "timeupdate", "waiting"); }

    if (m.textTracks) updateCues(m.textTracks, over ? m.duration : t);
    const runs = !m.paused && !over && state >= 3 && !m.seeking && m.playbackRate > 0;
    if (runs) { if (m.from === null) m.from = t; countPlayed(m, t); } else { countPlayed(m, t); m.from = null; }
    p.run(runs, m.complete ? Math.min(end ?? m.duration, m.duration) : end ?? 0);
    if (runs) {
      const now = host.now();
      if (now - m.told >= 249) { m.told = now; fire(e, "timeupdate"); }
      p.wakeIn(Math.max(1, m.told + 250 - now));
    }
    if (over && !m.ended && !m.paused) {
      if (e.hasAttribute("loop")) return seekMedia(e, 0);
      m.ended = true; m.paused = true;
      fire(e, "timeupdate", "pause", "ended");
      settle(m, new DOMException("The play() request was interrupted by the end of the media.", "AbortError"));
    }
  };
  const seekMedia = (e, t) => {
    const m = mediaOf(e);
    if (!m.info) { m.start = Math.max(0, t); return; }
    countPlayed(m, m.player.time());
    m.from = null; m.ended = false; m.seeking = true; m.told = host.now();
    t = Math.max(0, Math.min(t, m.duration || 0));
    m.player.seek(t);
    fire(e, "seeking");
    if (!m.paused && m.readyState >= 3) fire(e, "waiting");
    m.readyState = 1;
    host.task(() => updateMedia(e));
    m.player.wakeIn(0);
  };
  const pauseMedia = (e) => {
    const m = mediaOf(e);
    m.autoplaying = false;
    if (m.paused) return;
    m.paused = true;
    fire(e, "timeupdate", "pause");
    settle(m, new DOMException("The play() request was interrupted by a call to pause().", "AbortError"));
    updateMedia(e);
  };
  const setVolume = (e) => { const m = mediaOf(e); m.player?.setVolume(m.muted ? 0 : m.volume); };
  const describeMedia = (e, info) => {
    const m = mediaOf(e);
    m.info = info;
    if (m.start > 0) { const t = m.start; m.start = 0; seekMedia(e, t); }
    updateMedia(e);
  };

  const loadMedia = (e, restart = true) => {
    const m = mediaOf(e);
    if (!restart && (m.networkState === 1 || m.networkState === 2)) return;
    const load = ++m.loads;
    const attrSrc = e.getAttribute("src");
    const candidates = attrSrc !== null ? [{ el: null, src: attrSrc }] : [...e.querySelectorAll("source[src]")].filter((s) => !s.type || mediaSupport(s.type)).map((el) => ({ el, src: el.getAttribute("src") }));
    const hasAnySource = attrSrc !== null || !!e.querySelector("source[src]");
    if (m.source) { m.source._detach(); m.source = null; }
    if (m.networkState === 1 || m.networkState === 2) fire(e, "abort");
    if (m.networkState !== 0) fire(e, "emptied");
    m.player?.reset();
    if (!m.paused) { m.paused = true; settle(m, new DOMException("The play() request was interrupted by a new load request.", "AbortError")); }
    Object.assign(m, { error: null, networkState: 0, readyState: 0, currentSrc: "", ended: false, seeking: false, autoplaying: true, duration: NaN, info: null, complete: false, start: 0, played: [], from: null, stalled: false, size: [0, 0], loadedData: false, playbackRate: m.defaultPlaybackRate });
    if (!hasAnySource && !m.srcObject) return;
    if (m.srcObject instanceof MediaSource) {
      m.networkState = 2;
      fire(e, "loadstart");
      m.player ??= host.media(e);
      m.player.setRate(m.playbackRate);
      setVolume(e);
      return host.task(() => { if (load === m.loads && !m.srcObject._attach(e)) failMedia(e, 4, "MEDIA_ELEMENT_ERROR: Unable to attach MediaSource"); });
    }
    if (!candidates.length || (attrSrc !== null && !attrSrc)) {
      m.networkState = 3;
      return host.task(() => { if (load === m.loads) failMedia(e, 4, "MEDIA_ELEMENT_ERROR: Empty src attribute"); });
    }
    m.networkState = 2;
    fire(e, "loadstart");
    m.player ??= host.media(e);
    m.player.setRate(m.playbackRate);
    setVolume(e);
    let idx = 0;
    const tryNext = () => {
      if (load !== m.loads) return;
      while (idx < candidates.length) {
        const { el, src } = candidates[idx++];
        let url = null;
        if (src) try { url = new URL(src, host.baseUrl()).href; } catch {}
        if (!url) {
          if (el) fire(el, "error");
          continue;
        }
        m.currentSrc = url;
        const mediaSource = mediaSources.get(url);
        if (mediaSource) return host.task(() => { if (load === m.loads && !mediaSource._attach(e)) failMedia(e, 4, "MEDIA_ELEMENT_ERROR: Unable to attach MediaSource"); });
        m.player.load(url, (ok) => {
          if (load !== m.loads) return;
          if (!ok) {
            if (el) {
              fire(el, "error");
              m.player.reset();
              return tryNext();
            }
            return failMedia(e, 4, "MEDIA_ELEMENT_ERROR: Format error");
          }
          m.networkState = 1; m.complete = true;
          m.duration = m.player.ranges(0).at(-1) ?? 0;
          fire(e, "progress", "suspend");
          describeMedia(e, m.player.info(0));
        });
        return;
      }
      m.currentSrc = "";
      m.networkState = 3;
      host.task(() => { if (load === m.loads) failMedia(e, 4, "MEDIA_ELEMENT_ERROR: Format error"); });
    };
    tryNext();
  };
  const members = (c, list) => { for (const [k, d] of Object.entries(Object.getOwnPropertyDescriptors(list))) Object.defineProperty(c.prototype, k, { ...d, enumerable: true }); };
  members(HTMLMediaElement, {
    canPlayType(type) { return mediaSupport(type); },
    load() { loadMedia(this); },
    play() {
      const m = mediaOf(this);
      if (m.networkState === 0) loadMedia(this);
      if (m.error?.code === 4) return Promise.reject(new DOMException("Failed to load because no supported source was found.", "NotSupportedError"));
      return new Promise((resolve, reject) => {
        m.promises.push({ resolve, reject });
        m.autoplaying = false;
        if (m.ended) seekMedia(this, 0);
        if (m.paused) { m.paused = false; fire(this, "play"); if (m.readyState >= 3) fire(this, "playing"); else fire(this, "waiting"); }
        if (m.readyState >= 3) settle(m);
        updateMedia(this);
      });
    },
    pause() { if (mediaOf(this).networkState === 0) loadMedia(this); pauseMedia(this); },
    fastSeek(t) { seekMedia(this, Number(t)); },
    get currentTime() { const m = mediaOf(this); return timeOf(m); },
    set currentTime(t) { t = Number(t); if (!Number.isFinite(t)) throw new TypeError("Failed to set the 'currentTime' property on 'HTMLMediaElement': The provided double value is non-finite."); seekMedia(this, t); },
    get paused() { return mediaOf(this).paused; }, get ended() { const m = mediaOf(this); return m.ended; }, get seeking() { return mediaOf(this).seeking; },
    get duration() { return mediaOf(this).duration; }, get readyState() { return mediaOf(this).readyState; },
    get buffered() { const m = mediaOf(this); return timeRanges(m.info ? m.player.ranges(-1) : []); },
    get played() { const m = mediaOf(this); if (m.info) countPlayed(m, m.player.time()); return timeRanges(m.played); },
    get seekable() { const m = mediaOf(this); return timeRanges(m.info && m.duration > 0 ? (m.duration === Infinity ? m.source?._live ?? [0, m.player.ranges(-1).at(-1) ?? 0] : [0, m.duration]) : []); },
    get volume() { return mediaOf(this).volume; },
    set volume(v) {
      v = Number(v);
      if (!(v >= 0 && v <= 1)) throw new DOMException(`The volume provided (${v}) is outside the range [0, 1].`, "IndexSizeError");
      const m = mediaOf(this);
      if (m.volume !== v) { m.volume = v; setVolume(this); fire(this, "volumechange"); }
    },
    get muted() { return mediaOf(this).muted; },
    set muted(v) { const m = mediaOf(this); if (m.muted !== !!v) { m.muted = !!v; setVolume(this); fire(this, "volumechange"); } },
    get playbackRate() { return mediaOf(this).playbackRate; },
    set playbackRate(v) {
      const m = mediaOf(this);
      v = Number(v);
      if (!(v === 0 || (v >= 0.0625 && v <= 16))) throw new DOMException(`The provided playback rate (${v}) is not in the supported playback range.`, "NotSupportedError");
      if (m.playbackRate === v) return;
      m.playbackRate = v;
      if (v > 0) m.player?.setRate(v);
      fire(this, "ratechange");
      updateMedia(this);
    },
    get srcObject() { return mediaOf(this).srcObject; },
    set srcObject(v) { mediaOf(this).srcObject = v ?? null; loadMedia(this); },
    get preload() { return this.getAttribute("preload") ?? "metadata"; }, set preload(v) { this.setAttribute("preload", v); },
  });
  const { play: playMedia } = HTMLMediaElement.prototype;
  const controlMedia = (e, action, amount) => {
    const m = mediaOf(e);
    if (action === "toggle") { if (m.paused) playMedia.call(e).catch(() => {}); else pauseMedia(e); }
    else if (action === "mute") { m.muted = !m.muted; setVolume(e); fire(e, "volumechange"); }
    else if (m.info && m.duration > 0) seekMedia(e, action === "seek" ? amount * m.duration : m.player.time() + amount);
  };
  for (const k of ["error", "networkState", "currentSrc"]) Object.defineProperty(HTMLMediaElement.prototype, k, { configurable: true, enumerable: true, get() { return mediaOf(this)[k]; } });
  Object.defineProperty(HTMLMediaElement.prototype, "defaultPlaybackRate", { configurable: true, enumerable: true, get() { return mediaOf(this).defaultPlaybackRate; }, set(v) { mediaOf(this).defaultPlaybackRate = Number(v); } });
  Object.defineProperty(HTMLMediaElement.prototype, "preservesPitch", { configurable: true, enumerable: true, get() { return mediaOf(this).preservesPitch; }, set(v) { mediaOf(this).preservesPitch = !!v; } });
  for (const [c, k, name] of [[HTMLMediaElement, "autoplay"], [HTMLMediaElement, "loop"], [HTMLMediaElement, "controls"], [HTMLMediaElement, "defaultMuted", "muted"], [HTMLVideoElement, "playsInline", "playsinline"]]) {
    Object.defineProperty(c.prototype, k, { configurable: true, enumerable: true, get() { return this.hasAttribute(name ?? k); }, set(v) { this.toggleAttribute(name ?? k, !!v); } });
  }
  for (const [k, v] of Object.entries({ NETWORK_EMPTY: 0, NETWORK_IDLE: 1, NETWORK_LOADING: 2, NETWORK_NO_SOURCE: 3, HAVE_NOTHING: 0, HAVE_METADATA: 1, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA: 4 })) {
    for (const o of [HTMLMediaElement, HTMLMediaElement.prototype]) Object.defineProperty(o, k, { value: v, enumerable: true });
  }
  members(HTMLVideoElement, {
    get videoWidth() { return mediaOf(this).size[0]; }, get videoHeight() { return mediaOf(this).size[1]; },
    getVideoPlaybackQuality() { const s = mediaOf(this).player?.state(); return { creationTime: host.now(), totalVideoFrames: s?.[3] ?? 0, droppedVideoFrames: s?.[4] ?? 0, corruptedVideoFrames: 0 }; },
    get poster() { const p = this.getAttribute("poster"); if (!p) return ""; try { return new URL(p, host.baseUrl()).href; } catch { return p; } },
    set poster(v) { this.setAttribute("poster", v); },
  });
  class TextTrackCue extends EventTarget {
    id = ""; pauseOnExit = false; _track = null; _active = false;
    constructor(start, end) {
      super();
      this.startTime = Number(start); this.endTime = Number(end);
      if (!Number.isFinite(this.startTime) || Number.isNaN(this.endTime)) throw new TypeError("The provided double value is non-finite.");
    }
    get track() { return this._track; }
  }
  handler(TextTrackCue, "enter", "exit");
  tag(TextTrackCue);
  class VTTCue extends TextTrackCue {
    region = null; vertical = ""; snapToLines = true; line = "auto"; lineAlign = "start"; position = "auto"; positionAlign = "auto"; size = 100; align = "center";
    constructor(start, end, text) { super(start, end); this.text = String(text); }
  }
  tag(VTTCue);
  class TextTrackCueList {
    _list = [];
    get length() { return this._list.length; }
    [Symbol.iterator]() { return this._list[Symbol.iterator](); }
    getCueById(id) { id = String(id); return (id && this._list.find((c) => c.id === id)) || null; }
    _splice(at, remove, ...cues) {
      const before = this._list.length;
      this._list.splice(at, remove, ...cues);
      for (let i = at; i < Math.max(before, this._list.length); i++) if (i < this._list.length) this[i] = this._list[i]; else delete this[i];
    }
  }
  tag(TextTrackCueList);
  const trackKinds = ["subtitles", "captions", "descriptions", "chapters", "metadata"];
  class TextTrack extends EventTarget {
    _mode = "disabled"; _cues = new TextTrackCueList(); _active = new TextTrackCueList(); _owner = null; _element = null;
    constructor(kind, label, language) { super(); this._words = [kind, label, language]; }
    get kind() { return this._element ? this._element.kind : this._words[0]; }
    get label() { return this._element ? this._element.label : this._words[1]; }
    get language() { return this._element ? this._element.srclang : this._words[2]; }
    get id() { return this._element?.id ?? ""; }
    get inBandMetadataTrackDispatchType() { return ""; }
    get mode() { return this._mode; }
    set mode(v) {
      v = String(v);
      if (v === this._mode || !["disabled", "hidden", "showing"].includes(v)) return;
      this._mode = v;
      this._owner?._changed();
    }
    get cues() { return this._mode === "disabled" ? null : this._cues; }
    get activeCues() { return this._mode === "disabled" ? null : this._active; }
    addCue(cue) {
      if (!(cue instanceof TextTrackCue)) throw new TypeError("Failed to execute 'addCue' on 'TextTrack': parameter 1 is not of type 'TextTrackCue'.");
      cue._track?.removeCue(cue);
      cue._track = this;
      const list = this._cues._list;
      let at = list.length;
      while (at > 0 && (list[at - 1].startTime > cue.startTime || (list[at - 1].startTime === cue.startTime && list[at - 1].endTime < cue.endTime))) at--;
      this._cues._splice(at, 0, cue);
    }
    removeCue(cue) {
      const at = this._cues._list.indexOf(cue);
      if (at < 0) throw new DOMException("The specified cue is not listed in the TextTrack's list of cues.", "NotFoundError");
      this._cues._splice(at, 1);
      const active = this._active._list.indexOf(cue);
      if (active >= 0) this._active._splice(active, 1);
      cue._track = null; cue._active = false;
    }
  }
  handler(TextTrack, "cuechange");
  tag(TextTrack);
  class TrackEvent extends Event {
    #track;
    constructor(type, init) { super(type, init); this.#track = init?.track ?? null; }
    get track() { return this.#track; }
  }
  tag(TrackEvent);
  class TextTrackList extends EventTarget {
    _list = []; _added = []; _pending = false;
    constructor(element) { super(); this._element = element; }
    get length() { this._sync(); return this._list.length; }
    [Symbol.iterator]() { this._sync(); return this._list[Symbol.iterator](); }
    getTrackById(id) { this._sync(); id = String(id); return (id && this._list.find((t) => t.id === id)) || null; }
    _sync() {
      const old = this._list, list = [...this._element.children].filter((c) => c instanceof HTMLTrackElement).map((c) => c.track).concat(this._added);
      if (list.length === old.length && list.every((t, i) => t === old[i])) return;
      this._list = list;
      for (let i = 0; i < Math.max(old.length, list.length); i++) if (i < list.length) this[i] = list[i]; else delete this[i];
      const tell = (name, track) => host.task(() => this.dispatchEvent(new TrackEvent(name, { track })));
      for (const t of old) if (!list.includes(t)) { if (t._owner === this) t._owner = null; tell("removetrack", t); }
      for (const t of list) if (!old.includes(t)) { t._owner = this; tell("addtrack", t); }
    }
    _changed() {
      if (this._pending) return;
      this._pending = true;
      host.task(() => { this._pending = false; this.dispatchEvent(new Event("change")); });
    }
  }
  handler(TextTrackList, "change", "addtrack", "removetrack");
  tag(TextTrackList);
  const updateCues = (tracks, t) => {
    for (const track of tracks) {
      if (track._mode === "disabled") continue;
      const old = track._active._list, active = track._cues._list.filter((c) => c.startTime <= t && t < c.endTime);
      if (active.length === old.length && active.every((c, i) => c === old[i])) continue;
      track._active._splice(0, old.length, ...active);
      for (const c of track._cues._list) {
        const now = active.includes(c);
        if (now !== c._active) { c._active = now; fire(c, now ? "enter" : "exit"); }
      }
      fire(track, "cuechange");
    }
  };
  members(HTMLMediaElement, {
    get textTracks() { const m = mediaOf(this); return (m.textTracks ??= new TextTrackList(this)); },
    addTextTrack(kind, label = "", language = "") {
      kind = String(kind);
      if (!trackKinds.includes(kind)) throw new TypeError(`Failed to execute 'addTextTrack' on 'HTMLMediaElement': The provided value '${kind}' is not a valid enum value of type TextTrackKind.`);
      const track = new TextTrack(kind, String(label), String(language)), list = this.textTracks;
      track._mode = "hidden";
      list._added.push(track);
      list._sync();
      return track;
    },
  });
  const elementTracks = new WeakMap();
  members(HTMLTrackElement, {
    get track() {
      let t = elementTracks.get(this);
      if (!t) { elementTracks.set(this, (t = new TextTrack())); t._element = this; }
      return t;
    },
    get kind() { const k = this.getAttribute("kind")?.toLowerCase(); return k === undefined ? "subtitles" : trackKinds.includes(k) ? k : "metadata"; },
    set kind(v) { this.setAttribute("kind", v); },
    get label() { return this.getAttribute("label") ?? ""; }, set label(v) { this.setAttribute("label", v); },
    get srclang() { return this.getAttribute("srclang") ?? ""; }, set srclang(v) { this.setAttribute("srclang", v); },
    get src() { const s = this.getAttribute("src"); if (s === null) return ""; try { return new URL(s, host.baseUrl()).href; } catch { return s; } },
    set src(v) { this.setAttribute("src", v); },
    get default() { return this.hasAttribute("default"); }, set default(v) { this.toggleAttribute("default", !!v); },
    get readyState() { return 0; },
  });
  define("Audio", function Audio(src) { const a = document.createElement("audio"); a.preload = "auto"; if (src !== undefined) a.src = src; return a; });
  Image.prototype = HTMLImageElement.prototype; Option.prototype = HTMLOptionElement.prototype; Audio.prototype = HTMLAudioElement.prototype;

  const sourceOf = (b) => { const s = b._source; if (!s) throw new DOMException("This SourceBuffer has been removed from the parent media source.", "InvalidStateError"); return s; };
  const idleSource = (b) => { const s = sourceOf(b); if (b._updating) throw new DOMException("This SourceBuffer is still processing an 'appendBuffer' or 'remove' operation.", "InvalidStateError"); return s; };
  const mediaQuota = { video: 150 << 20, audio: 12 << 20 };
  class SourceBuffer extends EventTarget {
    _updating = false; _offset = 0; _start = 0; _end = Infinity; _job = 0; _described = false;
    constructor(source, type, id) {
      if (!(source instanceof MediaSource)) throw new TypeError("Illegal constructor");
      super(); this._source = source; this._quota = mediaQuota[/^video/i.test(type) ? "video" : "audio"]; this._id = id;
    }
    get updating() { return this._updating; }
    get mode() { return "segments"; }
    set mode(v) { idleSource(this); if (v === "sequence") throw new DOMException("Sequence mode is not supported.", "NotSupportedError"); }
    get buffered() { return timeRanges(playerOf(sourceOf(this))?.ranges(this._id) ?? []); }
    get timestampOffset() { return this._offset; }
    set timestampOffset(v) { reopen(idleSource(this)); this._offset = Number(v); }
    get appendWindowStart() { return this._start; }
    set appendWindowStart(v) { idleSource(this); v = Number(v); if (!(v >= 0 && v < this._end)) throw new TypeError("The value provided is outside the allowed range."); this._start = v; }
    get appendWindowEnd() { return this._end; }
    set appendWindowEnd(v) { idleSource(this); v = Number(v); if (!(v > this._start)) throw new TypeError("The value provided is outside the allowed range."); this._end = v; }
    appendBuffer(data) {
      const s = idleSource(this), p = playerOf(s), e = s._element;
      if (!p || mediaOf(e).error) throw new DOMException("The HTMLMediaElement.error attribute is not null.", "InvalidStateError");
      data = bytesOf(data);
      if (p.size(this._id) + data.length > this._quota) p.remove(this._id, 0, Math.max(0, mediaOf(e).currentTime - 10));
      if (p.size(this._id) + data.length > this._quota && p.size(this._id) > 0) throw new DOMException("The SourceBuffer is full, and cannot free space to append additional buffers.", "QuotaExceededError");
      reopen(s);
      const result = p.append(this._id, data, this._offset, this._start, this._end);
      this._run(() => {
        if (result === null) { this._fire("error"); return () => s.readyState === "open" && endSource(s, "decode"); }
        if (result) {
          this._described = true;
          s.activeSourceBuffers._update(s.sourceBuffers._list.filter((b) => b._described));
          if (Number.isNaN(s._duration)) { const d = p.info(this._id)[0]; s._duration = Number.isNaN(d) ? Infinity : d; setDuration(e, s._duration); }
        }
        s._refresh();
      });
    }
    remove(start, end) {
      const s = idleSource(this);
      start = Number(start); end = Number(end);
      if (!(start >= 0 && start <= s.duration)) throw new TypeError("The start value provided is outside the allowed range.");
      if (!(end > start)) throw new TypeError("The end value provided must be greater than the start value.");
      reopen(s);
      this._run(() => { playerOf(s)?.remove(this._id, start, end); s._refresh(); });
    }
    abort() {
      const s = sourceOf(this);
      if (s.readyState !== "open") throw new DOMException("The MediaSource's readyState is not 'open'.", "InvalidStateError");
      if (this._updating) { this._job++; this._updating = false; this._fire("abort"); this._fire("updateend"); }
      playerOf(s)?.abort(this._id);
      this._start = 0; this._end = Infinity;
    }
    changeType(type) {
      const s = idleSource(this);
      if (!mseSupport(type)) throw new DOMException(`The type provided ('${type}') is not supported.`, "NotSupportedError");
      reopen(s);
      playerOf(s)?.changeType(this._id, mediaContainer(type));
    }
    _fire(name) { this.dispatchEvent(new Event(name)); }
    _run(work) {
      const job = ++this._job;
      this._updating = true;
      host.task(() => this._job === job && this._fire("updatestart"));
      host.task(() => {
        if (this._job !== job || !this._source) return;
        const after = work();
        this._updating = false;
        if (!after) this._fire("update");
        this._fire("updateend");
        after?.();
      });
    }
  }
  handler(SourceBuffer, "updatestart", "update", "updateend", "error", "abort");
  tag(SourceBuffer);
  class SourceBufferList extends EventTarget {
    _list = [];
    get length() { return this._list.length; }
    [Symbol.iterator]() { return this._list[Symbol.iterator](); }
    _update(list) {
      const old = this._list;
      this._list = list;
      for (let i = 0; i < Math.max(old.length, list.length); i++) if (i < list.length) this[i] = list[i]; else delete this[i];
      if (list.length > old.length) fire(this, "addsourcebuffer");
      if (list.length < old.length) fire(this, "removesourcebuffer");
    }
  }
  handler(SourceBufferList, "addsourcebuffer", "removesourcebuffer");
  tag(SourceBufferList);

  const playerOf = (s) => (s._element ? mediaOf(s._element).player : null);
  const setReadyState = (s, state) => { if (s._state !== state) { s._state = state; fire(s, { open: "sourceopen", ended: "sourceended", closed: "sourceclose" }[state]); } };
  const reopen = (s) => {
    if (s._state !== "ended") return;
    setReadyState(s, "open");
    mediaOf(s._element).complete = false;
    playerOf(s).setComplete(false);
  };
  const highestEnd = (s) => Math.max(0, ...s.sourceBuffers._list.map((b) => playerOf(s).ranges(b._id).at(-1) ?? 0));
  const endSource = (s, error) => {
    const e = s._element, m = mediaOf(e);
    setReadyState(s, "ended");
    if (error) return failMedia(e, m.info ? (error === "decode" ? 3 : 2) : 4, "The media source ended with an error: " + error);
    s._duration = highestEnd(s);
    setDuration(e, s._duration);
    m.complete = true;
    m.player.setComplete(true);
    updateMedia(e);
  };
  class MediaSource extends EventTarget {
    _state = "closed"; _duration = NaN; _element = null; _live = null;
    sourceBuffers = new SourceBufferList(); activeSourceBuffers = new SourceBufferList();
    static isTypeSupported(type) { return mseSupport(type); }
    static get canConstructInDedicatedWorker() { return false; }
    get readyState() { return this._state; }
    get duration() { return this._state === "closed" ? NaN : this._duration; }
    set duration(d) {
      d = Number(d);
      if (!(d >= 0)) throw new TypeError("The duration provided is not valid.");
      this._idle();
      if (d === this._duration) return;
      const end = highestEnd(this);
      if (d < end && this.sourceBuffers._list.some((b) => b._described)) for (const b of this.sourceBuffers._list) playerOf(this).remove(b._id, d, Infinity);
      this._duration = d;
      setDuration(this._element, d);
      if (mediaOf(this._element).info && playerOf(this).time() > d) seekMedia(this._element, d);
    }
    addSourceBuffer(type) {
      type = String(type);
      if (type === "") throw new TypeError("The type provided is empty.");
      if (!mseSupport(type)) throw new DOMException(`Failed to execute 'addSourceBuffer' on 'MediaSource': The type provided ('${type}') is unsupported.`, "NotSupportedError");
      if (this._state !== "open") throw new DOMException("The MediaSource's readyState is not 'open'.", "InvalidStateError");
      if (this.sourceBuffers.length >= 2 || mediaOf(this._element).info) throw new DOMException("This MediaSource has reached the limit of SourceBuffer objects it can handle.", "QuotaExceededError");
      const b = new SourceBuffer(this, type, playerOf(this).addBuffer(mediaContainer(type)));
      this.sourceBuffers._update([...this.sourceBuffers._list, b]);
      return b;
    }
    removeSourceBuffer(b) {
      if (!this.sourceBuffers._list.includes(b)) throw new DOMException("The SourceBuffer provided is not contained in this MediaSource.", "NotFoundError");
      if (b._updating) { b._job++; b._updating = false; b._fire("abort"); b._fire("updateend"); }
      playerOf(this)?.removeBuffer(b._id);
      b._source = null;
      for (const list of [this.sourceBuffers, this.activeSourceBuffers]) if (list._list.includes(b)) list._update(list._list.filter((x) => x !== b));
    }
    endOfStream(error) {
      if (error !== undefined && error !== "network" && error !== "decode") throw new TypeError(`The provided value '${error}' is not a valid enum value of type EndOfStreamError.`);
      this._idle();
      endSource(this, error);
    }
    setLiveSeekableRange(start, end) { this._idle(); if (!(start >= 0 && start <= end)) throw new TypeError("The start value provided is not valid."); this._live = [start, end]; }
    clearLiveSeekableRange() { this._idle(); this._live = null; }
    _idle() {
      if (this._state !== "open") throw new DOMException("The MediaSource's readyState is not 'open'.", "InvalidStateError");
      if (this.sourceBuffers._list.some((b) => b._updating)) throw new DOMException("The 'updating' attribute is true on one or more of this MediaSource's SourceBuffers.", "InvalidStateError");
    }
    _attach(e) {
      if (this._state !== "closed") return false;
      this._element = e; this._duration = NaN;
      mediaOf(e).source = this;
      setReadyState(this, "open");
      return true;
    }
    _detach() {
      for (const b of this.sourceBuffers._list) { b._source = null; b._updating = false; b._job++; }
      this.sourceBuffers._update([]); this.activeSourceBuffers._update([]);
      this._element = null; this._duration = NaN;
      setReadyState(this, "closed");
    }
    _refresh() {
      const e = this._element;
      if (!e) return;
      const m = mediaOf(e), p = m.player, now = host.now();
      if (now - m.progress > 350) { m.progress = now; fire(e, "progress"); }
      const end = highestEnd(this);
      if (end > this._duration) { this._duration = end; setDuration(e, end); }
      if (m.info || !this.sourceBuffers.length || this.sourceBuffers._list.some((b) => !b._described)) return updateMedia(e);
      const all = this.sourceBuffers._list.map((b) => p.info(b._id)), video = all.find((i) => i[1]);
      describeMedia(e, [this._duration, !!video, all.some((i) => i[2]), video?.[3] ?? 0, video?.[4] ?? 0]);
    }
  }
  handler(MediaSource, "sourceopen", "sourceended", "sourceclose");
  tag(MediaSource);
  const createBlobURL = URL.createObjectURL;
  URL.createObjectURL = (o) => {
    const url = createBlobURL(o instanceof MediaSource ? new Blob([]) : o);
    if (o instanceof MediaSource) mediaSources.set(url, o);
    return url;
  };
  const revokeBlobURL = URL.revokeObjectURL;
  URL.revokeObjectURL = (url) => { mediaSources.delete(String(url)); revokeBlobURL(url); };
  const mediaCapabilities = {
    async decodingInfo(c) {
      if (!c?.audio && !c?.video) throw new TypeError("The configuration dictionary has neither |video| nor |audio| specified.");
      const v = c.video, supported = [c.audio, v].every((x) => !x || mediaSupport(x.contentType) === "probably") && !c.keySystemConfiguration;
      return { supported, smooth: supported && (!v || v.width * v.height * v.framerate <= 1920 * 1080 * 60), powerEfficient: false, keySystemAccess: null, configuration: c };
    },
    async encodingInfo(c) { return { supported: false, smooth: false, powerEfficient: false, configuration: c }; },
  };
  Object.defineProperty(Navigator.prototype, "mediaCapabilities", { configurable: true, enumerable: true, get() { return mediaCapabilities; } });

  tag(class DataTransfer {
    #data = new Map(); dropEffect = "none"; effectAllowed = "all"; files = []; items = [];
    get types() { return [...this.#data.keys()]; }
    getData(t) { return this.#data.get(t === "text" ? "text/plain" : t) ?? ""; }
    setData(t, v) { this.#data.set(t === "text" ? "text/plain" : t, String(v)); }
    clearData(t) { t ? this.#data.delete(t) : this.#data.clear(); }
    setDragImage() {}
  });

  {
  const slot = Symbol("indexedDB");
  let mayMakeDatabase = false;
  const makeIdb = (c, state) => { mayMakeDatabase = true; try { const o = new c(); Object.defineProperty(o, slot, { value: state }); return o; } finally { mayMakeDatabase = false; } };
  const idbBase = (parent) => class extends parent { constructor() { if (!mayMakeDatabase) throw new TypeError("Illegal constructor"); super(); } };
  const idbError = (name, message = name) => { throw new DOMException(message, name); };
  const nameList = (names) => {
    const list = [...names].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    Object.defineProperty(list, "contains", { value: (n) => list.includes(String(n)) });
    Object.defineProperty(list, "item", { value: (i) => list[i] ?? null });
    return list;
  };

  const toKey = (v, seen = []) => {
    if (typeof v === "number") return Number.isNaN(v) ? undefined : v;
    if (typeof v === "string") return v;
    if (typeof v !== "object" || v === null || seen.includes(v)) return undefined;
    if (isA(v, "Date")) return Number.isNaN(v.getTime()) ? undefined : new Date(v.getTime());
    if (isA(v, "ArrayBuffer")) return new Uint8Array(v).slice().buffer;
    if (ArrayBuffer.isView(v)) return new Uint8Array(v.buffer, v.byteOffset, v.byteLength).slice().buffer;
    if (!Array.isArray(v)) return undefined;
    const out = [];
    for (const x of v) { const k = toKey(x, [...seen, v]); if (k === undefined) return undefined; out.push(k); }
    return out;
  };
  const validKey = (v) => toKey(v) ?? idbError("DataError", "The parameter is not a valid key.");
  const rank = (k) => (typeof k === "number" ? 0 : isA(k, "Date") ? 1 : typeof k === "string" ? 2 : Array.isArray(k) ? 4 : 3);
  const order = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
  const compareKeys = (a, b) => {
    const r = rank(a), d = order(r, rank(b));
    if (d) return d;
    if (r === 1) return order(a.getTime(), b.getTime());
    if (r < 3) return order(a, b);
    if (r === 3) { a = new Uint8Array(a); b = new Uint8Array(b); }
    for (let i = 0; i < a.length && i < b.length; i++) { const x = r === 3 ? order(a[i], b[i]) : compareKeys(a[i], b[i]); if (x) return x; }
    return order(a.length, b.length);
  };

  const checkPath = (path) => {
    const valid = (p) => p === "" || p.split(".").every((x) => /^[\p{L}\p{Nl}$_][\p{L}\p{Nl}\p{Mn}\p{Mc}\p{Nd}\p{Pc}$]*$/u.test(x));
    if (path === null || path === undefined) return null;
    const out = Array.isArray(path) ? path.map(String) : String(path);
    if (Array.isArray(out) ? !out.length || !out.every(valid) : !valid(out)) idbError("SyntaxError", "The keyPath is not valid.");
    return out;
  };
  const follow = (value, path) => {
    if (Array.isArray(path)) { const out = path.map((p) => follow(value, p)); return out.includes(undefined) ? undefined : out; }
    if (path === "") return value;
    for (const part of path.split(".")) {
      if (value === null || value === undefined) return undefined;
      if (part !== "length" || (typeof value !== "string" && !Array.isArray(value))) if (typeof value !== "object" || !Object.hasOwn(value, part)) return isA(value, "Blob") && ["size", "type"].includes(part) ? value[part] : undefined;
      value = value[part];
    }
    return value;
  };

  class IDBKeyRange {
    constructor() { if (!mayMakeDatabase) throw new TypeError("Illegal constructor"); }
    get lower() { return this[slot].lower; }
    get upper() { return this[slot].upper; }
    get lowerOpen() { return this[slot].lowerOpen; }
    get upperOpen() { return this[slot].upperOpen; }
    includes(key) { return inRange(this[slot], validKey(key)); }
    static only(v) { const k = validKey(v); return makeIdb(IDBKeyRange, { lower: k, upper: k, lowerOpen: false, upperOpen: false }); }
    static lowerBound(v, open = false) { return makeIdb(IDBKeyRange, { lower: validKey(v), upper: undefined, lowerOpen: !!open, upperOpen: true }); }
    static upperBound(v, open = false) { return makeIdb(IDBKeyRange, { lower: undefined, upper: validKey(v), lowerOpen: true, upperOpen: !!open }); }
    static bound(a, b, lowerOpen = false, upperOpen = false) {
      const lower = validKey(a), upper = validKey(b), d = compareKeys(lower, upper);
      if (d > 0 || (d === 0 && (lowerOpen || upperOpen))) idbError("DataError", "The lower key is greater than the upper key.");
      return makeIdb(IDBKeyRange, { lower, upper, lowerOpen: !!lowerOpen, upperOpen: !!upperOpen });
    }
  }
  tag(IDBKeyRange);
  const everything = { lower: undefined, upper: undefined, lowerOpen: true, upperOpen: true };
  const inRange = (r, key) => {
    if (r.lower !== undefined) { const d = compareKeys(key, r.lower); if (d < 0 || (d === 0 && r.lowerOpen)) return false; }
    if (r.upper !== undefined) { const d = compareKeys(key, r.upper); if (d > 0 || (d === 0 && r.upperOpen)) return false; }
    return true;
  };
  const toRange = (q, required) => {
    if (q instanceof IDBKeyRange) return q[slot];
    if (q === undefined || q === null) return required ? idbError("DataError", "No key or key range specified.") : everything;
    const k = validKey(q);
    return { lower: k, upper: k, lowerOpen: false, upperOpen: false };
  };

  const firstAt = (list, key, after) => {
    let from = 0, to = list.length;
    while (from < to) { const i = (from + to) >> 1, d = compareKeys(list[i].key, key); if (d < 0 || (after && d === 0)) from = i + 1; else to = i; }
    return from;
  };
  const within = (list, r) => list.slice(r.lower === undefined ? 0 : firstAt(list, r.lower, r.lowerOpen), r.upper === undefined ? list.length : firstAt(list, r.upper, !r.upperOpen));
  const indexKeys = (index, value) => {
    const found = follow(value, index.keyPath);
    if (index.multiEntry && Array.isArray(found)) {
      const keys = [];
      for (const x of found) { const k = toKey(x); if (k !== undefined && !keys.some((o) => compareKeys(o, k) === 0)) keys.push(k); }
      return keys;
    }
    const k = toKey(found);
    return k === undefined ? [] : [k];
  };
  const entriesOf = (source) => {
    const { store, index } = source;
    if (!index) return store.records;
    if (index.from !== store.records || index.revision !== store.revision) {
      index.list = store.records.flatMap((r) => indexKeys(index, r.value).map((key) => ({ key, primaryKey: r.key, value: r.value })));
      index.list.sort((a, b) => compareKeys(a.key, b.key) || compareKeys(a.primaryKey, b.primaryKey));
      index.from = store.records; index.revision = store.revision;
    }
    return index.list;
  };

  const databases = () => host.databases();
  const isWaiting = (t) => t.state === "waiting" && t.isLive();
  const schedule = (data) => {
    data.transactions = data.transactions.filter((t) => t.state !== "finished" && (t.isLive() || (t.state === "running" && t.undo(), false)));
    const held = [];
    for (const t of data.transactions) {
      const blocked = held.some((o) => (o.mode !== "readonly" || t.mode !== "readonly") && o.scope.some((n) => t.scope.includes(n)));
      held.push(t);
      if (isWaiting(t) && !blocked) { t.state = "running"; t.wake(); }
    }
  };
  const fireAt = (path, type, init) => {
    const e = new Event(type, init);
    let stopped = false;
    const stop = e.stopPropagation;
    Object.defineProperty(e, "stopPropagation", { value() { stopped = true; stop.call(e); } });
    Object.defineProperty(e, "target", { value: path[0] });
    for (const o of path) { if (stopped) break; o.dispatchEvent(e); if (!init?.bubbles) break; }
    return e;
  };

  class IDBRequest extends idbBase(EventTarget) {
    get result() { return this[slot].done ? this[slot].result : idbError("InvalidStateError", "The request has not finished."); }
    get error() { return this[slot].done ? this[slot].error : idbError("InvalidStateError", "The request has not finished."); }
    get source() { return this[slot].source; }
    get transaction() { return this[slot].transaction; }
    get readyState() { return this[slot].done ? "done" : "pending"; }
  }
  handler(IDBRequest, "success", "error");
  tag(IDBRequest);
  class IDBOpenDBRequest extends IDBRequest {}
  handler(IDBOpenDBRequest, "blocked", "upgradeneeded");
  tag(IDBOpenDBRequest);
  class IDBVersionChangeEvent extends Event {
    constructor(type, init = {}) { super(type, init); this.oldVersion = init.oldVersion ?? 0; this.newVersion = init.newVersion ?? null; }
  }
  tag(IDBVersionChangeEvent);

  class IDBTransaction extends idbBase(EventTarget) {
    get db() { return this[slot].db; }
    get mode() { return this[slot].mode; }
    get durability() { return "default"; }
    get error() { return this[slot].error; }
    get objectStoreNames() { return nameList(this[slot].mode === "versionchange" ? this[slot].data.stores.keys() : this[slot].scope); }
    objectStore(name) {
      const t = this[slot];
      if (t.state === "finished") idbError("InvalidStateError", "The transaction has finished.");
      const store = t.data.stores.get(String(name));
      if (!store || (t.mode !== "versionchange" && !t.scope.includes(String(name)))) idbError("NotFoundError", "The specified object store was not found.");
      return storeObject(this, store);
    }
    abort() { if (this[slot].state === "finished" || this[slot].committing) idbError("InvalidStateError", "The transaction has finished."); this[slot].abort(null); }
    commit() { const t = this[slot]; if (!t.active) idbError("InvalidStateError", "The transaction is not active."); t.active = false; t.committing = true; }
  }
  handler(IDBTransaction, "abort", "complete", "error");
  tag(IDBTransaction);
  const storeObject = (transaction, store) => {
    const t = transaction[slot];
    if (!t.objects.has(store)) t.objects.set(store, makeIdb(IDBObjectStore, { transaction, store }));
    return t.objects.get(store);
  };

  const beginTransaction = (db, data, scope, mode, finished) => {
    const saved = new Map();
    const t = {
      db, data, scope, mode, state: "waiting", active: true, committing: false, error: null, queue: [], objects: new Map(), object: null,
      isLive: () => host.isLive(window),
      wake: () => host.task(step),
      touch(store) { if (!saved.has(store)) saved.set(store, { records: store.records.slice(), next: store.next, name: store.name, indexes: new Map(store.indexes) }); store.revision++; },
      undo() {
        for (const [store, old] of saved) { Object.assign(store, old); store.revision++; }
        if (t.before) { data.stores = t.before.stores; data.version = t.before.version; }
      },
      abort(error) {
        if (t.state === "finished") return;
        t.error = error; t.active = false;
        t.undo();
        t.state = "finished";
        for (const r of t.queue.splice(0)) host.task(() => { Object.assign(r.request[slot], { done: true, result: undefined, error: new DOMException("The transaction was aborted.", "AbortError") }); fireAt([r.request, t.object, db], "error", { bubbles: true, cancelable: true }); });
        host.task(() => { fireAt([t.object, db], "abort", { bubbles: true }); schedule(data); finished?.(false); });
      },
      request(source, work, request = makeIdb(IDBRequest, { source, transaction: t.object, done: false, error: null })) {
        if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
        request[slot].done = false;
        t.queue.push({ request, work });
        return request;
      },
    };
    if (mode === "versionchange") t.before = { stores: new Map(data.stores), version: data.version };
    t.object = makeIdb(IDBTransaction, t);
    const step = () => {
      if (t.state !== "running") return;
      const next = t.queue.shift();
      if (!next) {
        t.active = false; t.state = "finished";
        host.task(() => { fireAt([t.object], "complete"); schedule(data); finished?.(true); });
        return;
      }
      const r = next.request, s = r[slot];
      let failure = null;
      try { s.result = next.work(); s.error = null; } catch (e) { failure = e; s.result = undefined; s.error = e; }
      s.done = true;
      if (!t.committing) t.active = true;
      const threw = [];
      const event = fireAt([r, t.object, db], failure ? "error" : "success", failure ? { bubbles: true, cancelable: true } : undefined, threw);
      if (failure && !event.defaultPrevented) return t.abort(failure);
      if (t.state === "running") host.task(step);
    };
    data.transactions.push(t);
    if (mode !== "versionchange") { host.task(() => { if (t.state === "waiting") schedule(data); }); }
    return t;
  };

  const writable = (o) => {
    const t = o[slot].transaction[slot];
    checkAlive(o);
    if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
    if (t.mode === "readonly") idbError("ReadOnlyError", "The transaction is read-only.");
    return t;
  };
  const readable = (o) => {
    const t = o[slot].transaction[slot];
    checkAlive(o);
    if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
    return t;
  };
  const upgrading = (o) => {
    const t = o[slot].transaction[slot];
    if (t.mode !== "versionchange") idbError("InvalidStateError", "The database is not running a version change transaction.");
    checkAlive(o);
    if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
    return t;
  };
  const checkAlive = (o) => {
    const { store, index, transaction } = o[slot], { data } = transaction[slot];
    if (data.stores.get(store.name) !== store || (index && store.indexes.get(index.name) !== index)) idbError("InvalidStateError", "The object store or index has been deleted.");
  };
  const removeRange = (t, store, r) => { t.touch(store); const gone = within(store.records, r); if (gone.length) store.records.splice(firstAt(store.records, gone[0].key, false), gone.length); };
  const putRecord = (t, store, key, value, overwrite) => {
    t.touch(store);
    const { records } = store;
    if (key === undefined) {
      if (store.next > 2 ** 53) idbError("ConstraintError", "The key generator has reached its limit.");
      key = store.next++;
      if (store.keyPath !== null) {
        const parts = store.keyPath.split("."), last = parts.pop();
        let o = value;
        for (const p of parts) o = Object.hasOwn(o, p) ? o[p] : (o[p] = {});
        o[last] = key;
      }
    } else if (store.autoIncrement && typeof key === "number" && key >= store.next) store.next = Math.floor(Math.min(key, 2 ** 53)) + 1;
    const at = firstAt(records, key, false), exists = at < records.length && compareKeys(records[at].key, key) === 0;
    if (exists && !overwrite) idbError("ConstraintError", "Key already exists in the object store.");
    for (const index of store.indexes.values()) if (index.unique) for (const k of indexKeys(index, value)) {
      const list = entriesOf({ store, index }), i = firstAt(list, k, false);
      if (i < list.length && compareKeys(list[i].key, k) === 0 && compareKeys(list[i].primaryKey, key) !== 0) idbError("ConstraintError", "A uniqueness requirement of an index was not met.");
    }
    records.splice(at, exists ? 1 : 0, { key, value });
    store.revision++;
    return clone(key);
  };
  const store = (o, value, key, overwrite) => {
    const t = writable(o), s = o[slot].store;
    if (key !== undefined && s.keyPath !== null) idbError("DataError", "The object store uses in-line keys and the key parameter was provided.");
    if (key === undefined && s.keyPath === null && !s.autoIncrement) idbError("DataError", "The object store uses out-of-line keys and has no key generator and the key parameter was not provided.");
    if (key !== undefined) key = validKey(key);
    t.active = false;
    let copy;
    try { copy = clone(value); } finally { t.active = true; }
    if (s.keyPath !== null) {
      const found = follow(copy, s.keyPath);
      if (found !== undefined) key = validKey(found);
      else if (!s.autoIncrement || typeof copy !== "object" || copy === null) idbError("DataError", "Evaluating the object store's key path did not yield a value.");
    }
    return t.request(o, () => putRecord(t, s, key, copy, overwrite));
  };
  const many = (o, query, count, pick) => {
    const t = readable(o), r = toRange(query);
    return t.request(o, () => { const list = within(entriesOf(o[slot]), r); return (count ? list.slice(0, count >>> 0) : list).map(pick); });
  };
  const first = (o, query, pick) => { const t = readable(o), r = toRange(query, true); return t.request(o, () => { const [x] = within(entriesOf(o[slot]), r); return x && pick(x); }); };
  const primaryOf = (x) => clone(x.primaryKey ?? x.key), valueOf = (x) => clone(x.value);

  const cursorSteps = ["next", "nextunique", "prev", "prevunique"];
  const openCursor = (o, query, direction, withValue) => {
    const t = readable(o), range = toRange(query);
    if (!cursorSteps.includes(direction)) throw new TypeError(`The provided value '${direction}' is not a valid enum value of type IDBCursorDirection.`);
    const c = { source: o, range, direction, position: null, request: null, ready: false, object: null, withValue };
    c.object = makeIdb(withValue ? IDBCursorWithValue : IDBCursor, c);
    c.request = t.request(o, () => moveCursor(c, 1));
    return c.request;
  };
  const moveCursor = (c, count, key, primaryKey) => {
    const back = c.direction.startsWith("prev"), unique = c.direction.endsWith("unique"), sign = back ? -1 : 1;
    const primary = (x) => x.primaryKey ?? x.key;
    const list = within(entriesOf(c.source[slot]), c.range);
    if (back) list.reverse();
    let i = 0;
    for (; count > 0; count--) {
      const at = c.position;
      while (i < list.length) {
        const x = list[i];
        const d = at ? sign * compareKeys(x.key, at.key) : 1;
        const passed = d > 0 || (d === 0 && !unique && sign * compareKeys(primary(x), primary(at)) > 0);
        const wanted = key === undefined ? 1 : sign * compareKeys(x.key, key);
        if (passed && wanted >= 0 && (primaryKey === undefined || wanted > 0 || sign * compareKeys(primary(x), primaryKey) >= 0)) break;
        i++;
      }
      if (i >= list.length) { c.position = null; c.ready = false; return null; }
      c.position = list[i];
      if (c.direction === "prevunique") while (i + 1 < list.length && compareKeys(list[i + 1].key, c.position.key) === 0) c.position = list[++i];
    }
    c.ready = true;
    c.key = clone(c.position.key); c.primaryKey = primaryOf(c.position);
    if (c.withValue) c.value = valueOf(c.position);
    return c.object;
  };
  const advanceCursor = (o, ...how) => { const c = o[slot], t = c.source[slot].transaction[slot]; c.ready = false; t.request(c.source, () => moveCursor(c, ...how), c.request); };
  const readyCursor = (o) => { readable(o[slot].source); if (!o[slot].ready) idbError("InvalidStateError", "The cursor is being iterated or has iterated past its end."); return o[slot]; };
  class IDBCursor extends idbBase(Object) {
    get source() { return this[slot].source; }
    get direction() { return this[slot].direction; }
    get key() { return this[slot].key; }
    get primaryKey() { return this[slot].primaryKey; }
    get request() { return this[slot].request; }
    advance(n) { if (!(n >= 1)) throw new TypeError("A count argument with value 0 (zero) was supplied, must be greater than 0."); readyCursor(this); advanceCursor(this, Math.floor(n)); }
    continue(key) {
      const c = readyCursor(this);
      if (key !== undefined) { key = validKey(key); if (compareKeys(key, c.position.key) * (c.direction.startsWith("prev") ? -1 : 1) <= 0) idbError("DataError", "The parameter is not beyond this cursor's position."); }
      advanceCursor(this, 1, key);
    }
    continuePrimaryKey(key, primaryKey) {
      const c = readyCursor(this);
      if (!c.source[slot].index || c.direction.endsWith("unique")) idbError("InvalidAccessError", "The cursor's source is not an index or its direction is unique.");
      key = validKey(key); primaryKey = validKey(primaryKey);
      const d = (compareKeys(key, c.position.key) || compareKeys(primaryKey, c.position.primaryKey)) * (c.direction === "prev" ? -1 : 1);
      if (d <= 0) idbError("DataError", "The parameter is not beyond this cursor's position.");
      advanceCursor(this, 1, key, primaryKey);
    }
    update(value) {
      const c = this[slot], t = writable(c.source), s = c.source[slot].store;
      readyCursor(this);
      if (!c.withValue) idbError("InvalidStateError", "The cursor is a key cursor.");
      const copy = clone(value), key = c.position.primaryKey ?? c.position.key;
      if (s.keyPath !== null) { const found = toKey(follow(copy, s.keyPath)); if (found === undefined || compareKeys(found, key) !== 0) idbError("DataError", "The effective object store of this cursor uses in-line keys and evaluating the key path results in a different value than the cursor's effective key."); }
      return t.request(this, () => putRecord(t, s, key, copy, true));
    }
    delete() {
      const c = this[slot], t = writable(c.source);
      readyCursor(this);
      if (!c.withValue) idbError("InvalidStateError", "The cursor is a key cursor.");
      const key = c.position.primaryKey ?? c.position.key;
      return t.request(this, () => removeRange(t, c.source[slot].store, { lower: key, upper: key, lowerOpen: false, upperOpen: false }));
    }
  }
  tag(IDBCursor);
  class IDBCursorWithValue extends IDBCursor { get value() { return this[slot].value; } }
  tag(IDBCursorWithValue);

  const reading = {
    get(q) { return first(this, q, valueOf); },
    getKey(q) { return first(this, q, primaryOf); },
    getAll(q, count) { return many(this, q, count, valueOf); },
    getAllKeys(q, count) { return many(this, q, count, primaryOf); },
    count(q) { const t = readable(this), r = toRange(q); return t.request(this, () => within(entriesOf(this[slot]), r).length); },
    openCursor(q, direction = "next") { return openCursor(this, q, direction, true); },
    openKeyCursor(q, direction = "next") { return openCursor(this, q, direction, false); },
  };
  class IDBIndex extends idbBase(Object) {
    get name() { return this[slot].index.name; }
    set name(v) {
      const t = upgrading(this), { store: s, index } = this[slot];
      v = String(v);
      if (v === index.name) return;
      if (s.indexes.has(v)) idbError("ConstraintError", "An index with the specified name already exists.");
      t.touch(s); s.indexes.delete(index.name); index.name = v; s.indexes.set(v, index);
    }
    get objectStore() { return storeObject(this[slot].transaction, this[slot].store); }
    get keyPath() { return this[slot].index.keyPath; }
    get multiEntry() { return this[slot].index.multiEntry; }
    get unique() { return this[slot].index.unique; }
  }
  class IDBObjectStore extends idbBase(Object) {
    get name() { return this[slot].store.name; }
    set name(v) {
      const t = upgrading(this), s = this[slot].store;
      v = String(v);
      if (v === s.name) return;
      if (t.data.stores.has(v)) idbError("ConstraintError", "An object store with the specified name already exists.");
      t.touch(s); t.data.stores.delete(s.name); s.name = v; t.data.stores.set(v, s);
    }
    get keyPath() { return this[slot].store.keyPath; }
    get autoIncrement() { return this[slot].store.autoIncrement; }
    get indexNames() { return nameList(this[slot].store.indexes.keys()); }
    get transaction() { return this[slot].transaction; }
    add(value, key) { return store(this, value, key, false); }
    put(value, key) { return store(this, value, key, true); }
    delete(q) { const t = writable(this), r = toRange(q, true); return t.request(this, () => removeRange(t, this[slot].store, r)); }
    clear() { const t = writable(this); return t.request(this, () => removeRange(t, this[slot].store, everything)); }
    index(name) {
      const { transaction, store: s } = this[slot], t = transaction[slot];
      if (t.state === "finished") idbError("InvalidStateError", "The transaction has finished.");
      checkAlive(this);
      const index = s.indexes.get(String(name)) ?? idbError("NotFoundError", "The specified index was not found.");
      if (!t.objects.has(index)) t.objects.set(index, makeIdb(IDBIndex, { transaction, store: s, index }));
      return t.objects.get(index);
    }
    createIndex(name, keyPath, options = {}) {
      const t = upgrading(this), s = this[slot].store;
      name = String(name);
      if (s.indexes.has(name)) idbError("ConstraintError", "An index with the specified name already exists.");
      keyPath = checkPath(keyPath);
      if (Array.isArray(keyPath) && options?.multiEntry) idbError("InvalidAccessError", "The keyPath argument was an array and the multiEntry option is true.");
      const index = { name, keyPath, unique: !!options?.unique, multiEntry: !!options?.multiEntry };
      t.touch(s); s.indexes.set(name, index);
      if (index.unique) t.request(this, () => { const l = entriesOf({ store: s, index }); if (l.some((x, i) => i && compareKeys(l[i - 1].key, x.key) === 0)) t.abort(new DOMException("Unable to add key to index: at least one key does not satisfy the uniqueness requirements.", "ConstraintError")); });
      return this.index(name);
    }
    deleteIndex(name) {
      const t = upgrading(this), s = this[slot].store;
      if (!s.indexes.has(String(name))) idbError("NotFoundError", "The specified index was not found.");
      t.touch(s); s.indexes.delete(String(name));
    }
  }
  for (const c of [IDBIndex, IDBObjectStore]) { for (const k in reading) Object.defineProperty(c.prototype, k, { value: reading[k], writable: true, configurable: true, enumerable: true }); tag(c); }

  class IDBDatabase extends idbBase(EventTarget) {
    get name() { return this[slot].data.name; }
    get version() { return this[slot].version; }
    get objectStoreNames() { return nameList(this[slot].data.stores.keys()); }
    transaction(names, mode = "readonly") {
      const { data, closing, upgrade } = this[slot];
      if (closing || (upgrade && upgrade.state !== "finished")) idbError("InvalidStateError", closing ? "The database connection is closing." : "A version change transaction is running.");
      const scope = [...new Set(typeof names === "object" && names?.[Symbol.iterator] ? [...names].map(String) : [String(names)])];
      if (scope.some((n) => !data.stores.has(n))) idbError("NotFoundError", "One of the specified object stores was not found.");
      if (!scope.length) idbError("InvalidAccessError", "The storeNames parameter was empty.");
      if (mode !== "readonly" && mode !== "readwrite") throw new TypeError(`The provided value '${mode}' is not a valid enum value of type IDBTransactionMode.`);
      return beginTransaction(this, data, scope, mode).object;
    }
    createObjectStore(name, options = {}) {
      const t = this[slot].upgrade, { data } = this[slot];
      if (!t || t.state === "finished") idbError("InvalidStateError", "The database is not running a version change transaction.");
      if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
      const keyPath = checkPath(options?.keyPath), autoIncrement = !!options?.autoIncrement;
      name = String(name);
      if (data.stores.has(name)) idbError("ConstraintError", "An object store with the specified name already exists.");
      if (autoIncrement && (keyPath === "" || Array.isArray(keyPath))) idbError("InvalidAccessError", "The autoIncrement option was set but the keyPath option was empty or an array.");
      const s = { name, keyPath, autoIncrement, next: 1, records: [], indexes: new Map(), revision: 0 };
      data.stores.set(name, s);
      return storeObject(t.object, s);
    }
    deleteObjectStore(name) {
      const t = this[slot].upgrade, { data } = this[slot];
      if (!t || t.state === "finished") idbError("InvalidStateError", "The database is not running a version change transaction.");
      if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
      if (!data.stores.delete(String(name))) idbError("NotFoundError", "The specified object store was not found.");
    }
    close() { const s = this[slot]; if (s.closing) return; s.closing = true; wakeDatabase(s.data); }
  }
  handler(IDBDatabase, "abort", "close", "error", "versionchange");
  tag(IDBDatabase);
  const openConnections = (data) => (data.connections = data.connections.filter((c) => c.isLive() && !(c.closing && !data.transactions.some((t) => t.db === c.object && t.state !== "finished" && t.isLive()))));
  const wakeDatabase = (data) => host.task(() => runOpen(data));
  const runOpen = (data) => {
    data.waiting = data.waiting.filter((w) => w.isLive());
    if (data.busy && !data.busy()) data.busy = null;
    if (!data.busy && data.waiting.length) data.waiting[0].run();
  };
  const enqueueOpen = (data, run) => {
    const entry = { isLive: () => host.isLive(window), run, asked: false };
    data.waiting.push(entry);
    host.task(() => runOpen(data));
    const done = () => { data.waiting = data.waiting.filter((w) => w !== entry); data.busy = null; for (const w of data.waiting) { w.run === run || host.task(() => runOpen(data)); break; } };
    return { entry, done };
  };
  const clearWay = (data, entry, request, newVersion) => {
    const others = openConnections(data);
    if (!others.length) return true;
    if (!entry.asked) {
      entry.asked = true;
      for (const c of others) if (!c.closing) c.versionChange(data.version, newVersion);
      host.task(() => { if (openConnections(data).length) request.dispatchEvent(new IDBVersionChangeEvent("blocked", { oldVersion: data.version, newVersion })); else runOpen(data); });
    }
    return false;
  };
  const settle = (request, result, error, event) => { Object.assign(request[slot], { done: true, result, error }); request.dispatchEvent(event ?? new Event(error ? "error" : "success", error ? { bubbles: true, cancelable: true } : undefined)); };
  const checkOrigin = () => { if (location.origin === "null" && location.protocol !== "file:") idbError("SecurityError", "The database cannot be used from an opaque origin."); };
  class IDBFactory extends idbBase(Object) {
    open(name, version) {
      if (version !== undefined) { version = Math.trunc(Number(version)); if (!(version >= 1 && version <= Number.MAX_SAFE_INTEGER)) throw new TypeError("The version provided must not be 0 or negative."); }
      checkOrigin();
      name = String(name);
      const all = databases(), request = makeIdb(IDBOpenDBRequest, { source: null, transaction: null, done: false, error: null });
      if (!all.has(name)) all.set(name, { name, version: 0, stores: new Map(), connections: [], transactions: [], waiting: [], busy: null });
      const data = all.get(name);
      const { entry, done } = enqueueOpen(data, () => {
        const wanted = version ?? (data.version || 1);
        if (wanted < data.version) { done(); return settle(request, undefined, new DOMException(`The requested version (${wanted}) is less than the existing version (${data.version}).`, "VersionError")); }
        if (wanted > data.version && !clearWay(data, entry, request, wanted)) return;
        all.set(name, data);
        const c = { data, version: wanted, closing: false, upgrade: null, object: null, isLive: () => host.isLive(window), versionChange: (oldVersion, newVersion) => host.task(() => { if (!c.closing) c.object.dispatchEvent(new IDBVersionChangeEvent("versionchange", { oldVersion, newVersion })); }) };
        const db = (c.object = makeIdb(IDBDatabase, c));
        data.connections.push(c);
        if (wanted === data.version) { done(); return settle(request, db, null); }
        const oldVersion = data.version;
        const t = (c.upgrade = beginTransaction(db, data, [], "versionchange", (ok) => {
          request[slot].transaction = null; c.upgrade = null;
          if (ok && !c.closing) { done(); return settle(request, db, null); }
          c.closing = true;
          if (!ok) c.version = oldVersion;
          if (!data.version) all.delete(name);
          done();
          settle(request, undefined, new DOMException("The connection was closed or the version change was aborted.", "AbortError"));
        }));
        data.busy = () => { if (t.isLive()) return true; t.undo(); t.state = "finished"; return false; };
        data.version = wanted;
        t.state = "running";
        request[slot].transaction = t.object;
        settle(request, db, null, new IDBVersionChangeEvent("upgradeneeded", { oldVersion, newVersion: wanted }));
        t.wake();
      });
      return request;
    }
    deleteDatabase(name) {
      checkOrigin();
      name = String(name);
      const all = databases(), request = makeIdb(IDBOpenDBRequest, { source: null, transaction: null, done: false, error: null });
      const data = all.get(name) ?? { name, version: 0, stores: new Map(), connections: [], transactions: [], waiting: [], busy: null };
      const { entry, done } = enqueueOpen(data, () => {
        if (!clearWay(data, entry, request, null)) return;
        const oldVersion = data.version;
        data.stores = new Map(); data.version = 0;
        if (data.waiting.length < 2) all.delete(name);
        done();
        settle(request, undefined, null, new IDBVersionChangeEvent("success", { oldVersion, newVersion: null }));
      });
      return request;
    }
    async databases() { return [...databases().values()].filter((d) => d.version).map(({ name, version }) => ({ name, version })); }
    cmp(a, b) { return compareKeys(validKey(a), validKey(b)); }
  }
  tag(IDBFactory);
  const factory = makeIdb(IDBFactory, null);
  Object.defineProperty(window, "indexedDB", { configurable: true, enumerable: true, get: () => factory });
  }

  return {
    clone, history, loadMedia, updateMedia, controlMedia,
    receive([data, origin, source, ports]) { window.dispatchEvent(new MessageEvent("message", { data, origin, source, ports: ports ? [...ports] : [] })); },
    animation(frames, options) {
      const duration = typeof options === "number" ? options : Number(options?.duration) || 0;
      const a = new EventTarget();
      let settle;
      const finish = () => { if (a.playState === "finished") return; a.playState = "finished"; a.onfinish?.(new Event("finish")); a.dispatchEvent(new Event("finish")); settle(a); };
      Object.assign(a, { playState: "running", currentTime: 0, effect: null, finished: new Promise((r) => (settle = r)), ready: Promise.resolve(), onfinish: null, oncancel: null, play() {}, pause() {}, reverse() {}, finish, cancel() { a.playState = "idle"; a.oncancel?.(new Event("cancel")); }, commitStyles() {}, persist() {} });
      setTimeout(finish, duration);
      return a;
    },
  };
})
