importScripts("lib.js");
let runs = 0;
addEventListener("install", (e) => e.waitUntil(caches.open("app").then((c) => c.put("saved.txt", new Response("from the cache", { headers: { "content-type": "text/plain" } })))));
addEventListener("activate", (e) => e.waitUntil(clients.claim()));
addEventListener("fetch", (e) => {
  const name = new URL(e.request.url).pathname.split("/").pop();
  if (name === "answer") e.respondWith(new Response(lib + " " + ++runs));
  if (name === "saved.txt") e.respondWith(caches.match(e.request));
  if (name === "gone.html") e.respondWith(new Response("<title>offline</title>made by the worker", { headers: { "content-type": "text/html" } }));
});
