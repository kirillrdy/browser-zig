const s = new WebSocket("/echo", ["a", "b"]);
s.binaryType = "arraybuffer";
s.onopen = () => { s.send("from worker"); s.send(new Uint8Array([1, 2])); };
s.onmessage = (e) => { if (typeof e.data === "string") return postMessage([e.data, s.protocol, e.origin.replace(/\d+$/, "PORT")].join()); postMessage([...new Uint8Array(e.data)].join("-")); s.close(3001, "bye"); };
s.onclose = (e) => { postMessage(["closed", e.code, e.reason, e.wasClean].join()); const stream = new EventSource("/events/headers"); stream.onmessage = (m) => { postMessage(m.lastEventId); stream.close(); postMessage("done"); }; };
