var log = [];
var finished = (async () => {
  const sw = navigator.serviceWorker, text = (u, o) => fetch(u, o).then((r) => r.text());
  const next = () => new Promise((r) => sw.addEventListener("message", (e) => r(e.data), { once: true }));
  const attempt = async (f) => { try { const v = await f(); return v === undefined ? "undefined" : v; } catch (e) { return e.name; } };
  const load = (tag, set) => new Promise((r) => { const x = document.createElement(tag); x.onload = () => r(x); x.onerror = () => r(null); set(x); document.body.append(x); });
  const until = async (f) => { while (!(await f())) await new Promise((r) => setTimeout(r, 10)); };
  log.push("start " + sw.controller, "none " + (await attempt(() => sw.getRegistration())));
  for (const [u, o] of [["https://example.com/a.js"], ["missing.js"], ["../bad.js", { scope: "../bad/" }], ["worker.js", { scope: "../" }], ["index.html"], ["../bad.js"]]) log.push("refused " + u + " " + (await attempt(() => sw.register(u, o))));
  const changes = [];
  sw.addEventListener("controllerchange", () => changes.push("controller"));
  const [reg, twin] = await Promise.all([sw.register("worker.js"), sw.register("worker.js")]);
  log.push("same " + (reg === twin), "scope " + new URL(reg.scope).pathname, "installing " + reg.installing?.state);
  reg.installing.addEventListener("statechange", (e) => changes.push(e.target.state));
  const ready = await sw.ready;
  await until(() => changes.includes("activated") && sw.controller);
  log.push("ready " + (ready === reg), "changes " + changes.join(), "controller " + (sw.controller === reg.active) + " " + new URL(sw.controller.scriptURL).pathname);
  let answer = next(); sw.controller.postMessage("seen"); log.push("seen " + (await answer));
  const made = await fetch("made"); log.push(["made", made.status, made.ok, made.headers.get("x-made"), made.type, await made.text()].join(" "));
  log.push("echo " + (await text("echo", { method: "POST", body: "sent", headers: { "x-sent": "1" } })));
  for (const u of ["fails", "errors", "prevented"]) log.push(u + " " + (await attempt(() => fetch(u))));
  log.push("rewritten " + (await text("rewritten")).trim(), "cached " + (await text("cached")).trim(), "network " + (await text("style.css")).trim(), "outside " + (await fetch("../lib.js")).status);
  const x = new XMLHttpRequest(); x.open("GET", "made"); await new Promise((r) => { x.onload = r; x.send(); }); log.push("xhr " + x.status + " " + x.responseText);
  await load("script", (e) => (e.src = "script.js"));
  await load("link", (e) => { e.rel = "stylesheet"; e.href = "sheet.css"; }); log.push("width " + getComputedStyle(p).width + " " + getComputedStyle(p).color);
  const told = () => new Promise((r) => addEventListener("message", (e) => r(e.data), { once: true }));
  answer = told(); const frame = await load("iframe", (e) => (e.src = "page")); log.push(await answer);
  const channel = new MessageChannel(); const reply = new Promise((r) => (channel.port1.onmessage = (e) => r(e.data))); sw.controller.postMessage("clients", [channel.port2]); log.push("clients " + (await reply).split(";").sort().join(";")); frame.remove();
  answer = told(); (await load("iframe", (e) => (e.src = "faked"))).remove(); log.push(await answer);
  answer = next(); sw.controller.postMessage("late"); log.push("late " + (await answer));

  const other = "http://localhost:" + location.port, foreign = "foreign?url=" + encodeURIComponent(other + "/foreign.js");
  const direct = await fetch(other + "/foreign.js", { mode: "no-cors" }); log.push("opaque " + [direct.type, direct.status, direct.ok, direct.body, (await direct.text()).length].join(" "));
  log.push("foreign cors " + (await attempt(() => text(foreign))) + " no-cors " + (await fetch(foreign, { mode: "no-cors" })).type);
  await load("script", (e) => (e.src = foreign));
  answer = told(); (await load("iframe", (e) => (e.src = "go"))).remove(); log.push(await answer);
  answer = next(); sw.controller.postMessage("seen"); log.push("seen " + (await answer).split(" ").slice(0, 6).join(" "));

  const c = await caches.open("mine"); await c.put("a?x=1", new Response("one", { headers: { "x-a": "b" } })); await c.put("b", new Response("two", { headers: { vary: "x-kind" } })); await c.put("a?x=1", new Response("again"));
  log.push("cache " + [await (await c.match("a?x=1")).text(), await c.match("a"), await (await c.match("a", { ignoreSearch: true })).text(), await c.match(new Request("b", { headers: { "x-kind": "z" } })), (await c.keys()).map((r) => r.url.split("/").pop()).join(), await c.delete("b"), await c.delete("b"), (await caches.keys()).join(), await caches.has("v1")].join(" "));
  for (const f of [() => c.put("a", new Response("", { status: 206 })), () => c.put(new Request("a", { method: "POST" }), new Response("")), () => c.addAll(["missing"]), () => c.put("a", new Response("", { headers: { vary: "*" } })), () => new Response("", { status: 204 }), () => new Response("", { status: 99 })]) log.push("cache refuses " + (await attempt(f)));
  await caches.delete("mine");
  const body = new Response("streamed"), reader = body.body.getReader(), part = await reader.read(); log.push("stream " + new TextDecoder().decode(part.value) + " " + (await reader.read()).done + " " + (await attempt(() => body.text())));

  const refusing = await sw.register("../refuses.js", { scope: "../refuses/" }), w = refusing.installing; await until(() => w.state === "redundant"); log.push("refusing " + w.state + " " + (await sw.getRegistration("../refuses/")));
  const mod = await sw.register("../module.js", { scope: "../module/", type: "module" }); await until(() => mod.active?.state === "activated");
  const inner = await load("iframe", (e) => (e.src = "../module/")); log.push("module " + (await inner.contentWindow.fetch("answer").then((r) => r.text())) + " " + (await inner.contentWindow.navigator.serviceWorker.getRegistration()).scope.split("/").slice(3).join("/")); inner.remove(); await mod.unregister();

  const live = await sw.register("../changing.js", { scope: "../live/" }); await until(() => live.active?.state === "activated");
  const user = await load("iframe", (e) => (e.src = "../live/")), theirs = user.contentWindow.navigator.serviceWorker, says = () => new Promise((r) => { theirs.addEventListener("message", (e) => r(e.data), { once: true }); });
  answer = says(); theirs.controller.postMessage("?"); const before = await answer; let found = 0; live.onupdatefound = () => found++;
  await live.update(); await until(() => live.waiting); log.push("waiting " + live.waiting.state + " " + live.active.state + " " + found);
  const old = live.active, changed = new Promise((r) => (theirs.oncontrollerchange = r)); live.waiting.postMessage("skip"); await changed; await until(() => live.active.state === "activated");
  answer = says(); theirs.controller.postMessage("?"); log.push("updated " + ((await answer) !== before) + " " + old.state + " " + live.waiting);
  log.push("unregister " + (await live.unregister()) + " " + (await live.unregister()) + " " + !!theirs.controller + " " + (await sw.getRegistration("../live/"))); user.remove();
  log.push("left " + (await sw.getRegistrations()).map((r) => new URL(r.scope).pathname).join());
})().catch((e) => log.push("threw " + e.name + ": " + e.message + " " + e.stack)).then(() => log.push("done"));
