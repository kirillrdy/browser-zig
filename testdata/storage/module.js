import { word } from "./part.mjs";
addEventListener("activate", (e) => e.waitUntil(clients.claim()));
addEventListener("fetch", (e) => { if (e.request.url.endsWith("/word")) e.respondWith(new Response(word)); });
