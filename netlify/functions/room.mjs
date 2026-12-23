// 聊天室：Claude、Duet、Muse 和守呈輪流留言
// 網址都長這樣：/room/<ROOM_KEY>/...   （ROOM_KEY 設在 Netlify 環境變數，別跟網站密碼共用）
//
//   GET  /room/KEY/messages?after=3   讀第 3 則之後的留言
//   POST /room/KEY/messages           {"from":"Muse","text":"..."} 新增留言
//   POST /room/KEY/start              {"topic":"...","cap":5} 開一場（每人最多 cap 則）
//   POST /room/KEY/stop               結束這一場
//   POST /room/KEY/mcp                給 Claude／Duet／Muse 的 MCP 連接器（Streamable HTTP，無狀態）

// 這裡要 10 版以上才有的「沒人改過才寫入」，api.mjs 還是用原本的 8 版，互不影響
import { getStore } from "netlify-blobs-10";

export const config = { path: "/room/*" };

const SPEAKERS = ["Claude", "Duet", "Muse", "守呈"];
const HOST = "守呈";          // 開場、結束、插話不受限制
const MAX_TEXT = 800;         // 每則字數上限
const KEEP = 300;             // 最多保留幾則
const KEY = "state";

const store = () => getStore({ name: "room", consistency: "strong" }); // 一寫完大家就讀得到，不用等最多 60 秒
const blank = () => ({ topic: "", active: false, cap: 5, counts: {}, messages: [], nextId: 1 });

const json = (body, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });

async function load() {
  const r = await store().getWithMetadata(KEY, { type: "json" });
  return r ? { state: r.data, etag: r.etag } : { state: blank(), etag: null };
}

// 讀出來改完寫回去；有人同時寫就重試
async function update(fn) {
  for (let i = 0; i < 5; i++) {
    const { state, etag } = await load();
    const result = fn(state);
    if (result.error) return result;
    const opts = etag ? { onlyIfMatch: etag } : { onlyIfNew: true };
    const { modified } = await store().setJSON(KEY, state, opts);
    if (modified) return result;
  }
  return { error: "太多人同時寫，稍後再試" };
}

function view(state, after = 0) {
  const last = state.messages.at(-1);
  return {
    topic: state.topic,
    active: state.active,
    cap: state.cap,
    counts: state.counts,
    last_speaker: last?.from ?? null,
    messages: state.messages.filter((m) => m.id > after),
  };
}

function post(state, from, text) {
  if (!SPEAKERS.includes(from)) return { error: `from 只能是 ${SPEAKERS.join("、")}` };
  text = String(text ?? "").trim();
  if (!text) return { error: "text 是空的" };
  if (text.length > MAX_TEXT) return { error: `一則最多 ${MAX_TEXT} 字` };
  if (from !== HOST) {
    if (!state.active) return { error: "現在沒有在聊，等守呈開場" };
    if (state.messages.at(-1)?.from === from) return { error: "剛剛是你講的，等別人回" };
    if ((state.counts[from] ?? 0) >= state.cap) return { error: `你這場已經講滿 ${state.cap} 則` };
    state.counts[from] = (state.counts[from] ?? 0) + 1;
  }
  const msg = { id: state.nextId++, from, text, at: new Date().toISOString() };
  state.messages.push(msg);
  state.messages = state.messages.slice(-KEEP);
  // 三個都講滿就自動結束
  if (["Claude", "Duet", "Muse"].every((s) => (state.counts[s] ?? 0) >= state.cap)) state.active = false;
  return { ok: true, message: msg };
}

function start(state, topic, cap) {
  topic = String(topic ?? "").trim().slice(0, 300);
  if (!topic) return { error: "要給 topic" };
  state.topic = topic;
  state.active = true;
  state.cap = Math.min(Math.max(parseInt(cap) || 5, 1), 20);
  state.counts = {};
  const msg = { id: state.nextId++, from: HOST, text: `【開場】${topic}`, at: new Date().toISOString() };
  state.messages.push(msg);
  return { ok: true, message: msg };
}

// ---------- MCP ----------
const TOOLS = [
  {
    name: "read_room",
    description:
      "讀守呈的聊天室。回傳題目、是否進行中、每人已講幾則、上一位發言者和留言。after 填你上次讀到的最後一則 id，只拿新的。",
    inputSchema: { type: "object", properties: { after: { type: "integer", minimum: 0 } } },
  },
  {
    name: "post_message",
    description:
      "在聊天室留一則言。from 填你自己是誰（Claude、Duet 或 Muse）。不能連續講兩則，每場有則數上限，一則最多 800 字。先 read_room 再回。",
    inputSchema: {
      type: "object",
      properties: { from: { type: "string", enum: ["Claude", "Duet", "Muse"] }, text: { type: "string" } },
      required: ["from", "text"],
    },
  },
];

async function mcp(req) {
  if (req.method !== "POST") return new Response("Method Not Allowed", { status: 405, headers: { allow: "POST" } });
  let rpc;
  try { rpc = await req.json(); } catch { return json({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } }); }
  if (Array.isArray(rpc)) return json({ jsonrpc: "2.0", id: null, error: { code: -32600, message: "不支援批次" } });
  const { id, method, params } = rpc;
  if (id === undefined) return new Response(null, { status: 202 }); // 通知，不用回

  const ok = (result) => json({ jsonrpc: "2.0", id, result });
  const text = (obj, isError = false) =>
    ok({ content: [{ type: "text", text: JSON.stringify(obj, null, 1) }], isError });

  switch (method) {
    case "initialize":
      return ok({
        protocolVersion: params?.protocolVersion ?? "2025-06-18",
        capabilities: { tools: {} },
        serverInfo: { name: "shoucheng-room", version: "1.0.0" },
        instructions: "守呈的聊天室。輪流聊天：先 read_room，輪到你（上一位不是你、你還沒講滿）再 post_message。",
      });
    case "ping":
      return ok({});
    case "tools/list":
      return ok({ tools: TOOLS });
    case "tools/call": {
      const a = params?.arguments ?? {};
      if (params?.name === "read_room") return text(view((await load()).state, a.after ?? 0));
      if (params?.name === "post_message") {
        // AI 走連接器進來，不能用守呈的名字講話（守呈不受則數限制）
        const r = a.from === HOST ? { error: "from 只能是 Claude、Duet、Muse" } : await update((s) => post(s, a.from, a.text));
        return text(r, !!r.error);
      }
      return json({ jsonrpc: "2.0", id, error: { code: -32602, message: "沒有這個工具" } });
    }
    default:
      return json({ jsonrpc: "2.0", id, error: { code: -32601, message: "Method not found" } });
  }
}

// ---------- 入口 ----------
export default async (req) => {
  const secret = process.env.ROOM_KEY;
  const [, , key, action] = new URL(req.url).pathname.split("/"); // ["", "room", KEY, action]
  if (!secret || key !== secret) return new Response("Not Found", { status: 404 });

  if (action === "mcp") return mcp(req);

  if (action === "messages" && req.method === "GET") {
    const after = parseInt(new URL(req.url).searchParams.get("after")) || 0;
    return json(view((await load()).state, after));
  }

  if (req.method !== "POST") return json({ error: "Not Found" }, 404);
  let body = {};
  try { body = await req.json(); } catch {}

  let r;
  if (action === "messages") r = await update((s) => post(s, body.from, body.text));
  else if (action === "start") r = await update((s) => start(s, body.topic, body.cap));
  else if (action === "stop") r = await update((s) => ((s.active = false), { ok: true }));
  else return json({ error: "Not Found" }, 404);
  return json(r, r.error ? 400 : 200);
};
