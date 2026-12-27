importScripts("../lib.js");
postMessage(["scope", typeof window, typeof document, typeof importScripts, self instanceof DedicatedWorkerGlobalScope, self instanceof WorkerGlobalScope, name, fromLibrary, location.pathname, typeof localStorage, typeof Worker, typeof caches, typeof XMLHttpRequest, "serviceWorker" in navigator].join(" "));
onmessage = async (e) => {
  const { op, x } = e.data;
  if (op === "types") postMessage([x.list instanceof Array, x.bytes instanceof Uint8Array, x.bytes.join(), x.map instanceof Map, x.map.get("k"), x.date instanceof Date, x.blob instanceof Blob, await x.blob.text(), x.error instanceof Error, x.error.name + x.error.message, x.pixels instanceof ImageData, x.pixels.width, e.data instanceof Object].join(" "));
  if (op === "back") postMessage({ list: [1], bytes: new Uint8Array([7, 8]), error: new RangeError("far"), blob: new Blob(["made there"]), file: new File(["f"], "n.txt") });
  if (op === "take") postMessage(x, [x]), postMessage("left " + x.byteLength);
  if (op === "port") { const p = e.ports[0]; p.onmessage = (m) => p.postMessage("port got " + m.data + " " + (p instanceof MessagePort)); }
  if (op === "inside") x.port.postMessage("inside " + (x.port instanceof MessagePort));
  if (op === "throw") setTimeout(() => { throw new TypeError("thrown there"); });
  if (op === "fetch") postMessage([(await (await fetch("../lib.js")).text()).trim(), (await fetch("nothing").catch(() => 0)).status].join(" "));
  if (op === "nested") { const w = new Worker("nested.js"); w.onmessage = (m) => postMessage("via " + m.data); }
  if (op === "close") { postMessage("closing"); close(); postMessage("after"); setTimeout(() => postMessage("never"), 0); }
  if (op === "timer") { let n = 0; const t = setInterval(() => { if (++n === 3) { clearInterval(t); postMessage("ticked " + n); } }, 1); }
};
