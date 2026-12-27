var log = [];
const add = (...a) => { log.push(a.join(" ").replaceAll(location.port, "PORT")); if (location.hash) console.log(log.at(-1)); };
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const bytesOf = async (d) => (typeof d === "string" ? (d.length > 600 ? `${d.length} chars` : JSON.stringify(d)) : d instanceof Blob ? `blob ${d.type} ${[...new Uint8Array(await d.arrayBuffer())]}` : `buffer ${[...new Uint8Array(d)]}`);
const attempt = (name, f) => { try { const r = f(); add(name, "ok", r?.url ?? r); return r; } catch (e) { add(name, e.name, e instanceof DOMException ? e.code : "", e.message); } };
const run = (path, act = {}, protocols) => new Promise((done) => {
  add("--", path);
  const s = new WebSocket(path, protocols ?? []);
  if (act.type) s.binaryType = act.type;
  let turn = Promise.resolve();
  s.addEventListener("open", (e) => { add("open", s.readyState, s.protocol, s.extensions, e instanceof MessageEvent, e.isTrusted, e.bubbles); act.open?.(s); });
  s.onmessage = (e) => { const state = s.readyState; turn = turn.then(async () => { const text = await bytesOf(e.data); add("message", state, text, e.origin, JSON.stringify(e.lastEventId), e.source, e.ports.length, e.isTrusted); act.message?.(s, e, text); }); };
  s.onerror = (e) => add("error", s.readyState, e.constructor.name, e.cancelable);
  s.onclose = (e) => turn.then(() => { add("close", s.readyState, e.code, JSON.stringify(e.reason), e.wasClean, e.constructor.name, s.bufferedAmount); done(s); });
  act.now?.(s);
});
const last = async () => { await wait(30); return (await fetch("/last")).text(); };
const raw = async (hex) => { await run("/raw?" + hex); add("server saw", (await last()).replace(/88:03e[a-f]\w*/, "a complaint")); };
const events = (url, count, options) => new Promise((done) => {
  add("--", url);
  const s = new EventSource(url, options), end = () => { s.close(); add("closed", s.readyState); done(); };
  const show = (e) => { add(e.type, s.readyState, JSON.stringify(e.data), JSON.stringify(e.lastEventId), e.origin, e.isTrusted); if (!--count) end(); };
  s.onopen = () => add("open", s.readyState);
  s.onmessage = show; s.addEventListener("named", show); s.addEventListener("lost", show);
  s.onerror = (e) => { add("error", s.readyState, e.constructor.name); if (s.readyState === 2) done(); };
});

(async () => {
  const W = (...a) => new WebSocket(...a), base = "ws://" + location.host;
  for (const u of ["ftp://x/", "http://[", "ws://x/#a", "ws://x/#", "ws://127.0.0.1:25/", "ws://127.0.0.1:6000/", "mailto:x"]) attempt("url " + u, () => W(u));
  for (const p of [["a", "a"], ["a", "A", "a"], [""], "", "a b", "a,b", "(", {}, null]) attempt("protocols " + JSON.stringify(p), () => W("ws://x/", p));
  attempt("none", () => W());
  try { WebSocket("ws://x/"); } catch (e) { add("call", e.name); }
  for (const u of ["/a?b", "ws:/x.test/y", "HTTPS://X.test", "http://x.test:80/", "wss://u:p@x.test:443/%20 é"]) { const s = attempt("url " + u, () => W(u)); s?.close(); add(s?.readyState); }
  add([WebSocket.CONNECTING, WebSocket.OPEN, WebSocket.CLOSING, WebSocket.CLOSED, WebSocket.prototype.CLOSED, WebSocket.length, WebSocket.name, String(new WebSocket("/echo")), EventSource.CONNECTING, EventSource.OPEN, EventSource.CLOSED, EventSource.length].join());

  await run("/echo", {
    now(s) { add("start", s.readyState, s.binaryType, s.bufferedAmount, JSON.stringify(s.protocol), JSON.stringify(s.extensions), s.url); s.binaryType = "wrong"; add(s.binaryType); attempt("early", () => s.send("x")); },
    open(s) {
      s.send("héllo \u{1f600}"); add(s.bufferedAmount); s.send(""); s.send("\ud800x"); s.send(new Uint8Array([1, 2, 3]).subarray(1)); s.send(new Uint8Array([4, 5]).buffer); s.send(new DataView(new ArrayBuffer(3), 1)); s.send(new Blob(["blob"])); s.send(12); s.send({}); s.send(null); s.send("y".repeat(70000)); s.send("end"); add(s.bufferedAmount);
      attempt("no data", () => s.send());
      for (const a of [[1001], [999], [2999], [5000], [NaN], ["x"], [1000, "é".repeat(62)], [70000]]) attempt("close " + a[0], () => s.close(...a));
    },
    message(s, e, text) { if (text !== '"end"') return; s.close(3000.5, "é".repeat(61)); add("closing", s.readyState); s.send("lost"); add(s.bufferedAmount); s.close(1000); },
  });
  await run("/echo", { type: "arraybuffer", open(s) { s.send(new Uint8Array([1, 2, 3])); s.send(new ArrayBuffer(0)); }, message(s, e) { if (!e.data.byteLength) s.close(); } });
  await run("/echo", { now(s) { s.close(); add(s.readyState); s.close(4000, "x"); } });
  await run("/echo", { open(s) { s.send("close 0fa1c3a9"); } });
  add("server saw", await last());
  await run("/raw", { open(s) { s.send("ab"); s.close(); } });
  add("server saw", await last());
  await run("/raw", { open(s) { s.close(1000, "both"); } });
  add("server saw", await last());
  for (const [p, path] of [[["a", "b"], "/echo"], ["one", "/echo"], ["a", "/bad/ignored"], [[], "/bad/protocol"], ["a", "/bad/protocol"]]) await run(path, { open: (s) => s.close() }, p);
  for (const x of ["status", "version", "upgrade", "connection", "accept", "twice", "extension", "parameter"]) await run("/bad/" + x, { open: (s) => s.close() });
  for (const x of ["/redirect", "/refuse", "/hangup"]) await run(x);
  await run("ws://127.0.0.1:1/".replace(":1/", ":9/x").replace(":9/x", ":3/"));
  await run("/headers", { message: (s) => s.close() });
  await run("ws://localhost:" + location.port + "/headers", { message: (s) => s.close() });
  add(document.cookie);

  const frames = {
    "ping and pong": "8902414289008a0178" + "8800", "fragments": "010161" + "890170" + "0000" + "800162" + "8803" + "03e878", "binary fragments": "020101" + "800102" + "8800",
    "split character": "0101c3" + "8001a9" + "8800", "bad text": "8101ff" + "8800", "surrogate": "8103eda080", "overlong": "8102c080", "cut off": "8101c3",
    "masked": "818100000000" + "61", "rsv1": "c10161", "rsv2": "a10161", "rsv3": "910161", "opcode 3": "830161", "opcode 11": "8b00", "continuation first": "800161", "text in text": "010161010162", "fragmented ping": "090161", "long ping": "897e0080" + "00".repeat(128),
    "close 1 byte": "880103", "close 999": "880203e7", "close 1004": "880203ec", "close 1005": "880203ed", "close 1006": "880203ee", "close 1012": "880203f4", "close 1014": "880203f6", "close 1015": "880203f7", "close 1016": "880203f8", "close 2000": "880207d0", "close 2999": "88020bb7", "close 3000": "88020bb8", "close 5000": "88021388", "close 65535": "8802ffff",
    "close reason not utf-8": "880303e8ff", "close with text after": "880203e8810161", "length not minimal": "817e000161", "length 64 not minimal": "817f000000000000000161", "length high bit": "817f8000000000000001", "ping length 126": "897e007e" + "00".repeat(126),
  };
  for (const name in frames) { add("#", name); await raw(frames[name]); }
  await run("/drop");
  {
    add("-- /many");
    const s = new WebSocket("/many"), got = [];
    await new Promise((r) => { s.onmessage = (e) => { got.push(e.data); if (got.length === 3000) r(); }; });
    add(got.length, got.every((x, i) => x === String(i)));
    s.close(); await new Promise((r) => (s.onclose = r)); add(s.readyState);
  }
  await run("/big", { message: (s) => s.close() });
  {
    const order = [];
    const s = new WebSocket("/echo");
    s.onmessage = () => { order.push("message"); Promise.resolve().then(() => order.push("microtask")); setTimeout(() => order.push("timeout")); };
    s.addEventListener("message", () => order.push("second"));
    s.onopen = () => { order.push("open"); s.send("1"); s.close(); };
    s.onmessage = null; s.onmessage = () => order.push("late");
    await new Promise((r) => (s.onclose = r)); add(order.join());
  }

  for (const params of ["", "; client_no_context_takeover", "; server_no_context_takeover; client_max_window_bits=9", "; server_max_window_bits=10", "; client_max_window_bits=%228%22"]) {
    const text = JSON.stringify([...Array(400)].map((_, i) => ({ id: i, x: i * 7 % 97, name: "élément " + (i % 13) })));
    let n = 0;
    await run("/packed?" + params.replaceAll(" ", "%20"), {
      open(s) { s.send("hello hello hello hello hello hello"); s.send(text); s.send(text); s.send("é"); s.send(new Uint8Array(3)); },
      message(s, e) { if (typeof e.data === "string" && e.data.length > 100) add(e.data === text); if (++n === 9 || e.data instanceof Blob) s.close(); },
    });
  }

  {
    add("-- worker");
    const w = new Worker("worker.js");
    await new Promise((r) => { w.onmessage = (e) => { if (e.data === "done") r(); else add(e.data); }; });
    add("-- frame");
    const f = document.createElement("iframe"); f.src = "frame.html"; document.body.append(f);
    await new Promise((r) => { onmessage = (e) => { add(e.data); r(); }; });
    f.remove(); add("server saw", await last());
  }

  await events("/events", 8);
  await events("/events/headers", 2);
  await events("/events/moved", 1);
  const other = "http://localhost:" + location.port;
  await events(other + "/events/shared", 2);
  await events(other + "/events/shared", 1, { withCredentials: true });
  for (const x of ["/events/status", "/events/type", "/events/none", other + "/events/foreign"]) await events(x, 1);
  await events("data:text/event-stream,data: in the URL%0A%0A", 1);
  attempt("stream http://[", () => new EventSource("http://["));
  attempt("stream", () => new EventSource());
  { const s = new EventSource("/events/endless#x", { withCredentials: 1 }); add(s.url, s.withCredentials, s.readyState); s.close(); s.close(); add(s.readyState, String(s)); }
  log.push("done");
})().catch((e) => log.push(e.stack, "done")).then(() => console.log(log.join("\n")));
