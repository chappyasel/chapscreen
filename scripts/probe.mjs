// Connects to chapscreen like the phone does, records the stream, and writes it as Annex B H.264.
//
//   node scripts/probe.mjs [ws://127.0.0.1:8765/ws] [seconds=3] [out=probe.h264] [target]
//
// Prints frame counts, bitrate and the ping round trip, so ffprobe/ffmpeg can check the output.
import { writeFileSync } from "node:fs";

const [url = "ws://127.0.0.1:8765/ws", seconds = "3", out = "probe.h264", target] = process.argv.slice(2);
const ws = new WebSocket(url);
ws.binaryType = "arraybuffer";

const chunks = [];
const startCode = Buffer.from([0, 0, 0, 1]);
let paramSets = [], nalLen = 4, configs = 0, frames = 0, keys = 0, bytes = 0, firstFrameMs = null, rtt = null, hello = null, onConsole = null;
const t0 = performance.now();

function parseAvcC(a) {
  nalLen = (a[4] & 3) + 1;
  const sets = [];
  let i = 6;
  for (let n = a[5] & 0x1f; n > 0; n--) { const l = (a[i] << 8) | a[i + 1]; sets.push(a.subarray(i + 2, i + 2 + l)); i += 2 + l; }
  for (let n = a[i++]; n > 0; n--) { const l = (a[i] << 8) | a[i + 1]; sets.push(a.subarray(i + 2, i + 2 + l)); i += 2 + l; }
  return sets;
}

ws.onopen = () => {
  if (target) ws.send(JSON.stringify({ t: "select", target }));
  setTimeout(() => ws.send(JSON.stringify({ t: "ping", c: performance.now() })), 500);
  setTimeout(() => ws.close(), Number(seconds) * 1000);
};
ws.onmessage = e => {
  if (typeof e.data === "string") {
    const m = JSON.parse(e.data);
    if (m.t === "pong") rtt = performance.now() - m.c;
    else if (m.t === "hello") hello = m.target;
    else if (m.t === "console") onConsole = m.on;
    else console.log("message:", e.data);
    return;
  }
  const b = new Uint8Array(e.data);
  bytes += b.length;
  if (b[0] === 1) {
    configs++;
    const w = b[1] | (b[2] << 8), h = b[3] | (b[4] << 8);
    paramSets = parseAvcC(b.subarray(5));
    if (configs === 1) console.log(`config ${w}x${h} codec avc1.${[...b.subarray(6, 9)].map(x => x.toString(16).padStart(2, "0")).join("")}`);
  } else if (b[0] === 2) {
    const key = b[1] === 1;
    if (firstFrameMs == null) firstFrameMs = performance.now() - t0;
    frames++; if (key) keys++;
    if (key) for (const s of paramSets) chunks.push(startCode, Buffer.from(s));
    let i = 10;
    while (i + nalLen <= b.length) {
      let l = 0; for (let k = 0; k < nalLen; k++) l = (l << 8) | b[i + k];
      chunks.push(startCode, Buffer.from(b.subarray(i + nalLen, i + nalLen + l)));
      i += nalLen + l;
    }
  }
};
ws.onclose = () => {
  writeFileSync(out, Buffer.concat(chunks));
  const secs = (performance.now() - t0) / 1000;
  console.log(JSON.stringify({ target: hello, configs, frames, keys, kbps: Math.round(bytes * 8 / 1000 / secs),
    firstFrameMs: firstFrameMs && Math.round(firstFrameMs), rttMs: rtt && Math.round(rtt * 10) / 10, onConsole, out }));
};
ws.onerror = e => console.error("websocket error", e.message ?? "");
