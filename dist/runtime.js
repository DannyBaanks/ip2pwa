// PWA host for a translated ip2pwa module.
//
// This file does not implement any application behaviour. It only loads
// program.wasm and calls its exported `run`. If the wasm is missing or the
// signature does not match, it says so instead of substituting a JS answer.
const statusEl = document.getElementById("status");
const shaEl = document.getElementById("sha");
const outEl = document.getElementById("out");
const provEl = document.getElementById("prov");
const goEl = document.getElementById("go");

let runFn = null;

function setStatus(text, cls) {
  statusEl.textContent = text;
  statusEl.className = "v " + (cls || "");
}

async function sha256Hex(buf) {
  const digest = await crypto.subtle.digest("SHA-256", buf);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function boot() {
  try {
    const res = await fetch("./program.wasm", { cache: "no-cache" });
    if (!res.ok) throw new Error(`program.wasm ${res.status}`);
    const bytes = await res.arrayBuffer();
    shaEl.textContent = (await sha256Hex(bytes)).slice(0, 32) + "…";

    const { instance } = await WebAssembly.instantiate(bytes, {});
    if (typeof instance.exports.run !== "function") {
      throw new Error("module exports no run()");
    }
    runFn = instance.exports.run;
    goEl.disabled = false;
    setStatus("module loaded", "ok");
  } catch (e) {
    setStatus("failed: " + e.message, "bad");
    outEl.textContent = "—";
  }
}

function runOnce() {
  if (!runFn) return;
  const a = BigInt(document.getElementById("a").value || "0");
  const b = BigInt(document.getElementById("b").value || "0");
  const c = BigInt(document.getElementById("c").value || "0");
  try {
    const r = runFn(a, b, c);
    outEl.textContent = r.toString();
    provEl.textContent = `wasm · run(${a}, ${b}, ${c})`;
  } catch (e) {
    outEl.textContent = "trap";
    provEl.textContent = e.message;
  }
}

goEl.addEventListener("click", runOnce);
boot().then(runOnce);

if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("./sw.js").catch(() => {});
}
