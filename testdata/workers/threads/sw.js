onfetch = (e) => {
  const name = new URL(e.request.url).pathname.split("/").pop();
  if (name === "made") e.respondWith((async () => new Response(`made for ${e.request.method} ${await e.request.text()}`, { headers: { "x-kind": "own" } }))());
  if (name === "broken") e.respondWith(Promise.reject(new Error("no")));
};
