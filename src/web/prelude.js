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
    get length() { return host.historyLength(); }
    get state() { return host.historyState(); }
    get scrollRestoration() { return "auto"; }
    set scrollRestoration(v) {}
    pushState(state, title, url) { host.historyPush(clone(state), url, false); }
    replaceState(state, title, url) { host.historyPush(clone(state), url, true); }
    go(n = 0) { n ? host.historyGo(n) : host.reload(); }
    back() { host.historyGo(-1); }
    forward() { host.historyGo(1); }
  }
  tag(History);
  define("history", new History());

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
      if (v instanceof Date) return keep(new Date(v.getTime()));
      if (v instanceof RegExp) return keep(new RegExp(v.source, v.flags));
      if (v instanceof Map) { out = keep(new Map()); for (const [a, b] of [...v]) out.set(copy(a), copy(b)); return out; }
      if (v instanceof Set) { out = keep(new Set()); for (const a of [...v]) out.add(copy(a)); return out; }
      if (v instanceof ArrayBuffer) return keep(v.slice(0));
      if (ArrayBuffer.isView(v)) { const buffer = copy(v.buffer); return keep(new v.constructor(buffer, v.byteOffset, v instanceof DataView ? v.byteLength : v.length)); }
      if (v instanceof Error) { out = keep(new (window[v.name] ?? Error)(v.message)); out.stack = v.stack; return out; }
      if (v instanceof Boolean || v instanceof Number || v instanceof String) return keep(Object(v.valueOf()));
      if (v instanceof Blob) return keep(v);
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
  class Body {
    #used = false;
    get bodyUsed() { return this.#used; }
    get body() { return null; }
    async #take() { if (this.#used) throw new TypeError("body stream already read"); this.#used = true; return this._body === null ? new Uint8Array(0) : bytesOf(this._body); }
    async text() { return host.decode(await this.#take()); }
    async json() { return JSON.parse(host.decode(await this.#take())); }
    async arrayBuffer() { return (await this.#take()).slice().buffer; }
    async bytes() { return (await this.#take()).slice(); }
    async blob() { return new Blob([await this.#take()], { type: this.headers.get("content-type") ?? "" }); }
  }
  class Request extends Body {
    constructor(input, init = {}) {
      super();
      const from = input instanceof Request ? input : null;
      this.url = from ? from.url : new URL(String(input), host.baseUrl()).href;
      this.method = String(init.method ?? from?.method ?? "GET").toUpperCase();
      this.headers = new Headers(init.headers ?? from?.headers);
      this.signal = init.signal ?? from?.signal ?? new AbortSignal();
      this.credentials = init.credentials ?? "same-origin"; this.mode = init.mode ?? "cors"; this.cache = init.cache ?? "default";
      this.redirect = init.redirect ?? "follow"; this.referrer = "about:client"; this.integrity = "";
      this._body = init.body !== undefined ? encodeBody(init.body, this.headers) : from?._body ?? null;
    }
    clone() { return new Request(this); }
  }
  tag(Request);
  class Response extends Body {
    constructor(body = null, init = {}) {
      super();
      this.status = init.status ?? 200; this.statusText = init.statusText ?? ""; this.headers = new Headers(init.headers);
      this.type = "default"; this.url = ""; this.redirected = false;
      this._body = encodeBody(body, this.headers);
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    clone() { const r = new Response(null, this); r._body = this._body; r.url = this.url; return r; }
    static json(data, init) { const r = new Response(JSON.stringify(data), init); r.headers.set("content-type", "application/json"); return r; }
    static error() { return new Response(null, { status: 0 }); }
  }
  tag(Response);
  const parseHeaders = (text) => text.split("\r\n").filter(Boolean).map((l) => { const i = l.indexOf(": "); return [l.slice(0, i), l.slice(i + 2)]; });
  define("fetch", function fetch(input, init) {
    return new Promise((resolve, reject) => {
      const r = new Request(input, init);
      if (r.signal.aborted) return reject(r.signal.reason);
      r.signal.addEventListener("abort", () => reject(r.signal.reason));
      host.request(r.method, r.url, flatten(r.headers), r._body, (result) => {
        if (!result[0]) return reject(new TypeError("Failed to fetch"));
        const out = new Response(null, { status: result[1] || 200, headers: parseHeaders(result[3]) });
        if (!out.headers.has("content-type") && result[4]) out.headers.set("content-type", result[4]);
        out._body = result[5]; out.url = result[2]; out.type = "basic";
        resolve(out);
      });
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
      });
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

  class Navigator {
    get userAgent() { return "Mozilla/5.0 (X11; Linux x86_64)"; }
    get appVersion() { return "5.0 (X11; Linux x86_64)"; }
    get appName() { return "Netscape"; }
    get appCodeName() { return "Mozilla"; }
    get product() { return "Gecko"; }
    get platform() { return "Linux x86_64"; }
    get vendor() { return ""; }
    get language() { return "en-US"; }
    get languages() { return ["en-US", "en"]; }
    get onLine() { return true; }
    get cookieEnabled() { return true; }
    get hardwareConcurrency() { return 4; }
    get maxTouchPoints() { return 0; }
    get plugins() { return []; }
    get mimeTypes() { return []; }
    get doNotTrack() { return null; }
    get webdriver() { return false; }
    get clipboard() { return { writeText: async () => {}, readText: async () => "" }; }
    sendBeacon(url, body) { fetch(url, { method: "POST", body }).catch(() => {}); return true; }
    javaEnabled() { return false; }
    vibrate() { return false; }
  }
  tag(Navigator);
  define("navigator", new Navigator());
  define("clientInformation", navigator);
  define("screen", { get width() { return top.innerWidth; }, get height() { return top.innerHeight; }, get availWidth() { return top.innerWidth; }, get availHeight() { return top.innerHeight; }, availLeft: 0, availTop: 0, colorDepth: 24, pixelDepth: 24, orientation: { type: "landscape-primary", angle: 0, addEventListener() {}, removeEventListener() {} } });
  define("visualViewport", Object.assign(new EventTarget(), { offsetLeft: 0, offsetTop: 0, pageLeft: 0, pageTop: 0, scale: 1 }));
  for (const [k, from] of [["width", "innerWidth"], ["height", "innerHeight"]]) Object.defineProperty(visualViewport, k, { get: () => window[from] });
  define("name", ""); define("status", ""); define("closed", false); define("isSecureContext", true); define("crossOriginIsolated", false); define("event", undefined);
  Object.defineProperty(window, "origin", { configurable: true, get: () => location.origin });
  const bar = () => ({ visible: true });
  for (const n of ["locationbar", "menubar", "personalbar", "scrollbars", "statusbar", "toolbar"]) define(n, bar());

  const digits = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));
  define("crypto", {
    getRandomValues: host.random,
    randomUUID() { const b = host.random(new Uint8Array(16)); b[6] = (b[6] & 15) | 64; b[8] = (b[8] & 63) | 128; const h = [...b].map((x) => digits[x]).join(""); return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`; },
  });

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
  // Media elements of a browser that supports no format: whatever they are given fails to load.
  class MediaError { constructor(code, message) { this.code = code; this.message = message; } }
  tag(MediaError);
  class TimeRanges {
    get length() { return 0; }
    start() { throw new DOMException("The index provided is greater than or equal to the maximum bound (0).", "IndexSizeError"); }
    end() { return this.start(); }
  }
  tag(TimeRanges);
  const media = new WeakMap();
  const mediaOf = (e) => {
    if (!(e instanceof HTMLMediaElement)) throw new TypeError("Illegal invocation");
    if (!media.has(e)) media.set(e, { error: null, networkState: 0, currentSrc: "", volume: 1, muted: e.hasAttribute("muted"), playbackRate: 1, defaultPlaybackRate: 1, preservesPitch: true, currentTime: 0, srcObject: null, loads: 0 });
    return media.get(e);
  };
  const loadMedia = (e) => {
    const m = mediaOf(e), source = e.getAttribute("src") ?? e.querySelector("source[src]")?.getAttribute("src") ?? null, load = ++m.loads;
    m.error = null; m.networkState = 0; m.currentSrc = "";
    if (source === null && !m.srcObject) return;
    m.networkState = 3;
    if (source !== null) try { m.currentSrc = new URL(source, host.baseUrl()).href; } catch {}
    host.task(() => {
      if (load !== m.loads) return;
      m.error = new MediaError(4, "MEDIA_ELEMENT_ERROR: Format error");
      e.dispatchEvent(new Event("error"));
    });
  };
  const members = (c, list) => { for (const [k, d] of Object.entries(Object.getOwnPropertyDescriptors(list))) Object.defineProperty(c.prototype, k, { ...d, enumerable: true }); };
  members(HTMLMediaElement, {
    canPlayType() { return ""; },
    load() { loadMedia(this); },
    play() {
      const m = mediaOf(this);
      if (m.networkState === 0) loadMedia(this);
      return m.networkState === 3 ? Promise.reject(new DOMException("Failed to load because no supported source was found.", "NotSupportedError")) : new Promise(() => {});
    },
    pause() { mediaOf(this); },
    fastSeek(t) { this.currentTime = t; },
    get paused() { return true; }, get ended() { return false; }, get seeking() { return false; },
    get duration() { return NaN; }, get readyState() { return 0; },
    get buffered() { return new TimeRanges(); }, get played() { return new TimeRanges(); }, get seekable() { return new TimeRanges(); },
    get volume() { return mediaOf(this).volume; },
    set volume(v) {
      v = Number(v);
      if (!(v >= 0 && v <= 1)) throw new DOMException(`The volume provided (${v}) is outside the range [0, 1].`, "IndexSizeError");
      const m = mediaOf(this);
      if (m.volume !== v) { m.volume = v; host.task(() => this.dispatchEvent(new Event("volumechange"))); }
    },
    get muted() { return mediaOf(this).muted; },
    set muted(v) { const m = mediaOf(this); if (m.muted !== !!v) { m.muted = !!v; host.task(() => this.dispatchEvent(new Event("volumechange"))); } },
    get srcObject() { return mediaOf(this).srcObject; },
    set srcObject(v) { mediaOf(this).srcObject = v ?? null; loadMedia(this); },
    get preload() { return this.getAttribute("preload") ?? "metadata"; }, set preload(v) { this.setAttribute("preload", v); },
  });
  for (const k of ["error", "networkState", "currentSrc"]) Object.defineProperty(HTMLMediaElement.prototype, k, { configurable: true, enumerable: true, get() { return mediaOf(this)[k]; } });
  for (const k of ["currentTime", "playbackRate", "defaultPlaybackRate"]) Object.defineProperty(HTMLMediaElement.prototype, k, { configurable: true, enumerable: true, get() { return mediaOf(this)[k]; }, set(v) { mediaOf(this)[k] = Number(v); } });
  Object.defineProperty(HTMLMediaElement.prototype, "preservesPitch", { configurable: true, enumerable: true, get() { return mediaOf(this).preservesPitch; }, set(v) { mediaOf(this).preservesPitch = !!v; } });
  for (const [c, k, name] of [[HTMLMediaElement, "autoplay"], [HTMLMediaElement, "loop"], [HTMLMediaElement, "controls"], [HTMLMediaElement, "defaultMuted", "muted"], [HTMLVideoElement, "playsInline", "playsinline"]]) {
    Object.defineProperty(c.prototype, k, { configurable: true, enumerable: true, get() { return this.hasAttribute(name ?? k); }, set(v) { this.toggleAttribute(name ?? k, !!v); } });
  }
  for (const [k, v] of Object.entries({ NETWORK_EMPTY: 0, NETWORK_IDLE: 1, NETWORK_LOADING: 2, NETWORK_NO_SOURCE: 3, HAVE_NOTHING: 0, HAVE_METADATA: 1, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA: 4 })) {
    for (const o of [HTMLMediaElement, HTMLMediaElement.prototype]) Object.defineProperty(o, k, { value: v, enumerable: true });
  }
  members(HTMLVideoElement, {
    get videoWidth() { return 0; }, get videoHeight() { return 0; },
    get poster() { const p = this.getAttribute("poster"); if (!p) return ""; try { return new URL(p, host.baseUrl()).href; } catch { return p; } },
    set poster(v) { this.setAttribute("poster", v); },
  });
  define("Audio", function Audio(src) { const a = document.createElement("audio"); a.preload = "auto"; if (src !== undefined) a.src = src; return a; });
  Image.prototype = HTMLImageElement.prototype; Option.prototype = HTMLOptionElement.prototype; Audio.prototype = HTMLAudioElement.prototype;

  tag(class DataTransfer {
    #data = new Map(); dropEffect = "none"; effectAllowed = "all"; files = []; items = [];
    get types() { return [...this.#data.keys()]; }
    getData(t) { return this.#data.get(t === "text" ? "text/plain" : t) ?? ""; }
    setData(t, v) { this.#data.set(t === "text" ? "text/plain" : t, String(v)); }
    clearData(t) { t ? this.#data.delete(t) : this.#data.clear(); }
    setDragImage() {}
  });

  return {
    clone,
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
