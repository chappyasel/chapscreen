// Loads the phone page in headless Chrome at iPhone size, lets it decode for a few seconds,
// then reports what the page shows and saves a screenshot. Runs offscreen: no window, no focus.
//
//   node scripts/browser-test.mjs [http://127.0.0.1:8765/] [out.png] [target]
//
// NATIVE=1 fakes the iOS app's message handler and prints what the page posts to it.
import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const [url = "http://127.0.0.1:8765/", out = "page.png", target] = process.argv.slice(2);
const chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const profile = mkdtempSync(join(tmpdir(), "pd-chrome-"));
const port = 9333;
const proc = spawn(chrome, ["--headless=new", `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
  "--no-first-run", "--no-default-browser-check", "about:blank"], { stdio: "ignore" });
const sleep = ms => new Promise(r => setTimeout(r, ms));

try {
  let pages;
  for (let i = 0; i < 50 && !pages; i++) {
    await sleep(200);
    pages = await fetch(`http://127.0.0.1:${port}/json`).then(r => r.json()).catch(() => null);
  }
  const page = pages.find(p => p.type === "page");
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise(r => (ws.onopen = r));
  let id = 0;
  const pending = new Map();
  ws.onmessage = e => { const m = JSON.parse(e.data); pending.get(m.id)?.(m); pending.delete(m.id); };
  const cdp = (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })); });

  await cdp("Emulation.setDeviceMetricsOverride", { width: 393, height: 852, deviceScaleFactor: 3, mobile: true });
  await cdp("Emulation.setTouchEmulationEnabled", { enabled: true });
  if (process.env.NATIVE) {
    await cdp("Page.enable");
    await cdp("Page.addScriptToEvaluateOnNewDocument", { source: `
      window.posted = [];
      window.webkit = { messageHandlers: { chapscreen: { postMessage: m => posted.push(m) }, haptic: { postMessage() {} } } };` });
  }
  await cdp("Page.navigate", { url });
  await sleep(2500);
  if (target) {
    await cdp("Runtime.evaluate", { expression: `send({ t: "select", target: ${JSON.stringify(target)} })` });
    await sleep(2500);
  }
  await sleep(1500);
  const r = await cdp("Runtime.evaluate", { returnByValue: true, expression: `(() => {
    const c = document.getElementById("screen");
    const px = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
    let lit = 0; for (let i = 0; i < px.length; i += 4 * 97) if (px[i] + px[i+1] + px[i+2] > 30) lit++;
    return { secure: isSecureContext, webcodecs: "VideoDecoder" in window, decoder: decoder && decoder.state,
      canvas: c.width + "x" + c.height, cssSize: c.style.width + " x " + c.style.height,
      litSamples: lit, status: document.getElementById("status").textContent,
      message: document.getElementById("msg").textContent, options: document.getElementById("targets").options.length };
  })()` });
  console.log(JSON.stringify(r.result.result.value));
  if (process.env.NATIVE) {
    await cdp("Runtime.evaluate", { expression: "chapscreen.setInsets(120, 760, 768)" });
    await sleep(300);
    const n = await cdp("Runtime.evaluate", { returnByValue: true, expression: `(() => {
      const kinds = {}; for (const m of posted) kinds[m.t] = (kinds[m.t] || 0) + 1;
      const last = t => posted.filter(m => m.t === t).pop();
      return { kinds, status: last("status")?.text, target: last("target")?.id,
        windows: last("targets")?.windows.length, displays: last("targets")?.displays.length,
        topBarShown: getComputedStyle(document.getElementById("top")).display !== "none",
        canvasTop: document.getElementById("screen").style.top };
    })()` });
    console.log(JSON.stringify(n.result.result.value ?? n.result.exceptionDetails?.exception?.description));
    // Fill the screen, then zoom back out.
    const rect = `(() => { const r = document.getElementById("screen").getBoundingClientRect();
      return { s: +view.s.toFixed(2), left: Math.round(r.left), top: Math.round(r.top), right: Math.round(r.right), bottom: Math.round(r.bottom) }; })()`;
    await cdp("Runtime.evaluate", { expression: "chapscreen.fill()" });
    await sleep(500);
    const f = await cdp("Runtime.evaluate", { returnByValue: true, expression: rect });
    // The key bar rises above a keyboard to y=420: the filled video should refit above it.
    await cdp("Runtime.evaluate", { expression: "chapscreen.setInsets(120, 412, 420)" });
    await sleep(500);
    const k = await cdp("Runtime.evaluate", { returnByValue: true, expression: rect });
    await cdp("Runtime.evaluate", { expression: "chapscreen.setInsets(120, 760, 768)" });
    await cdp("Runtime.evaluate", { expression: "chapscreen.zoomOut()" });
    await sleep(500);
    const o = await cdp("Runtime.evaluate", { returnByValue: true, expression: rect });
    console.log(JSON.stringify({ filled: f.result.result.value, keyboard: k.result.result.value, out: o.result.result.value }));
  }
  const shot = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(out, Buffer.from(shot.result.data, "base64"));

  // Pinch out with two fingers around the middle of the screen, then capture the zoomed view.
  const pts = (spread, id0 = 0) => [{ x: 196 - spread, y: 420, id: id0 }, { x: 196 + spread, y: 420, id: id0 + 1 }];
  await cdp("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: pts(30) });
  for (let s = 40; s <= 150; s += 10) {
    await cdp("Input.dispatchTouchEvent", { type: "touchMove", touchPoints: pts(s) });
    await sleep(16);
  }
  await cdp("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
  await sleep(1200);
  const z = await cdp("Runtime.evaluate", { returnByValue: true, expression: `({ zoom: view.s.toFixed(2), transform: document.getElementById("screen").style.transform })` });
  console.log(JSON.stringify(z.result.result.value));
  const zoomed = await cdp("Page.captureScreenshot", { format: "png" });
  writeFileSync(out.replace(/\.png$/, "-zoomed.png"), Buffer.from(zoomed.result.data, "base64"));
  ws.close();
} finally {
  proc.kill();
  await sleep(300);
  rmSync(profile, { recursive: true, force: true });
}
