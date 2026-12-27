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

  const codes = { IndexSizeError: 1, HierarchyRequestError: 3, WrongDocumentError: 4, InvalidCharacterError: 5, NotFoundError: 8, NotSupportedError: 9, InUseAttributeError: 10, InvalidStateError: 11, SyntaxError: 12, InvalidModificationError: 13, NamespaceError: 14, InvalidAccessError: 15, SecurityError: 18, NetworkError: 19, AbortError: 20, QuotaExceededError: 22, TimeoutError: 23, DataCloneError: 25 };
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
      if (isA(v, "ImageData")) return keep(new ImageData(new Uint8ClampedArray(v.data), v.width, v.height));
      if (v instanceof Error || Object.prototype.toString.call(v) === "[object Error]") { out = keep(new (window[v.name] ?? Error)(v.message)); out.stack = v.stack; return out; }
      if (v instanceof Boolean || v instanceof Number || v instanceof String) return keep(Object(v.valueOf()));
      if (hasStamp(v)) return keep(makeKey(v.type, v.extractable, copy(v.algorithm), copy(v.usages), stampOf(v)));
      if (v instanceof Blob) return keep(v);
      if (isA(v, "File")) return keep(new File([v._bytes], v.name, { type: v.type, lastModified: v.lastModified }));
      if (isA(v, "Blob")) return keep(new Blob([v._bytes], { type: v.type }));
      if (isA(v, "MessagePort")) return keep(adopt(v));
      if (v instanceof EventTarget) fail(Object.prototype.toString.call(v));
      out = keep({});
      for (const k of Object.keys(v)) out[k] = copy(v[k]);
      return out;
    };
    const out = copy(value);
    for (const v of Array.isArray(options) ? options : options?.transfer ?? []) if (isA(v, "ArrayBuffer")) v.transfer();
    return out;
  };
  define("structuredClone", clone);
  define("reportError", function reportError(e) { host.report(e); });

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

  let entriesOf, formEntries;
  const collecting = new Set();
  class FormData {
    #list = [];
    static { entriesOf = (d) => d.#list; }
    constructor(form, submitter = null) {
      if (form === undefined) return;
      if (!(form instanceof HTMLFormElement)) throw new TypeError("Failed to construct 'FormData': parameter 1 is not of type 'HTMLFormElement'.");
      if (submitter !== null) {
        if (!(submitter instanceof HTMLElement)) throw new TypeError("Failed to construct 'FormData': parameter 2 is not of type 'HTMLElement'.");
        if (!(submitter.matches("button, input") && /^(submit|image)$/.test(submitter.type))) throw new TypeError("Failed to construct 'FormData': The specified element is not a submit button.");
        if (submitter.form !== form) throw new DOMException("Failed to construct 'FormData': The specified element is not owned by this form element.", "NotFoundError");
      }
      this.#fill(form, submitter);
    }
    static { formEntries = (form, submitter) => { const d = new FormData(); d.#fill(form, submitter); return d.#list.flatMap(([k, v]) => (typeof v === "string" ? [k, v, null, null, null] : [k, null, v.name, v.type, v._bytes])); }; }
    #fill(form, submitter) {
      if (collecting.has(form)) throw new DOMException("Failed to construct 'FormData': The form is constructing entry list.", "InvalidStateError");
      collecting.add(form);
      try {
        const e = host.submitForm(form, submitter);
        for (let i = 0; i < e.length; i += 2) this.#list.push([e[i], e[i + 1] ?? new File([], "", { type: "application/octet-stream" })]);
        form.dispatchEvent(new FormDataEvent("formdata", { bubbles: true, formData: this }));
      } finally { collecting.delete(form); }
    }
    append(k, v, name) { this.#list.push([String(k), v instanceof Blob ? (v instanceof File && name === undefined ? v : new File([v], name === undefined ? "blob" : String(name), { type: v.type })) : String(v)]); }
    delete(k) { this.#list = this.#list.filter((e) => e[0] !== k); }
    get(k) { return this.#list.find((e) => e[0] === k)?.[1] ?? null; }
    getAll(k) { return this.#list.filter((e) => e[0] === k).map((e) => e[1]); }
    has(k) { return this.#list.some((e) => e[0] === k); }
    set(k, ...v) { this.delete(k); this.append(k, ...v); }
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
    if (body instanceof BodyStream) return drain(body);
    type("text/plain;charset=UTF-8");
    return String(body);
  };
  const flatten = (headers) => [...headers].flat();
  let bodyOf, setBody, requestState, drain, responseState, grab;
  class BodyStream {
    #take; #locked = false; #done = false;
    constructor(take) { this.#take = take; }
    static { drain = (s) => { if (s.#locked || s.#done) throw new TypeError("The stream is locked or already read"); s.#done = s.#locked = true; return s.#take(); }; }
    get locked() { return this.#locked; }
    getReader() {
      if (this.#locked) throw new TypeError("Failed to execute 'getReader' on 'ReadableStream': ReadableStreamDefaultReader constructor can only accept readable streams that are not yet locked to a reader");
      this.#locked = true;
      return {
        closed: Promise.resolve(),
        read: async () => { if (this.#done) return { done: true, value: undefined }; this.#done = true; const value = this.#take(); return value.length ? { done: false, value: value.slice() } : { done: true, value: undefined }; },
        cancel: async () => { this.#done = true; },
        releaseLock: () => { this.#locked = false; },
      };
    }
    async cancel() { this.#done = true; }
    tee() { const all = drain(this); return [new BodyStream(() => all), new BodyStream(() => all)]; }
    async *[Symbol.asyncIterator]() { const r = this.getReader(); for (let x; !(x = await r.read()).done; ) yield x.value; }
  }
  Object.defineProperty(BodyStream.prototype, Symbol.toStringTag, { value: "ReadableStream", configurable: true });
  class Body {
    #used = false;
    #body = null;
    #stream = null;
    static {
      bodyOf = (b) => b.#body;
      setBody = (b, body) => { b.#body = body; };
      grab = (b) => b.#grab();
    }
    get bodyUsed() { return this.#used; }
    get body() { return this.#body === null ? null : (this.#stream ??= new BodyStream(() => { this.#used = true; return bytesOf(this.#body); })); }
    #grab() { if (this.#used || this.#stream?.locked) throw new TypeError("body stream already read"); if (this.#body === null) return new Uint8Array(0); this.#used = true; return bytesOf(this.#body); }
    async text() { return host.decode(this.#grab()); }
    async json() { return JSON.parse(host.decode(this.#grab())); }
    async arrayBuffer() { return this.#grab().slice().buffer; }
    async bytes() { return this.#grab().slice(); }
    async blob() { return new Blob([this.#grab()], { type: this.headers.get("content-type") ?? "" }); }
  }
  class Request extends Body {
    #state;
    static { requestState = (r) => r.#state; }
    constructor(input, init = {}) {
      super();
      const from = typeof input === "object" && input !== null && #state in input ? input : null;
      const old = from?.#state;
      if (init.mode === "navigate") throw new TypeError("Failed to construct 'Request': Cannot construct a Request with a RequestInit whose mode member is set as 'navigate'.");
      const headers = new Headers(init.headers ?? old?.headers);
      this.#state = {
        url: old ? old.url : new URL(String(input), host.baseUrl()).href,
        method: String(init.method ?? old?.method ?? "GET").toUpperCase(),
        headers,
        signal: init.signal ?? old?.signal ?? new AbortSignal(),
        credentials: init.credentials ?? old?.credentials ?? "same-origin",
        mode: init.mode ?? (old?.mode === "navigate" && Object.keys(init).length ? "same-origin" : old?.mode ?? "cors"),
        destination: old && !Object.keys(init).length ? old.destination : "",
        cache: init.cache ?? old?.cache ?? "default",
        redirect: init.redirect ?? old?.redirect ?? "follow",
        referrer: "about:client",
        integrity: init.integrity ?? old?.integrity ?? "",
      };
      const what = "Failed to construct 'Request': ";
      this.#state.cache = String(this.#state.cache);
      if (!["default", "no-store", "reload", "no-cache", "force-cache", "only-if-cached"].includes(this.#state.cache)) throw new TypeError(`${what}Failed to read the 'cache' property from 'RequestInit': The provided value '${this.#state.cache}' is not a valid enum value of type RequestCache.`);
      if (this.#state.cache === "only-if-cached" && this.#state.mode !== "same-origin") throw new TypeError(`${what}'only-if-cached' can be set only with 'same-origin' mode`);
      setBody(this, init.body !== undefined ? encodeBody(init.body, headers) : from ? bodyOf(from) : null);
    }
    get url() { return this.#state.url; }
    get method() { return this.#state.method; }
    get headers() { return this.#state.headers; }
    get signal() { return this.#state.signal; }
    get credentials() { return this.#state.credentials; }
    get mode() { return this.#state.mode; }
    get destination() { return this.#state.destination; }
    get cache() { return this.#state.cache; }
    get redirect() { return this.#state.redirect; }
    get referrer() { return this.#state.referrer; }
    get integrity() { return this.#state.integrity; }
    clone() { return new Request(this); }
  }
  tag(Request);
  class Response extends Body {
    #state = { status: 200, statusText: "", type: "default", url: "", hidden: null };
    #headers;
    static { responseState = (r) => r.#state; }
    constructor(body = null, init = {}) {
      super();
      const status = init?.status === undefined ? 200 : Math.trunc(Number(init.status));
      if (!(status >= 200 && status <= 599)) throw new RangeError(`Failed to construct 'Response': The status provided (${status}) is outside the range [200, 599].`);
      if (body !== null && body !== undefined && [204, 205, 304].includes(status)) throw new TypeError("Failed to construct 'Response': Response with null body status cannot have body");
      Object.assign(this.#state, { status, statusText: String(init?.statusText ?? "") });
      this.#headers = new Headers(init?.headers);
      setBody(this, encodeBody(body, this.#headers));
    }
    get status() { return this.#state.status; }
    get statusText() { return this.#state.statusText; }
    get headers() { return this.#headers; }
    get type() { return this.#state.type; }
    get url() { return this.#state.url; }
    get redirected() { return false; }
    get ok() { return this.status >= 200 && this.status < 300; }
    clone() { if (this.bodyUsed || this.body?.locked) throw new TypeError("Failed to execute 'clone' on 'Response': Response body is already used"); return makeResponse({ ...this.#state, headers: [...this.#headers] }, bodyOf(this)); }
    static json(data, init) { const r = new Response(JSON.stringify(data), init); if (!new Headers(init?.headers).has("content-type")) r.headers.set("content-type", "application/json"); return r; }
    static error() { return makeResponse({ status: 0, statusText: "", type: "error", url: "", hidden: null, headers: [] }, null); }
    static redirect(url, status = 302) {
      if (![301, 302, 303, 307, 308].includes(status)) throw new RangeError("Failed to execute 'redirect' on 'Response': Invalid status code");
      return new Response(null, { status, headers: { location: new URL(String(url), host.baseUrl()).href } });
    }
  }
  tag(Response);
  const { seal, unseal, isSealed, stamp, stampOf, hasStamp, portId, setPortId } = host.vault(() => {
    let seal, unseal, isSealed, stamp, stampOf, hasStamp, portId, setPortId;
    class PortId extends (function (o) { return o; }) {
      #id;
      static {
        portId = (o) => (#id in o ? o.#id : 0);
        setPortId = (o, id) => { if (!(#id in o)) new PortId(o); o.#id = id; };
      }
    }
    class Stamp extends (function (o) { return o; }) {
      #content;
      constructor(o, content) { super(o); this.#content = content; }
      static {
        stamp = (o, content) => new Stamp(o, content);
        stampOf = (o) => o.#content;
        hasStamp = (o) => #content in o;
      }
    }
    class Sealed {
      #content;
      static {
        seal = (content) => { const s = new Sealed(); s.#content = content; return s; };
        unseal = (s) => s.#content;
        isSealed = (s) => #content in s;
      }
    }
    return { seal, unseal, isSealed, stamp, stampOf, hasStamp, portId, setPortId };
  });
  const pack = (o) => {
    if (isSealed(o)) return ["Sealed", unseal(o)];
    if (hasStamp(o)) return ["CryptoKey", o.type, o.extractable, o.algorithm, o.usages, stampOf(o)];
    if (o instanceof File) return ["File", o._bytes, String(o.name), String(o.type), Number(o.lastModified)];
    if (o instanceof Blob) return ["Blob", o._bytes, String(o.type)];
    if (isA(o, "ImageData")) return ["ImageData", o.data, o.width, o.height];
    return undefined;
  };
  const unpack = (parts) => {
    const kind = parts[0], a = parts[1], b = parts[2], c = parts[3], d = parts[4], e = parts[5];
    if (kind === "Sealed") return seal(a);
    if (kind === "CryptoKey") return makeKey(a, b, c, d, e);
    if (kind === "File") return new File([a], b, { type: c, lastModified: d });
    if (kind === "Blob") return new Blob([a], { type: b });
    return kind === "ImageData" ? new ImageData(a, b, c) : undefined;
  };
  const makeResponse = ({ headers, ...state }, body) => {
    const r = new Response(null, { headers });
    const s = responseState(r);
    s.status = state.status; s.statusText = state.statusText; s.type = state.type; s.url = state.url; s.hidden = state.hidden;
    setBody(r, body);
    return r;
  };
  const parseHeaders = (text) => text.split("\r\n").filter(Boolean).map((l) => { const i = l.indexOf(":"); return [l.slice(0, i), l.slice(i + 1).trim()]; });
  const receiveResponse = (result) => {
    const hides = result[6];
    if (hides) return makeResponse({ status: 0, statusText: "", type: hides === 1 ? "opaque" : "opaqueredirect", url: "", hidden: seal(result), headers: [] }, null);
    const status = result[1], url = result[2], text = result[3], type = result[4], bytes = result[5];
    const headers = new Headers(parseHeaders(text));
    if (!headers.has("content-type") && type) headers.set("content-type", type);
    return makeResponse({ status: status || 200, statusText: "", type: "basic", url, hidden: null, headers: [...headers] }, bytes);
  };
  define("fetch", function fetch(input, init) {
    return new Promise((resolve, reject) => {
      const request = new Request(input, init);
      const r = requestState(request);
      if (r.signal.aborted) return reject(r.signal.reason);
      r.signal.addEventListener("abort", () => reject(r.signal.reason));
      host.request(r.method, r.url, flatten(r.headers), bodyOf(request), (result) => { if (result[0]) resolve(receiveResponse(result)); else reject(new TypeError("Failed to fetch")); }, r.credentials, r.mode, r.destination, r.cache);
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

  const portsOf = (options) => [...(Array.isArray(options) ? options : options?.transfer ?? [])].filter((p) => Object.prototype.toString.call(p) === "[object MessagePort]");
  const buffersOf = (options) => [...(Array.isArray(options) ? options : options?.transfer ?? [])].filter((v) => isA(v, "ArrayBuffer"));
  const farPorts = new Map();
  class MessagePort extends EventTarget {
    _other = null; _started = false; _queue = []; _moved = null; #handler = null;
    postMessage(data, options) {
      const ports = portsOf(options), id = portId(this);
      if (ports.includes(this)) throw new DOMException("Failed to execute 'postMessage' on 'MessagePort': Port at index 0 contains the source port.", "DataCloneError");
      if (id) return host.portSend(id, data, buffersOf(options), ports);
      const copy = clone(data, options), to = this._other;
      if (to) to._accept(copy, ports);
    }
    start() {
      if (this._started) return;
      this._started = true;
      if (portId(this)) host.portStart(portId(this)); else for (const _ of this._queue) host.task(() => this._next());
    }
    close() { const id = portId(this); if (id) { host.portClose(id); farPorts.delete(id); setPortId(this, 0); } this._other = null; }
    get onmessage() { return this.#handler; }
    set onmessage(f) { this.#handler = f; this.start(); }
    _accept(data, ports) { this._queue.push([data, ports]); if (this._started) host.task(() => this._next()); }
    _next() { const m = this._queue.shift(); if (m && host.isLive(window)) this._dispatch(clone(m[0]), m[1].map(adopt)); }
    _attach(id) { setPortId(this, id); host.portMove(id); farPorts.set(id, this); this._other = null; if (this._started) host.portStart(id); }
    _dispatch(data, ports) {
      const e = new MessageEvent("message", { data, ports });
      if (typeof this.#handler === "function") this.#handler.call(this, e);
      this.dispatchEvent(e);
    }
  }
  const adopt = (port) => {
    while (port._moved) port = port._moved;
    if (port instanceof MessagePort) return port;
    const own = new MessagePort(), id = portId(port);
    if (id) { setPortId(port, 0); own._attach(id); }
    own._other = port._other; own._queue = port._queue; port._queue = []; port._moved = own;
    if (own._other) own._other._other = own;
    return own;
  };
  const portLeaves = (port) => {
    while (port._moved) port = port._moved;
    const id = portId(port), other = port._other;
    if (id) { setPortId(port, 0); farPorts.delete(id); return id; }
    const pair = host.portPair(), near = pair[0], far = pair[1], queue = port._queue;
    if (other) other._attach(far);
    port._other = null; port._queue = [];
    for (let i = 0; i < queue.length; i++) host.portSend(far, queue[i][0], [], queue[i][1]);
    if (!other) host.portClose(far);
    return near;
  };
  const portArrives = (id) => { const port = new MessagePort(); port._attach(id); return port; };
  const portReady = (id) => { const m = host.portTake(id), port = farPorts.get(id); if (m && port) port._dispatch(m[0], m[1]); };
  tag(MessagePort);
  class MessageChannel {
    port1 = new MessagePort(); port2 = new MessagePort();
    constructor() { this.port1._other = this.port2; this.port2._other = this.port1; }
  }
  tag(MessageChannel);
  const channels = () => (host.registrations().channels ??= new Set());
  class BroadcastChannel extends EventTarget {
    #entry;
    constructor(name) {
      super(); this.name = String(name);
      this.#entry = { name: this.name, isLive: () => host.isLive(window), receive: (data) => host.task(() => { if (channels().has(this.#entry)) this.dispatchEvent(new MessageEvent("message", { data: clone(data), origin: window.origin })); }) };
      channels().add(this.#entry);
      host.channelOpen(this.name);
    }
    postMessage(data) {
      const all = channels();
      if (!all.has(this.#entry)) throw new DOMException("Failed to execute 'postMessage' on 'BroadcastChannel': Channel is closed", "InvalidStateError");
      data = clone(data);
      for (const c of [...all]) if (!c.isLive()) all.delete(c); else if (c !== this.#entry && c.name === this.name) c.receive(data);
      host.channelPost(this.name, data);
    }
    close() { if (channels().delete(this.#entry)) host.channelClose(this.name); }
  }
  const broadcastArrived = (name, given) => { const all = channels(); for (const c of [...all]) if (!c.isLive()) all.delete(c); else if (c.name === name) c.receive(given[0]); };
  handler(BroadcastChannel, "message", "messageerror");
  tag(BroadcastChannel);
  const constants = (c, names) => names.forEach((name, value) => { for (const o of [c, c.prototype]) Object.defineProperty(o, name, { value, enumerable: true }); });
  class WebSocket extends EventTarget {
    #id; #url; #state = 0; #protocol = ""; #extensions = ""; #type = "blob"; #left = 0;
    constructor(url, protocols = []) {
      if (!arguments.length) throw new TypeError("Failed to construct 'WebSocket': 1 argument required, but only 0 present.");
      super();
      const list = typeof protocols === "object" && protocols?.[Symbol.iterator] ? [...protocols].map(String) : [String(protocols)];
      [this.#id, this.#url] = host.socketOpen(this, String(url), list, (what, value) => this.#receive(what, value));
    }
    #receive(what, value) {
      if (what === "text") return this.#state === 1;
      if (what === "binary") return this.#state !== 1 ? null : this.#type === "blob" ? new Blob([value]) : value.buffer;
      if (what === "open") { this.#state = 1; [this.#protocol, this.#extensions] = value; }
      if (what === "closing") this.#state = 2;
      if (what === "closed") { this.#state = 3; this.#left = value; }
    }
    get url() { return this.#url; }
    get readyState() { return this.#state; }
    get bufferedAmount() { return this.#state === 3 ? this.#left : host.socketBuffered(this.#id); }
    get extensions() { return this.#extensions; }
    get protocol() { return this.#protocol; }
    get binaryType() { return this.#type; }
    set binaryType(v) { v = String(v); if (v === "blob" || v === "arraybuffer") this.#type = v; }
    send(data) {
      if (!arguments.length) throw new TypeError("Failed to execute 'send' on 'WebSocket': 1 argument required, but only 0 present.");
      if (isA(data, "Blob") || isA(data, "File")) data = data._bytes;
      else if (isA(data, "ArrayBuffer")) data = new Uint8Array(data);
      else data = ArrayBuffer.isView(data) ? bytesOf(data) : String(data);
      if (this.#state === 0) throw new DOMException("Failed to execute 'send' on 'WebSocket': Still in CONNECTING state.", "InvalidStateError");
      if (this.#state === 3) this.#left += (typeof data === "string" ? host.encode(data) : data).length;
      else host.socketSend(this.#id, data);
    }
    close(code = undefined, reason = undefined) {
      if (code !== undefined) {
        code = Math.min(Math.max(Number(code) || 0, 0), 65535);
        code = code % 1 === 0.5 ? 2 * Math.round(code / 2) : Math.round(code);
        if (code !== 1000 && !(code >= 3000 && code <= 4999)) throw new DOMException(`Failed to execute 'close' on 'WebSocket': The close code must be either 1000, or between 3000 and 4999. ${code} is neither.`, "InvalidAccessError");
      }
      const bytes = host.encode(reason === undefined ? "" : String(reason));
      if (bytes.length > 123) throw new DOMException("Failed to execute 'close' on 'WebSocket': The close reason must not be greater than 123 UTF-8 bytes.", "SyntaxError");
      if (this.#state > 1) return;
      this.#state = 2;
      host.socketClose(this.#id, code, bytes);
    }
  }
  constants(WebSocket, ["CONNECTING", "OPEN", "CLOSING", "CLOSED"]);
  handler(WebSocket, "open", "message", "error", "close");
  tag(WebSocket);
  class EventSource extends EventTarget {
    #id; #url; #state = 0; #credentials;
    constructor(url, options = {}) {
      if (!arguments.length) throw new TypeError("Failed to construct 'EventSource': 1 argument required, but only 0 present.");
      super();
      this.#credentials = !!options?.withCredentials;
      [this.#id, this.#url] = host.streamOpen(this, String(url), this.#credentials, (what) => { this.#state = { open: 1, waiting: 0, closed: 2 }[what]; });
    }
    get url() { return this.#url; }
    get readyState() { return this.#state; }
    get withCredentials() { return this.#credentials; }
    close() { if (this.#state !== 2) { this.#state = 2; host.socketClose(this.#id); } }
  }
  constants(EventSource, ["CONNECTING", "OPEN", "CLOSED"]);
  handler(EventSource, "open", "message", "error");
  tag(EventSource);

  class Storage {
    constructor() {}
  }
  const areaLimit = 5 * 1024 * 1024;
  const usedBy = (map) => { if (map.used === undefined) { map.used = 0; for (const [k, v] of map) map.used += k.length + v.length; } return map.used; };
  const storeItem = (map, k, v) => {
    const old = map.get(k), used = usedBy(map) + v.length - (old === undefined ? -k.length : old.length);
    if (used > areaLimit && used > map.used) throw new DOMException(`Failed to execute 'setItem' on 'Storage': Setting the value of '${k}' exceeded the quota.`, "QuotaExceededError");
    if (old === v) return;
    map.used = used; map.set(k, v);
    if (saved.has(map)) host.localSet(k, v);
  };
  const removeItem = (map, k) => { const old = map.get(k); if (old === undefined) return; map.used = usedBy(map) - k.length - old.length; map.delete(k); if (saved.has(map)) host.localSet(k); };
  const saved = new WeakSet();
  const storageMethods = {
    getItem(k) { const m = maps.get(this); k = String(k); return m.has(k) ? m.get(k) : null; },
    setItem(k, v) { storeItem(maps.get(this), String(k), String(v)); },
    removeItem(k) { removeItem(maps.get(this), String(k)); },
    clear() { const m = maps.get(this); if (!m.size) return; m.clear(); m.used = 0; if (saved.has(m)) host.localSet(); },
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
      set(t, k, v) { storeItem(map, k, String(v)); return true; },
      has(t, k) { return map.has(k) || k in t; },
      deleteProperty(t, k) { removeItem(map, k); return true; },
      ownKeys() { return [...map.keys()]; },
      getOwnPropertyDescriptor(t, k) { return map.has(k) ? { value: map.get(k), writable: true, enumerable: true, configurable: true } : undefined; },
    });
    maps.set(proxy, map);
    return proxy;
  };
  for (const name of ["localStorage", "sessionStorage"]) {
    let storage;
    Object.defineProperty(window, name, { configurable: true, enumerable: true, get() { if (!storage) { const map = host[name](); if (name === "localStorage") saved.add(map); storage = makeStorage(map); } return storage; } });
  }

  const siteWrite = (area, ops, generation, expected) => {
    let settle;
    const done = new Promise((resolve, reject) => (settle = (ok) => { if (ok) resolve(); else reject(new DOMException("The data could not be saved.", "UnknownError")); }));
    const state = host.siteWrite(area, ops, false, settle, generation, undefined, expected);
    if (state === 3) return null;
    if (state === 0) throw new DOMException("Quota exceeded.", "QuotaExceededError");
    if (state === 1) settle(true);
    return done;
  };
  let madeManager = false;
  class StorageManager {
    constructor() { if (madeManager) throw new TypeError("Illegal constructor"); madeManager = true; }
    async estimate() {
      if (location.origin === "null") throw new TypeError("The operation is not supported.");
      const [databases, caches, workers, quota] = host.siteUsage(), usageDetails = {};
      for (const [k, v] of [["caches", caches], ["indexedDB", databases], ["serviceWorkerRegistrations", workers]]) if (v) usageDetails[k] = v;
      return { quota, usage: databases + caches + workers, usageDetails };
    }
    async persisted() { return false; }
    async persist() { return false; }
  }
  tag(StorageManager);
  const storageManager = new StorageManager();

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
    get storage() { return storageManager; }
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
    stamp(key, raw);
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
    if (typeof key !== "object" || !key || !hasStamp(key)) throw new TypeError("parameter is not of type 'CryptoKey'.");
    if (key.algorithm.name !== name) fail("InvalidAccessError", "key.algorithm does not match that of operation");
    if (usage && !key.usages.includes(usage)) fail("InvalidAccessError", "key.usages does not permit this operation");
    return stampOf(key);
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
  const isShared = (v) => typeof SharedArrayBuffer === "function" && v instanceof SharedArrayBuffer;
  tag(class TextDecoder {
    #id; #name; #fatal; #keepsMark; #held = null; #started = false; #streaming = false;
    constructor(label = "utf-8", options = {}) {
      const found = host.textEncoding(String(label));
      if (!found) throw new RangeError(`Failed to construct 'TextDecoder': The encoding label provided ('${label}') is invalid.`);
      [this.#id, this.#name] = [found[0], found[1]];
      this.#fatal = !!options?.fatal;
      this.#keepsMark = !!options?.ignoreBOM;
    }
    get encoding() { return this.#name; }
    get fatal() { return this.#fatal; }
    get ignoreBOM() { return this.#keepsMark; }
    decode(v, options) {
      if (v !== undefined && !(v instanceof ArrayBuffer) && !ArrayBuffer.isView(v) && !isShared(v)) throw new TypeError("Failed to execute 'decode' on 'TextDecoder': parameter 1 is not of type 'ArrayBuffer'.");
      if (!this.#streaming) { this.#held = null; this.#started = false; }
      this.#streaming = !!options?.stream;
      const r = host.decodeText(this.#id, this.#held, v === undefined ? null : ArrayBuffer.isView(v) ? bytesOf(v) : new Uint8Array(v), this.#streaming, this.#fatal, !this.#keepsMark && !this.#started);
      this.#held = r[1];
      this.#started ||= r[2];
      return r[0];
    }
  });
  tag(class DOMParser { parseFromString(text, type) { return host.parseDocument(String(text), String(type)); } });
  {
    let opening = null, ariaOf;
    const open = (C, node) => { opening = node; try { return new C(); } finally { opening = null; } };
    const opened = (name) => { if (!opening) throw new TypeError(`Failed to construct '${name}': Illegal constructor`); return opening; };
    const needs = (count, name, n) => { if (n < count) throw new TypeError(`${name}: ${count} argument${count > 1 ? "s" : ""} required, but only ${n} present.`); };
    const flagNames = ["valueMissing", "typeMismatch", "patternMismatch", "tooLong", "tooShort", "rangeUnderflow", "rangeOverflow", "stepMismatch", "badInput", "customError"];

    class ValidityState {
      #node = opened("ValidityState");
      get valid() { return host.validityFlags(this.#node) === 0; }
      static { flagNames.forEach((name, i) => Object.defineProperty(this.prototype, name, { configurable: true, enumerable: true, get() { return (host.validityFlags(this.#node) & (1 << i)) !== 0; } })); }
    }
    tag(ValidityState);
    const states = new WeakMap();
    const validityOf = (node) => { let s = states.get(node); if (!s) states.set(node, (s = open(ValidityState, node))); return s; };

    class CustomStateSet {
      #node = opened("CustomStateSet"); #own = new Set();
      get size() { return this.#own.size; }
      add(...a) { needs(1, "Failed to execute 'add' on 'CustomStateSet'", a.length); const v = String(a[0]); this.#own.add(v); host.setState(this.#node, v, true); return this; }
      delete(...a) { needs(1, "Failed to execute 'delete' on 'CustomStateSet'", a.length); const v = String(a[0]); host.setState(this.#node, v, false); return this.#own.delete(v); }
      has(...a) { needs(1, "Failed to execute 'has' on 'CustomStateSet'", a.length); return this.#own.has(String(a[0])); }
      clear() { for (const v of this.#own) host.setState(this.#node, v, false); this.#own.clear(); }
      forEach(f, self) { this.#own.forEach((v) => f.call(self, v, v, this)); }
      entries() { return this.#own.entries(); }
      keys() { return this.#own.keys(); }
      values() { return this.#own.values(); }
      static { Object.defineProperty(this.prototype, Symbol.iterator, { value: this.prototype.values, writable: true, configurable: true }); }
    }
    tag(CustomStateSet);

    const entryOf = (v) => {
      if (v === null || v === undefined) return null;
      if (v instanceof FormData) return entriesOf(v).flat();
      return v instanceof File ? v : String(v).toWellFormed();
    };
    class ElementInternals {
      #node = opened("ElementInternals"); #states = null; #aria = new Map();
      #control(doing) {
        if (!host.isFormAssociated(this.#node)) throw new DOMException(`Failed to ${doing} 'ElementInternals': The target element is not a form-associated custom element.`, "NotSupportedError");
        return this.#node;
      }
      get form() { return host.formOwner(this.#control("read the 'form' property from")); }
      get willValidate() { return host.willValidate(this.#control("read the 'willValidate' property from")); }
      get validity() { return validityOf(this.#control("read the 'validity' property from")); }
      get validationMessage() { return host.validationMessage(this.#control("read the 'validationMessage' property from")); }
      get labels() { return host.controlLabels(this.#control("read the 'labels' property from")); }
      get states() { return (this.#states ??= open(CustomStateSet, this.#node)); }
      get shadowRoot() { return host.shadowOf(this.#node); }
      checkValidity() { return host.checkValidity(this.#control("execute 'checkValidity' on"), false); }
      reportValidity() { return host.checkValidity(this.#control("execute 'reportValidity' on"), true); }
      setFormValue(...a) {
        needs(1, "Failed to execute 'setFormValue' on 'ElementInternals'", a.length);
        const node = this.#control("execute 'setFormValue' on"), value = entryOf(a[0]);
        host.setFormValue(node, value, a.length > 1 ? entryOf(a[1]) : value);
      }
      setValidity(...a) {
        const [flags, message, anchor] = a, prefix = "Failed to execute 'setValidity' on 'ElementInternals'";
        needs(1, prefix, a.length);
        const node = this.#control("execute 'setValidity' on");
        if (flags !== null && flags !== undefined && typeof flags !== "object" && typeof flags !== "function") throw new TypeError(`${prefix}: The provided value is not of type 'ValidityStateFlags'.`);
        const bits = flagNames.reduce((n, name, i) => (flags?.[name] ? n | (1 << i) : n), 0);
        const text = message === undefined ? "" : String(message);
        if (anchor !== undefined && !(anchor instanceof HTMLElement)) throw new TypeError(`${prefix}: parameter 3 is not of type 'HTMLElement'.`);
        if (bits && !text) throw new TypeError(`${prefix}: The second argument should not be empty if one or more flags in the first argument are true.`);
        host.setValidity(node, bits, text, anchor);
      }
      static { ariaOf = (i) => i.#aria; }
    }
    tag(ElementInternals);

    const texts = ["role"].concat("Atomic AutoComplete Busy BrailleLabel BrailleRoleDescription Checked ColCount ColIndex ColIndexText ColSpan Current Description Disabled Expanded HasPopup Hidden Invalid KeyShortcuts Label Level Live Modal MultiLine MultiSelectable Orientation Placeholder PosInSet Pressed ReadOnly Relevant Required RoleDescription RowCount RowIndex RowIndexText RowSpan Selected SetSize Sort ValueMax ValueMin ValueNow ValueText".split(" ").map((n) => "aria" + n));
    const property = (C, name, get, set) => Object.defineProperty(C.prototype, name, { configurable: true, enumerable: true, get, set });
    for (const name of texts) {
      const attribute = name.toLowerCase().replace(/^aria/, "aria-");
      property(ElementInternals, name, function () { return ariaOf(this).get(name) ?? null; }, function (v) { if (v === null || v === undefined) ariaOf(this).delete(name); else ariaOf(this).set(name, String(v)); });
      property(Element, name, function () { return this.getAttribute(attribute); }, function (v) { if (v === null || v === undefined) this.removeAttribute(attribute); else this.setAttribute(attribute, v); });
    }
    const elementOf = (v, name) => { if (v instanceof Element) return v; throw new TypeError(`Failed to set the '${name}' property on 'ElementInternals': Failed to convert value to 'Element'.`); };
    property(ElementInternals, "ariaActiveDescendantElement", function () { return ariaOf(this).get("active") ?? null; }, function (v) { ariaOf(this).set("active", v === null || v === undefined ? null : elementOf(v, "ariaActiveDescendantElement")); });
    for (const kind of ["Actions", "Controls", "DescribedBy", "Details", "ErrorMessage", "FlowTo", "LabelledBy"]) {
      const name = `aria${kind}Elements`;
      property(ElementInternals, name, function () { return ariaOf(this).get(name) ?? null; }, function (v) { ariaOf(this).set(name, v === null || v === undefined ? null : Object.freeze([...v].map((x) => elementOf(x, name)))); });
    }

    const method = (C, name, value) => Object.defineProperty(C.prototype, name, { configurable: true, enumerable: true, writable: true, value });
    method(HTMLElement, "attachInternals", function attachInternals() { host.attachInternals(this); return open(ElementInternals, this); });
    for (const C of [HTMLInputElement, HTMLButtonElement, HTMLSelectElement, HTMLTextAreaElement, HTMLFieldSetElement, HTMLOutputElement, HTMLObjectElement]) {
      const own = (node) => { if (node instanceof C) return node; throw new TypeError("Illegal invocation"); };
      property(C, "validity", function () { return validityOf(own(this)); });
      property(C, "willValidate", function () { return host.willValidate(own(this)); });
      property(C, "validationMessage", function () { return host.validationMessage(own(this)); });
      method(C, "checkValidity", function checkValidity() { return host.checkValidity(own(this), false); });
      method(C, "reportValidity", function reportValidity() { return host.checkValidity(own(this), true); });
      method(C, "setCustomValidity", function setCustomValidity(...a) { needs(1, `Failed to execute 'setCustomValidity' on '${C.name}'`, a.length); host.setCustomValidity(own(this), String(a[0])); });
    }
    method(HTMLFormElement, "checkValidity", function checkValidity() { return host.checkValidity(this, false); });
    method(HTMLFormElement, "reportValidity", function reportValidity() { return host.checkValidity(this, true); });
  }
  let caretAt = null;
  class CaretPosition {
    #node; #offset;
    constructor() { if (!caretAt) throw new TypeError("Illegal constructor"); [this.#node, this.#offset] = caretAt; }
    get offsetNode() { return this.#node; }
    get offset() { return this.#offset; }
    getClientRect() {
      if (this.#node.nodeType === 1) return this.#node.getBoundingClientRect();
      const r = document.createRange();
      r.setStart(this.#node, this.#offset);
      return r.getBoundingClientRect();
    }
  }
  tag(CaretPosition);
  Object.defineProperty(Document.prototype, "caretPositionFromPoint", { configurable: true, enumerable: true, writable: true, value: function caretPositionFromPoint(x, y) {
    caretAt = host.caretPoint(this, x, y);
    try { return caretAt && new CaretPosition(); } finally { caretAt = null; }
  } });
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

  let databaseHooks;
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
      index.list = store.records.flatMap((r) => indexKeys(index, loadedValue(r)).map((key) => ({ key, primaryKey: r.key, value: r.value })));
      index.list.sort((a, b) => compareKeys(a.key, b.key) || compareKeys(a.primaryKey, b.primaryKey));
      index.from = store.records; index.revision = store.revision;
    }
    return index.list;
  };

  const databases = () => host.databases();
  const loadedValue = (r) => { if (r.from) { r.value = host.siteRead(r.from.area, ["r", r.from.id, r.key]); r.from = undefined; } return r.value; };
  const newDatabase = (name) => { const area = "db:" + name; return { name, area, generation: 0, seen: undefined, version: 0, nextId: 1, stores: new Map(), connections: [], transactions: [], waiting: [], busy: null }; };
  const grants = new Map();
  let nextGrant = 1;
  const lockIn = (holder, area, isWriting, stores, granted) => {
    holder.lock = nextGrant++;
    if (host.databaseLock(area, holder.lock, isWriting, stores)) granted(); else grants.set(holder.lock, granted);
  };
  const unlockIn = (holder, area) => { if (!holder.lock) return; grants.delete(holder.lock); host.databaseUnlock(area, holder.lock); holder.lock = 0; };
  const refreshStore = (s) => {
    const seen = host.databaseRevision(s.area, s.id);
    if (s.seen === seen) return;
    s.seen = seen; s.revision++;
    s.next = host.siteRead(s.area, ["g", s.id]) ?? 1;
    s.records = host.siteKeys(s.area, ["r", s.id]).map((key) => ({ key, value: undefined, from: s }));
  };
  const refreshDatabase = (data) => {
    const seen = host.databaseRevision(data.area, 0), generation = host.siteGeneration(data.area);
    if (data.seen === seen && data.generation === generation) return;
    const saved = host.siteRead(data.area, ["m"]);
    data.seen = seen; data.generation = generation; data.version = saved?.version ?? 0; data.nextId = saved?.nextId ?? 1; data.stores = new Map();
    for (const { indexes, ...x } of saved?.stores ?? []) data.stores.set(x.name, { ...x, area: data.area, next: 1, records: [], indexes: new Map(indexes.map((i) => [i.name, { ...i }])), revision: 0, seen: undefined });
  };
  const describeDatabase = ({ version, nextId, stores }) => ({ version, nextId, stores: [...stores.values()].map(({ id, name, keyPath, autoIncrement, indexes }) => ({ id, name, keyPath, autoIncrement, indexes: [...indexes.values()].map(({ name, keyPath, unique, multiEntry }) => ({ name, keyPath, unique, multiEntry })) })) });
  const openConnections = (data) => {
    const all = data.connections;
    data.connections = all.filter((c) => c.isLive() && !(c.closing && !data.transactions.some((t) => t.db === c.object && t.state !== "finished" && t.isLive())));
    for (const c of all) if (!data.connections.includes(c) && c.isLive()) c.disconnect();
    return data.connections;
  };
  const isWaiting = (t) => t.state === "waiting" && t.isLive();
  const schedule = (data) => {
    data.transactions = data.transactions.filter((t) => t.state !== "finished" && (t.isLive() || (t.state === "running" && !t.sealed && t.undo(), false)));
    const held = [];
    for (const t of data.transactions) {
      const blocked = held.some((o) => (o.mode !== "readonly" || t.mode !== "readonly") && o.scope.some((n) => t.scope.includes(n)));
      held.push(t);
      if (isWaiting(t) && !blocked) { t.state = "asking"; t.acquire(); }
    }
    openConnections(data);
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
    get durability() { return this[slot].durability; }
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

  const beginTransaction = (db, data, scope, mode, finished, durability = "default") => {
    const saved = new Map();
    const t = {
      db, data, scope, mode, durability, state: "waiting", active: true, committing: false, sealed: false, ops: [], error: null, queue: [], objects: new Map(), object: null,
      isLive: () => host.isLive(window),
      wake: () => host.task(step),
      acquire: () => lockIn(t, data.area, mode !== "readonly", scope.map((n) => data.stores.get(n)?.id ?? 0), () => {
        if (t.state !== "asking") return unlockIn(t, data.area);
        for (const n of scope) if (data.stores.has(n)) refreshStore(data.stores.get(n));
        t.state = "running"; t.wake();
      }),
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
        unlockIn(t, data.area);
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
    const complete = () => { t.state = "finished"; unlockIn(t, data.area); host.task(() => { fireAt([t.object], "complete"); schedule(data); finished?.(true); }); };
    const commit = () => {
      t.active = false;
      for (const [store, old] of saved) if (store.next !== old.next && data.stores.get(store.name) === store) t.ops.push(1, ["g", store.id], store.next);
      if (mode === "versionchange") t.ops.push(1, ["m"], describeDatabase(data));
      if (!t.ops.length) return complete();
      t.committing = true;
      const changed = mode === "versionchange" ? [...data.stores.values()] : [...saved.keys()];
      const state = host.siteWrite(data.area, t.ops.splice(0), durability === "strict", (ok) => { if (ok) complete(); else t.abort(new DOMException("The transaction could not be saved.", "UnknownError")); }, data.generation, mode === "versionchange" ? [0, ...changed.map((s) => s.id)] : changed.map((s) => s.id));
      for (const s of changed) s.seen = host.databaseRevision(data.area, s.id);
      if (mode === "versionchange") data.seen = host.databaseRevision(data.area, 0);
      if (state === 0) t.abort(new DOMException("The transaction was aborted due to exceeding the storage quota.", "QuotaExceededError"));
      else if (state === 1) complete();
      else t.sealed = true;
    };
    const step = () => {
      if (t.state !== "running") return;
      const next = t.queue.shift();
      if (!next) return commit();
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
  const removeRange = (t, store, r) => { t.touch(store); const gone = within(store.records, r); if (gone.length === store.records.length) t.ops.push(3, ["r", store.id], 0); else for (const g of gone) t.ops.push(2, ["r", store.id, g.key], 0); if (gone.length) store.records.splice(firstAt(store.records, gone[0].key, false), gone.length); };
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
    t.ops.push(1, ["r", store.id, key], value);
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
  const primaryOf = (x) => clone(x.primaryKey ?? x.key), valueOf = (x) => clone(loadedValue(x));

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
    transaction(names, mode = "readonly", options = {}) {
      const { data, closing, upgrade } = this[slot];
      if (closing || (upgrade && upgrade.state !== "finished")) idbError("InvalidStateError", closing ? "The database connection is closing." : "A version change transaction is running.");
      const scope = [...new Set(typeof names === "object" && names?.[Symbol.iterator] ? [...names].map(String) : [String(names)])];
      if (scope.some((n) => !data.stores.has(n))) idbError("NotFoundError", "One of the specified object stores was not found.");
      if (!scope.length) idbError("InvalidAccessError", "The storeNames parameter was empty.");
      if (mode !== "readonly" && mode !== "readwrite") throw new TypeError(`The provided value '${mode}' is not a valid enum value of type IDBTransactionMode.`);
      const durability = String(options?.durability ?? "default");
      if (!["default", "strict", "relaxed"].includes(durability)) throw new TypeError(`Failed to read the 'durability' property from 'IDBTransactionOptions': The provided value '${durability}' is not a valid enum value of type IDBTransactionDurability.`);
      return beginTransaction(this, data, scope, mode, undefined, durability).object;
    }
    createObjectStore(name, options = {}) {
      const t = this[slot].upgrade, { data } = this[slot];
      if (!t || t.state === "finished") idbError("InvalidStateError", "The database is not running a version change transaction.");
      if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
      const keyPath = checkPath(options?.keyPath), autoIncrement = !!options?.autoIncrement;
      name = String(name);
      if (data.stores.has(name)) idbError("ConstraintError", "An object store with the specified name already exists.");
      if (autoIncrement && (keyPath === "" || Array.isArray(keyPath))) idbError("InvalidAccessError", "The autoIncrement option was set but the keyPath option was empty or an array.");
      const s = { id: data.nextId++, area: data.area, name, keyPath, autoIncrement, next: 1, records: [], indexes: new Map(), revision: 0, seen: undefined };
      data.stores.set(name, s);
      t.ops.push(1, ["g", s.id], 1);
      return storeObject(t.object, s);
    }
    deleteObjectStore(name) {
      const t = this[slot].upgrade, { data } = this[slot];
      if (!t || t.state === "finished") idbError("InvalidStateError", "The database is not running a version change transaction.");
      if (!t.active) idbError("TransactionInactiveError", "The transaction is not active.");
      const s = data.stores.get(String(name)) ?? idbError("NotFoundError", "The specified object store was not found.");
      data.stores.delete(s.name);
      t.ops.push(3, ["r", s.id], 0, 2, ["g", s.id], 0);
    }
    close() { const s = this[slot]; if (s.closing) return; s.closing = true; openConnections(s.data); wakeDatabase(s.data); }
  }
  handler(IDBDatabase, "abort", "close", "error", "versionchange");
  tag(IDBDatabase);
  const wakeDatabase = (data) => host.task(() => runOpen(data));
  const runOpen = (data) => {
    data.waiting = data.waiting.filter((w) => w.isLive());
    if (data.busy && !data.busy()) data.busy = null;
    if (!data.busy && data.waiting.length) data.waiting[0].run();
  };
  const enqueueOpen = (data, run) => {
    const entry = {
      isLive: () => host.isLive(window), asked: false, state: 0, lock: 0,
      run() {
        if (entry.state === 2) return run();
        if (entry.state === 1) return;
        entry.state = 1;
        lockIn(entry, data.area, true, [0xffffffff], () => { entry.state = 2; refreshDatabase(data); runOpen(data); });
      },
    };
    data.waiting.push(entry);
    host.task(() => runOpen(data));
    const done = () => { data.waiting = data.waiting.filter((w) => w !== entry); data.busy = null; unlockIn(entry, data.area); if (data.waiting.length) host.task(() => runOpen(data)); };
    return { entry, done };
  };
  const clearWay = (data, entry, request, newVersion) => {
    const isClear = () => !openConnections(data).length && !host.databaseOthers(data.area);
    if (isClear()) return true;
    if (!entry.asked) {
      let isBlocked = false;
      entry.asked = true;
      for (const c of data.connections) if (!c.closing) c.versionChange(data.version, newVersion);
      host.databaseAsk(data.area, data.version, newVersion);
      entry.check = () => {
        if (isClear()) return runOpen(data);
        if (isBlocked || host.databaseUnanswered(data.area)) return;
        isBlocked = true;
        request.dispatchEvent(new IDBVersionChangeEvent("blocked", { oldVersion: data.version, newVersion }));
      };
      host.task(entry.check);
    }
    return false;
  };
  const dataIn = (area) => [...databases().values()].find((d) => d.area === area);
  databaseHooks = {
    databaseLocked(id) { const f = grants.get(id); grants.delete(id); f?.(); },
    databaseUpgrade(area, oldVersion, newVersion) {
      for (const c of dataIn(area)?.connections ?? []) if (!c.closing) c.versionChange(oldVersion, newVersion);
      host.task(() => host.databaseTold(area));
    },
    databaseFreed(area) { dataIn(area)?.waiting[0]?.check?.(); },
  };
  const settle = (request, result, error, event) => { Object.assign(request[slot], { done: true, result, error }); request.dispatchEvent(event ?? new Event(error ? "error" : "success", error ? { bubbles: true, cancelable: true } : undefined)); };
  const checkOrigin = () => { if (location.origin === "null" && location.protocol !== "file:") idbError("SecurityError", "The database cannot be used from an opaque origin."); };
  class IDBFactory extends idbBase(Object) {
    open(name, version) {
      if (version !== undefined) { version = Math.trunc(Number(version)); if (!(version >= 1 && version <= Number.MAX_SAFE_INTEGER)) throw new TypeError("The version provided must not be 0 or negative."); }
      checkOrigin();
      name = String(name);
      const all = databases(), request = makeIdb(IDBOpenDBRequest, { source: null, transaction: null, done: false, error: null });
      const data = all.get(name) ?? newDatabase(name);
      all.set(name, data);
      const { entry, done } = enqueueOpen(data, () => {
        const wanted = version ?? (data.version || 1);
        if (wanted < data.version) { done(); return settle(request, undefined, new DOMException(`The requested version (${wanted}) is less than the existing version (${data.version}).`, "VersionError")); }
        if (wanted > data.version && !clearWay(data, entry, request, wanted)) return;
        all.set(name, data);
        const c = { id: nextGrant++, disconnect: () => host.databaseDisconnect(data.area, c.id), data, version: wanted, closing: false, upgrade: null, object: null, isLive: () => host.isLive(window), versionChange: (oldVersion, newVersion) => host.task(() => { if (!c.closing) c.object.dispatchEvent(new IDBVersionChangeEvent("versionchange", { oldVersion, newVersion })); }) };
        const db = (c.object = makeIdb(IDBDatabase, c));
        data.connections.push(c);
        host.databaseConnect(data.area, c.id);
        if (wanted === data.version) { done(); return settle(request, db, null); }
        const oldVersion = data.version;
        for (const s of data.stores.values()) refreshStore(s);
        const t = (c.upgrade = beginTransaction(db, data, [], "versionchange", (ok) => {
          request[slot].transaction = null; c.upgrade = null;
          if (ok && !c.closing) { done(); return settle(request, db, null); }
          c.closing = true;
          if (!ok) c.version = oldVersion;
          openConnections(data);
          if (!data.version) all.delete(name);
          done();
          settle(request, undefined, new DOMException("The connection was closed or the version change was aborted.", "AbortError"));
        }));
        data.busy = () => { if (t.isLive()) return true; if (!t.sealed) t.undo(); t.state = "finished"; return false; };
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
      const data = all.get(name) ?? newDatabase(name);
      all.set(name, data);
      const { entry, done } = enqueueOpen(data, () => {
        if (!clearWay(data, entry, request, null)) return;
        const oldVersion = data.version;
        data.stores = new Map(); data.version = 0;
        const finish = () => {
          if (data.waiting.length < 2) all.delete(name);
          done();
          settle(request, undefined, null, new IDBVersionChangeEvent("success", { oldVersion, newVersion: null }));
        };
        if (!oldVersion) return finish();
        data.busy = () => host.isLive(window);
        const state = host.siteWrite(data.area, [3, [], 0], false, finish, data.generation, [0]);
        data.seen = undefined;
        if (state !== 2) finish();
      });
      return request;
    }
    async databases() {
      checkOrigin();
      const out = [];
      for (const name of host.siteNames()) { const version = host.siteRead("db:" + name, ["m"])?.version; if (version) out.push({ name, version }); }
      return out;
    }
    cmp(a, b) { return compareKeys(validKey(a), validKey(b)); }
  }
  tag(IDBFactory);
  const factory = makeIdb(IDBFactory, null);
  Object.defineProperty(window, "indexedDB", { configurable: true, enumerable: true, get: () => factory });
  }

  let createWebgl, flushGl;
  {
  const glValues = "DEPTH_BUFFER_BIT 100 STENCIL_BUFFER_BIT 400 COLOR_BUFFER_BIT 4000 POINTS 0 LINES 1 LINE_LOOP 2 LINE_STRIP 3 TRIANGLES 4 TRIANGLE_STRIP 5 TRIANGLE_FAN 6 ZERO 0 ONE 1 SRC_COLOR 300 ONE_MINUS_SRC_COLOR 301 SRC_ALPHA 302 ONE_MINUS_SRC_ALPHA 303 DST_ALPHA 304 ONE_MINUS_DST_ALPHA 305 DST_COLOR 306 ONE_MINUS_DST_COLOR 307 SRC_ALPHA_SATURATE 308 FUNC_ADD 8006 BLEND_EQUATION 8009 BLEND_EQUATION_RGB 8009 BLEND_EQUATION_ALPHA 883d FUNC_SUBTRACT 800a FUNC_REVERSE_SUBTRACT 800b BLEND_DST_RGB 80c8 BLEND_SRC_RGB 80c9 BLEND_DST_ALPHA 80ca BLEND_SRC_ALPHA 80cb CONSTANT_COLOR 8001 ONE_MINUS_CONSTANT_COLOR 8002 CONSTANT_ALPHA 8003 ONE_MINUS_CONSTANT_ALPHA 8004 BLEND_COLOR 8005 ARRAY_BUFFER 8892 ELEMENT_ARRAY_BUFFER 8893 ARRAY_BUFFER_BINDING 8894 ELEMENT_ARRAY_BUFFER_BINDING 8895 STREAM_DRAW 88e0 STATIC_DRAW 88e4 DYNAMIC_DRAW 88e8 BUFFER_SIZE 8764 BUFFER_USAGE 8765 CURRENT_VERTEX_ATTRIB 8626 FRONT 404 BACK 405 FRONT_AND_BACK 408 CULL_FACE b44 BLEND be2 DITHER bd0 STENCIL_TEST b90 DEPTH_TEST b71 SCISSOR_TEST c11 POLYGON_OFFSET_FILL 8037 SAMPLE_ALPHA_TO_COVERAGE 809e SAMPLE_COVERAGE 80a0 NO_ERROR 0 INVALID_ENUM 500 INVALID_VALUE 501 INVALID_OPERATION 502 OUT_OF_MEMORY 505 CW 900 CCW 901 LINE_WIDTH b21 ALIASED_POINT_SIZE_RANGE 846d ALIASED_LINE_WIDTH_RANGE 846e CULL_FACE_MODE b45 FRONT_FACE b46 DEPTH_RANGE b70 DEPTH_WRITEMASK b72 DEPTH_CLEAR_VALUE b73 DEPTH_FUNC b74 STENCIL_CLEAR_VALUE b91 STENCIL_FUNC b92 STENCIL_FAIL b94 STENCIL_PASS_DEPTH_FAIL b95 STENCIL_PASS_DEPTH_PASS b96 STENCIL_REF b97 STENCIL_VALUE_MASK b93 STENCIL_WRITEMASK b98 STENCIL_BACK_FUNC 8800 STENCIL_BACK_FAIL 8801 STENCIL_BACK_PASS_DEPTH_FAIL 8802 STENCIL_BACK_PASS_DEPTH_PASS 8803 STENCIL_BACK_REF 8ca3 STENCIL_BACK_VALUE_MASK 8ca4 STENCIL_BACK_WRITEMASK 8ca5 VIEWPORT ba2 SCISSOR_BOX c10 COLOR_CLEAR_VALUE c22 COLOR_WRITEMASK c23 UNPACK_ALIGNMENT cf5 PACK_ALIGNMENT d05 MAX_TEXTURE_SIZE d33 MAX_VIEWPORT_DIMS d3a SUBPIXEL_BITS d50 RED_BITS d52 GREEN_BITS d53 BLUE_BITS d54 ALPHA_BITS d55 DEPTH_BITS d56 STENCIL_BITS d57 POLYGON_OFFSET_UNITS 2a00 POLYGON_OFFSET_FACTOR 8038 TEXTURE_BINDING_2D 8069 SAMPLE_BUFFERS 80a8 SAMPLES 80a9 SAMPLE_COVERAGE_VALUE 80aa SAMPLE_COVERAGE_INVERT 80ab COMPRESSED_TEXTURE_FORMATS 86a3 DONT_CARE 1100 FASTEST 1101 NICEST 1102 GENERATE_MIPMAP_HINT 8192 BYTE 1400 UNSIGNED_BYTE 1401 SHORT 1402 UNSIGNED_SHORT 1403 INT 1404 UNSIGNED_INT 1405 FLOAT 1406 DEPTH_COMPONENT 1902 ALPHA 1906 RGB 1907 RGBA 1908 LUMINANCE 1909 LUMINANCE_ALPHA 190a UNSIGNED_SHORT_4_4_4_4 8033 UNSIGNED_SHORT_5_5_5_1 8034 UNSIGNED_SHORT_5_6_5 8363 FRAGMENT_SHADER 8b30 VERTEX_SHADER 8b31 MAX_VERTEX_ATTRIBS 8869 MAX_VERTEX_UNIFORM_VECTORS 8dfb MAX_VARYING_VECTORS 8dfc MAX_COMBINED_TEXTURE_IMAGE_UNITS 8b4d MAX_VERTEX_TEXTURE_IMAGE_UNITS 8b4c MAX_TEXTURE_IMAGE_UNITS 8872 MAX_FRAGMENT_UNIFORM_VECTORS 8dfd SHADER_TYPE 8b4f DELETE_STATUS 8b80 LINK_STATUS 8b82 VALIDATE_STATUS 8b83 ATTACHED_SHADERS 8b85 ACTIVE_UNIFORMS 8b86 ACTIVE_ATTRIBUTES 8b89 SHADING_LANGUAGE_VERSION 8b8c CURRENT_PROGRAM 8b8d NEVER 200 LESS 201 EQUAL 202 LEQUAL 203 GREATER 204 NOTEQUAL 205 GEQUAL 206 ALWAYS 207 KEEP 1e00 REPLACE 1e01 INCR 1e02 DECR 1e03 INVERT 150a INCR_WRAP 8507 DECR_WRAP 8508 VENDOR 1f00 RENDERER 1f01 VERSION 1f02 NEAREST 2600 LINEAR 2601 NEAREST_MIPMAP_NEAREST 2700 LINEAR_MIPMAP_NEAREST 2701 NEAREST_MIPMAP_LINEAR 2702 LINEAR_MIPMAP_LINEAR 2703 TEXTURE_MAG_FILTER 2800 TEXTURE_MIN_FILTER 2801 TEXTURE_WRAP_S 2802 TEXTURE_WRAP_T 2803 TEXTURE_2D de1 TEXTURE 1702 TEXTURE_CUBE_MAP 8513 TEXTURE_BINDING_CUBE_MAP 8514 TEXTURE_CUBE_MAP_POSITIVE_X 8515 TEXTURE_CUBE_MAP_NEGATIVE_X 8516 TEXTURE_CUBE_MAP_POSITIVE_Y 8517 TEXTURE_CUBE_MAP_NEGATIVE_Y 8518 TEXTURE_CUBE_MAP_POSITIVE_Z 8519 TEXTURE_CUBE_MAP_NEGATIVE_Z 851a MAX_CUBE_MAP_TEXTURE_SIZE 851c ACTIVE_TEXTURE 84e0 REPEAT 2901 CLAMP_TO_EDGE 812f MIRRORED_REPEAT 8370 FLOAT_VEC2 8b50 FLOAT_VEC3 8b51 FLOAT_VEC4 8b52 INT_VEC2 8b53 INT_VEC3 8b54 INT_VEC4 8b55 BOOL 8b56 BOOL_VEC2 8b57 BOOL_VEC3 8b58 BOOL_VEC4 8b59 FLOAT_MAT2 8b5a FLOAT_MAT3 8b5b FLOAT_MAT4 8b5c SAMPLER_2D 8b5e SAMPLER_CUBE 8b60 VERTEX_ATTRIB_ARRAY_ENABLED 8622 VERTEX_ATTRIB_ARRAY_SIZE 8623 VERTEX_ATTRIB_ARRAY_STRIDE 8624 VERTEX_ATTRIB_ARRAY_TYPE 8625 VERTEX_ATTRIB_ARRAY_NORMALIZED 886a VERTEX_ATTRIB_ARRAY_POINTER 8645 VERTEX_ATTRIB_ARRAY_BUFFER_BINDING 889f IMPLEMENTATION_COLOR_READ_TYPE 8b9a IMPLEMENTATION_COLOR_READ_FORMAT 8b9b COMPILE_STATUS 8b81 LOW_FLOAT 8df0 MEDIUM_FLOAT 8df1 HIGH_FLOAT 8df2 LOW_INT 8df3 MEDIUM_INT 8df4 HIGH_INT 8df5 FRAMEBUFFER 8d40 RENDERBUFFER 8d41 RGBA4 8056 RGB5_A1 8057 RGB565 8d62 DEPTH_COMPONENT16 81a5 STENCIL_INDEX8 8d48 DEPTH_STENCIL 84f9 RENDERBUFFER_WIDTH 8d42 RENDERBUFFER_HEIGHT 8d43 RENDERBUFFER_INTERNAL_FORMAT 8d44 RENDERBUFFER_RED_SIZE 8d50 RENDERBUFFER_GREEN_SIZE 8d51 RENDERBUFFER_BLUE_SIZE 8d52 RENDERBUFFER_ALPHA_SIZE 8d53 RENDERBUFFER_DEPTH_SIZE 8d54 RENDERBUFFER_STENCIL_SIZE 8d55 FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE 8cd0 FRAMEBUFFER_ATTACHMENT_OBJECT_NAME 8cd1 FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL 8cd2 FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE 8cd3 COLOR_ATTACHMENT0 8ce0 DEPTH_ATTACHMENT 8d00 STENCIL_ATTACHMENT 8d20 DEPTH_STENCIL_ATTACHMENT 821a NONE 0 FRAMEBUFFER_COMPLETE 8cd5 FRAMEBUFFER_INCOMPLETE_ATTACHMENT 8cd6 FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT 8cd7 FRAMEBUFFER_INCOMPLETE_DIMENSIONS 8cd9 FRAMEBUFFER_UNSUPPORTED 8cdd FRAMEBUFFER_BINDING 8ca6 RENDERBUFFER_BINDING 8ca7 MAX_RENDERBUFFER_SIZE 84e8 INVALID_FRAMEBUFFER_OPERATION 506 UNPACK_FLIP_Y_WEBGL 9240 UNPACK_PREMULTIPLY_ALPHA_WEBGL 9241 CONTEXT_LOST_WEBGL 9242 UNPACK_COLORSPACE_CONVERSION_WEBGL 9243 BROWSER_DEFAULT_WEBGL 9244".split(" ");
  const GL = {};
  for (let i = 0; i < glValues.length; i += 2) GL[glValues[i]] = parseInt(glValues[i + 1], 16);
  for (let i = 0; i < 32; i++) GL["TEXTURE" + i] = 0x84c0 + i;
  const glTypes = { float: GL.FLOAT, vec2: 0x8b50, vec3: 0x8b51, vec4: 0x8b52, int: GL.INT, ivec2: 0x8b53, ivec3: 0x8b54, ivec4: 0x8b55, bool: 0x8b56, bvec2: 0x8b57, bvec3: 0x8b58, bvec4: 0x8b59, mat2: 0x8b5a, mat3: 0x8b5b, mat4: 0x8b5c, sampler2D: 0x8b5e, samplerCube: 0x8b60, uint: GL.UNSIGNED_INT, uvec2: 0x8dc6, uvec3: 0x8dc7, uvec4: 0x8dc8, mat2x3: 0x8b65, mat2x4: 0x8b66, mat3x2: 0x8b67, mat3x4: 0x8b68, mat4x2: 0x8b69, mat4x3: 0x8b6a, sampler3D: 0x8b5f, sampler2DArray: 0x8dc1, sampler2DShadow: 0x8b62, samplerCubeShadow: 0x8dc5, sampler2DArrayShadow: 0x8dc4, isampler2D: 0x8dca, isampler3D: 0x8dcb, isamplerCube: 0x8dcc, isampler2DArray: 0x8dcf, usampler2D: 0x8dd2, usampler3D: 0x8dd3, usamplerCube: 0x8dd4, usampler2DArray: 0x8dd7 };
  const glKey = Symbol("gl");
  let mayMakeGl = false;
  const makeGl = (c, state) => { mayMakeGl = true; const o = new c(); mayMakeGl = false; Object.defineProperty(o, glKey, { value: state }); return o; };
  const glClass = (name, parent = Object) => { const c = { [name]: class extends parent { constructor() { if (!mayMakeGl) throw new TypeError("Illegal constructor"); super(); } } }[name]; tag(c); return c; };
  const WebGLObject = glClass("WebGLObject"), WebGLBuffer = glClass("WebGLBuffer", WebGLObject), WebGLFramebuffer = glClass("WebGLFramebuffer", WebGLObject), WebGLProgram = glClass("WebGLProgram", WebGLObject), WebGLRenderbuffer = glClass("WebGLRenderbuffer", WebGLObject), WebGLShader = glClass("WebGLShader", WebGLObject), WebGLTexture = glClass("WebGLTexture", WebGLObject), WebGLVertexArrayObjectOES = glClass("WebGLVertexArrayObjectOES", WebGLObject), WebGLUniformLocation = glClass("WebGLUniformLocation");
  tag(class WebGLActiveInfo { #v; constructor(...v) { if (!mayMakeGl) throw new TypeError("Illegal constructor"); this.#v = v; } get name() { return this.#v[0]; } get size() { return this.#v[1]; } get type() { return this.#v[2]; } });
  tag(class WebGLShaderPrecisionFormat { #v; constructor(...v) { if (!mayMakeGl) throw new TypeError("Illegal constructor"); this.#v = v; } get rangeMin() { return this.#v[0]; } get rangeMax() { return this.#v[1]; } get precision() { return this.#v[2]; } });
  const makeInfo = (c, ...v) => { mayMakeGl = true; const o = new c(...v); mayMakeGl = false; return o; };
  const WebGLContextEvent = tag(class WebGLContextEvent extends Event { constructor(type, init) { super(type, init); this.statusMessage = init?.statusMessage ?? ""; } });

  const maxSize = 4096;
  const isPowerOfTwo = (n) => n > 0 && (n & (n - 1)) === 0;
  const newAttributes = () => Array.from({ length: 16 }, () => ({ on: false, size: 4, type: GL.FLOAT, normalized: false, stride: 0, offset: 0, buffer: null, divisor: 0, whole: false }));
  const newState = (canvas, attributes, two) => ({
    two, bound: two ? { 0x8f36: null, 0x8f37: null, 0x88eb: null, 0x88ec: null, 0x8c8e: null, 0x8a11: null } : {}, uniformBuffers: [], queries: {}, reading: null, readPoint: GL.BACK, drawPoint: GL.BACK, valueTypes: [],
    canvas, attributes, error: 0, lost: false, frame: -1, dirty: false, width: 0, height: 0,
    enabled: { [GL.DITHER]: true }, buffer: null, vao: null, plain: { attributes: newAttributes(), elements: null }, values: Array.from({ length: 16 }, () => [0, 0, 0, 1]),
    program: null, framebuffer: null, renderbuffer: null, unit: 0, units: Array.from({ length: 32 }, () => ({ [GL.TEXTURE_2D]: null, [GL.TEXTURE_CUBE_MAP]: null, ...(two && { 0x806f: null, 0x8c1a: null }) })),
    viewport: [0, 0, 0, 0], scissor: [0, 0, 0, 0], range: [0, 1], clearColor: [0, 0, 0, 0], clearDepth: 1, clearStencil: 0, colorMask: [true, true, true, true], depthMask: true, depthFunc: GL.LESS,
    cull: GL.BACK, front: GL.CCW, equations: [GL.FUNC_ADD, GL.FUNC_ADD], factors: [1, 0, 1, 0], blendColor: [0, 0, 0, 0], offset: [0, 0], lineWidth: 1, coverage: [1, false], hint: GL.DONT_CARE,
    stencils: [0, 1].map(() => ({ func: GL.ALWAYS, ref: 0, read: 0xffffffff, write: 0xffffffff, fail: GL.KEEP, zfail: GL.KEEP, zpass: GL.KEEP })),
    unpack: { [GL.UNPACK_ALIGNMENT]: 4, [GL.PACK_ALIGNMENT]: 4, [GL.UNPACK_FLIP_Y_WEBGL]: false, [GL.UNPACK_PREMULTIPLY_ALPHA_WEBGL]: false, [GL.UNPACK_COLORSPACE_CONVERSION_WEBGL]: GL.BROWSER_DEFAULT_WEBGL, ...(two && { 0x0cf2: 0, 0x0cf3: 0, 0x0cf4: 0, 0x806d: 0, 0x806e: 0, 0x0d02: 0, 0x0d03: 0, 0x0d04: 0 }) },
    color: null, depth: null, stencil: null, packed: new Float64Array(256), extensions: {}, handled: new WeakSet(),
  });
  const own = (g, o, c) => { if (o === null || o === undefined) return null; if (!(o instanceof c)) throw new TypeError(`parameter 1 is not of type '${c.name}'.`); if (o[glKey].context !== g) { g.fail(GL.INVALID_OPERATION); return null; } return o; };

  class GlState {
    constructor(canvas, attributes, two) { Object.assign(this, newState(canvas, attributes, two)); this.feedback = this.plainFeedback = newFeedback(this); this.resize(); this.viewport = [0, 0, this.width, this.height]; this.scissor = [0, 0, this.width, this.height]; }
    fail(code) { if (!this.error) this.error = code; return null; }
    resize() {
      const { width, height } = this.canvas;
      if (width === this.width && height === this.height && this.color) return;
      this.width = width; this.height = height;
      this.color = new Uint8Array(width * height * 4);
      this.depth = this.attributes.depth ? new Float32Array(width * height).fill(1) : null;
      this.stencil = this.attributes.stencil ? new Uint8Array(width * height) : null;
      if (!this.attributes.alpha) host.glRestrict(this.color, GL.RGB);
    }
    begin() {
      this.resize();
      if (!this.dirty && this.frame >= 0 && !this.attributes.preserveDrawingBuffer && host.glFrame() !== this.frame) {
        this.color.fill(0); this.depth?.fill(1); this.stencil?.fill(0);
        if (!this.attributes.alpha) host.glRestrict(this.color, GL.RGB);
      }
      this.frame = -1;
    }
    touched() {
      if (this.framebuffer || this.dirty) return;
      this.dirty = true;
      Promise.resolve().then(() => this.present());
    }
    present() {
      if (!this.dirty) return;
      this.dirty = false;
      this.frame = host.glFrame();
      this.resize();
      host.glPresent(this.canvas, this.color, this.attributes.alpha, this.attributes.premultipliedAlpha);
    }
    target() {
      if (!this.framebuffer) { this.begin(); return { width: this.width, height: this.height, colors: [this.drawPoint ? this.own() : null], depth: this.depth, stencil: this.stencil }; }
      const f = this.framebuffer[glKey];
      if (statusOf(f) !== GL.FRAMEBUFFER_COMPLETE) return this.fail(GL.INVALID_FRAMEBUFFER_OPERATION);
      return targetOf(f);
    }
    own() { const { alpha } = this.attributes; return { data: this.color, kind: 0, format: glFormats.get(alpha ? 0x8058 : 0x8051), mask: alpha ? 15 : 7, width: this.width, height: this.height }; }
    source() {
      if (!this.reading) { this.begin(); return this.readPoint ? this.own() : this.fail(GL.INVALID_OPERATION); }
      const f = this.reading[glKey], a = f.attachments[f.read];
      if (statusOf(f) !== GL.FRAMEBUFFER_COMPLETE) return this.fail(GL.INVALID_FRAMEBUFFER_OPERATION);
      return a ? colorOf(a) : this.fail(GL.INVALID_OPERATION);
    }
    vertices() { return this.vao ? this.vao[glKey] : this.plain; }
    texture(target) {
      const cube = target >= GL.TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL.TEXTURE_CUBE_MAP_NEGATIVE_Z;
      if (!cube && !(target in this.units[0])) return this.fail(GL.INVALID_ENUM);
      return this.units[this.unit][cube ? GL.TEXTURE_CUBE_MAP : target]?.[glKey] ?? this.fail(GL.INVALID_OPERATION);
    }
  }
  const glFormats = new Map();
  for (const line of "8229 1903 0 1401 1|8f94 1903 2 1400 0|822d 1903 2 140b,1406 2|822e 1903 2 1406 3|8232 8d94 3 1401 1|8231 8d94 3 1400 1|8234 8d94 3 1403 1|8233 8d94 3 1402 1|8236 8d94 3 1405 1|8235 8d94 3 1404 1|822b 8227 0 1401 1|8f95 8227 2 1400 0|822f 8227 2 140b,1406 2|8230 8227 2 1406 3|8238 8228 3 1401 1|8237 8228 3 1400 1|823a 8228 3 1403 1|8239 8228 3 1402 1|823c 8228 3 1405 1|823b 8228 3 1404 1|8051 1907 0 1401 1|8c41 1907 1 1401 0|8d62 1907 0 1401,8363 1|8f96 1907 2 1400 0|8c3a 1907 2 8c3b,140b,1406 3|8c3d 1907 2 8c3e,140b,1406 0|881b 1907 2 140b,1406 0|8815 1907 2 1406 0|8d7d 8d98 3 1401 0|8d8f 8d98 3 1400 0|8d77 8d98 3 1403 0|8d89 8d98 3 1402 0|8d71 8d98 3 1405 0|8d83 8d98 3 1404 0|8058 1908 0 1401 1|8c43 1908 1 1401 1|8f97 1908 2 1400 0|8057 1908 0 1401,8034,8368 1|8056 1908 0 1401,8033 1|8059 1908 0 8368 1|881a 1908 2 140b,1406 2|8814 1908 2 1406 3|8d7c 8d99 3 1401 1|8d8e 8d99 3 1400 1|906f 8d99 3 8368 1|8d76 8d99 3 1403 1|8d88 8d99 3 1402 1|8d70 8d99 3 1405 1|8d82 8d99 3 1404 1|81a5 1902 4 1403,1405 0|81a6 1902 4 1405 0|8cac 1902 4 1406 0|88f0 84f9 4 84fa 0|8cad 84f9 4 8dad 0|1908 1908 0 1401,8033,8034 1|1907 1907 0 1401,8363 1|1909 1909 0 1401 0|190a 190a 0 1401 0|1906 1906 0 1401 0".split("|")) {
    const [internal, base, kind, types, drawn] = line.split(" ");
    glFormats.set(parseInt(internal, 16), { internal: parseInt(internal, 16), base: parseInt(base, 16), kind: Number(kind), types: types.split(",").map((x) => parseInt(x, 16)), drawn: Number(drawn) });
  }
  const isUnsignedFormat = new Set([0x8232, 0x8234, 0x8236, 0x8238, 0x823a, 0x823c, 0x8d7d, 0x8d77, 0x8d71, 0x8d7c, 0x906f, 0x8d76, 0x8d70]);
  const masksOf = { 0x1903: 1, 0x8d94: 1, 0x8227: 3, 0x8228: 3, 0x1907: 7, 0x8d98: 7, 0x1908: 15, 0x8d99: 15 };
  const channelsOf = { 0x1903: 1, 0x8d94: 1, 0x8227: 2, 0x8228: 2, 0x1907: 3, 0x8d98: 3, 0x1908: 4, 0x8d99: 4, 0x1909: 1, 0x190a: 2, 0x1906: 1, 0x1902: 1, 0x84f9: 1 };
  const packedSizes = { 0x8033: 2, 0x8034: 2, 0x8363: 2, 0x8368: 4, 0x8c3b: 4, 0x8c3e: 4, 0x84fa: 4, 0x8dad: 8 };
  const viewsOf = { 0x1400: [Int8Array], 0x1401: [Uint8Array, Uint8ClampedArray], 0x1402: [Int16Array], 0x1403: [Uint16Array], 0x1404: [Int32Array], 0x1405: [Uint32Array], 0x1406: [Float32Array], 0x140b: [Uint16Array], 0x8033: [Uint16Array], 0x8034: [Uint16Array], 0x8363: [Uint16Array], 0x8368: [Uint32Array], 0x8c3b: [Uint32Array], 0x8c3e: [Uint32Array], 0x84fa: [Uint32Array], 0x8dad: [] };
  const unitOf = (type) => (type === GL.FLOAT || type === GL.INT || type === GL.UNSIGNED_INT ? 4 : type === 0x140b || type === GL.SHORT || type === GL.UNSIGNED_SHORT ? 2 : 1);
  const texelSize = (format, type) => packedSizes[type] ?? channelsOf[format] * unitOf(type);
  const texels = (kind, n) => new [Uint8Array, Uint8Array, Float32Array, Uint32Array, Float32Array][kind](kind === 4 ? n : n * 4);
  const blankImage = (format, width, height, depth = 1) => {
    const n = width * height * depth, data = texels(format.kind, n);
    if (format.kind === 4) data.fill(1); else host.glRestrict(data, format.base, format.kind);
    return { width, height, depth, data, format, stencil: format.base === 0x84f9 ? new Uint8Array(n) : null };
  };
  const colorPoints = [0, 1, 2, 3].map((i) => GL.COLOR_ATTACHMENT0 + i);
  const imageAt = (a) => (a.renderbuffer ? a.renderbuffer[glKey].image : a.texture[glKey].faces[a.face][a.level]);
  const sliceOf = (a, name) => {
    const image = imageAt(a), all = image[name];
    if (!all || image.depth === 1) return all;
    const n = image.width * image.height * (name === "data" && image.format.kind !== 4 ? 4 : 1);
    return all.subarray(n * a.layer, n * (a.layer + 1));
  };
  const isDrawable = (g, f) => f.drawn === 1 || (f.drawn > 1 && !!(g.extensions.EXT_color_buffer_float || (f.drawn === 2 && g.extensions.EXT_color_buffer_half_float)));
  const statusOf = (f) => {
    const g = f.context, points = Object.keys(f.attachments);
    if (!points.length) return GL.FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT;
    let size = null;
    for (const point of points) {
      const a = f.attachments[point], image = imageAt(a), p = Number(point);
      if (!image || !image.width || !image.height || a.layer >= image.depth) return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
      const depth = image.format?.kind === 4 && image.data;
      if (p === GL.DEPTH_ATTACHMENT ? !depth : p === GL.STENCIL_ATTACHMENT ? !image.stencil : p === GL.DEPTH_STENCIL_ATTACHMENT ? !depth || !image.stencil : !image.data || depth || !isDrawable(g, image.format)) return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
      if (size && (size[0] !== image.width || size[1] !== image.height)) return GL.FRAMEBUFFER_INCOMPLETE_DIMENSIONS;
      size = [image.width, image.height];
    }
    const [d, s, both] = [GL.DEPTH_ATTACHMENT, GL.STENCIL_ATTACHMENT, GL.DEPTH_STENCIL_ATTACHMENT].map((p) => f.attachments[p]);
    if ((both && (d || s)) || (d && s && (!g.two || imageAt(d) !== imageAt(s)))) return GL.FRAMEBUFFER_UNSUPPORTED;
    return GL.FRAMEBUFFER_COMPLETE;
  };
  const colorOf = (a) => { const { format, width, height } = imageAt(a); return { data: sliceOf(a, "data"), kind: format.kind, format, mask: masksOf[format.base], width, height }; };
  const targetOf = (f) => {
    const { attachments: list } = f, { width, height } = imageAt(Object.values(list)[0]);
    const depth = list[GL.DEPTH_ATTACHMENT] ?? list[GL.DEPTH_STENCIL_ATTACHMENT], stencil = list[GL.STENCIL_ATTACHMENT] ?? list[GL.DEPTH_STENCIL_ATTACHMENT];
    return { width, height, colors: colorPoints.map((p, i) => (f.draws[i] === p && list[p] ? colorOf(list[p]) : null)), depth: depth ? sliceOf(depth, "data") : null, stencil: stencil ? sliceOf(stencil, "stencil") : null };
  };
  const wrapModes = [GL.REPEAT, GL.CLAMP_TO_EDGE, GL.MIRRORED_REPEAT];
  const shapes = { [GL.TEXTURE_2D]: 0, [GL.TEXTURE_CUBE_MAP]: 1, 0x806f: 2, 0x8c1a: 3 };
  const levelsOf = (t, mips) => { const p = t.parameters, low = t.immutable ? Math.min(p[0x813c], t.immutable - 1) : p[0x813c], base = t.faces[0][low]; if (!base) return null; const most = 31 - Math.clz32(Math.max(base.width, base.height, t.target === 0x806f ? base.depth : 1)); return [base, low, mips ? Math.max(1, Math.min(most, p[0x813d] - low, t.immutable ? t.immutable - 1 - low : 99) + 1) : 1]; };
  const nativeTexture = (g, t, sampler) => {
    const key = sampler?.[glKey] ?? t, held = t.native?.get(key);
    if (held && held.version === key.version) return held.value;
    const make = () => {
      const p = key.parameters, small = p[GL.TEXTURE_MIN_FILTER], big = p[GL.TEXTURE_MAG_FILTER], mips = small !== GL.NEAREST && small !== GL.LINEAR;
      const found = levelsOf(t, mips);
      if (!found) return null;
      const [base, low, levels] = found, { width, height, depth, format } = base;
      if (!width || !height || !depth) return null;
      const wraps = [GL.TEXTURE_WRAP_S, GL.TEXTURE_WRAP_T, 0x8072].map((n) => wrapModes.indexOf(p[n] ?? GL.REPEAT));
      if (!g.two && (!isPowerOfTwo(width) || !isPowerOfTwo(height)) && (mips || (!t.cube && (wraps[0] !== 1 || wraps[1] !== 1)))) return null;
      if (t.cube && width !== height) return null;
      const compares = p[0x884c] === 0x884e, smooth = big === GL.LINEAR || (small !== GL.NEAREST && small !== GL.NEAREST_MIPMAP_NEAREST);
      if (smooth && (format.kind === 3 || (format.kind === 4 && !compares))) return null;
      const data = [];
      for (let f = 0; f < (t.cube ? 6 : 1); f++) for (let l = 0; l < levels; l++) {
        const image = t.faces[f][low + l];
        if (!image || image.format !== format || image.width !== Math.max(1, width >> l) || image.height !== Math.max(1, height >> l) || image.depth !== (t.target === 0x806f ? Math.max(1, depth >> l) : depth)) return null;
        data.push(image.data);
      }
      return [Float64Array.of(shapes[t.target], levels, width, height, small, big, ...wraps, depth, format.kind, compares ? p[0x884d] : 0, g.two ? 1 : 0, p[0x813a] ?? -1000, p[0x813b] ?? 1000), ...data];
    };
    const value = make();
    (t.native ??= new Map()).set(key, { version: key.version, value });
    return value;
  };

  const glEnums = (...names) => { const s = new Set(names.map((n) => GL[n])); return (v) => s.has(v); };
  const isFunc = glEnums("NEVER", "LESS", "EQUAL", "LEQUAL", "GREATER", "NOTEQUAL", "GEQUAL", "ALWAYS"), isStencilOp = glEnums("KEEP", "ZERO", "REPLACE", "INCR", "INCR_WRAP", "DECR", "DECR_WRAP", "INVERT"), isFace = glEnums("FRONT", "BACK", "FRONT_AND_BACK"), isEquation = glEnums("FUNC_ADD", "FUNC_SUBTRACT", "FUNC_REVERSE_SUBTRACT");
  const isFactor = glEnums("ZERO", "ONE", "SRC_COLOR", "ONE_MINUS_SRC_COLOR", "DST_COLOR", "ONE_MINUS_DST_COLOR", "SRC_ALPHA", "ONE_MINUS_SRC_ALPHA", "DST_ALPHA", "ONE_MINUS_DST_ALPHA", "CONSTANT_COLOR", "ONE_MINUS_CONSTANT_COLOR", "CONSTANT_ALPHA", "ONE_MINUS_CONSTANT_ALPHA", "SRC_ALPHA_SATURATE");
  const isCapability = glEnums("BLEND", "CULL_FACE", "DEPTH_TEST", "DITHER", "POLYGON_OFFSET_FILL", "SAMPLE_ALPHA_TO_COVERAGE", "SAMPLE_COVERAGE", "SCISSOR_TEST", "STENCIL_TEST"), isFormat = glEnums("ALPHA", "RGB", "RGBA", "LUMINANCE", "LUMINANCE_ALPHA"), isUsage = glEnums("STREAM_DRAW", "STATIC_DRAW", "DYNAMIC_DRAW");
  const isTexelType = glEnums("UNSIGNED_BYTE", "UNSIGNED_SHORT_4_4_4_4", "UNSIGNED_SHORT_5_5_5_1", "UNSIGNED_SHORT_5_6_5"), isAttributeType = glEnums("BYTE", "UNSIGNED_BYTE", "SHORT", "UNSIGNED_SHORT", "FLOAT"), isAttachment = glEnums("COLOR_ATTACHMENT0", "DEPTH_ATTACHMENT", "STENCIL_ATTACHMENT", "DEPTH_STENCIL_ATTACHMENT");
  const sidesOf = (face) => (face === GL.FRONT ? [0] : face === GL.BACK ? [1] : [0, 1]);
  const clamp01 = (x) => Math.min(1, Math.max(0, +x || 0));
  const sourceBytes = (g, source, type, offset) => {
    const buffer = g.bound[0x88ec];
    if (typeof source === "number") {
      if (!buffer) return g.fail(GL.INVALID_OPERATION);
      if (source % (packedSizes[type] ?? unitOf(type))) return g.fail(GL.INVALID_OPERATION);
      const { data } = buffer[glKey];
      return source > data.length ? g.fail(GL.INVALID_OPERATION) : data.subarray(source);
    }
    if (buffer) return g.fail(GL.INVALID_OPERATION);
    if (!ArrayBuffer.isView(source)) throw new TypeError("parameter 9 is not of type 'ArrayBufferView'.");
    if (!viewsOf[type].some((c) => source instanceof c)) return g.fail(GL.INVALID_OPERATION);
    if (offset > source.length) return g.fail(GL.INVALID_VALUE);
    return bytesOf(offset ? source.subarray(offset) : source);
  };
  const unpackPixels = (g, to, w, h, d, format, type, source, offset) => {
    if (source === null || source === undefined) return g.bound[0x88ec] ? g.fail(GL.INVALID_OPERATION) : blankImage(to, w, h, d);
    const bytes = sourceBytes(g, source, type, offset | 0);
    if (!bytes) return null;
    const u = g.unpack, size = texelSize(format, type), align = u[GL.UNPACK_ALIGNMENT];
    const row = Math.ceil(((u[0x0cf2] || w) * size) / align) * align, slice = row * (u[0x806e] || h), start = (u[0x806d] ?? 0) * slice + (u[0x0cf3] ?? 0) * row + (u[0x0cf4] ?? 0) * size;
    const image = { width: w, height: h, depth: d, data: null, format: to, stencil: to.base === 0x84f9 ? new Uint8Array(w * h * d) : null };
    if (w && h && d && bytes.length < start + slice * (d - 1) + row * (h - 1) + w * size) return g.fail(GL.INVALID_OPERATION);
    if (d !== 1) image.data = texels(to.kind, w * h * d);
    for (let z = 0; z < d; z++) {
      const from = start || z ? bytes.subarray(start + z * slice) : bytes;
      const part = host.glUnpack(from, w, h, format, type, row, u[GL.UNPACK_FLIP_Y_WEBGL], u[GL.UNPACK_PREMULTIPLY_ALPHA_WEBGL], to.kind);
      if (d === 1) image.data = part; else image.data.set(part, part.length * z);
      if (image.stencil) for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) image.stencil[(z * h + y) * w + x] = from[y * row + x * size + (type === 0x84fa ? 0 : 4)];
    }
    if (masksOf[format] !== masksOf[to.base]) host.glRestrict(image.data, to.base, to.kind);
    return image;
  };
  const unpackImage = (g, to, source, w, h) => {
    let picture;
    if (g.bound[0x88ec] || to.kind > 2) return g.fail(GL.INVALID_OPERATION);
    if (source instanceof ImageData) picture = [source.width, source.height, bytesOf(source.data)];
    else if (source instanceof HTMLImageElement || source instanceof HTMLCanvasElement || source instanceof HTMLVideoElement) { flushGl(source); picture = host.glPicture(source); }
    else throw new TypeError("Overload resolution failed.");
    const [across, down, raw] = picture ?? [0, 0, new Uint8Array(0)], width = w ?? across, height = h ?? down;
    if (width > across || height > down) return g.fail(GL.INVALID_VALUE);
    const data = host.glUnpack(raw, width, height, GL.RGBA, GL.UNSIGNED_BYTE, across * 4, g.unpack[GL.UNPACK_FLIP_Y_WEBGL], g.unpack[GL.UNPACK_PREMULTIPLY_ALPHA_WEBGL], to.kind);
    host.glRestrict(data, to.base, to.kind);
    return { width, height, depth: 1, data, format: to, stencil: null };
  };
  const formatFor = (g, internal, format, type) => {
    if (!g.two && (!isFormat(format) || !isTexelType(type))) return g.fail(GL.INVALID_ENUM);
    const to = glFormats.get(internal);
    if (!to || (!g.two && internal !== to.base)) return g.fail(to || !g.two ? GL.INVALID_OPERATION : GL.INVALID_VALUE);
    if (!(format in channelsOf) || !(type in viewsOf)) return g.fail(GL.INVALID_ENUM);
    return to.base === format && to.types.includes(type) ? to : g.fail(GL.INVALID_OPERATION);
  };
  const checkTexture = (g, target, level, w, h, d = 1) => {
    if (target === GL.TEXTURE_CUBE_MAP) return g.fail(GL.INVALID_ENUM);
    const t = g.texture(target);
    if (!t) return null;
    if (level < 0 || level > 12 || w < 0 || h < 0 || d < 0 || w > maxSize >> level || h > maxSize >> level || d > (target === 0x806f ? 512 : 1024)) return g.fail(GL.INVALID_VALUE);
    return { t, face: t.cube ? target - GL.TEXTURE_CUBE_MAP_POSITIVE_X : 0 };
  };
  const setImage = ({ t, face }, level, image) => { t.faces[face][level] = image; t.native = undefined; };
  const copyRows = (from, fw, fh, x, y, to, tw, left, bottom, w, h, n = 4) => {
    const x0 = Math.max(0, -x), x1 = Math.min(w, fw - x);
    if (x1 > x0) for (let r = Math.max(0, -y); r < Math.min(h, fh - y); r++) to.set(from.subarray(((y + r) * fw + x + x0) * n, ((y + r) * fw + x + x1) * n), ((bottom + r) * tw + left + x0) * n);
  };
  const putImage = (g, to, image, x, y, z) => {
    if (x < 0 || y < 0 || z < 0 || x + image.width > to.width || y + image.height > to.height || z + image.depth > to.depth) return g.fail(GL.INVALID_VALUE);
    const n = to.format.kind === 4 ? 1 : 4, area = image.width * image.height * n, whole = to.width * to.height * n;
    for (let i = 0; i < image.depth; i++) copyRows(image.data.subarray(i * area, (i + 1) * area), image.width, image.height, 0, 0, to.data.subarray((z + i) * whole, (z + i + 1) * whole), to.width, x, y, image.width, image.height, n);
  };
  const copyImage = (g, format, x, y, w, h) => {
    const from = g.source();
    if (!from) return null;
    if ((from.kind === 3) !== (format.kind === 3) || format.kind === 4) return g.fail(GL.INVALID_OPERATION);
    const image = blankImage(format, w, h);
    if (w && h) host.glBlit(from.data, image.data, Float64Array.of(from.width, from.height, w, h, x, y, x + w, y + h, 0, 0, w, h, 0, 0, w, h), false, from.kind, format.kind, 15);
    host.glRestrict(image.data, format.base, format.kind);
    return image;
  };
  const samplerTargets = { 0x8b5e: GL.TEXTURE_2D, 0x8b60: GL.TEXTURE_CUBE_MAP, 0x8b5f: 0x806f, 0x8dc1: 0x8c1a, 0x8b62: GL.TEXTURE_2D, 0x8dc5: GL.TEXTURE_CUBE_MAP, 0x8dc4: 0x8c1a, 0x8dca: GL.TEXTURE_2D, 0x8dcc: GL.TEXTURE_CUBE_MAP, 0x8dcb: 0x806f, 0x8dcf: 0x8c1a, 0x8dd2: GL.TEXTURE_2D, 0x8dd4: GL.TEXTURE_CUBE_MAP, 0x8dd3: 0x806f, 0x8dd7: 0x8c1a };
  const attributeUnit = (type) => (type === 0x8368 || type === 0x8d9f ? 0 : unitOf(type));
  const attributeSize = (x) => attributeUnit(x.type) * x.size || 4;
  const store = (g, captured) => {
    const f = g.feedback[glKey], p = f.program[glKey], sizes = p.captured.map((c) => c.size * Math.max(1, c.len) * 4), stride = sizes.reduce((a, b) => a + b, 0), count = captured.length / stride;
    const put = (i, size, write) => {
      const at = f.buffers[i], data = at?.buffer?.[glKey].data;
      if (!data) return;
      const end = at.size ? Math.min(data.length, at.offset + at.size) : data.length, start = at.offset + f.written[i];
      if (start + size * count > end) return g.fail(GL.INVALID_OPERATION);
      write(data, start);
      at.buffer[glKey].maxima.clear();
      f.written[i] += size * count;
    };
    if (p.captureMode === 0x8c8c) return put(0, stride, (data, start) => data.set(captured, start));
    let from = 0;
    sizes.forEach((size, i) => { const skip = from; put(i, size, (data, start) => { for (let k = 0; k < count; k++) data.set(captured.subarray(k * stride + skip, k * stride + skip + size), start + k * size); }); from += size; });
  };
  const drawGl = (g, mode, first, count, size, offset, instances) => {
    if (!(mode >= 0 && mode <= 6)) return g.fail(GL.INVALID_ENUM);
    if (first < 0 || count < 0 || offset < 0 || instances < 0) return g.fail(GL.INVALID_VALUE);
    const p = g.program?.[glKey], v = g.vertices(), f = g.feedback[glKey], captures = f.active && !f.paused;
    if (!p?.linked) return g.fail(GL.INVALID_OPERATION);
    if (captures && (f.program !== g.program || size || (f.mode === GL.POINTS ? mode !== GL.POINTS : f.mode === GL.LINES ? mode < 1 || mode > 3 : mode < 4))) return g.fail(GL.INVALID_OPERATION);
    if (size && (!v.elements || offset % size)) return g.fail(GL.INVALID_OPERATION);
    if (size && offset + count * size > v.elements[glKey].data.length) return g.fail(GL.INVALID_OPERATION);
    const [a, b] = g.stencils;
    if (g.enabled[GL.STENCIL_TEST] && (a.ref !== b.ref || (a.read & 255) !== (b.read & 255) || (a.write & 255) !== (b.write & 255))) return g.fail(GL.INVALID_OPERATION);
    const buffers = [], s = g.packed, on = (n) => (g.enabled[n] ? 1 : 0);
    let at = 64, limit = Infinity;
    if (!size) limit = first + count;
    else if (p.slots.some((i) => v.attributes[i].on && !v.attributes[i].divisor)) {
      const { data } = v.elements[glKey], n = Math.min(count, (data.length - offset) / size), list = new (size === 1 ? Uint8Array : size === 2 ? Uint16Array : Uint32Array)(data.buffer, offset, n);
      const e = v.elements[glKey], key = `${size} ${offset} ${n} ${g.two}`, restart = g.two ? 2 ** (size * 8) - 1 : -1;
      if (e.maxima.has(key)) limit = e.maxima.get(key);
      else { limit = 0; for (let i = 0; i < n; i++) if (list[i] >= limit && list[i] !== restart) limit = list[i] + 1; e.maxima.set(key, limit); }
    } else limit = 0;
    for (let k = 0; k < 16; k++) s[64 + k * 12] = 0;
    p.slots.forEach((i, k) => {
      const x = v.attributes[i];
      if (x.on) {
        if (!x.buffer || x.whole !== !!p.wholes[k]) { limit = -1; return; }
        const last = x.divisor ? Math.ceil(instances / x.divisor) : limit;
        if (count && last > 0 && x.offset + (last - 1) * (x.stride || attributeSize(x)) + attributeSize(x) > x.buffer[glKey].data.length) limit = -1;
      }
      buffers.push(x.on ? x.buffer[glKey].data : null);
      s.set([x.on ? 1 : 0, x.size, x.type, x.normalized ? 1 : 0, x.stride, x.offset, ...g.values[i], x.divisor, p.wholes[k]], at);
      at += 12;
    });
    if (limit < 0) return g.fail(GL.INVALID_OPERATION);
    const blocks = [];
    for (const { binding, size: needed } of p.blocks) {
      const u = g.uniformBuffers[binding], data = u?.buffer?.[glKey].data;
      const bytes = data && data.subarray(u.offset, u.size ? u.offset + u.size : data.length);
      if (!bytes || bytes.length < needed) return g.fail(GL.INVALID_OPERATION);
      blocks.push(bytes);
    }
    const target = g.target();
    if (!target || !count || !instances) return;
    const textures = new Array(32).fill(null), kinds = new Map();
    for (const u of p.uniforms) if (u.type in samplerTargets) for (let i = 0; i < Math.max(1, u.len); i++) {
      const unit = p.values[u.at + i], kind = samplerTargets[u.type];
      if (kinds.has(unit) && kinds.get(unit) !== kind) return g.fail(GL.INVALID_OPERATION);
      kinds.set(unit, kind);
      const t = g.units[unit][kind]?.[glKey];
      if (!t) continue;
      const native = nativeTexture(g, t, g.units[unit].sampler);
      textures[unit] = native;
      if (g.framebuffer) for (const x of Object.values(g.framebuffer[glKey].attachments)) {
        const low = t.parameters[0x813c];
        if (x.texture?.[glKey] === t && (!native || (x.level >= low && x.level < low + native[0][1]))) return g.fail(GL.INVALID_OPERATION);
      }
    }
    const blends = on(GL.BLEND), allowed = g.colorMask.reduce((m, x, i) => (x ? m | (1 << i) : m), 0);
    const targets = target.colors.map((c) => c && [c.data, c.kind, c.mask & allowed]);
    s.set([mode, first, count, size, offset, target.width, target.height, ...g.viewport, ...g.range, on(GL.SCISSOR_TEST), ...g.scissor, on(GL.CULL_FACE) && (g.cull === GL.FRONT ? 1 : g.cull === GL.BACK ? 2 : 3), g.front === GL.CW ? 1 : 0, on(GL.DEPTH_TEST), g.depthFunc, g.depthMask ? 1 : 0, blends, ...g.equations, g.factors[0], g.factors[1], g.factors[2], g.factors[3], ...g.blendColor, 1, 1, 1, 1, on(GL.STENCIL_TEST)], 0);
    let i = 39;
    for (const x of g.stencils) { s.set([x.func, x.ref, x.read & 255, x.write & 255, x.fail, x.zfail, x.zpass], i); i += 7; }
    s.set([on(GL.POLYGON_OFFSET_FILL), ...g.offset, g.lineWidth, instances, on(0x8c89), g.two && size ? 1 : 0], i);
    const result = host.glDraw(p.handle, s, p.values, buffers, textures, targets, target.depth, target.stencil, size ? v.elements[glKey].data : null, blocks);
    if (result) {
      if (captures && result[2]) store(g, result[2]);
      for (const k of [0x8c2f, 0x8d6a]) if (g.queries[k]) g.queries[k][glKey].count += result[0];
      if (captures && g.queries[0x8c88]) g.queries[0x8c88][glKey].count += result[1];
    }
    if (!on(0x8c89)) g.touched();
  };
  const fillColor = (g, t, c, color, mask) => fillBox(g, t, c.data, [...color, ...[0, 1, 2, 3].map((i) => ((c.mask & mask) >> i) & 1), 0, 0, 0, 0], [0, 5, 3, 4][c.kind]);
  const fillBox = (g, t, data, values, code) => {
    let box = [0, 0, t.width, t.height];
    if (g.enabled[GL.SCISSOR_TEST]) { const [x, y, w, h] = g.scissor; box = [Math.max(0, x), Math.max(0, y), Math.min(t.width, x + w), Math.min(t.height, y + h)]; }
    if (box[2] > box[0] && box[3] > box[1]) host.glClear(bytesOf(data), Float64Array.of(t.width, t.height, ...box, ...values), code);
  };
  const fillDepth = (g, t, v) => { if (t.depth && g.depthMask) fillBox(g, t, t.depth, [0, 0, 0, 0, 0, 0, 0, 0, clamp01(v), 0, 0, 0], 1); };
  const fillStencil = (g, t, v) => { if (t.stencil) fillBox(g, t, t.stencil, [0, 0, 0, 0, 0, 0, 0, 0, 0, v & 255, g.stencils[0].write & 255, 0], 2); };
  const allowedMask = (g) => g.colorMask.reduce((m, x, i) => (x ? m | (1 << i) : m), 0);

  const isPicture = (x) => x instanceof ImageData || x instanceof HTMLImageElement || x instanceof HTMLCanvasElement || x instanceof HTMLVideoElement;
  const oldParameters = { [GL.TEXTURE_MIN_FILTER]: 1, [GL.TEXTURE_MAG_FILTER]: 1, [GL.TEXTURE_WRAP_S]: 1, [GL.TEXTURE_WRAP_T]: 1 };
  const samplerDefaults = () => ({ [GL.TEXTURE_MIN_FILTER]: GL.NEAREST_MIPMAP_LINEAR, [GL.TEXTURE_MAG_FILTER]: GL.LINEAR, [GL.TEXTURE_WRAP_S]: GL.REPEAT, [GL.TEXTURE_WRAP_T]: GL.REPEAT, 0x8072: GL.REPEAT, 0x813a: -1000, 0x813b: 1000, 0x884c: 0, 0x884d: GL.LEQUAL });
  const isPoint = (g, p) => isAttachment(p) || (g.two && colorPoints.includes(p));
  const framebufferAt = (g, target) => (target === GL.FRAMEBUFFER || (g.two && target === 0x8ca9) ? g.framebuffer : g.two && target === 0x8ca8 ? g.reading : undefined);
  const attach = (g, f, point, a) => {
    const list = f[glKey].attachments, points = g.two && point === GL.DEPTH_STENCIL_ATTACHMENT ? [GL.DEPTH_ATTACHMENT, GL.STENCIL_ATTACHMENT] : [point];
    for (const p of points) if (a) list[p] = a; else delete list[p];
  };
  const partOf = (g, source, offset, length) => {
    if (!offset && !length) return bytesOf(source);
    const from = source instanceof DataView || !ArrayBuffer.isView(source) ? bytesOf(source) : source;
    if (offset + length > from.length || offset > from.length) return g.fail(GL.INVALID_VALUE);
    return bytesOf(from.subarray(offset, length ? offset + length : from.length));
  };
  const copyInto = (g, target, level, left, bottom, layer, x, y, w, h) => {
    const at = checkTexture(g, target, level, w, h), to = at?.t.faces[at.face][level];
    if (!at) return;
    if (!to) return g.fail(GL.INVALID_OPERATION);
    if (left < 0 || bottom < 0 || layer < 0 || left + w > to.width || bottom + h > to.height || layer >= to.depth) return g.fail(GL.INVALID_VALUE);
    const image = copyImage(g, to.format, x, y, w, h);
    if (image) putImage(g, to, image, left, bottom, layer);
  };
  const storeRenderbuffer = (g, target, samples, internal, width, height) => {
    const format = glFormats.get({ [GL.RGBA4]: 0x8058, [GL.RGB5_A1]: 0x8058, [GL.RGB565]: 0x8051, [GL.DEPTH_STENCIL]: 0x88f0 }[internal] ?? internal);
    const old = [GL.RGBA4, GL.RGB565, GL.RGB5_A1, GL.DEPTH_COMPONENT16, GL.STENCIL_INDEX8, GL.DEPTH_STENCIL].includes(internal);
    if (target !== GL.RENDERBUFFER || (!old && (!g.two || !format || (format.kind !== 4 && !isDrawable(g, format)) || (internal === format.base)))) return g.fail(GL.INVALID_ENUM);
    if (width < 0 || height < 0 || width > maxSize || height > maxSize || samples < 0) return g.fail(GL.INVALID_VALUE);
    if (!g.renderbuffer || samples > (format?.kind === 3 ? 0 : 4)) return g.fail(GL.INVALID_OPERATION);
    const image = internal === GL.STENCIL_INDEX8 ? { width, height, depth: 1, format: null, data: null, stencil: new Uint8Array(width * height) } : blankImage(format, width, height);
    if (image.data && format.kind !== 4) image.data.fill(0);
    if (image.data && masksOf[format.base] < 15) host.glRestrict(image.data, format.base, format.kind);
    Object.assign(g.renderbuffer[glKey], { samples: samples ? 4 : 0, named: internal, image });
  };
  const kindOf = (t) => (t === GL.INT || (t >= GL.INT_VEC2 && t <= GL.INT_VEC4) ? "i" : t === GL.UNSIGNED_INT || (t >= 0x8dc6 && t <= 0x8dc8) ? "ui" : t >= GL.BOOL && t <= GL.BOOL_VEC4 ? "b" : t in samplerTargets ? "s" : "f");
  const matrixShapes = { 0x8b5a: "2x2", 0x8b5b: "3x3", 0x8b5c: "4x4", 0x8b65: "2x3", 0x8b66: "2x4", 0x8b67: "3x2", 0x8b68: "3x4", 0x8b69: "4x2", 0x8b6a: "4x3" };

  const glMethods = {
    getContextAttributes() { return this.lost ? null : { ...this.attributes }; },
    isContextLost() { return this.lost; },
    getError() { const e = this.error; this.error = 0; return e; },
    finish() {}, flush() {},
    getSupportedExtensions() { return ["ANGLE_instanced_arrays", "EXT_shader_texture_lod", "OES_element_index_uint", "OES_standard_derivatives", "OES_vertex_array_object", "WEBGL_lose_context"]; },
    getExtension(name) {
      const g = this, wanted = (g.two ? newMethods : glMethods).getSupportedExtensions().find((n) => n.toLowerCase() === String(name).toLowerCase());
      if (!wanted) return null;
      return (g.extensions[wanted] ??= {
        ANGLE_instanced_arrays: () => ({ VERTEX_ATTRIB_ARRAY_DIVISOR_ANGLE: 0x88fe, drawArraysInstancedANGLE: (mode, first, count, n) => drawGl(g, mode, first | 0, count | 0, 0, 0, n | 0), drawElementsInstancedANGLE: (mode, count, type, offset, n) => elements(g, mode, count, type, offset, n | 0), vertexAttribDivisorANGLE: (i, d) => { if ((i >>>= 0) >= 16) g.fail(GL.INVALID_VALUE); else g.vertices().attributes[i].divisor = d >>> 0; } }),
        OES_standard_derivatives: () => ({ FRAGMENT_SHADER_DERIVATIVE_HINT_OES: 0x8b8b }),
        OES_vertex_array_object: () => ({
          VERTEX_ARRAY_BINDING_OES: 0x85b5,
          createVertexArrayOES: () => makeGl(WebGLVertexArrayObjectOES, { context: g, attributes: newAttributes(), elements: null }),
          bindVertexArrayOES: (v) => { v = v ? own(g, v, WebGLVertexArrayObjectOES) ?? undefined : null; if (v?.[glKey].deleted) return g.fail(GL.INVALID_OPERATION); if (v !== undefined) { g.vao = v; if (v) v[glKey].bound = true; } },
          deleteVertexArrayOES: (v) => { if (own(g, v, WebGLVertexArrayObjectOES)) { v[glKey].deleted = true; if (g.vao === v) g.vao = null; } },
          isVertexArrayOES: (v) => !!v?.[glKey]?.bound && !v[glKey].deleted,
        }),
        WEBGL_lose_context: () => ({
          loseContext: () => { if (g.lost) return g.fail(GL.INVALID_OPERATION); g.lost = true; host.task(() => (g.restorable = !g.canvas.dispatchEvent(new WebGLContextEvent("webglcontextlost", { cancelable: true })))); },
          restoreContext: () => { if (!g.lost || !g.restorable) return g.fail(GL.INVALID_OPERATION); host.task(() => { const { canvas, attributes, extensions, two } = g; Object.assign(g, newState(canvas, attributes, two), { extensions }); g.feedback = g.plainFeedback = newFeedback(g); g.resize(); g.viewport = [0, 0, g.width, g.height]; g.scissor = [...g.viewport]; g.canvas.dispatchEvent(new WebGLContextEvent("webglcontextrestored")); }); },
        }),
      }[wanted]?.() ?? {});
    },

    createBuffer() { return makeGl(WebGLBuffer, { context: this, data: new Uint8Array(0), usage: GL.STATIC_DRAW, target: 0, maxima: new Map() }); },
    getBufferParameter(target, name) { const b = boundBuffer(this, target); return !b ? null : name === GL.BUFFER_SIZE ? b.data.length : name === GL.BUFFER_USAGE ? b.usage : this.fail(GL.INVALID_ENUM); },

    createShader(type) { return type === GL.VERTEX_SHADER || type === GL.FRAGMENT_SHADER ? makeGl(WebGLShader, { context: this, type, source: "", compiled: null, log: "", users: 0 }) : this.fail(GL.INVALID_ENUM); },
    shaderSource(o, text) { if (own(this, o, WebGLShader)) o[glKey].source = String(text); },
    getShaderSource(o) { return own(this, o, WebGLShader) && o[glKey].source; },
    getShaderParameter(o, name) { if (!own(this, o, WebGLShader)) return null; const s = o[glKey]; return name === GL.SHADER_TYPE ? s.type : name === GL.DELETE_STATUS ? !!s.deleted : name === GL.COMPILE_STATUS ? s.compiled !== null : this.fail(GL.INVALID_ENUM); },
    getShaderInfoLog(o) { return own(this, o, WebGLShader) && o[glKey].log; },
    deleteShader(o) { if (own(this, o, WebGLShader)) o[glKey].deleted = true; },
    isShader(o) { return o instanceof WebGLShader && o[glKey].context === this && !(o[glKey].deleted && !o[glKey].users); },
    getShaderPrecisionFormat(shader, kind) { return (shader !== GL.VERTEX_SHADER && shader !== GL.FRAGMENT_SHADER) || !(kind >= GL.LOW_FLOAT && kind <= GL.HIGH_INT) ? this.fail(GL.INVALID_ENUM) : kind <= GL.HIGH_FLOAT ? makeInfo(window.WebGLShaderPrecisionFormat, 127, 127, 23) : makeInfo(window.WebGLShaderPrecisionFormat, 24, 24, 0); },

    attachShader(p, o) { if (!own(this, p, WebGLProgram) || !own(this, o, WebGLShader)) return; const list = p[glKey].shaders; if (list.some((x) => x[glKey].type === o[glKey].type)) return this.fail(GL.INVALID_OPERATION); list.push(o); o[glKey].users++; },
    detachShader(p, o) { if (!own(this, p, WebGLProgram) || !own(this, o, WebGLShader)) return; const i = p[glKey].shaders.indexOf(o); if (i < 0) return this.fail(GL.INVALID_OPERATION); p[glKey].shaders.splice(i, 1); o[glKey].users--; },
    getAttachedShaders(p) { return own(this, p, WebGLProgram) && [...p[glKey].shaders]; },
    bindAttribLocation(p, i, name) { if (!own(this, p, WebGLProgram)) return; if ((i >>>= 0) >= 16) return this.fail(GL.INVALID_VALUE); if (String(name).startsWith("gl_")) return this.fail(GL.INVALID_OPERATION); p[glKey].bindings[name] = i; },
    getProgramInfoLog(o) { return own(this, o, WebGLProgram) && o[glKey].log; },
    validateProgram(o) { if (own(this, o, WebGLProgram)) o[glKey].valid = o[glKey].linked; },
    deleteProgram(o) { if (own(this, o, WebGLProgram)) o[glKey].deleted = true; },
    isProgram(o) { return o instanceof WebGLProgram && o[glKey].context === this && (!o[glKey].deleted || this.program === o); },
    getActiveAttrib(o, i) { if (!own(this, o, WebGLProgram)) return null; const a = o[glKey].actives[i]; return a ? makeInfo(window.WebGLActiveInfo, a.name, 1, a.type) : this.fail(GL.INVALID_VALUE); },
    getAttribLocation(o, name) { if (!own(this, o, WebGLProgram)) return -1; if (!o[glKey].linked) { this.fail(GL.INVALID_OPERATION); return -1; } return o[glKey].actives.find((a) => a.name === String(name))?.at ?? -1; },
    getUniformLocation(o, name) {
      if (!own(this, o, WebGLProgram)) return null;
      const p = o[glKey];
      if (!p.linked) return this.fail(GL.INVALID_OPERATION);
      name = String(name);
      const m = /^(.*)\[(\d+)\]$/.exec(name);
      let index = 0, u = p.uniforms.find((x) => x.name === name);
      if (!u && m) { u = p.uniforms.find((x) => x.name === m[1] && x.len > 0); index = Number(m[2]); if (u && index >= u.len) return null; }
      return u ? makeGl(WebGLUniformLocation, { program: o, version: p.version, u, index }) : null;
    },

    enableVertexAttribArray(i) { if ((i >>>= 0) >= 16) return this.fail(GL.INVALID_VALUE); this.vertices().attributes[i].on = true; },
    disableVertexAttribArray(i) { if ((i >>>= 0) >= 16) return this.fail(GL.INVALID_VALUE); this.vertices().attributes[i].on = false; },
    getVertexAttribOffset(i, name) { return (i >>>= 0) >= 16 ? this.fail(GL.INVALID_VALUE) ?? 0 : name === GL.VERTEX_ATTRIB_ARRAY_POINTER ? this.vertices().attributes[i].offset : this.fail(GL.INVALID_ENUM) ?? 0; },

    activeTexture(unit) { if (!(unit >= GL.TEXTURE0 && unit < GL.TEXTURE0 + 32)) return this.fail(GL.INVALID_ENUM); this.unit = unit - GL.TEXTURE0; },
    texParameteri(target, name, value) { setTexture(this, target, name, value); },
    texParameterf(target, name, value) { setTexture(this, target, name, value); },
    compressedTexImage2D() { this.fail(GL.INVALID_ENUM); }, compressedTexSubImage2D() { this.fail(GL.INVALID_ENUM); },
    deleteTexture(o) { if (!own(this, o, WebGLTexture)) return; o[glKey].deleted = true; for (const u of this.units) for (const k in u) if (u[k] === o) u[k] = null; dropAttachment(this, "texture", o); },
    isTexture(o) { return o instanceof WebGLTexture && o[glKey].context === this && !!o[glKey].target && !o[glKey].deleted; },

    isFramebuffer(o) { return o instanceof WebGLFramebuffer && o[glKey].context === this && !!o[glKey].bound && !o[glKey].deleted; },
    bindRenderbuffer(target, o) { if (target !== GL.RENDERBUFFER) return this.fail(GL.INVALID_ENUM); if (o && !own(this, o, WebGLRenderbuffer)) return; if (o?.[glKey].deleted) return this.fail(GL.INVALID_OPERATION); this.renderbuffer = o ?? null; if (o) o[glKey].bound = true; },
    deleteRenderbuffer(o) { if (!own(this, o, WebGLRenderbuffer)) return; o[glKey].deleted = true; if (this.renderbuffer === o) this.renderbuffer = null; dropAttachment(this, "renderbuffer", o); },
    isRenderbuffer(o) { return o instanceof WebGLRenderbuffer && o[glKey].context === this && !!o[glKey].bound && !o[glKey].deleted; },

    viewport(x, y, w, h) { if (w < 0 || h < 0) return this.fail(GL.INVALID_VALUE); this.viewport = [x | 0, y | 0, Math.min(16384, w | 0), Math.min(16384, h | 0)]; },
    scissor(x, y, w, h) { if (w < 0 || h < 0) return this.fail(GL.INVALID_VALUE); this.scissor = [x | 0, y | 0, w | 0, h | 0]; },
    depthRange(n, f) { if (n > f) return this.fail(GL.INVALID_OPERATION); this.range = [clamp01(n), clamp01(f)]; },
    clearColor(...v) { this.clearColor = v.map((x) => +x || 0); }, clearDepth(v) { this.clearDepth = clamp01(v); }, clearStencil(v) { this.clearStencil = v | 0; },
    colorMask(...v) { this.colorMask = v.map(Boolean); }, depthMask(v) { this.depthMask = !!v; },
    depthFunc(f) { if (isFunc(f)) this.depthFunc = f; else this.fail(GL.INVALID_ENUM); },
    cullFace(f) { if (isFace(f)) this.cull = f; else this.fail(GL.INVALID_ENUM); },
    frontFace(f) { if (f === GL.CW || f === GL.CCW) this.front = f; else this.fail(GL.INVALID_ENUM); },
    lineWidth(v) { if (v > 0) this.lineWidth = v; else this.fail(GL.INVALID_VALUE); }, polygonOffset(f, u) { this.offset = [+f, +u]; }, sampleCoverage(v, i) { this.coverage = [clamp01(v), !!i]; },
    hint(target, mode) { if ((target !== GL.GENERATE_MIPMAP_HINT && target !== 0x8b8b) || ![GL.FASTEST, GL.NICEST, GL.DONT_CARE].includes(mode)) return this.fail(GL.INVALID_ENUM); this.hint = mode; },
    blendColor(...v) { this.blendColor = v.map(clamp01); },
    blendEquation(e) { glMethods.blendEquationSeparate.call(this, e, e); },
    blendFunc(s, d) { glMethods.blendFuncSeparate.call(this, s, d, s, d); },
    blendFuncSeparate(a, b, c, d) {
      if (![a, b, c, d].every(isFactor) || b === GL.SRC_ALPHA_SATURATE || d === GL.SRC_ALPHA_SATURATE) return this.fail(GL.INVALID_ENUM);
      const color = (x) => x === GL.CONSTANT_COLOR || x === GL.ONE_MINUS_CONSTANT_COLOR, alpha = (x) => x === GL.CONSTANT_ALPHA || x === GL.ONE_MINUS_CONSTANT_ALPHA;
      if ((color(a) && alpha(b)) || (alpha(a) && color(b))) return this.fail(GL.INVALID_OPERATION);
      this.factors = [a, b, c, d];
    },
    stencilFunc(f, r, m) { glMethods.stencilFuncSeparate.call(this, GL.FRONT_AND_BACK, f, r, m); },
    stencilFuncSeparate(face, func, ref, read) { if (!isFace(face) || !isFunc(func)) return this.fail(GL.INVALID_ENUM); for (const i of sidesOf(face)) Object.assign(this.stencils[i], { func, ref: Math.min(255, Math.max(0, ref)), read: read >>> 0 }); },
    stencilOp(a, b, c) { glMethods.stencilOpSeparate.call(this, GL.FRONT_AND_BACK, a, b, c); },
    stencilOpSeparate(face, fail, zfail, zpass) { if (!isFace(face) || ![fail, zfail, zpass].every(isStencilOp)) return this.fail(GL.INVALID_ENUM); for (const i of sidesOf(face)) Object.assign(this.stencils[i], { fail, zfail, zpass }); },
    stencilMask(m) { glMethods.stencilMaskSeparate.call(this, GL.FRONT_AND_BACK, m); },
    stencilMaskSeparate(face, m) { if (!isFace(face)) return this.fail(GL.INVALID_ENUM); for (const i of sidesOf(face)) this.stencils[i].write = m >>> 0; },

    drawArrays(mode, first, count) { drawGl(this, mode, first | 0, count | 0, 0, 0, 1); },
    drawElements(mode, count, type, offset) { elements(this, mode, count, type, offset, 1); },
    getParameter(name) {
      const [a, b] = this.stencils, v = this.vertices(), f = this.framebuffer && statusOf(this.framebuffer[glKey]) === GL.FRAMEBUFFER_COMPLETE ? targetOf(this.framebuffer[glKey]) : this.framebuffer ? {} : this, shown = f.colors ? f.colors.find(Boolean) : f.color && this.own();
      if (name in this.unpack) return this.unpack[name];
      if (isCapability(name)) return !!this.enabled[name];
      switch (name) {
        case GL.VENDOR: return "BrowserZig"; case GL.RENDERER: return "BrowserZig software renderer"; case GL.VERSION: return "WebGL 1.0 (BrowserZig)"; case GL.SHADING_LANGUAGE_VERSION: return "WebGL GLSL ES 1.0 (BrowserZig)";
        case GL.MAX_TEXTURE_SIZE: case GL.MAX_CUBE_MAP_TEXTURE_SIZE: case GL.MAX_RENDERBUFFER_SIZE: return maxSize;
        case GL.MAX_VIEWPORT_DIMS: return new Int32Array([16384, 16384]);
        case GL.MAX_VERTEX_ATTRIBS: case GL.MAX_VARYING_VECTORS: case GL.MAX_TEXTURE_IMAGE_UNITS: case GL.MAX_VERTEX_TEXTURE_IMAGE_UNITS: return 16;
        case GL.MAX_COMBINED_TEXTURE_IMAGE_UNITS: return 32;
        case GL.MAX_VERTEX_UNIFORM_VECTORS: case GL.MAX_FRAGMENT_UNIFORM_VECTORS: return 1024;
        case GL.ALIASED_POINT_SIZE_RANGE: return new Float32Array([1, 1024]); case GL.ALIASED_LINE_WIDTH_RANGE: return new Float32Array([1, 1]);
        case GL.COMPRESSED_TEXTURE_FORMATS: return new Uint32Array(0);
        case GL.SUBPIXEL_BITS: return 8; case GL.SAMPLES: case GL.SAMPLE_BUFFERS: return 0;
        case GL.RED_BITS: case GL.GREEN_BITS: case GL.BLUE_BITS: return shown ? 8 : 0; case GL.ALPHA_BITS: return shown && shown.mask & 8 ? 8 : 0; case GL.DEPTH_BITS: return f.depth ? 24 : 0; case GL.STENCIL_BITS: return f.stencil ? 8 : 0;
        case GL.IMPLEMENTATION_COLOR_READ_FORMAT: return GL.RGBA; case GL.IMPLEMENTATION_COLOR_READ_TYPE: return GL.UNSIGNED_BYTE;
        case GL.ACTIVE_TEXTURE: return GL.TEXTURE0 + this.unit; case GL.TEXTURE_BINDING_2D: return this.units[this.unit][GL.TEXTURE_2D]; case GL.TEXTURE_BINDING_CUBE_MAP: return this.units[this.unit][GL.TEXTURE_CUBE_MAP];
        case GL.ARRAY_BUFFER_BINDING: return this.buffer; case GL.ELEMENT_ARRAY_BUFFER_BINDING: return v.elements; case GL.CURRENT_PROGRAM: return this.program; case GL.FRAMEBUFFER_BINDING: return this.framebuffer; case GL.RENDERBUFFER_BINDING: return this.renderbuffer; case 0x85b5: return this.vao;
        case GL.VIEWPORT: return new Int32Array(this.viewport); case GL.SCISSOR_BOX: return new Int32Array(this.scissor); case GL.DEPTH_RANGE: return new Float32Array(this.range);
        case GL.COLOR_CLEAR_VALUE: return new Float32Array(this.clearColor); case GL.DEPTH_CLEAR_VALUE: return this.clearDepth; case GL.STENCIL_CLEAR_VALUE: return this.clearStencil; case GL.COLOR_WRITEMASK: return [...this.colorMask]; case GL.DEPTH_WRITEMASK: return this.depthMask; case GL.DEPTH_FUNC: return this.depthFunc;
        case GL.CULL_FACE_MODE: return this.cull; case GL.FRONT_FACE: return this.front; case GL.LINE_WIDTH: return this.lineWidth; case GL.POLYGON_OFFSET_FACTOR: return this.offset[0]; case GL.POLYGON_OFFSET_UNITS: return this.offset[1]; case GL.SAMPLE_COVERAGE_VALUE: return this.coverage[0]; case GL.SAMPLE_COVERAGE_INVERT: return this.coverage[1]; case GL.GENERATE_MIPMAP_HINT: case 0x8b8b: return this.hint;
        case GL.BLEND_COLOR: return new Float32Array(this.blendColor); case GL.BLEND_EQUATION_RGB: return this.equations[0]; case GL.BLEND_EQUATION_ALPHA: return this.equations[1]; case GL.BLEND_SRC_RGB: return this.factors[0]; case GL.BLEND_DST_RGB: return this.factors[1]; case GL.BLEND_SRC_ALPHA: return this.factors[2]; case GL.BLEND_DST_ALPHA: return this.factors[3];
        case GL.STENCIL_FUNC: return a.func; case GL.STENCIL_REF: return a.ref; case GL.STENCIL_VALUE_MASK: return a.read; case GL.STENCIL_WRITEMASK: return a.write; case GL.STENCIL_FAIL: return a.fail; case GL.STENCIL_PASS_DEPTH_FAIL: return a.zfail; case GL.STENCIL_PASS_DEPTH_PASS: return a.zpass;
        case GL.STENCIL_BACK_FUNC: return b.func; case GL.STENCIL_BACK_REF: return b.ref; case GL.STENCIL_BACK_VALUE_MASK: return b.read; case GL.STENCIL_BACK_WRITEMASK: return b.write; case GL.STENCIL_BACK_FAIL: return b.fail; case GL.STENCIL_BACK_PASS_DEPTH_FAIL: return b.zfail; case GL.STENCIL_BACK_PASS_DEPTH_PASS: return b.zpass;
      }
      return this.fail(GL.INVALID_ENUM);
    },
    bindBuffer(target, o) {
      const known = target === GL.ARRAY_BUFFER || target === GL.ELEMENT_ARRAY_BUFFER || (this.two && target in this.bound);
      if (!known) return this.fail(GL.INVALID_ENUM);
      if (o && !own(this, o, WebGLBuffer)) return;
      const b = o?.[glKey], copies = target === 0x8f36 || target === 0x8f37, kind = target === GL.ELEMENT_ARRAY_BUFFER ? target : GL.ARRAY_BUFFER;
      if (b && (b.deleted || (b.target && !copies && b.target !== kind))) return this.fail(GL.INVALID_OPERATION);
      if (b && !copies) b.target = kind;
      if (b) b.bound = true;
      if (target === GL.ARRAY_BUFFER) this.buffer = o ?? null; else if (target === GL.ELEMENT_ARRAY_BUFFER) this.vertices().elements = o ?? null; else this.bound[target] = o ?? null;
    },
    bufferData(target, source, usage, offset = 0, length = 0) {
      const b = boundBuffer(this, target);
      if (!b) return;
      if (!isUsage(usage) && !(this.two && usage >= 0x88e1 && usage <= 0x88ea && usage % 4 !== 3)) return this.fail(GL.INVALID_ENUM);
      if (source === null || source === undefined) return this.fail(GL.INVALID_VALUE);
      if (typeof source === "number") { if (source < 0) return this.fail(GL.INVALID_VALUE); b.data = new Uint8Array(source); } else { const from = partOf(this, source, offset, length); if (!from) return; b.data = from.slice(); }
      b.usage = usage; b.maxima.clear();
    },
    bufferSubData(target, at, source, offset = 0, length = 0) {
      const b = boundBuffer(this, target);
      if (!b) return;
      const from = partOf(this, source, offset, length);
      if (!from) return;
      if (at < 0 || at + from.length > b.data.length) return this.fail(GL.INVALID_VALUE);
      b.data.set(from, at); b.maxima.clear();
    },
    deleteBuffer(o) {
      if (!own(this, o, WebGLBuffer)) return;
      o[glKey].deleted = true;
      if (this.buffer === o) this.buffer = null;
      for (const k in this.bound) if (this.bound[k] === o) this.bound[k] = null;
      for (const list of [this.uniformBuffers, this.feedback[glKey].buffers]) list.forEach((x, i) => { if (x?.buffer === o) list[i] = null; });
      const v = this.vertices();
      if (v.elements === o) v.elements = null;
      for (const a of v.attributes) if (a.buffer === o) a.buffer = null;
    },
    isBuffer(o) { return o instanceof WebGLBuffer && o[glKey].context === this && !!o[glKey].bound && !o[glKey].deleted; },
    compileShader(o) { if (!own(this, o, WebGLShader)) return; const s = o[glKey], log = host.glCheck(s.type === GL.FRAGMENT_SHADER, s.source, this.two); s.log = log ?? ""; s.compiled = log === null ? s.source : null; },
    createProgram() { return makeGl(WebGLProgram, { context: this, shaders: [], bindings: {}, linked: false, log: "", uniforms: [], members: [], blocks: [], outputs: [], captured: [], captures: [], captureNext: [[], 0x8c8c], captureMode: 0x8c8c, actives: [], slots: [], wholes: [], values: null, handle: null, version: 0 }); },
    linkProgram(o) {
      if (!own(this, o, WebGLProgram)) return;
      const p = o[glKey], source = (type) => p.shaders.find((s) => s[glKey].type === type)?.[glKey].compiled ?? null;
      const f = this.feedback[glKey];
      if (f.active && f.program === o) return this.fail(GL.INVALID_OPERATION);
      p.linked = false; p.version++;
      const vertex = source(GL.VERTEX_SHADER), fragment = source(GL.FRAGMENT_SHADER);
      if (vertex === null || fragment === null) { p.log = "Attached shaders are missing or not compiled.\n"; return; }
      const [captures, mode] = p.captureNext, result = host.glLink(vertex, fragment, this.two, captures);
      if (typeof result === "string") { p.log = result; return; }
      const [handle, total, modern, attributes, uniforms, members, blocks, outputs, captured] = result;
      const plain = ([name, type, len, size]) => ({ name, type: glTypes[type], len, size });
      const list = attributes.map((a) => ({ ...plain(a), at: a[4] >= 0 ? a[4] : p.bindings[a[0]] ?? -1, columns: a[5], whole: a[6] }));
      const taken = new Set();
      for (const a of list) if (a.at >= 0) for (let i = 0; i < a.columns; i++) { if (taken.has(a.at + i) || a.at + i >= 16) { p.log = `Attribute '${a.name}' aliases attribute at location ${a.at + i}\n`; return; } taken.add(a.at + i); }
      for (const a of list) if (a.at < 0) {
        let at = 0;
        while (at + a.columns <= 16 && Array.from({ length: a.columns }, (_, i) => at + i).some((i) => taken.has(i))) at++;
        if (at + a.columns > 16) { p.log = "Too many attributes.\n"; return; }
        a.at = at;
        for (let i = 0; i < a.columns; i++) taken.add(at + i);
      }
      const values = new Float32Array(total);
      Object.assign(p, {
        log: "", linked: true, handle, modern, actives: list, slots: list.flatMap((a) => Array.from({ length: a.columns }, (_, i) => a.at + i)), wholes: list.flatMap((a) => Array(a.columns).fill(a.whole)),
        uniforms: uniforms.map((u) => ({ ...plain(u), at: u[4], block: -1, offset: -1, arrayStride: -1, matrixStride: -1, byRows: false })),
        members: members.map((u) => ({ ...plain(u), at: -1, block: u[4], offset: u[5], arrayStride: u[6], matrixStride: u[7], byRows: !!u[8] })),
        blocks: blocks.map(([name, size, inVertex, inFragment]) => ({ name, size, inVertex, inFragment, binding: 0 })),
        outputs: outputs.map((x) => ({ ...plain(x), at: x[4] })), captured: captured.map(plain), captureMode: mode, values, ints: modern ? new Int32Array(values.buffer) : null,
      });
    },
    getProgramParameter(o, name) {
      if (!own(this, o, WebGLProgram)) return null;
      const p = o[glKey];
      switch (name) {
        case GL.DELETE_STATUS: return !!p.deleted;
        case GL.LINK_STATUS: return p.linked;
        case GL.VALIDATE_STATUS: return !!p.valid;
        case GL.ATTACHED_SHADERS: return p.shaders.length;
        case GL.ACTIVE_ATTRIBUTES: return p.actives.length;
        case GL.ACTIVE_UNIFORMS: return p.uniforms.length + p.members.length;
      }
      if (this.two) switch (name) { case 0x8a36: return p.blocks.length; case 0x8c83: return p.captured.length; case 0x8c7f: return p.captureMode; }
      return this.fail(GL.INVALID_ENUM);
    },
    useProgram(o) { if (o && !own(this, o, WebGLProgram)) return; const f = this.feedback[glKey]; if ((o && !o[glKey].linked) || (f.active && !f.paused)) return this.fail(GL.INVALID_OPERATION); this.program = o ?? null; },
    getActiveUniform(o, i) { if (!own(this, o, WebGLProgram)) return null; const p = o[glKey], u = p.uniforms[i] ?? p.members[i - p.uniforms.length]; return u ? makeInfo(window.WebGLActiveInfo, u.len ? u.name + "[0]" : u.name, Math.max(1, u.len), u.type) : this.fail(GL.INVALID_VALUE); },
    getUniform(o, l) {
      if (!own(this, o, WebGLProgram)) return null;
      const s = l[glKey], p = o[glKey];
      if (s.program !== o || s.version !== p.version) return this.fail(GL.INVALID_OPERATION);
      const { type: t, size } = s.u, from = s.u.at + s.index * size, kind = kindOf(t), v = (kind === "i" || kind === "ui") && p.ints ? p.ints.slice(from, from + size) : p.values.slice(from, from + size);
      if (kind === "b") return size === 1 ? !!v[0] : [...v].map(Boolean);
      const out = kind === "ui" ? new Uint32Array(v) : kind === "i" ? new Int32Array(v) : v;
      return size === 1 ? out[0] : out;
    },
    vertexAttribPointer(i, size, type, normalized, stride, offset) {
      const packed = this.two && (type === 0x8368 || type === 0x8d9f), more = this.two && (type === GL.INT || type === GL.UNSIGNED_INT || type === 0x140b);
      offset = Math.trunc(offset) || 0; stride |= 0;
      if (!isAttributeType(type) && !packed && !more) return this.fail(GL.INVALID_ENUM);
      const unit = packed ? 4 : unitOf(type);
      if ((i >>>= 0) >= 16 || size < 1 || size > 4 || stride < 0 || stride > 255 || offset < 0) return this.fail(GL.INVALID_VALUE);
      if (stride % unit || offset % unit || (!this.buffer && offset) || (packed && size !== 4)) return this.fail(GL.INVALID_OPERATION);
      Object.assign(this.vertices().attributes[i], { size, type, normalized: !!normalized, stride, offset, buffer: this.buffer, whole: false });
    },
    getVertexAttrib(i, name) {
      if ((i >>>= 0) >= 16) return this.fail(GL.INVALID_VALUE);
      const a = this.vertices().attributes[i];
      switch (name) {
        case GL.VERTEX_ATTRIB_ARRAY_BUFFER_BINDING: return a.buffer;
        case GL.VERTEX_ATTRIB_ARRAY_ENABLED: return a.on;
        case GL.VERTEX_ATTRIB_ARRAY_SIZE: return a.size;
        case GL.VERTEX_ATTRIB_ARRAY_STRIDE: return a.stride;
        case GL.VERTEX_ATTRIB_ARRAY_TYPE: return a.type;
        case GL.VERTEX_ATTRIB_ARRAY_NORMALIZED: return a.normalized;
        case GL.CURRENT_VERTEX_ATTRIB: return new (this.valueTypes[i] ?? Float32Array)(this.values[i]);
        case 0x88fe: return a.divisor;
        case 0x88fd: if (this.two) return a.whole;
      }
      return this.fail(GL.INVALID_ENUM);
    },
    createTexture() { return makeGl(WebGLTexture, { context: this, target: 0, cube: false, immutable: 0, faces: [[], [], [], [], [], []], native: undefined, parameters: { ...samplerDefaults(), [0x813c]: 0, [0x813d]: 1000 } }); },
    bindTexture(target, o) {
      if (!(target in this.units[0])) return this.fail(GL.INVALID_ENUM);
      if (o && !own(this, o, WebGLTexture)) return;
      const t = o?.[glKey];
      if (t && (t.deleted || (t.target && t.target !== target))) return this.fail(GL.INVALID_OPERATION);
      if (t) { t.target = target; t.cube = target === GL.TEXTURE_CUBE_MAP; }
      this.units[this.unit][target] = o ?? null;
    },
    getTexParameter(target, name) {
      const t = this.texture(target);
      if (!t) return null;
      if (this.two && name === 0x912f) return !!t.immutable;
      if (this.two && name === 0x82df) return t.immutable;
      return name in t.parameters && (this.two || name in oldParameters) ? t.parameters[name] : this.fail(GL.INVALID_ENUM);
    },
    texImage2D(target, level, internal, ...rest) {
      const direct = rest.length >= 5, [w, h, border, format, type, source, offset] = direct ? rest : [null, null, 0, ...rest];
      const at = checkTexture(this, target, level, w ?? 0, h ?? 0), to = at && formatFor(this, internal, format, type);
      if (!to) return;
      if (border || (at.t.cube && w !== h)) return this.fail(GL.INVALID_VALUE);
      if (at.t.immutable) return this.fail(GL.INVALID_OPERATION);
      const image = isPicture(source) || !direct ? unpackImage(this, to, source, w, h) : unpackPixels(this, to, w, h, 1, format, type, source, offset);
      if (!image) return;
      if (image.width > maxSize >> level || image.height > maxSize >> level) return this.fail(GL.INVALID_VALUE);
      setImage(at, level, { ...image, type });
    },
    texSubImage2D(target, level, x, y, ...rest) {
      const direct = rest.length >= 5, [w, h, format, type, source, offset] = direct ? rest : [null, null, ...rest];
      const at = checkTexture(this, target, level, w ?? 0, h ?? 0);
      if (!at) return;
      const to = at.t.faces[at.face][level];
      if (!to || !formatFor(this, to.format.internal, format, type) || (!this.two && to.type !== type)) return this.fail(GL.INVALID_OPERATION);
      if (direct && (source === null || source === undefined)) return this.fail(GL.INVALID_VALUE);
      const image = isPicture(source) || !direct ? unpackImage(this, to.format, source, w, h) : unpackPixels(this, to.format, w, h, 1, format, type, source, offset);
      if (image) putImage(this, to, image, x, y, 0);
    },
    copyTexImage2D(target, level, internal, x, y, w, h, border) {
      const at = checkTexture(this, target, level, w, h), format = glFormats.get(internal);
      if (!at) return;
      if (!format || (!this.two && !isFormat(internal))) return this.fail(GL.INVALID_ENUM);
      if (border) return this.fail(GL.INVALID_VALUE);
      if (at.t.immutable) return this.fail(GL.INVALID_OPERATION);
      const image = copyImage(this, format, x, y, w, h);
      if (image) setImage(at, level, { ...image, type: format.types[0] });
    },
    copyTexSubImage2D(target, level, left, bottom, x, y, w, h) { copyInto(this, target, level, left, bottom, 0, x, y, w, h); },
    generateMipmap(target) {
      if (!(target in this.units[0])) return this.fail(GL.INVALID_ENUM);
      const t = this.texture(target);
      if (!t) return;
      const faces = t.faces.slice(0, t.cube ? 6 : 1), low = t.parameters[0x813c], volume = target === 0x806f;
      if (faces.some((f) => !f[low] || (!this.two && (!isPowerOfTwo(f[low].width) || !isPowerOfTwo(f[low].height))) || f[low].format.kind > 2 || !f[low].format.drawn && f[low].format.internal !== f[low].format.base)) return this.fail(GL.INVALID_OPERATION);
      const most = t.immutable ? t.immutable - 1 : Math.max(low, t.parameters[0x813d]);
      for (const f of faces) for (let l = low; l < most && (f[l].width > 1 || f[l].height > 1 || (volume && f[l].depth > 1)); l++) f[l + 1] = { ...f[l], width: Math.max(1, f[l].width >> 1), height: Math.max(1, f[l].height >> 1), depth: volume ? Math.max(1, f[l].depth >> 1) : f[l].depth, data: host.glShrink(f[l].data, f[l].width, f[l].height, f[l].depth, f[l].format.kind, volume) };
      t.native = undefined;
    },
    pixelStorei(name, value) {
      if (!(name in this.unpack)) return this.fail(GL.INVALID_ENUM);
      if (((name === GL.UNPACK_ALIGNMENT || name === GL.PACK_ALIGNMENT) && ![1, 2, 4, 8].includes(value)) || value < 0) return this.fail(GL.INVALID_VALUE);
      this.unpack[name] = typeof this.unpack[name] === "boolean" ? !!value : value;
    },
    createFramebuffer() { return makeGl(WebGLFramebuffer, { context: this, attachments: {}, draws: [GL.COLOR_ATTACHMENT0, 0, 0, 0], read: GL.COLOR_ATTACHMENT0 }); },
    bindFramebuffer(target, o) {
      const draws = target === GL.FRAMEBUFFER || (this.two && target === 0x8ca9), reads = target === GL.FRAMEBUFFER || (this.two && target === 0x8ca8);
      if (!draws && !reads) return this.fail(GL.INVALID_ENUM);
      if (o && !own(this, o, WebGLFramebuffer)) return;
      if (o?.[glKey].deleted) return this.fail(GL.INVALID_OPERATION);
      if (draws) this.framebuffer = o ?? null;
      if (reads) this.reading = o ?? null;
      if (o) o[glKey].bound = true;
    },
    framebufferTexture2D(target, point, kind, o, level) {
      const f = framebufferAt(this, target);
      if (f === undefined || !isPoint(this, point) || (o && kind !== GL.TEXTURE_2D && !(kind >= GL.TEXTURE_CUBE_MAP_POSITIVE_X && kind <= GL.TEXTURE_CUBE_MAP_NEGATIVE_Z))) return this.fail(GL.INVALID_ENUM);
      if (level < 0 || level > 12 || (level && !this.two)) return this.fail(GL.INVALID_VALUE);
      if (!f || (o && (!own(this, o, WebGLTexture) || o[glKey].cube !== (kind !== GL.TEXTURE_2D)))) return this.fail(GL.INVALID_OPERATION);
      attach(this, f, point, o && { texture: o, face: kind === GL.TEXTURE_2D ? 0 : kind - GL.TEXTURE_CUBE_MAP_POSITIVE_X, level, layer: 0 });
    },
    framebufferRenderbuffer(target, point, kind, o) {
      const f = framebufferAt(this, target);
      if (f === undefined || !isPoint(this, point) || kind !== GL.RENDERBUFFER) return this.fail(GL.INVALID_ENUM);
      if (!f || (o && !own(this, o, WebGLRenderbuffer))) return this.fail(GL.INVALID_OPERATION);
      attach(this, f, point, o && { renderbuffer: o, layer: 0 });
    },
    checkFramebufferStatus(target) { const f = framebufferAt(this, target); return f === undefined ? this.fail(GL.INVALID_ENUM) ?? 0 : f ? statusOf(f[glKey]) : GL.FRAMEBUFFER_COMPLETE; },
    getFramebufferAttachmentParameter(target, point, name) {
      const f = framebufferAt(this, target);
      if (f === undefined || (!isPoint(this, point) && !(this.two && !f))) return this.fail(GL.INVALID_ENUM);
      if (!f && !this.two) return this.fail(GL.INVALID_OPERATION);
      const list = f?.[glKey].attachments, a = f && (list[point] ?? (point === GL.DEPTH_ATTACHMENT || point === GL.STENCIL_ATTACHMENT ? list[GL.DEPTH_STENCIL_ATTACHMENT] : undefined));
      if (name === GL.FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE) return !f ? 0x8218 : a ? (a.texture ? GL.TEXTURE : GL.RENDERBUFFER) : GL.NONE;
      if (f && !a) return this.fail(this.two ? GL.INVALID_OPERATION : GL.INVALID_ENUM);
      if (this.two && name >= 0x8210 && name <= 0x8217) {
        const format = f ? imageAt(a)?.format : glFormats.get(0x8058), kind = format?.kind ?? 0, bits = kind === 2 ? 32 : kind === 3 ? 32 : 8, mask = f ? masksOf[format?.base] ?? 0 : this.attributes.alpha ? 15 : 7;
        if (name === 0x8210) return kind === 1 ? 0x8c40 : GL.LINEAR;
        if (name === 0x8211) return kind === 2 ? GL.FLOAT : kind === 3 ? (isUnsignedFormat.has(format.internal) ? GL.UNSIGNED_INT : GL.INT) : 0x8c17;
        return name === 0x8216 ? (kind === 4 ? 24 : 0) : name === 0x8217 ? (format?.base === 0x84f9 ? 8 : 0) : (mask >> (name - 0x8212)) & 1 ? bits : 0;
      }
      if (!f) return this.fail(GL.INVALID_ENUM);
      if (name === GL.FRAMEBUFFER_ATTACHMENT_OBJECT_NAME) return a.texture ?? a.renderbuffer;
      if (a.texture && name === GL.FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL) return a.level;
      if (a.texture && this.two && name === 0x8cd4) return a.layer;
      if (a.texture && name === GL.FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE) return a.texture[glKey].cube ? GL.TEXTURE_CUBE_MAP_POSITIVE_X + a.face : 0;
      return this.fail(GL.INVALID_ENUM);
    },
    deleteFramebuffer(o) { if (!own(this, o, WebGLFramebuffer)) return; o[glKey].deleted = true; if (this.framebuffer === o) this.framebuffer = null; if (this.reading === o) this.reading = null; },
    createRenderbuffer() { return makeGl(WebGLRenderbuffer, { context: this, samples: 0, image: { width: 0, height: 0, depth: 1, format: null, data: null, stencil: null } }); },
    renderbufferStorage(target, format, width, height) { storeRenderbuffer(this, target, 0, format, width, height); },
    getRenderbufferParameter(target, name) {
      if (target !== GL.RENDERBUFFER) return this.fail(GL.INVALID_ENUM);
      const r = this.renderbuffer?.[glKey];
      if (!r) return this.fail(GL.INVALID_OPERATION);
      const { width, height, format, stencil } = r.image, kind = format?.kind ?? 0, mask = masksOf[format?.base] ?? 0;
      const map = { [GL.RENDERBUFFER_WIDTH]: width, [GL.RENDERBUFFER_HEIGHT]: height, [GL.RENDERBUFFER_INTERNAL_FORMAT]: r.named ?? GL.RGBA4, [GL.RENDERBUFFER_DEPTH_SIZE]: kind === 4 ? 24 : 0, [GL.RENDERBUFFER_STENCIL_SIZE]: stencil ? 8 : 0 };
      ["RED", "GREEN", "BLUE", "ALPHA"].forEach((n, i) => (map[GL[`RENDERBUFFER_${n}_SIZE`]] = (mask >> i) & 1 ? (kind > 1 ? 32 : 8) : 0));
      if (this.two) map[0x8cab] = r.samples;
      return map[name] ?? this.fail(GL.INVALID_ENUM);
    },
    clear(mask) {
      if (mask & ~0x4500) return this.fail(GL.INVALID_VALUE);
      const t = this.target();
      if (!t || this.enabled[0x8c89]) return;
      if (mask & GL.COLOR_BUFFER_BIT) for (const c of t.colors) if (c && c.kind !== 3) fillColor(this, t, c, this.clearColor, allowedMask(this)); else if (c) return this.fail(GL.INVALID_OPERATION);
      if (mask & GL.DEPTH_BUFFER_BIT) fillDepth(this, t, this.clearDepth);
      if (mask & GL.STENCIL_BUFFER_BIT) fillStencil(this, t, this.clearStencil);
      this.touched();
    },
    readPixels(x, y, w, h, format, type, out, start = 0) {
      const pack = this.bound[0x88eb];
      if (out === null || out === undefined || w < 0 || h < 0) return this.fail(GL.INVALID_VALUE);
      if ((typeof out === "number") !== !!pack) return this.fail(GL.INVALID_OPERATION);
      if (!(format in channelsOf) || !(type in viewsOf)) return this.fail(GL.INVALID_ENUM);
      const from = this.source();
      if (!from) return;
      const view = [Uint8Array, Uint8Array, Float32Array, null][from.kind] ?? (isUnsignedFormat.has(from.format.internal) ? Uint32Array : Int32Array);
      const fits = from.kind < 2 ? format === GL.RGBA && type === GL.UNSIGNED_BYTE : from.kind === 2 ? format === GL.RGBA && (type === GL.FLOAT || type === 0x140b) : format === 0x8d99 && type === (view === Uint32Array ? GL.UNSIGNED_INT : GL.INT);
      if (!fits) return this.fail(GL.INVALID_OPERATION);
      if (!pack && (!ArrayBuffer.isView(out) || !viewsOf[type].some((c) => out instanceof c))) return this.fail(GL.INVALID_OPERATION);
      const size = 4 * unitOf(type), to = pack ? pack[glKey].data.subarray(out) : bytesOf(out).subarray(start * out.BYTES_PER_ELEMENT), row = this.unpack[0x0d02] || w, skip = (this.unpack[0x0d03] ?? 0) * row + (this.unpack[0x0d04] ?? 0);
      if (w && h && (skip + (h - 1) * row + w) * size > to.length) return this.fail(GL.INVALID_OPERATION);
      let data = from.data;
      if (type === 0x140b) { data = new Uint16Array(from.data.length); host.glHalve(from.data, bytesOf(data)); }
      copyRows(bytesOf(data), from.width, from.height, x, y, to.subarray(skip * size), row, 0, 0, w, h, size);
      pack?.[glKey].maxima.clear();
    },
    blendEquationSeparate(a, b) { const fits = (e) => isEquation(e) || (this.two && (e === 0x8007 || e === 0x8008)); if (!fits(a) || !fits(b)) return this.fail(GL.INVALID_ENUM); this.equations = [a, b]; },
    enable(n) { if (isCapability(n) || (this.two && n === 0x8c89)) this.enabled[n] = true; else this.fail(GL.INVALID_ENUM); },
    disable(n) { if (isCapability(n) || (this.two && n === 0x8c89)) this.enabled[n] = false; else this.fail(GL.INVALID_ENUM); },
    isEnabled(n) { return isCapability(n) || (this.two && n === 0x8c89) ? !!this.enabled[n] : (this.fail(GL.INVALID_ENUM), false); },
  };
  const elements = (g, mode, count, type, offset, n) => { const size = { [GL.UNSIGNED_BYTE]: 1, [GL.UNSIGNED_SHORT]: 2, [GL.UNSIGNED_INT]: g.two || g.extensions.OES_element_index_uint ? 4 : 0 }[type]; if (!size) return g.fail(GL.INVALID_ENUM); drawGl(g, mode, 0, count | 0, size, Math.trunc(offset) || 0, n); };
  const boundBuffer = (g, target) => { if (target !== GL.ARRAY_BUFFER && target !== GL.ELEMENT_ARRAY_BUFFER && !(g.two && target in g.bound)) return g.fail(GL.INVALID_ENUM); return (target === GL.ARRAY_BUFFER ? g.buffer : target === GL.ELEMENT_ARRAY_BUFFER ? g.vertices().elements : g.bound[target])?.[glKey] ?? g.fail(GL.INVALID_OPERATION); };
  const dropAttachment = (g, kind, o) => { for (const f of new Set([g.framebuffer, g.reading])) { const list = f?.[glKey].attachments; for (const k in list) if (list[k][kind] === o) delete list[k]; } };
  const isParameter = (g, name, value, isSampler) => {
    const allowed = { [GL.TEXTURE_MIN_FILTER]: [GL.NEAREST, GL.LINEAR, 0x2700, 0x2701, 0x2702, 0x2703], [GL.TEXTURE_MAG_FILTER]: [GL.NEAREST, GL.LINEAR], [GL.TEXTURE_WRAP_S]: wrapModes, [GL.TEXTURE_WRAP_T]: wrapModes, ...(g.two && { 0x8072: wrapModes, 0x884c: [0, 0x884e], 0x884d: [0x200, 0x201, 0x202, 0x203, 0x204, 0x205, 0x206, 0x207] }) }[name];
    if (allowed) return allowed.includes(value);
    return g.two && (name === 0x813a || name === 0x813b || (!isSampler && (name === 0x813c || name === 0x813d)));
  };
  const setTexture = (g, target, name, value) => {
    const t = g.texture(target);
    if (!t) return;
    if (!isParameter(g, name, value, false)) return g.fail(GL.INVALID_ENUM);
    if ((name === 0x813c || name === 0x813d) && value < 0) return g.fail(GL.INVALID_VALUE);
    t.parameters[name] = value; t.native = undefined;
  };
  const setUniform = (g, l, n, kind, isArray, values, shape, transpose) => {
    if (l === null || l === undefined) return;
    if (!(l instanceof WebGLUniformLocation)) throw new TypeError("parameter 1 is not of type 'WebGLUniformLocation'.");
    const { program, version, u, index } = l[glKey], p = program[glKey];
    if (program !== g.program || version !== p.version) return g.fail(GL.INVALID_OPERATION);
    const wanted = kindOf(u.type), sampler = wanted === "s", bool = wanted === "b";
    if (u.size !== n || matrixShapes[u.type] !== shape || (!bool && kind !== (sampler ? "i" : wanted))) return g.fail(GL.INVALID_OPERATION);
    if (isArray && (!values.length || values.length % n)) return g.fail(GL.INVALID_VALUE);
    if (values.length > n && !u.len) return g.fail(GL.INVALID_OPERATION);
    const count = Math.min(values.length, (Math.max(1, u.len) - index) * n), at = u.at + index * n;
    if (sampler) for (let i = 0; i < count; i++) if (!(values[i] >= 0 && values[i] < 32)) return g.fail(GL.INVALID_VALUE);
    if (transpose) {
      const [cols, rows] = shape.split("x").map(Number), out = new Float32Array(count);
      for (let i = 0; i < count; i++) { const k = i % n; out[i] = values[i - k + (k % rows) * cols + Math.floor(k / rows)]; }
      return p.values.set(out, at);
    }
    if (!bool && kind === "f" && count === values.length) return p.values.set(values, at);
    const to = !bool && !sampler && p.ints ? p.ints : p.values;
    for (let i = 0; i < count; i++) to[at + i] = bool ? (values[i] ? 1 : 0) : kind === "f" ? values[i] : values[i] | 0;
  };
  const listFrom = (g, v, offset, length) => { if (!g.two || (!offset && !length)) return v; if (offset + (length || 0) > v.length) return []; return (Array.isArray(v) ? v.slice.bind(v) : v.subarray.bind(v))(offset, length ? offset + length : v.length); };
  const newMethods = {};
  for (const n of [1, 2, 3, 4]) {
    for (const kind of ["f", "i", "ui"]) {
      const to = kind === "ui" ? newMethods : glMethods;
      to[`uniform${n}${kind}`] = function (l, ...v) { v.length = n; setUniform(this, l, n, kind, false, v.map(Number)); };
      to[`uniform${n}${kind}v`] = function (l, v, offset = 0, length = 0) { setUniform(this, l, n, kind, true, listFrom(this, v, offset, length)); };
    }
    for (const m of [2, 3, 4]) if (n > 1) (m === n ? glMethods : newMethods)[`uniformMatrix${m === n ? n : `${n}x${m}`}fv`] = function (l, transpose, v, offset = 0, length = 0) { if (transpose && !this.two) return this.fail(GL.INVALID_VALUE); setUniform(this, l, n * m, "f", true, listFrom(this, v, offset, length), `${n}x${m}`, transpose); };
    const set = function (i, v) { if ((i >>>= 0) >= 16) return this.fail(GL.INVALID_VALUE); this.values[i] = [0, 1, 2, 3].map((k) => (k < n ? +v[k] : k === 3 ? 1 : 0)); this.valueTypes[i] = Float32Array; };
    glMethods[`vertexAttrib${n}f`] = function (i, ...v) { set.call(this, i, v); };
    glMethods[`vertexAttrib${n}fv`] = function (i, v) { if (v.length < n) return this.fail(GL.INVALID_VALUE); set.call(this, i, v); };
  }
  for (const [k, c] of [["i", Int32Array], ["ui", Uint32Array]]) {
    const set = function (i, v) { if ((i >>>= 0) >= 16 || v.length < 4) return this.fail(GL.INVALID_VALUE); this.values[i] = [...new c([v[0], v[1], v[2], v[3]])]; this.valueTypes[i] = c; };
    newMethods[`vertexAttribI4${k}`] = function (i, x, y, z, w) { set.call(this, i, [x, y, z, w]); };
    newMethods[`vertexAttribI4${k}v`] = function (i, v) { set.call(this, i, v); };
  }
  const WebGLQuery = glClass("WebGLQuery", WebGLObject), WebGLSampler = glClass("WebGLSampler", WebGLObject), WebGLSync = glClass("WebGLSync", WebGLObject), WebGLTransformFeedback = glClass("WebGLTransformFeedback", WebGLObject), WebGLVertexArrayObject = glClass("WebGLVertexArrayObject", WebGLObject);
  const newFeedback = (g) => makeGl(WebGLTransformFeedback, { context: g, buffers: [null, null, null, null], written: [0, 0, 0, 0], active: false, paused: false, mode: 0, program: null });
  const isLive = (g, o, c) => o instanceof c && o[glKey].context === g && !o[glKey].deleted;
  const queryKind = (t) => (t === 0x8d6a || t === 0x8c2f ? 0x8c2f : t);
  const clearBuffer = (g, buffer, i, values, offset, kinds) => {
    const t = g.target();
    if (!t) return;
    const v = listFrom(g, values, offset, 0);
    if (buffer === 0x1800) {
      if (i < 0 || i > 3 || v.length < 4) return g.fail(GL.INVALID_VALUE);
      const c = t.colors[i];
      if (c && (c.kind === 3 ? (isUnsignedFormat.has(c.format.internal) ? "ui" : "i") : "f") !== kinds) return g.fail(GL.INVALID_OPERATION);
      if (c) fillColor(g, t, c, [v[0], v[1], v[2], v[3]], allowedMask(g));
    } else if (buffer === 0x1801 && kinds === "f") { if (i || v.length < 1) return g.fail(GL.INVALID_VALUE); fillDepth(g, t, v[0]); }
    else if (buffer === 0x1802 && kinds === "i") { if (i || v.length < 1) return g.fail(GL.INVALID_VALUE); fillStencil(g, t, v[0]); }
    else return g.fail(GL.INVALID_ENUM);
    g.touched();
  };
  const allocate = (g, target, levels, internal, w, h, d) => {
    const at = checkTexture(g, target === GL.TEXTURE_CUBE_MAP ? GL.TEXTURE_CUBE_MAP_POSITIVE_X : target, 0, w, h, d), format = glFormats.get(internal), volume = target === 0x806f;
    if (!at) return;
    if (!format || internal === format.base) return g.fail(GL.INVALID_ENUM);
    if (levels < 1 || w < 1 || h < 1 || d < 1 || (at.t.cube && w !== h)) return g.fail(GL.INVALID_VALUE);
    if (at.t.immutable || levels > 32 - Math.clz32(Math.max(w, h, volume ? d : 1)) || (volume && format.kind === 4)) return g.fail(GL.INVALID_OPERATION);
    for (let f = 0; f < (at.t.cube ? 6 : 1); f++) for (let l = 0; l < levels; l++) at.t.faces[f][l] = { ...blankImage(format, Math.max(1, w >> l), Math.max(1, h >> l), volume ? Math.max(1, d >> l) : d), type: format.types[0] };
    at.t.immutable = levels; at.t.native = undefined;
  };
  const isDeep = (t) => t === 0x806f || t === 0x8c1a;
  const setIndexed = (g, target, i, o, offset, size) => {
    const list = target === 0x8a11 ? g.uniformBuffers : target === 0x8c8e ? g.feedback[glKey].buffers : null;
    if (!list) return g.fail(GL.INVALID_ENUM);
    if (i < 0 || i >= (target === 0x8a11 ? 24 : 4)) return g.fail(GL.INVALID_VALUE);
    if (o && offset % (target === 0x8a11 ? 256 : 4)) return g.fail(GL.INVALID_VALUE);
    if (target === 0x8c8e && g.feedback[glKey].active) return g.fail(GL.INVALID_OPERATION);
    glMethods.bindBuffer.call(g, target, o);
    if (g.bound[target] !== (o ?? null)) return;
    list[i] = o ? { buffer: o, offset, size } : null;
  };
  Object.assign(newMethods, {
    copyBufferSubData(from, to, a, b, size) {
      const x = boundBuffer(this, from), y = x && boundBuffer(this, to);
      if (!y) return;
      if (a < 0 || b < 0 || size < 0 || a + size > x.data.length || b + size > y.data.length || (x === y && a < b + size && b < a + size)) return this.fail(GL.INVALID_VALUE);
      if (x.target && y.target && x.target !== y.target) return this.fail(GL.INVALID_OPERATION);
      y.data.set(x.data.subarray(a, a + size), b); y.maxima.clear();
    },
    getBufferSubData(target, from, out, offset = 0, length = 0) {
      const b = boundBuffer(this, target), to = b && partOf(this, out, offset, length);
      if (!to) return;
      if (from < 0 || from + to.length > b.data.length) return this.fail(GL.INVALID_VALUE);
      to.set(b.data.subarray(from, from + to.length));
    },
    bindBufferBase(target, i, o) { setIndexed(this, target, i, o, 0, 0); },
    bindBufferRange(target, i, o, offset, size) { if (o && (size <= 0 || offset < 0)) return this.fail(GL.INVALID_VALUE); setIndexed(this, target, i, o, offset, size); },
    getIndexedParameter(name, i) {
      const list = name >= 0x8a28 && name <= 0x8a2a ? this.uniformBuffers : name === 0x8c8f || name === 0x8c84 || name === 0x8c85 ? this.feedback[glKey].buffers : null;
      if (!list) return this.fail(GL.INVALID_ENUM);
      if (i < 0 || i >= (list === this.uniformBuffers ? 24 : 4)) return this.fail(GL.INVALID_VALUE);
      return name === 0x8a28 || name === 0x8c8f ? list[i]?.buffer ?? null : name === 0x8a29 || name === 0x8c84 ? list[i]?.offset ?? 0 : list[i]?.size ?? 0;
    },
    blitFramebuffer(a, b, c, d, e, f, g, h, mask, filter) {
      if (mask & ~0x4500) return this.fail(GL.INVALID_VALUE);
      if (filter !== GL.NEAREST && filter !== GL.LINEAR) return this.fail(GL.INVALID_ENUM);
      if (mask & 0x500 && filter !== GL.NEAREST) return this.fail(GL.INVALID_OPERATION);
      const to = this.target(), read = this.reading && statusOf(this.reading[glKey]) !== GL.FRAMEBUFFER_COMPLETE ? this.fail(GL.INVALID_FRAMEBUFFER_OPERATION) : this.reading ? targetOf({ ...this.reading[glKey], draws: colorPoints }) : this;
      if (!to || !read) return;
      const box = this.enabled[GL.SCISSOR_TEST] ? [this.scissor[0], this.scissor[1], this.scissor[0] + this.scissor[2], this.scissor[1] + this.scissor[3]] : [0, 0, to.width, to.height];
      const boxes = Float64Array.of(read.width, read.height, to.width, to.height, a, b, c, d, e, f, g, h, ...box);
      if (mask & GL.COLOR_BUFFER_BIT && to.colors.some(Boolean)) {
        const from = this.source();
        if (!from) return;
        for (const x of to.colors) if (x) {
          if ((x.kind === 3) !== (from.kind === 3) || (from.kind === 3 && filter !== GL.NEAREST) || x.data === from.data) return this.fail(GL.INVALID_OPERATION);
          host.glBlit(from.data, x.data, boxes, filter === GL.LINEAR, from.kind, x.kind, x.mask);
        }
      }
      if (mask & GL.DEPTH_BUFFER_BIT && to.depth && read.depth) host.glBlit(bytesOf(read.depth), bytesOf(to.depth), boxes, false, 4, 4, 15);
      if (mask & GL.STENCIL_BUFFER_BIT && to.stencil && read.stencil) host.glBlit(read.stencil, to.stencil, boxes, false, 5, 0, 15);
      this.touched();
    },
    framebufferTextureLayer(target, point, o, level, layer) {
      const f = framebufferAt(this, target);
      if (f === undefined || !isPoint(this, point)) return this.fail(GL.INVALID_ENUM);
      if (!f || (o && (!own(this, o, WebGLTexture) || !isDeep(o[glKey].target)))) return this.fail(GL.INVALID_OPERATION);
      if (o && (level < 0 || level > 12 || layer < 0 || layer >= 1024)) return this.fail(GL.INVALID_VALUE);
      attach(this, f, point, o && { texture: o, face: 0, level, layer });
    },
    invalidateFramebuffer(target, list) { if (framebufferAt(this, target) === undefined) this.fail(GL.INVALID_ENUM); },
    invalidateSubFramebuffer(target, list, x, y, w, h) { if (framebufferAt(this, target) === undefined) this.fail(GL.INVALID_ENUM); },
    readBuffer(point) {
      if (point !== 0 && point !== GL.BACK && !(point >= GL.COLOR_ATTACHMENT0 && point <= 0x8cef)) return this.fail(GL.INVALID_ENUM);
      if (point && (this.reading ? !colorPoints.includes(point) : point !== GL.BACK)) return this.fail(GL.INVALID_OPERATION);
      if (this.reading) this.reading[glKey].read = point; else this.readPoint = point;
    },
    drawBuffers(list) {
      list = [...list];
      if (list.length > 4) return this.fail(GL.INVALID_VALUE);
      if (this.framebuffer ? list.some((p, i) => p && p !== colorPoints[i]) : list.length !== 1 || (list[0] && list[0] !== GL.BACK)) return this.fail(GL.INVALID_OPERATION);
      if (this.framebuffer) this.framebuffer[glKey].draws = colorPoints.map((_, i) => list[i] ?? 0); else this.drawPoint = list[0];
    },
    clearBufferfv(buffer, i, v, offset = 0) { clearBuffer(this, buffer, i, v, offset, "f"); },
    clearBufferiv(buffer, i, v, offset = 0) { clearBuffer(this, buffer, i, v, offset, "i"); },
    clearBufferuiv(buffer, i, v, offset = 0) { clearBuffer(this, buffer, i, v, offset, "ui"); },
    clearBufferfi(buffer, i, depth, stencil) { if (buffer !== GL.DEPTH_STENCIL) return this.fail(GL.INVALID_ENUM); if (i) return this.fail(GL.INVALID_VALUE); const t = this.target(); if (!t) return; fillDepth(this, t, depth); fillStencil(this, t, stencil); this.touched(); },
    getInternalformatParameter(target, internal, name) {
      const format = glFormats.get(internal);
      if (target !== GL.RENDERBUFFER || name !== GL.SAMPLES || (internal !== GL.STENCIL_INDEX8 && (!format || (format.kind !== 4 && !isDrawable(this, format))))) return this.fail(GL.INVALID_ENUM);
      return new Int32Array(format?.kind === 3 ? [] : [4]);
    },
    renderbufferStorageMultisample(target, samples, format, w, h) { storeRenderbuffer(this, target, samples, format, w, h); },
    texStorage2D(target, levels, format, w, h) { if (target !== GL.TEXTURE_2D && target !== GL.TEXTURE_CUBE_MAP) return this.fail(GL.INVALID_ENUM); allocate(this, target, levels, format, w, h, 1); },
    texStorage3D(target, levels, format, w, h, d) { if (!isDeep(target)) return this.fail(GL.INVALID_ENUM); allocate(this, target, levels, format, w, h, d); },
    texImage3D(target, level, internal, w, h, d, border, format, type, source, offset = 0) {
      const at = isDeep(target) ? checkTexture(this, target, level, w, h, d) : this.fail(GL.INVALID_ENUM), to = at && formatFor(this, internal, format, type);
      if (!to) return;
      if (border) return this.fail(GL.INVALID_VALUE);
      if (at.t.immutable || (target === 0x806f && to.kind === 4)) return this.fail(GL.INVALID_OPERATION);
      const image = isPicture(source) ? stacked(this, to, source, w, h, d) : unpackPixels(this, to, w, h, d, format, type, source, offset);
      if (image) setImage(at, level, { ...image, type });
    },
    texSubImage3D(target, level, x, y, z, w, h, d, format, type, source, offset = 0) {
      const at = isDeep(target) ? checkTexture(this, target, level, w, h, d) : this.fail(GL.INVALID_ENUM), to = at?.t.faces[0][level];
      if (!at) return;
      if (!to) return this.fail(GL.INVALID_OPERATION);
      if (!formatFor(this, to.format.internal, format, type)) return;
      if (source === null || source === undefined) return this.fail(GL.INVALID_VALUE);
      const image = isPicture(source) ? stacked(this, to.format, source, w, h, d) : unpackPixels(this, to.format, w, h, d, format, type, source, offset);
      if (image) putImage(this, to, image, x, y, z);
    },
    copyTexSubImage3D(target, level, left, bottom, layer, x, y, w, h) { if (!isDeep(target)) return this.fail(GL.INVALID_ENUM); copyInto(this, target, level, left, bottom, layer, x, y, w, h); },
    compressedTexImage3D(target, level, format, w, h, d, border) { this.fail(GL.INVALID_ENUM); },
    compressedTexSubImage3D(target, level, x, y, z, w, h, d, format) { this.fail(GL.INVALID_ENUM); },
    getFragDataLocation(o, name) {
      if (!own(this, o, WebGLProgram)) return -1;
      if (!o[glKey].linked) { this.fail(GL.INVALID_OPERATION); return -1; }
      const m = /^(\w+)(?:\[(\d+)\])?$/.exec(name), x = m && o[glKey].outputs.find((v) => v.name === m[1]), i = Number(m?.[2] ?? 0);
      return x && i < Math.max(1, x.len) ? x.at + i : -1;
    },
    vertexAttribIPointer(i, size, type, stride, offset) {
      if (!isAttributeType(type) && type !== GL.INT && type !== GL.UNSIGNED_INT || type === GL.FLOAT) return this.fail(GL.INVALID_ENUM);
      const unit = unitOf(type);
      if ((i >>>= 0) >= 16 || size < 1 || size > 4 || stride < 0 || stride > 255 || offset < 0) return this.fail(GL.INVALID_VALUE);
      if (stride % unit || offset % unit || (!this.buffer && offset)) return this.fail(GL.INVALID_OPERATION);
      Object.assign(this.vertices().attributes[i], { size, type, normalized: false, stride, offset: offset || 0, buffer: this.buffer, whole: true });
    },
    vertexAttribDivisor(i, d) { if ((i >>>= 0) >= 16) return this.fail(GL.INVALID_VALUE); this.vertices().attributes[i].divisor = d >>> 0; },
    drawArraysInstanced(mode, first, count, n) { drawGl(this, mode, first | 0, count | 0, 0, 0, n | 0); },
    drawElementsInstanced(mode, count, type, offset, n) { elements(this, mode, count, type, offset, n | 0); },
    drawRangeElements(mode, start, end, count, type, offset) { if (end < start) return this.fail(GL.INVALID_VALUE); elements(this, mode, count, type, offset, 1); },
    createVertexArray() { return makeGl(WebGLVertexArrayObject, { context: this, attributes: newAttributes(), elements: null }); },
    bindVertexArray(o) { if (o && !own(this, o, WebGLVertexArrayObject)) return; if (o?.[glKey].deleted) return this.fail(GL.INVALID_OPERATION); this.vao = o ?? null; if (o) o[glKey].bound = true; },
    deleteVertexArray(o) { if (own(this, o, WebGLVertexArrayObject)) { o[glKey].deleted = true; if (this.vao === o) this.vao = null; } },
    isVertexArray(o) { return isLive(this, o, WebGLVertexArrayObject) && !!o[glKey].bound; },
    createQuery() { return makeGl(WebGLQuery, { context: this, target: 0, count: 0, ready: false }); },
    deleteQuery(o) { if (!own(this, o, WebGLQuery)) return; o[glKey].deleted = true; for (const k in this.queries) if (this.queries[k] === o) this.queries[k] = null; },
    isQuery(o) { return isLive(this, o, WebGLQuery) && !!o[glKey].target; },
    beginQuery(target, o) {
      if (![0x8c2f, 0x8d6a, 0x8c88].includes(target)) return this.fail(GL.INVALID_ENUM);
      if (!own(this, o, WebGLQuery)) return;
      const q = o[glKey];
      if (q.deleted || (q.target && q.target !== target) || Object.keys(this.queries).some((k) => this.queries[k] && (queryKind(Number(k)) === queryKind(target) || this.queries[k] === o))) return this.fail(GL.INVALID_OPERATION);
      Object.assign(q, { target, count: 0, ready: false });
      this.queries[target] = o;
    },
    endQuery(target) {
      if (![0x8c2f, 0x8d6a, 0x8c88].includes(target)) return this.fail(GL.INVALID_ENUM);
      const o = this.queries[target];
      if (!o) return this.fail(GL.INVALID_OPERATION);
      this.queries[target] = null;
      host.task(() => (o[glKey].ready = true));
    },
    getQuery(target, name) { return ![0x8c2f, 0x8d6a, 0x8c88].includes(target) || name !== 0x8865 ? this.fail(GL.INVALID_ENUM) : this.queries[target] ?? null; },
    getQueryParameter(o, name) {
      if (!own(this, o, WebGLQuery)) return null;
      const q = o[glKey];
      if (!q.target || Object.values(this.queries).includes(o)) return this.fail(GL.INVALID_OPERATION);
      if (name === 0x8867) return q.ready;
      if (name !== 0x8866) return this.fail(GL.INVALID_ENUM);
      return !q.ready ? 0 : q.target === 0x8c88 ? q.count : q.count ? 1 : 0;
    },
    createSampler() { return makeGl(WebGLSampler, { context: this, version: 0, parameters: samplerDefaults() }); },
    deleteSampler(o) { if (!own(this, o, WebGLSampler)) return; o[glKey].deleted = true; for (const u of this.units) if (u.sampler === o) u.sampler = null; },
    isSampler(o) { return isLive(this, o, WebGLSampler); },
    bindSampler(unit, o) { if (o && !own(this, o, WebGLSampler)) return; if (!(unit >= 0 && unit < 32)) return this.fail(GL.INVALID_VALUE); if (o?.[glKey].deleted) return this.fail(GL.INVALID_OPERATION); this.units[unit].sampler = o ?? null; },
    samplerParameteri(o, name, value) { if (!own(this, o, WebGLSampler)) return; if (!isParameter(this, name, value, true)) return this.fail(GL.INVALID_ENUM); o[glKey].parameters[name] = value; o[glKey].version++; },
    samplerParameterf(o, name, value) { newMethods.samplerParameteri.call(this, o, name, value); },
    getSamplerParameter(o, name) { return !own(this, o, WebGLSampler) ? null : o[glKey].parameters[name] ?? this.fail(GL.INVALID_ENUM); },
    fenceSync(condition, flags) { if (condition !== 0x9117) return this.fail(GL.INVALID_ENUM); if (flags) return this.fail(GL.INVALID_VALUE); const o = makeGl(WebGLSync, { context: this, ready: false }); host.task(() => (o[glKey].ready = true)); return o; },
    isSync(o) { return isLive(this, o, WebGLSync); },
    deleteSync(o) { if (own(this, o, WebGLSync)) o[glKey].deleted = true; },
    clientWaitSync(o, flags, timeout) { if (!own(this, o, WebGLSync)) return 0x911d; if (flags & ~1 || timeout > 0) { this.fail(flags & ~1 ? GL.INVALID_VALUE : GL.INVALID_OPERATION); return 0x911d; } return o[glKey].ready ? 0x911a : 0x911b; },
    waitSync(o, flags, timeout) { if (own(this, o, WebGLSync) && (flags || timeout !== -1)) this.fail(GL.INVALID_VALUE); },
    getSyncParameter(o, name) { if (!own(this, o, WebGLSync)) return null; return { 0x9112: 0x9116, 0x9113: 0x9117, 0x9114: o[glKey].ready ? 0x9119 : 0x9118, 0x9115: 0 }[name] ?? this.fail(GL.INVALID_ENUM); },
    createTransformFeedback() { return newFeedback(this); },
    deleteTransformFeedback(o) { if (!own(this, o, WebGLTransformFeedback)) return; if (o[glKey].active) return this.fail(GL.INVALID_OPERATION); o[glKey].deleted = true; if (this.feedback === o) this.feedback = this.plainFeedback; },
    isTransformFeedback(o) { return isLive(this, o, WebGLTransformFeedback) && !!o[glKey].bound; },
    bindTransformFeedback(target, o) {
      if (target !== 0x8e22) return this.fail(GL.INVALID_ENUM);
      if (o && !own(this, o, WebGLTransformFeedback)) return;
      const f = this.feedback[glKey];
      if (o?.[glKey].deleted || (f.active && !f.paused)) return this.fail(GL.INVALID_OPERATION);
      this.feedback = o ?? this.plainFeedback;
      if (o) o[glKey].bound = true;
    },
    beginTransformFeedback(mode) {
      const f = this.feedback[glKey], p = this.program?.[glKey];
      if (mode !== GL.POINTS && mode !== GL.LINES && mode !== GL.TRIANGLES) return this.fail(GL.INVALID_ENUM);
      const needed = !p ? 0 : p.captureMode === 0x8c8d ? p.captured.length : 1;
      if (f.active || !p?.captured.length || f.buffers.slice(0, needed).some((x) => !x)) return this.fail(GL.INVALID_OPERATION);
      Object.assign(f, { active: true, paused: false, mode, program: this.program, written: [0, 0, 0, 0] });
    },
    endTransformFeedback() { const f = this.feedback[glKey]; if (!f.active) return this.fail(GL.INVALID_OPERATION); f.active = f.paused = false; f.program = null; },
    pauseTransformFeedback() { const f = this.feedback[glKey]; if (!f.active || f.paused) return this.fail(GL.INVALID_OPERATION); f.paused = true; },
    resumeTransformFeedback() { const f = this.feedback[glKey]; if (!f.active || !f.paused || f.program !== this.program) return this.fail(GL.INVALID_OPERATION); f.paused = false; },
    transformFeedbackVaryings(o, names, mode) {
      if (!own(this, o, WebGLProgram)) return;
      if (mode !== 0x8c8c && mode !== 0x8c8d) return this.fail(GL.INVALID_ENUM);
      const list = [...names].map(String);
      if (mode === 0x8c8d && list.length > 4) return this.fail(GL.INVALID_VALUE);
      o[glKey].captureNext = [list, mode];
    },
    getTransformFeedbackVarying(o, i) { if (!own(this, o, WebGLProgram)) return null; const x = o[glKey].captured[i]; return x ? makeInfo(window.WebGLActiveInfo, x.name, Math.max(1, x.len), x.type) : this.fail(GL.INVALID_VALUE); },
    getUniformIndices(o, names) { if (!own(this, o, WebGLProgram)) return null; const p = o[glKey], all = [...p.uniforms, ...p.members]; return [...names].map((n) => { const i = all.findIndex((u) => u.name === n || (u.len && u.name + "[0]" === n)); return i < 0 ? 0xffffffff : i; }); },
    getActiveUniforms(o, list, name) {
      if (!own(this, o, WebGLProgram)) return null;
      const p = o[glKey], all = [...p.uniforms, ...p.members], picked = [...list].map((i) => all[i]);
      if (picked.some((u) => !u)) return this.fail(GL.INVALID_VALUE);
      const get = { 0x8a37: (u) => u.type, 0x8a38: (u) => Math.max(1, u.len), 0x8a3a: (u) => u.block, 0x8a3b: (u) => u.offset, 0x8a3c: (u) => u.arrayStride, 0x8a3d: (u) => u.matrixStride, 0x8a3e: (u) => u.byRows }[name];
      return get ? picked.map(get) : this.fail(GL.INVALID_ENUM);
    },
    getUniformBlockIndex(o, name) { if (!own(this, o, WebGLProgram)) return 0xffffffff; const i = o[glKey].blocks.findIndex((x) => x.name === name || x.name === name + "[0]"); return i < 0 ? 0xffffffff : i; },
    getActiveUniformBlockParameter(o, i, name) {
      if (!own(this, o, WebGLProgram)) return null;
      const p = o[glKey], x = p.blocks[i];
      if (!x) return this.fail(GL.INVALID_VALUE);
      const inside = p.members.flatMap((u, k) => (u.block === i ? [k + p.uniforms.length] : []));
      const map = { 0x8a3f: x.binding, 0x8a40: x.size, 0x8a42: inside.length, 0x8a43: new Uint32Array(inside), 0x8a44: x.inVertex, 0x8a46: x.inFragment };
      return map[name] ?? this.fail(GL.INVALID_ENUM);
    },
    getActiveUniformBlockName(o, i) { return !own(this, o, WebGLProgram) ? null : o[glKey].blocks[i]?.name ?? this.fail(GL.INVALID_VALUE); },
    uniformBlockBinding(o, i, binding) { if (!own(this, o, WebGLProgram)) return; const x = o[glKey].blocks[i]; if (!x || binding < 0 || binding >= 24) return this.fail(GL.INVALID_VALUE); x.binding = binding; },
    getSupportedExtensions() { return ["EXT_color_buffer_float", "EXT_color_buffer_half_float", "EXT_float_blend", "OES_texture_float_linear", "WEBGL_lose_context"]; },
    getShaderPrecisionFormat(shader, kind) { return shader !== GL.VERTEX_SHADER && shader !== GL.FRAGMENT_SHADER || !(kind >= GL.LOW_FLOAT && kind <= GL.HIGH_INT) ? this.fail(GL.INVALID_ENUM) : kind <= GL.HIGH_FLOAT ? makeInfo(window.WebGLShaderPrecisionFormat, 127, 127, 23) : makeInfo(window.WebGLShaderPrecisionFormat, 31, 30, 0); },
    getParameter(name) {
      if (name in this.bound && name !== 0x8a11 && name !== 0x8c8e) return this.fail(GL.INVALID_ENUM);
      const f = this.feedback[glKey];
      switch (name) {
        case GL.VERSION: return "WebGL 2.0 (BrowserZig)"; case GL.SHADING_LANGUAGE_VERSION: return "WebGL GLSL ES 3.00 (BrowserZig)";
        case 0x88ed: return this.bound[0x88eb]; case 0x88ef: return this.bound[0x88ec]; case 0x8f36: return this.bound[name]; case 0x8f37: return this.bound[name]; case 0x8a28: return this.bound[0x8a11]; case 0x8c8f: return this.bound[0x8c8e];
        case 0x806a: return this.units[this.unit][0x806f]; case 0x8c1d: return this.units[this.unit][0x8c1a]; case 0x8919: return this.units[this.unit].sampler ?? null;
        case 0x8caa: return this.reading; case 0x0c02: return this.reading ? this.reading[glKey].read : this.readPoint; case 0x8c89: return !!this.enabled[name];
        case 0x8825: case 0x8826: case 0x8827: case 0x8828: { const i = name - 0x8825; return this.framebuffer ? this.framebuffer[glKey].draws[i] : i ? this.fail(GL.INVALID_ENUM) : this.drawPoint; }
        case 0x8e25: return this.feedback === this.plainFeedback ? null : this.feedback; case 0x8e24: return f.active; case 0x8e23: return f.paused;
        case 0x8073: return 512; case 0x88ff: return 1024; case 0x84fd: return 1000; case 0x8824: case 0x8cdf: case 0x8d57: return 4;
        case 0x8b4a: case 0x8b49: return 4096; case 0x8b4b: return 60; case 0x9122: return 64; case 0x9125: return 60; case 0x8904: return -8; case 0x8905: return 7;
        case 0x8a2b: case 0x8a2d: return 12; case 0x8a2e: case 0x8a2f: return 24; case 0x8a30: return 16384; case 0x8a31: case 0x8a33: return 4096 + 12 * 4096; case 0x8a34: return 256;
        case 0x8c8a: return 64; case 0x8c8b: return 4; case 0x8c80: return 4; case 0x80e8: case 0x80e9: return 1 << 20; case 0x8d6b: return 0xffffffff; case 0x9111: return 0;
        case GL.IMPLEMENTATION_COLOR_READ_FORMAT: { const s = this.source(); return s ? (s.kind === 3 ? 0x8d99 : GL.RGBA) : null; }
        case GL.IMPLEMENTATION_COLOR_READ_TYPE: { const s = this.source(); return s ? [GL.UNSIGNED_BYTE, GL.UNSIGNED_BYTE, GL.FLOAT, isUnsignedFormat.has(s.format.internal) ? GL.UNSIGNED_INT : GL.INT][s.kind] : null; }
      }
      return glMethods.getParameter.call(this, name);
    },
  });
  const stacked = (g, to, source, w, h, d) => {
    const image = unpackImage(g, to, source, w, h * d);
    return image && { ...image, height: h, depth: d };
  };
  const extras = "READ_BUFFER c02 UNPACK_ROW_LENGTH cf2 UNPACK_SKIP_ROWS cf3 UNPACK_SKIP_PIXELS cf4 PACK_ROW_LENGTH d02 PACK_SKIP_ROWS d03 PACK_SKIP_PIXELS d04 COLOR 1800 DEPTH 1801 STENCIL 1802 RED 1903 RGB8 8051 RGBA8 8058 RGB10_A2 8059 TEXTURE_BINDING_3D 806a UNPACK_SKIP_IMAGES 806d UNPACK_IMAGE_HEIGHT 806e TEXTURE_3D 806f TEXTURE_WRAP_R 8072 MAX_3D_TEXTURE_SIZE 8073 UNSIGNED_INT_2_10_10_10_REV 8368 MAX_ELEMENTS_VERTICES 80e8 MAX_ELEMENTS_INDICES 80e9 TEXTURE_MIN_LOD 813a TEXTURE_MAX_LOD 813b TEXTURE_BASE_LEVEL 813c TEXTURE_MAX_LEVEL 813d MIN 8007 MAX 8008 DEPTH_COMPONENT24 81a6 MAX_TEXTURE_LOD_BIAS 84fd TEXTURE_COMPARE_MODE 884c TEXTURE_COMPARE_FUNC 884d CURRENT_QUERY 8865 QUERY_RESULT 8866 QUERY_RESULT_AVAILABLE 8867 STREAM_READ 88e1 STREAM_COPY 88e2 STATIC_READ 88e5 STATIC_COPY 88e6 DYNAMIC_READ 88e9 DYNAMIC_COPY 88ea MAX_DRAW_BUFFERS 8824 DRAW_BUFFER0 8825 DRAW_BUFFER1 8826 DRAW_BUFFER2 8827 DRAW_BUFFER3 8828 DRAW_BUFFER4 8829 DRAW_BUFFER5 882a DRAW_BUFFER6 882b DRAW_BUFFER7 882c DRAW_BUFFER8 882d DRAW_BUFFER9 882e DRAW_BUFFER10 882f DRAW_BUFFER11 8830 DRAW_BUFFER12 8831 DRAW_BUFFER13 8832 DRAW_BUFFER14 8833 DRAW_BUFFER15 8834 MAX_FRAGMENT_UNIFORM_COMPONENTS 8b49 MAX_VERTEX_UNIFORM_COMPONENTS 8b4a SAMPLER_3D 8b5f SAMPLER_2D_SHADOW 8b62 FRAGMENT_SHADER_DERIVATIVE_HINT 8b8b PIXEL_PACK_BUFFER 88eb PIXEL_UNPACK_BUFFER 88ec PIXEL_PACK_BUFFER_BINDING 88ed PIXEL_UNPACK_BUFFER_BINDING 88ef FLOAT_MAT2x3 8b65 FLOAT_MAT2x4 8b66 FLOAT_MAT3x2 8b67 FLOAT_MAT3x4 8b68 FLOAT_MAT4x2 8b69 FLOAT_MAT4x3 8b6a SRGB 8c40 SRGB8 8c41 SRGB8_ALPHA8 8c43 COMPARE_REF_TO_TEXTURE 884e RGBA32F 8814 RGB32F 8815 RGBA16F 881a RGB16F 881b VERTEX_ATTRIB_ARRAY_INTEGER 88fd MAX_ARRAY_TEXTURE_LAYERS 88ff MIN_PROGRAM_TEXEL_OFFSET 8904 MAX_PROGRAM_TEXEL_OFFSET 8905 MAX_VARYING_COMPONENTS 8b4b TEXTURE_2D_ARRAY 8c1a TEXTURE_BINDING_2D_ARRAY 8c1d R11F_G11F_B10F 8c3a UNSIGNED_INT_10F_11F_11F_REV 8c3b RGB9_E5 8c3d UNSIGNED_INT_5_9_9_9_REV 8c3e TRANSFORM_FEEDBACK_BUFFER_MODE 8c7f MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS 8c80 TRANSFORM_FEEDBACK_VARYINGS 8c83 TRANSFORM_FEEDBACK_BUFFER_START 8c84 TRANSFORM_FEEDBACK_BUFFER_SIZE 8c85 TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN 8c88 RASTERIZER_DISCARD 8c89 MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS 8c8a MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS 8c8b INTERLEAVED_ATTRIBS 8c8c SEPARATE_ATTRIBS 8c8d TRANSFORM_FEEDBACK_BUFFER 8c8e TRANSFORM_FEEDBACK_BUFFER_BINDING 8c8f RGBA32UI 8d70 RGB32UI 8d71 RGBA16UI 8d76 RGB16UI 8d77 RGBA8UI 8d7c RGB8UI 8d7d RGBA32I 8d82 RGB32I 8d83 RGBA16I 8d88 RGB16I 8d89 RGBA8I 8d8e RGB8I 8d8f RED_INTEGER 8d94 RGB_INTEGER 8d98 RGBA_INTEGER 8d99 SAMPLER_2D_ARRAY 8dc1 SAMPLER_2D_ARRAY_SHADOW 8dc4 SAMPLER_CUBE_SHADOW 8dc5 UNSIGNED_INT_VEC2 8dc6 UNSIGNED_INT_VEC3 8dc7 UNSIGNED_INT_VEC4 8dc8 INT_SAMPLER_2D 8dca INT_SAMPLER_3D 8dcb INT_SAMPLER_CUBE 8dcc INT_SAMPLER_2D_ARRAY 8dcf UNSIGNED_INT_SAMPLER_2D 8dd2 UNSIGNED_INT_SAMPLER_3D 8dd3 UNSIGNED_INT_SAMPLER_CUBE 8dd4 UNSIGNED_INT_SAMPLER_2D_ARRAY 8dd7 DEPTH_COMPONENT32F 8cac DEPTH32F_STENCIL8 8cad FLOAT_32_UNSIGNED_INT_24_8_REV 8dad FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING 8210 FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE 8211 FRAMEBUFFER_ATTACHMENT_RED_SIZE 8212 FRAMEBUFFER_ATTACHMENT_GREEN_SIZE 8213 FRAMEBUFFER_ATTACHMENT_BLUE_SIZE 8214 FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE 8215 FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE 8216 FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE 8217 FRAMEBUFFER_DEFAULT 8218 UNSIGNED_INT_24_8 84fa DEPTH24_STENCIL8 88f0 UNSIGNED_NORMALIZED 8c17 DRAW_FRAMEBUFFER_BINDING 8ca6 READ_FRAMEBUFFER 8ca8 DRAW_FRAMEBUFFER 8ca9 READ_FRAMEBUFFER_BINDING 8caa RENDERBUFFER_SAMPLES 8cab FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER 8cd4 MAX_COLOR_ATTACHMENTS 8cdf COLOR_ATTACHMENT1 8ce1 COLOR_ATTACHMENT2 8ce2 COLOR_ATTACHMENT3 8ce3 COLOR_ATTACHMENT4 8ce4 COLOR_ATTACHMENT5 8ce5 COLOR_ATTACHMENT6 8ce6 COLOR_ATTACHMENT7 8ce7 COLOR_ATTACHMENT8 8ce8 COLOR_ATTACHMENT9 8ce9 COLOR_ATTACHMENT10 8cea COLOR_ATTACHMENT11 8ceb COLOR_ATTACHMENT12 8cec COLOR_ATTACHMENT13 8ced COLOR_ATTACHMENT14 8cee COLOR_ATTACHMENT15 8cef FRAMEBUFFER_INCOMPLETE_MULTISAMPLE 8d56 MAX_SAMPLES 8d57 HALF_FLOAT 140b RG 8227 RG_INTEGER 8228 R8 8229 RG8 822b RGB10_A2UI 906f R16F 822d R32F 822e RG16F 822f RG32F 8230 R8I 8231 R8UI 8232 R16I 8233 R16UI 8234 R32I 8235 R32UI 8236 RG8I 8237 RG8UI 8238 RG16I 8239 RG16UI 823a RG32I 823b RG32UI 823c VERTEX_ARRAY_BINDING 85b5 R8_SNORM 8f94 RG8_SNORM 8f95 RGB8_SNORM 8f96 RGBA8_SNORM 8f97 SIGNED_NORMALIZED 8f9c COPY_READ_BUFFER 8f36 COPY_WRITE_BUFFER 8f37 COPY_READ_BUFFER_BINDING 8f36 COPY_WRITE_BUFFER_BINDING 8f37 UNIFORM_BUFFER 8a11 UNIFORM_BUFFER_BINDING 8a28 UNIFORM_BUFFER_START 8a29 UNIFORM_BUFFER_SIZE 8a2a MAX_VERTEX_UNIFORM_BLOCKS 8a2b MAX_FRAGMENT_UNIFORM_BLOCKS 8a2d MAX_COMBINED_UNIFORM_BLOCKS 8a2e MAX_UNIFORM_BUFFER_BINDINGS 8a2f MAX_UNIFORM_BLOCK_SIZE 8a30 MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS 8a31 MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS 8a33 UNIFORM_BUFFER_OFFSET_ALIGNMENT 8a34 ACTIVE_UNIFORM_BLOCKS 8a36 UNIFORM_TYPE 8a37 UNIFORM_SIZE 8a38 UNIFORM_BLOCK_INDEX 8a3a UNIFORM_OFFSET 8a3b UNIFORM_ARRAY_STRIDE 8a3c UNIFORM_MATRIX_STRIDE 8a3d UNIFORM_IS_ROW_MAJOR 8a3e UNIFORM_BLOCK_BINDING 8a3f UNIFORM_BLOCK_DATA_SIZE 8a40 UNIFORM_BLOCK_ACTIVE_UNIFORMS 8a42 UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES 8a43 UNIFORM_BLOCK_REFERENCED_BY_VERTEX_SHADER 8a44 UNIFORM_BLOCK_REFERENCED_BY_FRAGMENT_SHADER 8a46 INVALID_INDEX ffffffff MAX_VERTEX_OUTPUT_COMPONENTS 9122 MAX_FRAGMENT_INPUT_COMPONENTS 9125 MAX_SERVER_WAIT_TIMEOUT 9111 OBJECT_TYPE 9112 SYNC_CONDITION 9113 SYNC_STATUS 9114 SYNC_FLAGS 9115 SYNC_FENCE 9116 SYNC_GPU_COMMANDS_COMPLETE 9117 UNSIGNALED 9118 SIGNALED 9119 ALREADY_SIGNALED 911a TIMEOUT_EXPIRED 911b CONDITION_SATISFIED 911c WAIT_FAILED 911d SYNC_FLUSH_COMMANDS_BIT 1 VERTEX_ATTRIB_ARRAY_DIVISOR 88fe ANY_SAMPLES_PASSED 8c2f ANY_SAMPLES_PASSED_CONSERVATIVE 8d6a SAMPLER_BINDING 8919 INT_2_10_10_10_REV 8d9f TRANSFORM_FEEDBACK 8e22 TRANSFORM_FEEDBACK_PAUSED 8e23 TRANSFORM_FEEDBACK_ACTIVE 8e24 TRANSFORM_FEEDBACK_BINDING 8e25 TEXTURE_IMMUTABLE_FORMAT 912f TEXTURE_IMMUTABLE_LEVELS 82df MAX_ELEMENT_INDEX 8d6b".split(" ");
  const GL2 = { ...GL, TIMEOUT_IGNORED: -1, MAX_CLIENT_WAIT_TIMEOUT_WEBGL: 0x9247 };
  for (let i = 0; i < extras.length; i += 2) GL2[extras[i]] = parseInt(extras[i + 1], 16);
  const takesFloats = /^(uniform\d|uniformM|vertexAttrib\d|clear[CDS]|clearBufferfi|depthRange|blendColor|sampleCoverage|lineWidth|polygonOffset|texParameterf|samplerParameterf)/;
  const whenLost = { getError: () => 0, isContextLost: () => true, getContextAttributes: () => null, checkFramebufferStatus: () => GL.FRAMEBUFFER_UNSUPPORTED, getAttribLocation: () => -1, getFragDataLocation: () => -1, clientWaitSync: () => 0x911d, getUniformBlockIndex: () => 0xffffffff };
  const defineContext = (name, constants, methods) => {
    const c = glClass(name);
    for (const o of [c, c.prototype]) for (const k in constants) Object.defineProperty(o, k, { value: constants[k], enumerable: true });
    for (const k in methods) {
      const f = methods[k], lost = whenLost[k] ?? (/^is/.test(k) ? () => false : /^(get|create|fence)/.test(k) ? () => null : () => {}), whole = !takesFloats.test(k);
      const method = { [k](...a) {
        const g = this[glKey];
        if (!g) throw new TypeError("Illegal invocation");
        if (a.length < f.length) throw new TypeError(`Failed to execute '${k}' on '${name}': ${f.length} arguments required, but only ${a.length} present.`);
        if (g.lost && k !== "getExtension") { if (k === "getError" && g.error) return f.call(g); return lost(); }
        if (whole) for (let i = 0; i < a.length; i++) if (typeof a[i] === "number" && !Number.isInteger(a[i])) a[i] = Number.isFinite(a[i]) ? Math.trunc(a[i]) : 0;
        return f.apply(g, a);
      } }[k];
      Object.defineProperty(method, "length", { value: f.length, configurable: true });
      Object.defineProperty(c.prototype, k, { value: method, writable: true, configurable: true, enumerable: true });
    }
    for (const [k, get] of [["canvas", (g) => g.canvas], ["drawingBufferWidth", (g) => { g.resize(); return g.width; }], ["drawingBufferHeight", (g) => { g.resize(); return g.height; }]]) Object.defineProperty(c.prototype, k, { configurable: true, enumerable: true, get() { return get(this[glKey]); } });
    return c;
  };
  const WebGLRenderingContext = defineContext("WebGLRenderingContext", GL, glMethods);
  const WebGL2RenderingContext = defineContext("WebGL2RenderingContext", GL2, { ...glMethods, ...newMethods });
  const glContexts = new WeakMap();
  flushGl = (canvas) => glContexts.get(canvas)?.present();
  createWebgl = (canvas, options, two) => {
    const pick = (k, d) => (options && typeof options === "object" && options[k] !== undefined ? !!options[k] : d);
    if (options?.failIfMajorPerformanceCaveat) return null;
    const g = new GlState(canvas, { alpha: pick("alpha", true), antialias: false, depth: pick("depth", true), desynchronized: false, failIfMajorPerformanceCaveat: false, powerPreference: "default", premultipliedAlpha: pick("premultipliedAlpha", true), preserveDrawingBuffer: pick("preserveDrawingBuffer", false), stencil: pick("stencil", false), xrCompatible: false }, two);
    glContexts.set(canvas, g);
    return makeGl(two ? WebGL2RenderingContext : WebGLRenderingContext, g);
  };
  }

  let workerHooks, takeMessage;
  {
  const registrations = () => { const all = host.registrations(); all.pending ??= new Map(); all.watchers ??= new Set(); all.workers ??= new Map(); all.generation ??= host.siteGeneration("workers"); return all; };
  const saveWorker = (ops) => { try { siteWrite("workers", ops, registrations().generation).catch(() => {}); } catch {} };
  const remember = (w, sources) => {
    const { scope, gone, checked, via } = w.reg;
    if (gone) return;
    const ops = [3, ["r", scope], 0, 1, ["r", scope, w.url], { type: w.type, isActive: w.state === "activated", checked, via }];
    if (sources) ops.push(1, ["v", scope], sources);
    saveWorker(ops);
  };
  const forgetWorker = (scope) => saveWorker([3, ["r", scope], 0, 2, ["v", scope], 0]);
  const viaOf = (options) => {
    const via = options?.updateViaCache === undefined ? "imports" : String(options.updateViaCache);
    if (!["imports", "all", "none"].includes(via)) throw new TypeError(`Failed to execute 'register' on 'ServiceWorkerContainer': Failed to read the 'updateViaCache' property from 'RegistrationOptions': The provided value '${via}' is not a valid enum value of type ServiceWorkerUpdateViaCache.`);
    return via;
  };
  const expire = () => {
    const all = registrations();
    for (const r of [...all.values()]) { r.gone = true; host.activate(r.scope, 0); const old = [r.installing, r.waiting, r.active]; r.installing = r.waiting = r.active = null; old.forEach(dismiss); changed(r); }
    all.clear();
    all.generation = undefined;
  };
  const bestMatch = (url) => { let best; url = String(url).split("#")[0]; for (const r of registrations().values()) if (url.startsWith(r.scope) && !(best && best.scope.length >= r.scope.length)) best = r; return best; };
  const watching = (f) => (...a) => { if (host.isLive(window)) host.task(() => f(...a)); };
  const newestOf = (r) => r.installing ?? r.waiting ?? r.active;
  const secret = {};
  const guard = (key) => { if (key !== secret) throw new TypeError("Illegal constructor"); };
  const isScript = (type) => /^\s*(text|application)\/(x-)?(java|ecma)script\s*(;|$)/i.test(type);
  const dirOf = (url) => url.replace(/[?#].*$/, "").replace(/[^/]*$/, "");
  const wrappers = new WeakMap();

  class ServiceWorker extends EventTarget {
    #record; #state;
    constructor(key, record) {
      guard(key); super();
      this.#record = record; this.#state = record.state;
      if (record.state !== "redundant") record.watchers.add(watching((state) => { this.#state = state; this.dispatchEvent(new Event("statechange")); }));
    }
    get scriptURL() { return this.#record.url; }
    get state() { return this.#state; }
    postMessage(message, options) { host.send(this.#record.id, "workerMessage", [clone(message, options), host.pageId(), location.origin, portsOf(options)]); }
  }
  handler(ServiceWorker, "statechange", "error");
  tag(ServiceWorker);
  const workerFor = (record) => { if (!record) return null; let o = wrappers.get(record); if (!o) wrappers.set(record, (o = new ServiceWorker(secret, record))); return o; };

  class ServiceWorkerRegistration extends EventTarget {
    #record; #now;
    constructor(key, record) {
      guard(key); super();
      const { installing, waiting, active } = (this.#record = record);
      this.#now = { installing, waiting, active };
      record.watchers.add(watching((now, found) => { this.#now = now; if (found) this.dispatchEvent(new Event("updatefound")); }));
    }
    get scope() { return this.#record.scope; }
    get updateViaCache() { return this.#record.via; }
    get installing() { return workerFor(this.#now.installing); }
    get waiting() { return workerFor(this.#now.waiting); }
    get active() { return workerFor(this.#now.active); }
    async unregister() {
      const r = this.#record, all = registrations();
      if (all.get(r.scope) !== r) return false;
      all.delete(r.scope); r.gone = true; host.activate(r.scope, 0); forgetWorker(r.scope);
      const { installing, waiting, active } = r;
      if (!active || !isUsed(active)) { r.installing = r.waiting = r.active = null; for (const w of [installing, waiting, active]) dismiss(w); changed(r); }
      return true;
    }
    async update() {
      const w = newestOf(this.#record);
      if (!w || this.#record.gone) throw new TypeError("Failed to update a ServiceWorker: there is no registration to update");
      return startJob(this.#record.scope, w.url, w.type, this.#record.via);
    }
  }
  handler(ServiceWorkerRegistration, "updatefound");
  tag(ServiceWorkerRegistration);
  const registrationFor = (record) => { if (!record) return undefined; let o = wrappers.get(record); if (!o) wrappers.set(record, (o = new ServiceWorkerRegistration(secret, record))); return o; };

  const changed = (r, found = false) => { const now = { installing: r.installing, waiting: r.waiting, active: r.active }; for (const f of [...r.watchers]) f(now, found); };
  const setState = (w, state) => { w.state = state; for (const f of [...w.watchers]) f(state); };
  const dismiss = (w) => { if (!w || w.state === "redundant") return; setState(w, "redundant"); registrations().workers.delete(w.id); host.terminate(w.id); };
  const isUsed = (w) => host.clients().some((c) => c[3] === w.id);
  const startJob = (scope, url, type, via) => new Promise((resolve, reject) => {
    const all = registrations(), waiter = {
      done: watching((r) => resolve(registrationFor(r))),
      fail: watching((name, message) => reject(name === "TypeError" ? new TypeError(message) : new DOMException(message, name))),
      again: watching(() => resolve(startJob(scope, url, type, via))),
    };
    const running = all.pending.get(scope);
    if (running) { running.waiters.push(waiter); running.same.push(running.url === url && running.type === type && running.via === via); return; }
    const job = { scope, url, type, via, waiters: [waiter], same: [true] };
    all.pending.set(scope, job);
    try { host.spawn(url, job); } catch (e) { all.pending.delete(scope); throw e; }
  });

  class ServiceWorkerContainer extends EventTarget {
    #ready; #started = false; #queue = []; #onmessage = null;
    constructor(key) { guard(key); super(); }
    get controller() { const id = host.controller(); return id ? workerFor(registrations().workers.get(id)) : null; }
    get ready() {
      return (this.#ready ??= new Promise((resolve) => {
        const all = registrations();
        const check = () => { const r = bestMatch(host.url()); if (!r?.active) return false; resolve(registrationFor(r)); return true; };
        if (check()) return;
        const f = watching(() => { if (check()) all.watchers.delete(f); });
        all.watchers.add(f);
      }));
    }
    async register(url, options = {}) {
      const script = new URL(String(url), host.baseUrl()), scope = options?.scope === undefined ? new URL("./", script) : new URL(String(options.scope), host.baseUrl());
      const what = `Failed to register a ServiceWorker for scope ('${scope.href}') with script ('${script.href}'): `;
      script.hash = scope.hash = "";
      for (const u of [script, scope]) {
        if (!/^https?:$/.test(u.protocol)) throw new TypeError(what + "The URL protocol is not supported.");
        if (/%2f|%5c/i.test(u.pathname)) throw new TypeError(what + "The path contains an escaped slash.");
        if (u.origin !== location.origin) throw new DOMException(what + "The origin does not match.", "SecurityError");
      }
      const type = options?.type === "module" ? "module" : "classic", known = registrations().get(scope.href), newest = known && newestOf(known);
      const via = viaOf(options);
      if (newest && newest.url === script.href && newest.type === type && known.via === via) return registrationFor(known);
      return startJob(scope.href, script.href, type, via);
    }
    async getRegistration(url = "") {
      const u = new URL(String(url), host.baseUrl());
      if (u.origin !== location.origin) throw new DOMException("The origin of the provided documentURL does not match the current origin.", "SecurityError");
      return registrationFor(bestMatch(u.href));
    }
    async getRegistrations() { return [...registrations().values()].map(registrationFor); }
    startMessages() { this.#started = true; for (const e of this.#queue.splice(0)) this.dispatchEvent(e); }
    get onmessage() { return this.#onmessage; }
    set onmessage(f) {
      if (!this.#onmessage) this.addEventListener("message", (e) => { if (typeof this.#onmessage === "function") this.#onmessage.call(this, e); });
      this.#onmessage = f; this.startMessages();
    }
    static { takeMessage = (c, e) => { if (c.#started || document.readyState !== "loading") { c.startMessages(); c.dispatchEvent(e); } else { c.#queue.push(e); document.addEventListener("DOMContentLoaded", () => c.startMessages(), { once: true }); } }; }
  }
  handler(ServiceWorkerContainer, "controllerchange", "messageerror");
  tag(ServiceWorkerContainer);
  const container = new ServiceWorkerContainer(secret);
  Object.defineProperty(Navigator.prototype, "serviceWorker", { configurable: true, enumerable: true, get: () => container });

  const cacheEntry = async (request, response) => {
    const state = responseState(response), headers = [...response.headers];
    if (state.status === 206) throw new TypeError("Partial response (status code 206) is unsupported");
    if ((response.headers.get("vary") ?? "").split(",").some((v) => v.trim() === "*")) throw new TypeError("Vary header contains *");
    const body = state.hidden ?? (bodyOf(response) === null ? null : grab(response).slice());
    return { meta: { url: request.url.split("#")[0], headers: [...request.headers], response: { ...state, headers, hidden: null }, has: state.hidden ? 2 : body ? 1 : 0 }, body };
  };
  const newCache = (id, all) => { const list = []; list.id = id; list.next = 1; list.generation = all.generation; return list; };
  const allCaches = () => {
    const all = host.cacheStorage(), revision = host.databaseRevision("caches", 0);
    if (all.next !== undefined && all.revision === revision) return all;
    const known = new Map([...all.values()].map((list) => [list.id, list]));
    all.clear();
    all.next = 1; all.generation = host.siteGeneration("caches"); all.revision = revision;
    if (host.databaseClaim("caches")) {
      const lost = host.siteKeys("caches", ["o"]).flatMap((id) => [3, ["e", id], 0, 3, ["b", id], 0, 2, ["o", id], 0]);
      if (lost.length) siteWrite("caches", lost, all.generation).catch(() => {});
    }
    for (const id of host.siteKeys("caches", ["c"])) {
      const list = known.get(id) ?? newCache(id, all);
      list.length = 0; list.generation = all.generation;
      for (const n of host.siteKeys("caches", ["e", id])) { const meta = host.siteRead("caches", ["e", id, n]); list.next = n + 1; if (meta) list.push({ ...meta, id: n }); }
      all.set(host.siteRead("caches", ["c", id]), list);
      all.next = id + 1;
    }
    return all;
  };
  const matches = (entry, request, options) => {
    if (request.method !== "GET" && !options?.ignoreMethod) return false;
    const strip = (url) => { url = url.split("#")[0]; return options?.ignoreSearch ? url.split("?")[0] : url; };
    if (strip(entry.url) !== strip(request.url)) return false;
    if (options?.ignoreVary) return true;
    const vary = new Headers(entry.response.headers).get("vary");
    if (!vary) return true;
    const stored = new Headers(entry.headers);
    return vary.split(",").every((name) => stored.get(name.trim()) === request.headers.get(name.trim()));
  };
  const asRequest = (r) => (r instanceof Request ? r : new Request(r));
  const revive = (list, entry) => {
    const body = entry.has ? host.siteRead("caches", ["b", list.id, entry.id]) : null;
    if (body === undefined) return undefined;
    return entry.has === 2 ? makeResponse({ ...entry.response, hidden: body }, null) : makeResponse(entry.response, body);
  };
  const change = (list, ops) => {
    const all = host.cacheStorage(), expected = all.revision, done = siteWrite("caches", ops, list.generation, expected);
    if (done) all.revision = (expected + 1) >>> 0;
    return done;
  };
  const storeEntries = async (list, entries) => {
    allCaches();
    let next = list.next, kept = [...list];
    const ops = [];
    for (const { meta, body } of entries) {
      const own = { method: "GET", url: meta.url, headers: new Headers(meta.headers) }, id = next++;
      const old = kept.filter((e) => matches(e, own));
      for (const e of old) ops.push(2, ["e", list.id, e.id], 0, 2, ["b", list.id, e.id], 0);
      kept = kept.filter((e) => !old.includes(e));
      kept.push({ ...meta, id });
      ops.push(1, ["e", list.id, id], meta);
      if (meta.has === 2) ops.push(4, ["b", list.id, id], body); else if (meta.has) ops.push(1, ["b", list.id, id], body);
    }
    const done = change(list, ops);
    if (!done) return storeEntries(list, entries);
    list.next = next;
    list.splice(0, list.length, ...kept);
    await done;
  };
  const cacheable = (request) => { if (!/^https?:/i.test(request.url)) throw new TypeError(`Request scheme '${request.url.split(":")[0]}' is unsupported`); if (request.method !== "GET") throw new TypeError(`Request method '${request.method}' is unsupported`); return request; };
  class Cache {
    #list;
    constructor(key, entries) { guard(key); this.#list = entries; }
    get #entries() { allCaches(); return this.#list; }
    async match(request, options) { const r = asRequest(request), all = this.#entries, e = all.find((x) => matches(x, r, options)); return e && revive(all, e); }
    async matchAll(request, options) { const r = request === undefined ? null : asRequest(request), all = this.#entries; return all.filter((x) => !r || matches(x, r, options)).map((x) => revive(all, x)).filter(Boolean); }
    async put(request, response) { const r = cacheable(asRequest(request)); if (!(response instanceof Response)) throw new TypeError("Failed to execute 'put' on 'Cache': parameter 2 is not of type 'Response'."); await storeEntries(this.#entries, [await cacheEntry(r, response)]); }
    async add(request) { return this.addAll([request]); }
    async addAll(requests) {
      const list = [...requests].map((r) => cacheable(asRequest(r)));
      const all = await Promise.all(list.map(async (r) => { const response = await fetch(r); if (!response.ok) throw new TypeError("Request failed"); return cacheEntry(r, response); }));
      await storeEntries(this.#entries, all);
    }
    async delete(request, options) {
      const r = asRequest(request), list = this.#entries, gone = list.filter((e) => matches(e, r, options));
      if (!gone.length) return false;
      const done = change(list, gone.flatMap((e) => [2, ["e", list.id, e.id], 0, 2, ["b", list.id, e.id], 0]));
      if (!done) return this.delete(r, options);
      list.splice(0, list.length, ...list.filter((e) => !gone.includes(e)));
      await done;
      return true;
    }
    async keys(request, options) { const r = request === undefined ? null : asRequest(request); return this.#entries.filter((x) => !r || matches(x, r, options)).map((e) => new Request(e.url, { headers: e.headers })); }
  }
  tag(Cache);
  class CacheStorage {
    constructor(key) { guard(key); }
    async open(name) {
      const all = allCaches();
      name = String(name);
      if (!all.has(name)) { const list = newCache(all.next, all), done = change(all, [1, ["c", list.id], name]); if (!done) return this.open(name); all.next++; all.set(name, list); await done; }
      return new Cache(secret, all.get(name) ?? newCache(all.next++, all));
    }
    async has(name) { return allCaches().has(String(name)); }
    async delete(name) {
      const all = allCaches(), list = all.get(String(name));
      if (!list) return false;
      const done = change(all, [2, ["c", list.id], 0, 1, ["o", list.id], 1]);
      if (!done) return this.delete(name);
      all.delete(String(name));
      await done;
      return true;
    }
    async keys() { return [...allCaches().keys()]; }
    async match(request, options) {
      for (const [name, entries] of allCaches()) if (options?.cacheName === undefined || String(options.cacheName) === name) { const r = await new Cache(secret, entries).match(request, options); if (r) return r; }
      return undefined;
    }
  }
  tag(CacheStorage);
  const cacheStorage = new CacheStorage(secret);
  Object.defineProperty(window, "caches", { configurable: true, enumerable: true, get: () => cacheStorage });

  const exposed = new Set("Object Function Array Number parseFloat parseInt Infinity NaN undefined Boolean String Symbol Date Promise RegExp Error AggregateError EvalError RangeError ReferenceError SyntaxError TypeError URIError SuppressedError globalThis JSON Math Intl ArrayBuffer SharedArrayBuffer Atomics Uint8Array Int8Array Uint16Array Int16Array Uint32Array Int32Array Float16Array Float32Array Float64Array Uint8ClampedArray BigUint64Array BigInt64Array DataView Map BigInt Set WeakMap WeakSet WeakRef FinalizationRegistry Iterator Proxy Reflect decodeURI decodeURIComponent encodeURI encodeURIComponent escape unescape eval isFinite isNaN console WebAssembly DisposableStack AsyncDisposableStack self location navigator setTimeout setInterval clearTimeout clearInterval queueMicrotask structuredClone atob btoa fetch caches indexedDB crypto performance origin isSecureContext crossOriginIsolated reportError Event EventTarget CustomEvent MessageEvent ErrorEvent PromiseRejectionEvent CloseEvent ProgressEvent AbortController AbortSignal Blob File FileReader FormData Headers Request Response URL URLSearchParams TextEncoder TextDecoder DOMException MessageChannel MessagePort BroadcastChannel WebSocket EventSource Crypto CryptoKey SubtleCrypto Cache CacheStorage Performance PerformanceEntry PerformanceMark PerformanceMeasure PerformanceObserver PerformanceObserverEntryList IDBCursor IDBCursorWithValue IDBDatabase IDBFactory IDBIndex IDBKeyRange IDBObjectStore IDBOpenDBRequest IDBRequest IDBTransaction IDBVersionChangeEvent StorageManager ImageData DOMMatrix DOMMatrixReadOnly DOMPoint DOMPointReadOnly DOMRect DOMRectReadOnly ServiceWorker ServiceWorkerContainer ServiceWorkerRegistration".split(" "));

  const scriptUrl = (url) => { try { return new URL(String(url), location.href).href; } catch { throw new DOMException(`Failed to execute 'importScripts' on 'WorkerGlobalScope': The URL '${url}' is invalid.`, "SyntaxError"); } };
  const ownOrigin = () => new URL(location.href).origin;
  const children = new Map();
  class Worker extends EventTarget {
    #id;
    constructor(url, options = {}) {
      super();
      let u;
      try { u = new URL(String(url), host.baseUrl()); } catch { throw new DOMException(`Failed to construct 'Worker': '${url}' is not a valid URL.`, "SyntaxError"); }
      const type = options?.type ?? "classic";
      if (type !== "classic" && type !== "module") throw new TypeError(`Failed to construct 'Worker': The provided value '${type}' is not a valid enum value of type WorkerType.`);
      if (u.protocol !== "data:" && u.origin !== ownOrigin()) throw new DOMException(`Failed to construct 'Worker': Script at '${u.href}' cannot be accessed from origin '${ownOrigin()}'.`, "SecurityError");
      const job = { url: u.href.split("#")[0], type, name: String(options?.name ?? ""), source: null, module: "" };
      if (u.protocol === "blob:" || u.protocol === "data:") {
        job.source = host.fetchNow(job.url) ?? [];
        if (type === "module" && job.source[0] && !isScript(job.source[1])) job.source = [];
        else if (type === "module" && job.source[0]) job.module = host.registerBlob(job.source[0], "text/javascript");
      }
      this.#id = host.spawnWorker(job.url, job);
      if (this.#id) children.set(this.#id, this);
      if (!this.#id) host.task(() => this.dispatchEvent(new Event("error")));
    }
    postMessage(message, options) { host.postToWorker(this.#id, message, buffersOf(options), portsOf(options)); }
    terminate() { children.delete(this.#id); host.stopWorker(this.#id); }
  }
  handler(Worker, "message", "messageerror", "error");
  tag(Worker);
  const besides = new Set(["Worker", "XMLHttpRequest", "XMLHttpRequestEventTarget", "XMLHttpRequestUpload"]);

  let dedicatedMessage;
  const becomeDedicated = (isTrusted) => {
    const waiting = [];
    let isReady = false;
    delete Navigator.prototype.serviceWorker;
    delete XMLHttpRequest.prototype.responseXML;
    if (!isTrusted) for (const n of ["caches", "Cache", "CacheStorage"]) delete window[n];
    for (const n of ["ServiceWorker", "ServiceWorkerContainer", "ServiceWorkerRegistration"]) delete window[n];
    class WorkerGlobalScope extends EventTarget { constructor() { throw new TypeError("Illegal constructor"); } }
    handler(WorkerGlobalScope, "error", "unhandledrejection", "rejectionhandled", "languagechange", "online", "offline");
    tag(WorkerGlobalScope);
    class DedicatedWorkerGlobalScope extends WorkerGlobalScope {}
    handler(DedicatedWorkerGlobalScope, "message", "messageerror");
    tag(DedicatedWorkerGlobalScope);
    Object.setPrototypeOf(window, DedicatedWorkerGlobalScope.prototype);
    const receive = (m) => EventTarget.prototype.dispatchEvent.call(window, new MessageEvent("message", { data: m[0], ports: m[1] }));
    dedicatedMessage = (message) => { if (isReady) receive(message); else waiting.push(message); };
    boot = async (job) => {
      const fail = () => { host.workerFailed(); host.closeWorker(); };
      window.name = job.name;
      define("postMessage", function postMessage(message, options = undefined) { host.postToOwner(message, buffersOf(options), portsOf(options)); });
      define("close", function close() { host.closeWorker(); });
      define("importScripts", function importScripts(...urls) {
        if (job.type === "module") throw new TypeError("Failed to execute 'importScripts' on 'WorkerGlobalScope': Module scripts don't support importScripts().");
        for (const url of urls.map(scriptUrl)) {
          const got = host.fetchNow(url);
          if (!got || (/^http/.test(url) && !isScript(got[1]))) throw new DOMException(`Failed to execute 'importScripts' on 'WorkerGlobalScope': The script at '${url}' failed to load.`, "NetworkError");
          host.runScript(got[0], url);
        }
      });
      let bytes = job.source?.[0];
      if (!job.source && job.type === "classic") {
        const r = await new Promise((resolve) => host.request("GET", job.url, [], null, resolve, "same-origin", "same-origin", "worker"));
        if (!r[0] || (r[1] || 200) > 299 || /^\s*(image|audio|video)\/|^\s*text\/csv/i.test(r[4])) return fail();
        bytes = r[5];
      }
      if (job.source && !bytes) return fail();
      try { if (job.type === "module") await host.importModule(job.module || job.url); else host.runScript(bytes, job.url); }
      catch (e) { host.report(e); }
      host.evaluated();
      isReady = true;
      for (const m of waiting.splice(0)) host.task(receive, m);
    };
  };

  let boot, becomeWorker, handleFetch, workerMessage, released, visited, reviveWorker;
  becomeWorker = (isDedicated, isTrusted) => {
    for (const key of Reflect.ownKeys(window)) if (typeof key === "string" && !exposed.has(key) && !(isDedicated && besides.has(key))) delete window[key];
    if (isDedicated) return becomeDedicated(isTrusted);
    let me = null, isActive = false, evaluating = false, updating = false;
    const early = [];
    const task = () => new Promise((resolve) => host.task(resolve));
    const dispatch = (e) => EventTarget.prototype.dispatchEvent.call(window, e);
    let settle;
    class ExtendableEvent extends Event {
      #pending = 0; #dispatching = false; #failed = false; #finish; #finished = new Promise((r) => (this.#finish = r));
      #check() { if (!this.#pending && !this.#dispatching) this.#finish(!this.#failed); }
      waitUntil(p) {
        if (!this.#dispatching && !this.#pending) throw new DOMException("The event handler is already finished.", "InvalidStateError");
        this.#pending++;
        Promise.resolve(p).catch((e) => { this.#failed = true; console.error("waitUntil:", e); }).then(() => queueMicrotask(() => { this.#pending--; this.#check(); }));
      }
      static { settle = (e) => { e.#dispatching = true; dispatch(e); e.#dispatching = false; e.#check(); return e.#finished; }; }
    }
    tag(ExtendableEvent);
    class InstallEvent extends ExtendableEvent {}
    tag(InstallEvent);
    class ExtendableMessageEvent extends ExtendableEvent {
      constructor(type, init) { super(type, init); for (const [k, v] of Object.entries({ data: null, origin: "", lastEventId: "", source: null, ports: [] })) Object.defineProperty(this, k, { value: init?.[k] ?? v, enumerable: true }); }
    }
    tag(ExtendableMessageEvent);
    let answerOf;
    class FetchEvent extends ExtendableEvent {
      #open = true; #answer = null;
      constructor(type, init) {
        super(type, init);
        for (const [k, v] of Object.entries({ request: init.request, clientId: init.clientId ?? "", resultingClientId: init.resultingClientId ?? "", replacesClientId: "", preloadResponse: Promise.resolve(undefined), handled: init.handled ?? Promise.resolve() })) Object.defineProperty(this, k, { value: v, enumerable: true });
      }
      respondWith(r) {
        if (!this.#open || this.#answer) throw new DOMException("Failed to execute 'respondWith' on 'FetchEvent': The event has already been responded to.", "InvalidStateError");
        this.stopImmediatePropagation();
        this.#answer = Promise.resolve(r);
        this.waitUntil(this.#answer.catch(() => {}));
      }
      static { answerOf = (e) => { e.#open = false; return e.#answer; }; }
    }
    tag(FetchEvent);

    class Client {
      #info;
      constructor(key, info) { guard(key); this.#info = info; }
      get id() { return String(this.#info[0]); }
      get url() { return this.#info[1]; }
      get type() { return "window"; }
      get frameType() { return this.#info[2] ? "nested" : "top-level"; }
      postMessage(message, options) { host.send(this.#info[0], "clientMessage", [clone(message, options), me, location.origin, portsOf(options)]); }
    }
    tag(Client);
    class WindowClient extends Client {
      #hidden;
      constructor(key, info) { super(key, info); this.#hidden = info[4]; }
      get visibilityState() { return this.#hidden ? "hidden" : "visible"; }
      get focused() { return this.frameType === "top-level"; }
      async focus() { return this; }
      async navigate(url) {
        const u = new URL(String(url), location.href);
        if (u.origin !== location.origin) throw new TypeError("Cannot navigate to another origin");
        if (!host.clients().some((c) => String(c[0]) === this.id && c[3] === me.id)) throw new TypeError("This service worker is not the client's active service worker.");
        host.navigateClient(Number(this.id), u.href);
        return this;
      }
    }
    tag(WindowClient);
    const clientAt = (id) => { const info = host.clients().find((c) => c[0] === id); return info ? new WindowClient(secret, info) : null; };
    class Clients {
      constructor(key) { guard(key); }
      async get(id) { return clientAt(Number(id)) ?? undefined; }
      async matchAll(options) { return options?.type && options.type !== "window" && options.type !== "all" ? [] : host.clients().filter((c) => options?.includeUncontrolled || c[3] === me.id).map((c) => new WindowClient(secret, c)); }
      async openWindow() { throw new DOMException("Not allowed to open a window.", "InvalidAccessError"); }
      async claim() {
        if (me.state !== "activating" && me.state !== "activated") throw new DOMException("Only the active worker can claim clients.", "InvalidStateError");
        for (const c of host.clients()) if (c[3] !== me.id && bestMatch(c[1]) === me.reg) host.setController(c[0], me.id);
      }
    }
    tag(Clients);

    class WorkerGlobalScope extends EventTarget { constructor() { throw new TypeError("Illegal constructor"); } }
    handler(WorkerGlobalScope, "error", "unhandledrejection", "rejectionhandled", "languagechange", "online", "offline");
    tag(WorkerGlobalScope);
    class ServiceWorkerGlobalScope extends WorkerGlobalScope {}
    handler(ServiceWorkerGlobalScope, "install", "activate", "fetch", "message", "messageerror", "push", "notificationclick", "notificationclose", "sync", "periodicsync");
    tag(ServiceWorkerGlobalScope);
    Object.setPrototypeOf(window, ServiceWorkerGlobalScope.prototype);
    const clients = new Clients(secret);
    const property = (name, get) => Object.defineProperty(window, name, { configurable: true, enumerable: true, get });
    property("clients", () => clients);
    property("registration", () => registrationFor(me.reg));
    property("serviceWorker", () => workerFor(me));
    define("skipWaiting", async function skipWaiting() { me.skip = true; me.advance(); });
    define("importScripts", function importScripts(...urls) {
      if (me.type === "module") throw new TypeError("Failed to execute 'importScripts' on 'WorkerGlobalScope': Module scripts don't support importScripts().");
      for (const url of urls.map(scriptUrl)) {
        let bytes = me.sources.get(url);
        if (!bytes) {
          const got = evaluating || me.state === "installing" ? host.fetchNow(url, importCache(me.reg)) : null;
          if (!got || !isScript(got[1])) throw new DOMException(`Failed to execute 'importScripts' on 'WorkerGlobalScope': The script at '${url}' failed to load.`, "NetworkError");
          me.sources.set(url, (bytes = seal(got[0])));
        }
        host.runScript(unseal(bytes), url);
      }
    });

    const isStale = (reg) => !!reg && !(Date.now() - reg.checked < 86400000);
    const importCache = (reg) => (reg.via === "none" || isStale(reg) ? "no-cache" : "default");
    const load = (url, mode, cache) => new Promise((resolve) => host.request("GET", url, mode === "same-origin" ? ["Service-Worker", "script"] : [], null, (r) => resolve(r[0] && (r[1] || 200) < 300 ? r : null), "same-origin", mode, "script", cache));
    const evaluate = async () => {
      if (me.type !== "module") return host.runScript(unseal(me.sources.get(me.url)), me.url);
      for (const [url, bytes] of me.sources) host.keepSource(url, unseal(bytes));
      await host.importModule(me.url);
      const list = host.moduleSources();
      for (let i = 0; i < list.length; i += 2) me.sources.set(list[i], seal(list[i + 1]));
    };
    reviveWorker = (scope) => {
      const all = registrations(), url = host.url();
      const meta = host.siteRead("workers", ["r", scope, url]), sources = host.siteRead("workers", ["v", scope]);
      if (!meta || !sources?.has(url)) { forgetWorker(scope); return host.terminate(host.pageId()); }
      const reg = { scope, installing: null, waiting: null, active: null, gone: false, watchers: new Set(), checked: meta.checked, via: meta.via };
      me = { id: host.pageId(), url, type: meta.type, state: meta.isActive ? "activated" : "activating", reg, skip: false, sources, watchers: new Set(), advance: () => host.task(advance) };
      reg.active = me; all.set(scope, reg); all.workers.set(me.id, me);
      host.task(async () => {
        try { await evaluate(); }
        catch (e) {
          console.error(e);
          if (all.get(scope) === reg) { all.delete(scope); host.activate(scope, 0); forgetWorker(scope); }
          reg.gone = true; reg.active = null; changed(reg);
          return dismiss(me);
        }
        host.evaluated();
        if (!meta.isActive) await becomeActive(); else startAnswering();
      });
    };
    const same = (sealed, bytes) => host.sameBytes(unseal(sealed), bytes);
    const isCurrent = async (old, bytes) => {
      if (!same(old.sources.get(old.url), bytes)) return false;
      const cache = importCache(old.reg);
      for (const [url, before] of old.sources) if (url !== old.url) { const now = await load(url.split(" ")[0], old.type === "module" ? "cors" : "no-cors", cache); if (now && !same(before, now[5])) return false; }
      return true;
    };
    boot = async (job) => {
      const all = registrations();
      const finish = (name, ...a) => { if (all.pending.get(job.scope) === job) all.pending.delete(job.scope); job.waiters.forEach((w, i) => (job.same[i] ? w[name](...a) : w.again())); };
      const give = (name, message) => { finish("fail", name, `Failed to register a ServiceWorker for scope ('${job.scope}') with script ('${job.url}'): ${message}`); host.terminate(host.pageId()); };
      const known = all.get(job.scope);
      const main = await load(job.url, "same-origin", job.via === "all" && !isStale(known) ? "default" : "no-cache");
      if (!main) return give("TypeError", "The script could not be loaded.");
      if (main[2] !== job.url) return give("SecurityError", "The script resource is behind a redirect, which is disallowed.");
      const headers = new Headers(parseHeaders(main[3]));
      if (!isScript(main[4])) return give("SecurityError", `The script has an unsupported MIME type ('${main[4]}').`);
      const widest = headers.has("service-worker-allowed") ? new URL(headers.get("service-worker-allowed"), job.url).href : dirOf(job.url);
      if (!job.scope.startsWith(widest)) return give("SecurityError", `The path of the provided scope is not under the max scope allowed ('${widest}'). Adjust the scope, move the Service Worker script, or use the Service-Worker-Allowed HTTP header to allow the scope.`);
      let reg = all.get(job.scope);
      const old = reg && newestOf(reg);
      if (old && old.url === job.url && old.type === job.type && (await isCurrent(old, main[5])) && all.get(job.scope) === reg) {
        reg.checked = Date.now(); reg.via = job.via;
        if (!reg.installing) remember(old);
        finish("done", reg);
        return host.terminate(host.pageId());
      }
      reg = all.get(job.scope) ?? { scope: job.scope, installing: null, waiting: null, active: null, gone: false, watchers: new Set(), checked: Date.now() };
      reg.via = job.via;
      me = { id: host.pageId(), url: job.url, type: job.type, state: "parsed", reg, skip: false, sources: new Map([[job.url, seal(main[5])]]), watchers: new Set(), advance: () => host.task(advance) };
      evaluating = true;
      try { if (job.type === "module") await evaluate(); else host.runScript(main[5], job.url); }
      catch (e) { console.error(e); return give("TypeError", "ServiceWorker script evaluation failed"); }
      finally { evaluating = false; }
      if (!all.has(job.scope)) { all.set(job.scope, reg); reg.gone = false; }
      all.workers.set(me.id, me);
      dismiss(reg.installing);
      reg.installing = me; setState(me, "installing"); changed(reg, true); finish("done", reg);
      await task();
      const ok = await settle(new InstallEvent("install"));
      if (me.state === "redundant") return;
      reg.installing = null;
      if (!ok) { if (!reg.waiting && !reg.active && all.get(reg.scope) === reg) all.delete(reg.scope); changed(reg); return dismiss(me); }
      dismiss(reg.waiting);
      reg.waiting = me; changed(reg); setState(me, "installed");
      reg.checked = Date.now();
      remember(me, me.sources);
      me.advance();
    };
    const advance = async () => {
      const reg = me?.reg, old = reg?.active;
      if (!reg || reg.waiting !== me || old?.state === "activating" || (old && !me.skip && isUsed(old))) return;
      reg.waiting = null; reg.active = me; changed(reg); setState(me, "activating");
      if (!reg.gone) host.activate(reg.scope, me.id);
      if (old) { for (const c of host.clients()) if (c[3] === old.id) host.setController(c[0], me.id); dismiss(old); }
      for (const f of [...registrations().watchers]) f();
      await becomeActive();
    };
    const startAnswering = () => { isActive = true; for (const f of early.splice(0)) handleFetch(f); };
    const becomeActive = async () => {
      const { reg } = me;
      await settle(new ExtendableEvent("activate"));
      setState(me, "activated");
      if (!reg.waiting) remember(me);
      startAnswering();
      reg.waiting?.advance();
    };
    released = () => {
      const reg = me?.reg;
      if (!reg || reg.active !== me) return;
      if (reg.gone && !isUsed(me)) { const { installing, waiting } = reg; reg.installing = reg.waiting = reg.active = null; for (const w of [installing, waiting, me]) dismiss(w); changed(reg); } else reg.waiting?.advance();
    };
    visited = () => {
      if (updating || !me || me.reg.gone) return;
      updating = true;
      setTimeout(() => { const w = newestOf(me.reg); (w && !me.reg.gone ? startJob(me.reg.scope, w.url, w.type, me.reg.via) : Promise.resolve()).catch(() => {}).then(() => (updating = false)); }, 1000);
    };
    workerMessage = async ([data, id, origin, ports]) => {
      const source = clientAt(id) ?? workerFor(registrations().workers.get(id));
      await settle(new ExtendableMessageEvent("message", { data: clone(data), origin, source, ports: ports.map(adopt) }));
    };
    const answerWith = (id, r) => {
      const state = responseState(r);
      if (state.hidden) return host.answer(id, unseal(state.hidden), true);
      if (state.type === "error") throw new TypeError("an error response was passed to respondWith()");
      host.answer(id, [true, state.status, state.url, [...r.headers].map(([k, v]) => `${k}: ${v}\r\n`).join(""), r.headers.get("content-type") ?? "", grab(r), 0], false);
    };
    handleFetch = (given) => {
      if (!isActive) { early.push(given); return; }
      if (isStale(me.reg)) visited();
      const [id, url, method, headers, body, mode, destination, credentials, client, resulting, accept, cache] = given;
      let handled, broken;
      const promise = new Promise((resolve, reject) => { handled = resolve; broken = reject; });
      promise.catch(() => {});
      const request = new Request(url, { method, headers });
      if (!request.headers.has("accept")) request.headers.set("accept", accept);
      Object.assign(requestState(request), { mode, destination, credentials, cache, redirect: mode === "navigate" ? "manual" : "follow" });
      setBody(request, body);
      const e = new FetchEvent("fetch", { cancelable: true, request, clientId: client ? String(client) : "", resultingClientId: resulting ? String(resulting) : "", handled: promise });
      settle(e);
      const answer = answerOf(e);
      if (!answer) { host.answer(id, e.defaultPrevented ? false : null); return handled(); }
      answer.then((r) => { if (!(r instanceof Response)) throw new TypeError("an object that was not a Response was passed to respondWith()"); answerWith(id, r); handled(); })
        .catch((error) => { console.error(`The FetchEvent for "${url}" resulted in a network error response:`, error); host.answer(id, false); broken(new TypeError("Failed to fetch")); });
    };
  };
  workerHooks = {
    becomeWorker,
    dedicatedMessage: (m) => dedicatedMessage(m),
    fromWorker(id, m) { children.get(id)?.dispatchEvent(new MessageEvent("message", { data: m[0], ports: m[1] })); },
    workerEnded(id) { children.delete(id); },
    portLeaves, portArrives, portReady, broadcastArrived,
    workerFailed(id, message, filename) { children.get(id)?.dispatchEvent(message === null ? new Event("error") : new ErrorEvent("error", { message, filename, cancelable: true })); },
    boot: (job) => boot(job), handleFetch: (a) => handleFetch(a), workerMessage: (a) => workerMessage(a), released: () => released(), visited: () => visited(), revive: (scope) => reviveWorker(scope), expire,
    clientMessage([data, record, origin, ports]) { takeMessage(container, new MessageEvent("message", { data: clone(data), origin, source: workerFor(record), ports: ports.map(adopt) })); },
    controllerChanged() { container.dispatchEvent(new Event("controllerchange")); },
    hideWorkers() { delete Navigator.prototype.serviceWorker; for (const n of ["caches", "Cache", "CacheStorage", "ServiceWorker", "ServiceWorkerContainer", "ServiceWorkerRegistration"]) delete window[n]; },
  };
  }

  let fontHooks;
  {
    const faces = new Map(), none = {};
    let settled, idOf, recheck, restart;
    const statuses = ["unloaded", "loading", "loaded", "error"];
    const defaults = { style: "normal", weight: "normal", stretch: "normal", unicodeRange: "U+0-10FFFF", display: "auto" };
    class FontFace {
      #isBytes = false; #id; #text; #loaded; #settle; #broken = false;
      constructor(family, source, descriptors = {}) {
        const d = { family: String(family) };
        for (const k in defaults) d[k] = descriptors?.[k] === undefined ? defaults[k] : String(descriptors[k]);
        this.#text = d;
        this.#loaded = new Promise((resolve, reject) => (this.#settle = [resolve, reject]));
        this.#loaded.catch(() => {});
        if (family === none) { this.#id = source; Object.assign(d, descriptors); }
        else {
          const bytes = source instanceof ArrayBuffer || ArrayBuffer.isView(source) ? bytesOf(source) : String(source);
          this.#isBytes = typeof bytes !== "string";
          this.#id = host.fontCreate(d.family, d.style, d.weight, d.stretch, d.unicodeRange, d.display, bytes);
          if (this.#id <= 0) { this.#broken = true; this.#settle[1](new DOMException(this.#id ? `Failed to construct 'FontFace': The source provided ('${source}') could not be parsed as a value list.` : "Failed to construct 'FontFace': A descriptor could not be parsed.", "SyntaxError")); return; }
        }
        faces.set(this.#id, this);
        const state = host.fontState(this.#id);
        if (state > 1) this.#finish(state);
      }
      #finish(state) { if (state === 2) this.#settle[0](this); else this.#settle[1](this.#isBytes ? new DOMException("Invalid font data in ArrayBuffer.", "SyntaxError") : new DOMException("A network error occurred.", "NetworkError")); }
      get family() { return this.#text.family; }
      get style() { return this.#text.style; }
      get weight() { return this.#text.weight; }
      get stretch() { return this.#text.stretch; }
      get unicodeRange() { return this.#text.unicodeRange; }
      get display() { return this.#text.display; }
      get variant() { return "normal"; }
      get featureSettings() { return "normal"; }
      get variationSettings() { return "normal"; }
      get ascentOverride() { return "normal"; }
      get descentOverride() { return "normal"; }
      get lineGapOverride() { return "normal"; }
      get sizeAdjust() { return "100%"; }
      get status() { return this.#broken ? "error" : statuses[host.fontState(this.#id)]; }
      get loaded() { return this.#loaded; }
      load() { if (!this.#broken) host.fontLoad(this.#id); return this.#loaded; }
      static { settled = (f) => f.#finish(host.fontState(f.#id)); idOf = (f) => (f.#broken ? 0 : f.#id); }
    }
    tag(FontFace);
    const faceAt = ([id, , family, style, weight, stretch, unicodeRange, display]) => faces.get(id) ?? new FontFace(none, id, { family, style, weight, stretch, unicodeRange, display });
    const broken = new Set();
    const current = () => [...host.fontList().map(faceAt), ...broken];
    class FontFaceSetLoadEvent extends Event { constructor(type, init) { super(type, init); Object.defineProperty(this, "fontfaces", { value: Object.freeze([...(init?.fontfaces ?? [])]), enumerable: true }); } }
    tag(FontFaceSetLoadEvent);
    let done = [], failed = [], active = 0;
    class FontFaceSet extends EventTarget {
      #ready = null; #resolve = null;
      constructor(key) { if (key !== none) throw new TypeError("Illegal constructor"); super(); }
      get size() { return current().length; }
      has(f) { return current().includes(f); }
      add(f) {
        if (!(f instanceof FontFace)) throw new TypeError("Failed to execute 'add' on 'FontFaceSet': parameter 1 is not of type 'FontFace'.");
        const id = idOf(f);
        if (!id) broken.add(f);
        else if (this.has(f)) return this;
        else if (host.fontList().some((x) => x[0] === id && x[1])) throw new DOMException("Failed to execute 'add' on 'FontFaceSet': Cannot add a CSS-connected FontFace.", "InvalidModificationError");
        else host.fontInclude(id, true);
        return this;
      }
      delete(f) { return broken.delete(f) || host.fontInclude(idOf(f), false); }
      clear() { broken.clear(); for (const f of current()) this.delete(f); }
      forEach(f, self) { for (const x of current()) f.call(self, x, x, this); }
      values() { return current().values(); }
      keys() { return current().values(); }
      entries() { return current().map((f) => [f, f]).values(); }
      [Symbol.iterator]() { return this.values(); }
      get status() { return active || host.fontList().some((x) => host.fontState(x[0]) === 1) ? "loading" : "loaded"; }
      get ready() { this.#ready ??= new Promise((resolve) => (this.#resolve = resolve)); this.#check(); return this.#ready; }
      #check() { if (this.#resolve && !host.fontsBusy()) { const f = this.#resolve; this.#resolve = null; f(this); } }
      check(font, text = " ") { const ids = host.fontMatch(String(font), String(text)); if (!ids) throw new DOMException(`Failed to execute 'check' on 'FontFaceSet': Could not resolve '${font}' as a font.`, "SyntaxError"); return ids.every((id) => host.fontState(id) === 2); }
      async load(font, text = " ") {
        const ids = host.fontMatch(String(font), String(text));
        if (!ids) throw new DOMException(`Failed to execute 'load' on 'FontFaceSet': Could not resolve '${font}' as a font.`, "SyntaxError");
        const all = new Map(host.fontList().map((x) => [x[0], x]));
        return Promise.all(ids.map((id) => faceAt(all.get(id)).load()));
      }
      static { recheck = (s) => s.#check(); restart = (s) => { if (s.#ready && !s.#resolve) s.#ready = null; }; }
    }
    handler(FontFaceSet, "loading", "loadingdone", "loadingerror");
    tag(FontFaceSet);
    const fonts = new FontFaceSet(none);
    Object.defineProperty(Document.prototype, "fonts", { configurable: true, enumerable: true, get: () => fonts });
    window.addEventListener("DOMContentLoaded", () => host.task(() => recheck(fonts)));
    window.addEventListener("load", () => host.task(() => recheck(fonts)));
    fontHooks = {
      fontLoading() { if (active++ === 0) { restart(fonts); fonts.dispatchEvent(new FontFaceSetLoadEvent("loading")); } },
      fontSettled(id) {
        const f = faces.get(id), entry = host.fontList().find((x) => x[0] === id);
        if (f) settled(f);
        if (!active) return;
        const known = f ?? (entry && faceAt(entry));
        if (known) (host.fontState(id) === 2 ? done : failed).push(known);
        if (--active) return;
        const a = done, b = failed;
        done = []; failed = [];
        host.task(() => {
          fonts.dispatchEvent(new FontFaceSetLoadEvent("loadingdone", { fontfaces: a }));
          if (b.length) fonts.dispatchEvent(new FontFaceSetLoadEvent("loadingerror", { fontfaces: b }));
          recheck(fonts);
        });
      },
    };
  }

  return {
    ...fontHooks,
    ...workerHooks,
    ...databaseHooks,
    formEntries,
    transfers: (options) => [buffersOf(options), portsOf(options)],
    pack, unpack, createWebgl, flushGl, clone, history, loadMedia, updateMedia, controlMedia,
    receive([data, origin, source, ports]) { window.dispatchEvent(new MessageEvent("message", { data, origin, source, ports: portsOf(ports).map(adopt) })); },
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
