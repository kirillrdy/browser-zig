const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const once = (target, type) => new Promise((r) => target.addEventListener(type, r, { once: true }));
const promised = (r) => new Promise((resolve, reject) => { r.onsuccess = () => resolve(r.result); r.onerror = () => reject(r.error); });
onmessage = async ({ data: [id, code, args] }) => {
  let ok = true, value;
  try { value = await (0, eval)(code)(...args); } catch (e) { ok = false; value = String(e); }
  postMessage([id, ok, value], value instanceof ArrayBuffer || value instanceof MessagePort ? [value] : []);
};
