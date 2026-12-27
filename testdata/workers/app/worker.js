importScripts("../lib.js");
const seen = [];
addEventListener("install", (e) => { seen.push("install"); e.waitUntil((async () => { const c = await caches.open("v1"); await c.addAll(["index.html", "style.css"]); seen.push("cached"); })()); });
addEventListener("activate", (e) => { seen.push("activate"); e.waitUntil(clients.claim()); });
onfetch = (e) => {
  const { pathname, searchParams } = new URL(e.request.url), name = pathname.split("/").pop(), r = e.request;
  if (name === "made") e.respondWith(new Response("made up", { status: 203, headers: { "x-made": "yes", "content-type": "text/x-made" } }));
  else if (name === "echo") e.respondWith(r.text().then((t) => Response.json({ method: r.method, body: t, header: r.headers.get("x-sent"), mode: r.mode, destination: r.destination, client: !!e.clientId })));
  else if (name === "fails") e.respondWith(Promise.reject(new Error("no")));
  else if (name === "errors") e.respondWith(Response.error());
  else if (name === "prevented") e.preventDefault();
  else if (name === "rewritten") e.respondWith(fetch("../lib.js").then((x) => new Response(x.body, { headers: { "content-type": "text/plain", "x-type": x.type } })));
  else if (name === "moved") e.respondWith(Response.redirect("../lib.js"));
  else if (name === "cached") e.respondWith(caches.match("style.css"));
  else if (name === "script.js") e.respondWith(new Response(`log.push("script ${r.mode} ${r.destination}")`, { headers: { "content-type": "text/javascript" } }));
  else if (name === "sheet.css") e.respondWith(new Response("p { width: 123px }", { headers: { "content-type": "text/css" } }));
  else if (name === "foreign") e.respondWith(fetch(searchParams.get("url"), { mode: "no-cors" }).then(async (x) => { seen.push([x.type, x.status, x.url === "", (await x.clone().text()).length, [...x.headers].length].join(" ")); return x; }));
  else if (name === "go") e.respondWith(fetch(r));
  else if (name === "offline") e.respondWith(caches.match("index.html"));
  else if (name === "page") e.respondWith(new Response(`<title>made</title><script>parent.postMessage("frame ${r.mode} ${r.destination} " + document.title + " " + location.pathname + " " + !!navigator.serviceWorker.controller, "*")</script>`, { headers: { "content-type": "text/html" } }));
  else if (name === "faked") e.respondWith((async () => { const x = new Response("<script>parent.postMessage('faked ' + origin.startsWith('http://127.0.0.1') + location.pathname, '*')</script>", { headers: { "content-type": "text/html" } }); try { Object.defineProperty(x, "url", { value: "https://example.com/" }); } catch {} return x; })());
};
addEventListener("message", (e) => {
  if (e.data === "seen") e.source.postMessage([seen.join(), fromLibrary, typeof window, typeof document, typeof localStorage, self instanceof ServiceWorkerGlobalScope, registration.scope.split("/").slice(3).join("/"), serviceWorker.state, location.pathname].join(" "));
  if (e.data === "clients") e.waitUntil(clients.matchAll().then((all) => e.ports[0].postMessage(all.map((c) => [c.type, c.frameType, new URL(c.url).pathname].join()).join(";"))));
  if (e.data === "late") setTimeout(() => { try { e.waitUntil(1); } catch (x) { e.source.postMessage(x.name); } }, 20);
});
