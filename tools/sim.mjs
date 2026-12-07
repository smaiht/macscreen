// Simulated phone on a slow/far link: frames "arrive" after queueing on a link of BW kbit/s plus RTT,
// the ack goes back then. Reports fps, frame latency (send→arrival, includes queueing) and bitrate.
// Sends no input. Takes over as the viewer (the phone, if connected, gets "replaced").
// usage: node tools/sim.mjs PORT|wss://DOMAIN/ws RTT_MS BW_KBIT SECONDS x,y,w,h
// e.g.   node tools/sim.mjs 8788 500 1500 15 430,236,1000,700   (with tools/target.swift anim on screen)
import fs from 'node:fs';
const [port, rttMs, bwKbit, secs, rectS] = process.argv.slice(2);
const RTT = +rttMs, BW = +bwKbit * 1000 / 8 / 1000;   // bytes per ms
const [x, y, w, h] = rectS.split(',').map(Number);
const env = fs.readFileSync(new URL('../.env', import.meta.url), 'utf8');
const key = (env.match(/^\s*PASSWORD\s*=\s*(.*?)\s*$/m)?.[1] ?? '').replace(/^(["'])(.*)\1$/, '$2');
const url = port.startsWith('wss') ? port : `ws://127.0.0.1:${port}/ws`;
const ws = new WebSocket(url); ws.binaryType = 'arraybuffer';
let linkFree = 0, n = 0, bytes = 0, lat = [], t0 = 0, keys = 0;
ws.onopen = () => ws.send(JSON.stringify({ t: 'auth', k: key }));
ws.onmessage = e => {
  const now = performance.now();
  if (typeof e.data === 'string') {
    const m = JSON.parse(e.data);
    if (m.t === 'hello') { ws.send(JSON.stringify({ t: 'rect', x, y, w, h })); t0 = now; }
    return;
  }
  const dv = new DataView(e.data), seq = dv.getUint32(10, true), size = e.data.byteLength;
  if (dv.getUint8(1) & 1) keys++;
  // one-way: half the RTT plus serialization behind earlier frames
  linkFree = Math.max(linkFree, now) + size / BW;
  const arrive = linkFree + RTT / 2;
  if (now - t0 > 2000) { n++; bytes += size; lat.push(arrive - now); }   // skip the first 2 s (keyframe, ramp-up)
  setTimeout(() => ws.readyState === 1 && ws.send(JSON.stringify({ t: 'ack', s: seq })), arrive + RTT / 2 - now);
};
setTimeout(() => {
  const s = (+secs) - 2; lat.sort((a, b) => a - b);
  const q = p => lat.length ? Math.round(lat[Math.min(lat.length - 1, Math.floor(p * lat.length))]) : 0;
  console.log(`rtt ${RTT} ms, link ${bwKbit} kbit/s: ${(n / s).toFixed(1)} fps, ${(bytes * 8 / s / 1000).toFixed(0)} kbit/s, frame latency p50 ${q(.5)} p90 ${q(.9)} max ${q(1)} ms (one-way incl. queue; base ${RTT / 2}), keyframes ${keys}`);
  process.exit(0);
}, +secs * 1000);
