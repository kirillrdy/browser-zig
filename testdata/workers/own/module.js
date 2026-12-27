import { answer } from "../part.mjs"; postMessage("module " + answer + " " + typeof importScripts + " " + new URL(import.meta.url).pathname); onmessage = (e) => postMessage("queued " + e.data);
