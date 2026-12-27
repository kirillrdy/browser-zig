import { answer } from "./part.mjs";
addEventListener("fetch", (e) => { if (e.request.url.endsWith("/module/answer")) e.respondWith(new Response(answer)); });
