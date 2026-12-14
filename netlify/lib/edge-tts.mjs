// Edge「大聲朗讀」的 Aria（不用 Azure 金鑰）。協定參考 rany2/edge-tts（LGPL-3.0 的 Python 套件），
// Sec-MS-GEC v2 權杖演算法照 edge_tts/drm.py 逐行翻成 JS，並用同樣的輸入比對過結果。
// 這是非官方用法，微軟隨時可能改掉；失敗時呼叫端會改用 Azure 或手機內建語音。
import { randomUUID, randomBytes } from "node:crypto";
import WebSocket from "ws";

const TOKEN = "6A5AA1D4EAFF4E9FB37E23D68491D6F4";
const CHROMIUM = "143.0.3650.75";
const MAJOR = CHROMIUM.split(".")[0];
const WSS = "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1";
const WIN_EPOCH = 11644473600;

// ---------- Sec-MS-GEC v2（全部是 mod 2^32 的運算）----------
const u = (x) => x >>> 0;
const mul = (a, b) => Math.imul(a, b) >>> 0;
const rotr = (x, n) => ((x >>> n) | (x << (32 - n))) >>> 0;
const rol16 = (x) => (((x << 16) | (x >>> 16)) >>> 0);
const sigma0 = (v) => u(rotr(v, 7) ^ rotr(v, 18) ^ (v >>> 3));
const sigma1 = (v) => u(rotr(v, 17) ^ rotr(v, 19) ^ (v >>> 10));

const INITIAL = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
const STATE = [0xfd9fbea2, 0x91243ce7, 0xbe499094, 0xcd2e1e0a, 0x6c006f49, 0x04bd35ab, 0xfeb0a7e4, 0x03effbd2];
const SCHEDULE = [0xeb24bf9e, 0x1558691f, 0xa0c09ee2, 0x0cfa32ba, 0xa622ee8c, 0xd1dd9491, 0xc0dd25a0,
  0xf9e70ab6, 0xf0c31573, 0x7058ce4e, 0x7188e606, 0x00e5ab33, 0xd258b060, 0x72766564];
const K = [0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2];
const ADJ = 0xc9dc06a7;
const KB = K.slice(); KB[14] = ADJ;
const SIG0_ADJ = 0x059c0b80, SIG1_ADJ = 0x000b92c0;
const CS64 = [[0xe82e91b1, 0xb32700d0], [0x44de24c6, 0x88dff51d], [0x3beb65bc, 0x29514038], [0xc89c5933, 0xb328cbdf],
  [0x8d1ec211, 0xd405b4d5], [0x314ef5d5, 0x26e55f3c], [0xe92491b1, 0x607801c6], [0xf0a5b9d5, 0x82b2c1fb],
  [0x06064cf3, 0xfa51a3da], [0xda79fa60, 0x207cc464], [0xbed20560, 0x3c3c74f3], [0x89f9c9f8, 0xd2d14b61],
  [0x35fa38c6, 0xbb04a2c1], [0xcb49e3c6, 0xc5626167]];
const CS64_FACTOR = 0x82893933, CS64_ADJ0 = 0xf2f90b1a, CS64_ADJ1 = 0x0b1a0000;

function rounds(state, w, first = 0) {
  const k = first === 14 ? KB : K;
  let [a, b, c, d, e, f, g, h] = state;
  for (let i = first; i < 64; i++) {
    const t1 = u(h + u(rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) + u(g ^ (e & (f ^ g))) + k[i] + w[i]);
    const t2 = u(u(rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) + u((a & b) | (c & (a | b))));
    h = g; g = f; f = e; e = u(d + t1); d = c; c = b; b = a; a = u(t1 + t2);
  }
  return [a, b, c, d, e, f, g, h];
}

function expand(w, from = 16) {
  for (let i = from; i < 64; i++) w.push(u(sigma1(w[i - 2]) + w[i - 7] + sigma0(w[i - 15]) + w[i - 16]));
}

function shaInit(d7) {
  const w = new Array(14).fill(0);
  w.push((d7[0] << 16 | d7[1] << 8 | d7[2]) >>> 0);
  w.push(((d7[3] << 24) | (d7[4] << 16) | (d7[5] << 8) | d7[6]) >>> 0);
  for (let i = 16; i < 30; i++) {
    let v = SCHEDULE[i - 16];
    if (i - 2 >= 14) v += i === 16 ? u(sigma1(w[i - 2]) ^ SIG1_ADJ) : sigma1(w[i - 2]);
    if (i - 7 >= 14) v += w[i - 7];
    if (i - 15 >= 14) v += i === 29 ? u(sigma0(w[i - 15]) ^ SIG0_ADJ) : sigma0(w[i - 15]);
    w.push(u(v));
  }
  w.push(u(sigma1(w[28]) + w[23] + sigma0(w[15]) + w[14] + ADJ - K[14]));
  expand(w, 31);
  const work = rounds(STATE, w, 14);
  return INITIAL.map((x, i) => u(x + work[i]));
}

function shaDigest(data) {
  const length = 57 + data.length;
  const zeros = (((55 - length) % 64) + 64) % 64;
  const rest = data.subarray(7);
  const padded = Buffer.alloc(rest.length + 1 + zeros + 8);
  rest.copy(padded, 0);
  padded[rest.length] = 0x80;
  padded.writeBigUInt64BE(BigInt(length * 8), padded.length - 8);
  let state = shaInit(data.subarray(0, 7));
  for (let off = 0; off < padded.length; off += 64) {
    const w = [];
    for (let j = 0; j < 16; j++) w.push(padded.readUInt32BE(off + j * 4));
    expand(w);
    const work = rounds(state, w);
    state = state.map((x, i) => u(x + work[i]));
  }
  const out = Buffer.alloc(32);
  state.forEach((x, i) => out.writeUInt32BE(x, i * 4));
  return out;
}

function cs64(data, digest) {
  let keyA = u(digest.readUInt32LE(0) | 1), keyB = u(digest.readUInt32LE(4) | 1);
  const factors = [mul(keyA, CS64_FACTOR), mul(keyB, CS64_FACTOR)];
  const terms = CS64.map(([c], i) => mul(c, factors[i % 2]));
  const offsets = CS64.map(([, o]) => o);
  const raw = Buffer.concat([Buffer.from([0]), data]);
  const padded = Buffer.concat([raw, Buffer.alloc((4 - (raw.length % 4)) % 4)]);
  const words = [];
  for (let i = 0; i < padded.length; i += 4) words.push(padded.readUInt32LE(i));
  if (words.length % 2) words.push(0);
  words.forEach((word, i) => {
    let term = mul(word, i % 2 === 0 ? keyA : keyB);
    let off = mul(rol16(word), i % 2 === 0 ? 0xef0569fb : 0xc31713db);
    if (i === 0) { term = u(term + mul(CS64_ADJ0, factors[0])); off = u(off + CS64_ADJ1); }
    terms.push(term); offsets.push(off);
  });
  let swapAcc = 0, swapLast = 0, state = 0, acc = 0;
  for (let i = 0; i < terms.length; i += 2) {
    const x = terms[i], y = terms[i + 1];
    let t = rol16(u(offsets[i] + x));
    let q = mul(t, 0x76f50f34);
    swapAcc = u(swapAcc + u(mul(rol16(q), 0xc3efea97) + q));
    t = rol16(u(offsets[i + 1] + y));
    q = mul(t, 0x1881ce3c);
    swapLast = u(mul(rol16(q), 0x35bd1ec9) + q);
    swapAcc = u(swapAcc + swapLast);
    state = u(mul(state, keyA) + x);
    state = mul(rol16(state), 0xcf98b111);
    state = mul(rol16(state), 0x87085b9f);
    state = mul(rol16(state), 0x12ceb96d);
    state = mul(rol16(state), 0x257e1d83);
    acc = u(acc + state);
    t = u(mul(state, keyB) + y);
    t = mul(rol16(t), 0xa27416f5);
    t = mul(rol16(t), 0xd38396ff);
    state = mul(rol16(mul(rol16(t), 0x7c932b89)), 0xbfa49f69);
    acc = u(acc + state);
  }
  return [u(swapLast ^ state), u(swapAcc ^ acc)];
}

export function secMsGec(unix = Date.now() / 1000) {
  let ticks = Math.floor(unix) + WIN_EPOCH;
  ticks -= ticks % 300;
  const data = Buffer.from(`${BigInt(ticks) * 10000000n}${TOKEN}`, "ascii");
  const digest = shaDigest(data);
  const [c0, c1] = cs64(data, digest);
  const cs = Buffer.alloc(8);
  cs.writeUInt32LE(c0, 0);
  cs.writeUInt32LE(c1, 4);
  return `${cs.toString("hex").toUpperCase()}-${digest.toString("hex").toUpperCase()}`;
}

// ---------- 朗讀 ----------
const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const stamp = () => {
  const d = new Date();
  const D = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][d.getUTCDay()];
  const M = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][d.getUTCMonth()];
  const p = (n) => String(n).padStart(2, "0");
  return `${D} ${M} ${p(d.getUTCDate())} ${d.getUTCFullYear()} ${p(d.getUTCHours())}:${p(d.getUTCMinutes())}:${p(d.getUTCSeconds())} GMT+0000 (Coordinated Universal Time)`;
};
const voiceName = (v) => {
  const m = /^([a-z]{2,3}-[A-Z]{2})-(.+)$/.exec(v);
  return m ? `Microsoft Server Speech Text to Speech Voice (${m[1]}, ${m[2]})` : v;
};

/** 回傳 MP3（24kHz、48kbps）的 Buffer */
export function edgeSpeak(text, { voice = "en-US-AriaNeural", rate = 0, pitch = 0, timeoutMs = 15000 } = {}) {
  const url = `${WSS}?TrustedClientToken=${TOKEN}&ConnectionId=${randomUUID().replace(/-/g, "")}` +
    `&Sec-MS-GEC=${secMsGec()}&Sec-MS-GEC-Version=2-${CHROMIUM}`;
  const headers = {
    "Pragma": "no-cache",
    "Cache-Control": "no-cache",
    "Origin": "chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold",
    "User-Agent": `Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${MAJOR}.0.0.0 Safari/537.36 Edg/${MAJOR}.0.0.0`,
    "Accept-Encoding": "gzip, deflate, br, zstd",
    "Accept-Language": "en-US,en;q=0.9",
    "Cookie": `muid=${randomBytes(16).toString("hex").toUpperCase()};`,
  };
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url, { headers });
    const chunks = [];
    const timer = setTimeout(() => { ws.terminate(); reject(new Error("edge timeout")); }, timeoutMs);
    const fail = (e) => { clearTimeout(timer); try { ws.terminate(); } catch {} reject(e); };
    ws.on("error", fail);
    ws.on("unexpected-response", (_req, res) => fail(new Error(`edge http ${res.statusCode}`)));
    ws.on("open", () => {
      ws.send(`X-Timestamp:${stamp()}\r\nContent-Type:application/json; charset=utf-8\r\nPath:speech.config\r\n\r\n` +
        `{"context":{"synthesis":{"audio":{"metadataoptions":{"sentenceBoundaryEnabled":"false","wordBoundaryEnabled":"false"},` +
        `"outputFormat":"audio-24khz-48kbitrate-mono-mp3"}}}}\r\n`);
      const r = `${rate >= 0 ? "+" : ""}${Math.round(rate)}%`;
      const p = `${pitch >= 0 ? "+" : ""}${Math.round(pitch)}Hz`;
      const ssml = `<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='en-US'>` +
        `<voice name='${voiceName(voice)}'><prosody pitch='${p}' rate='${r}' volume='+0%'>${esc(text)}</prosody></voice></speak>`;
      ws.send(`X-RequestId:${randomUUID().replace(/-/g, "")}\r\nContent-Type:application/ssml+xml\r\n` +
        `X-Timestamp:${stamp()}Z\r\nPath:ssml\r\n\r\n${ssml}`);
    });
    ws.on("message", (data, isBinary) => {
      if (isBinary) {
        const buf = Buffer.from(data);
        const hlen = buf.readUInt16BE(0);
        const head = buf.subarray(2, 2 + hlen).toString();
        if (head.includes("Path:audio")) chunks.push(buf.subarray(2 + hlen));
      } else if (data.toString().includes("Path:turn.end")) {
        clearTimeout(timer);
        ws.close();
        const mp3 = Buffer.concat(chunks);
        mp3.length ? resolve(mp3) : reject(new Error("edge: no audio"));
      }
    });
  });
}
