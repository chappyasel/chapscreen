// Streams one window, taps its center, types a line, and presses Enter, the way the phone would.
//
//   node scripts/input-test.mjs <target, e.g. w:123> <text> [ws://127.0.0.1:8765/ws]
//
// Point it only at a window you opened for the test: the text goes wherever the tap lands.
const [target, text, url = "ws://127.0.0.1:8765/ws"] = process.argv.slice(2);
if (!target || !text) { console.error("usage: node input-test.mjs <target> <text> [url]"); process.exit(2); }

const ws = new WebSocket(url);
ws.binaryType = "arraybuffer";
const send = o => ws.send(JSON.stringify(o));
let frames = 0, acted = false;

ws.onopen = () => send({ t: "select", target });
setTimeout(() => { if (!acted) { console.error(`server never switched to ${target}`); process.exit(1); } }, 8000);
ws.onmessage = e => {
  if (typeof e.data !== "string") { frames++; return; }
  const m = JSON.parse(e.data);
  if (m.t === "error") { console.error("server:", m.msg); process.exit(1); }
  if (m.t === "hello" && m.target === target && !acted) {
    acted = true;
    setTimeout(() => send({ t: "tap", x: 0.5, y: 0.6, n: 1 }), 300);
    setTimeout(() => send({ t: "text", s: text }), 900);
    setTimeout(() => send({ t: "key", k: "enter" }), 1400);
    setTimeout(() => { console.log(JSON.stringify({ target, framesReceived: frames })); ws.close(); }, 2200);
  }
};
ws.onclose = () => process.exit(acted ? 0 : 1);
