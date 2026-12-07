// Sends raw protocol messages to a local macscreen (coordinates in macscreen px = points × 2).
// usage: node tools/send.mjs PORT '[["down",x,y,[mods]],["wait",ms],["move",x,y],["up",x,y],["click",x,y,b,n,[mods]],["key",k,[mods]],["scroll",x,y,dx,dy],["text",s,enter]]'
// Aim only at the test window from tools/target.swift: these are real clicks and keys.
import fs from 'node:fs';
const port = process.argv[2];
const steps = JSON.parse(process.argv[3]);
const env = fs.readFileSync(new URL('../.env', import.meta.url), 'utf8');
const key = (env.match(/^\s*PASSWORD\s*=\s*(.*?)\s*$/m)?.[1] ?? '').replace(/^(["'])(.*)\1$/, '$2');
const ws = new WebSocket(`ws://127.0.0.1:${port}/ws`);
const sleep = ms => new Promise(r => setTimeout(r, ms));
ws.onmessage = async e => {
  if (typeof e.data !== 'string') return;
  const m = JSON.parse(e.data);
  if (m.t !== 'hello') { console.log('msg', m); return; }
  console.log('hello', m);
  for (const s of steps) {
    const [t, ...a] = s;
    if (t === 'wait') { await sleep(a[0]); continue; }
    let o;
    if (t === "down" || t === "up" || t === "move") o = { t, x: a[0], y: a[1], m: a[2] ?? [] };
    else if (t === 'click') o = { t, x: a[0], y: a[1], b: a[2] ?? 0, n: a[3] ?? 1, m: a[4] ?? [] };
    else if (t === 'key') o = { t, k: a[0], m: a[1] ?? [] };
    else if (t === 'scroll') o = { t, x: a[0], y: a[1], dx: a[2], dy: a[3] };
    else if (t === 'text') o = { t, s: a[0], enter: !!a[1] };
    else o = { t, ...a[0] };
    ws.send(JSON.stringify(o));
  }
  await sleep(400);
  ws.close(); process.exit(0);
};
ws.onopen = () => ws.send(JSON.stringify({ t: 'auth', k: key }));
ws.onerror = e => { console.log('ws error', e.message); process.exit(1); };
setTimeout(() => { console.log('timeout'); process.exit(2); }, 20000);
