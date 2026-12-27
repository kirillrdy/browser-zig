addEventListener("message", (e) => { if (e.data === "skip") skipWaiting(); else e.source.postMessage("count " + count); });
