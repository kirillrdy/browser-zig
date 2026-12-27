var log = [];
(async () => {
  const wait = (r) => new Promise((y, n) => { r.onsuccess = () => y(r.result); r.onerror = () => n(r.error); });
  const ended = (t) => new Promise((y, n) => { t.oncomplete = y; t.onabort = () => n(t.error); });
  localStorage.setItem("plain", "value"); localStorage.setItem("caf\u00e9 \u{1f600}", "\ud800 lone"); localStorage.setItem("gone", "x"); localStorage.removeItem("gone");
  sessionStorage.setItem("session", "x");
  const open = indexedDB.open("main", 3);
  open.onupgradeneeded = () => {
    const s = open.result.createObjectStore("things", { keyPath: "id" }); s.createIndex("byTag", "tags", { multiEntry: true });
    open.result.createObjectStore("auto", { autoIncrement: true }); open.result.createObjectStore("keys"); open.result.createObjectStore("dropped");
  };
  const db = await wait(open);
  let t = db.transaction(["things", "auto", "keys"], "readwrite", { durability: "strict" });
  const o = { id: 1, tags: ["a", "b"], date: new Date(1e12), re: /x+/gi, map: new Map([[1, { deep: [1, , 3] }]]), set: new Set(["s"]), big: -(2n ** 70n), bytes: new Uint8Array([1, 2, 3]).subarray(1), nan: NaN, zero: -0, undef: undefined, err: new RangeError("far"), box: Object(5), file: new File(["file text"], "f.txt", { type: "text/plain", lastModified: 5 }), wide: "\u4f60\ud800", key: await crypto.subtle.generateKey({ name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]) };
  o.self = o;
  t.objectStore("things").put(o); t.objectStore("things").put({ id: 2, tags: ["b"] });
  t.objectStore("auto").add("one"); t.objectStore("auto").add("two");
  for (const k of [[1, "x"], "\u{1f600}", "\uffff", "", "a", new Date(5), -Infinity, -1.5, 0, 7, new Uint8Array([255, 0]), [], [[]], "a\0", "a\0b"]) t.objectStore("keys").put(0, k);
  await ended(t);
  t = db.transaction("auto", "readwrite"); t.objectStore("auto").add("undone"); t.abort(); await ended(t).catch(() => {});
  t = db.transaction("auto", "readwrite"); t.objectStore("auto").delete(1); await ended(t);
  const extra = indexedDB.open("removed", 1); (await wait(extra)).close(); await wait(indexedDB.deleteDatabase("removed"));
  const c = await caches.open("pages");
  await c.put("/a", new Response("body a", { status: 201, headers: { "x-own": "1" } })); await c.put("/b", new Response(new Uint8Array(300000).fill(7))); await c.put("/c", new Response("c")); await c.delete("/c");
  await caches.open("doomed"); await caches.delete("doomed");
  const settled = async (scope, url, options) => { const r = await navigator.serviceWorker.register(url, { scope, ...options }); const w = r.installing ?? r.waiting ?? r.active; while (w.state !== "activated") await new Promise((y) => setTimeout(y, 2)); };
  await settled("/storage/", "/storage/worker.js", { updateViaCache: "all" }); await settled("/storage/module/", "/storage/module.js", { type: "module" });
  log.push("done");
})().catch((e) => log.push(e.stack, "done"));
