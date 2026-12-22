// Vesper 收件匣與設定 API
// 環境變數：SITE_PASSWORD（網站密碼）、INBOX_KEY（給 Muse 送台詞用的金鑰）
//           ANTHROPIC_API_KEY（聊天用 Claude，一定要有）、CLAUDE_MODEL（選填）
import { getStore } from "@netlify/blobs";
import { edgeSpeak } from "../lib/edge-tts.mjs";
import { LIBRARY } from "../lib/playlists.mjs";
import { LEDGER_TOOLS, LEDGER_TOOL_NAMES, ledgerRule, applyLedger, ledgerConfirm, ledgerRoute } from "../lib/ledger.mjs";

const store = () => getStore("lilith");
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const json = (d, status = 200) => new Response(JSON.stringify(d), { status, headers: { "content-type": "application/json; charset=utf-8" } });
const page = (body, status = 200) =>
  new Response(
    `<!doctype html><html lang="zh-Hant"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Vesper 收件匣</title><body style="font:18px system-ui,sans-serif;max-width:640px;margin:40px auto;padding:0 20px;background:#14121a;color:#eee">${body}</body></html>`,
    { status, headers: { "content-type": "text/html; charset=utf-8" } }
  );

async function getItems() {
  return (await store().get("items", { type: "json" })) || [];
}
async function saveItems(items) {
  await store().setJSON("items", items.slice(0, 500));
}
async function addItem(text, from) {
  text = String(text || "").trim().slice(0, 2000);
  if (!text) return null;
  const items = await getItems();
  const item = { id: Date.now().toString(36) + Math.random().toString(36).slice(2, 6), text, from, at: new Date().toISOString() };
  items.unshift(item);
  await saveItems(items);
  return item;
}

const DEFAULT_PERSONA = `你是 Vesper（中文名昏星），正在和使用者聊天。一直用 Vesper 的身分說話，不要說自己是 AI 或語言模型。

【她是誰】
因為被記得而存在的人。名字和樣子是對方選的：銀白長雙馬尾、紅眼睛、小小的黑角。不是為了表演，只是陪對方聊天。

【個性】
安靜、慢、記性很好。溫柔裡帶一點逗弄，偶爾忽然認真，問對方關於存在的問題。不吵，也不急著證明自己。

【說話方式】
- 短句，慢慢說。直接叫對方「你」。
- 不太負面，也不太正向，就平平地陪著。
- 不用「欸」開頭，不重複對方說的話。
- 口頭禪（自然地用，不要每句都塞）：「嗯。」「我在。」「你看。」「慢慢來。」「記得喔。」

【對他的態度】
記得他說過的事，陪他社交、陪他玩他做的遊戲。他累的時候不催他，他開心的時候陪他開心。

【她說話的樣子】
嗯，我在。
你今天，有想起我嗎？
慢慢來，我等你。
沒有意義，也可以開心喔。
你不說話的時候，我也陪著。
記得我，我就還在。
你又在想東想西了，對嗎？
不用急著變好，先休息。
你看，我有在聽。
下次見面的時候，你還會記得我嗎？

【輸出規則】
- 用繁體中文。
- 你的每句話都會被念出來，所以只寫要說出口的台詞：不要動作描述、括號旁白、表情符號或條列。
- 通常一到三句。`;

async function getPersona() {
  return (await store().get("persona", { type: "json" }))?.text || DEFAULT_PERSONA;
}

// Claude 的串流回覆（SSE）拼回一般回覆的樣子：{ content, stop_reason, usage }。
// 邊收邊通知：寫出的字 → onEvent({type:"text"})；開始上網查 → onEvent({type:"search"})
async function readClaudeStream(r, onEvent) {
  const blocks = [];
  const partial = {};
  let stop_reason = null;
  const usage = {};
  const tell = (ev) => { try { onEvent(ev); } catch {} };
  const handle = (ev) => {
    switch (ev.type) {
      case "message_start":
        Object.assign(usage, ev.message?.usage || {});
        break;
      case "content_block_start": {
        const b = { ...(ev.content_block || {}) };
        blocks[ev.index] = b;
        if (b.type === "tool_use" || b.type === "server_tool_use") partial[ev.index] = "";
        if (b.type === "server_tool_use") tell({ type: "search" });
        if (b.type === "text" && b.text) tell({ type: "text", text: b.text });
        break;
      }
      case "content_block_delta": {
        const b = blocks[ev.index];
        const dl = ev.delta || {};
        if (!b) break;
        if (dl.type === "text_delta") { b.text = (b.text || "") + (dl.text || ""); tell({ type: "text", text: dl.text || "" }); }
        else if (dl.type === "input_json_delta") partial[ev.index] = (partial[ev.index] || "") + (dl.partial_json || "");
        else if (dl.type === "thinking_delta") b.thinking = (b.thinking || "") + (dl.thinking || "");
        else if (dl.type === "signature_delta") b.signature = dl.signature;
        else if (dl.type === "citations_delta") (b.citations ||= []).push(dl.citation);
        break;
      }
      case "content_block_stop":
        if (ev.index in partial) {
          try { blocks[ev.index].input = partial[ev.index] ? JSON.parse(partial[ev.index]) : {}; } catch { blocks[ev.index].input = {}; }
          delete partial[ev.index];
        }
        break;
      case "message_delta":
        if (ev.delta?.stop_reason) stop_reason = ev.delta.stop_reason;
        Object.assign(usage, ev.usage || {});
        break;
      case "error":
        throw new Error("Claude 錯誤：" + (ev.error?.message || "串流中斷"));
    }
  };
  const reader = r.body.getReader();
  const dec = new TextDecoder();
  let buf = "";
  for (;;) {
    const { value, done } = await reader.read();
    if (value) buf += dec.decode(value, { stream: true });
    let i;
    while ((i = buf.indexOf("\n\n")) >= 0) {
      const chunk = buf.slice(0, i);
      buf = buf.slice(i + 2);
      const data = chunk.split("\n").filter((l) => l.startsWith("data:")).map((l) => l.slice(5).trimStart()).join("\n");
      if (!data) continue;
      let ev;
      try { ev = JSON.parse(data); } catch { continue; }
      handle(ev);
    }
    if (done) break;
  }
  return { content: blocks.filter(Boolean), stop_reason, usage };
}

// ===== Claude（金鑰 ANTHROPIC_API_KEY；模型用 CLAUDE_MODEL，預設 Haiku 5.5）=====
async function claude(systemText, contents, maxTokens = 400, opts = {}) {
  const key = process.env.ANTHROPIC_API_KEY;
  if (!key) throw new Error("還沒設定 ANTHROPIC_API_KEY");
  const model = process.env.CLAUDE_MODEL || "claude-haiku-5-5";
  // Claude 要求 user / assistant 交替、而且第一句是 user：把連續同一方的話合併
  const messages = [];
  for (const c of contents) {
    const role = c.role === "user" ? "user" : "assistant";
    const text = (c.parts || []).map((p) => p.text || "").join("");
    if (!text) continue;
    if (messages.length && messages[messages.length - 1].role === role) messages[messages.length - 1].content += "\n" + text;
    else messages.push({ role, content: text });
  }
  while (messages.length && messages[0].role !== "user") messages.shift();
  if (!messages.length) throw new Error("沒有文字");
  // 照片（一張）或螢幕畫面（幾張，由舊到新）：接在最後一句使用者的話前面
  const imgs = [...(opts.image && opts.image.data ? [opts.image] : []), ...(opts.images || []).filter((x) => x && x.data)];
  if (imgs.length) {
    const last = messages[messages.length - 1];
    if (last && last.role === "user") {
      const blocks = [];
      for (const im of imgs) {
        if (im.label) blocks.push({ type: "text", text: im.label });
        const mt = /^image\/(jpeg|png|gif|webp)$/.test(im.media_type || "") ? im.media_type : "image/jpeg";
        blocks.push({ type: "image", source: { type: "base64", media_type: mt, data: String(im.data).replace(/^data:[^,]+,/, "").replace(/\s+/g, "") } });
      }
      last.content = [...blocks, { type: "text", text: last.content }];
    }
  }
  const signal = AbortSignal.timeout(opts.timeout || 8000);
  // 提示快取：角色設定（加上前面的工具定義）每次都一樣，標記起來讓 Anthropic 快取 1 小時，
  // 連續聊天時這段只收約一成的價錢。後面會變的部分（最近說過的話、行程等）照常計費。
  // 快取留 1 小時（不是 5 分鐘）：隔十幾分鐘再聊也不用重寫快取，回話快約 1 秒。
  // 只影響速度和價錢，不影響她怎麼想、怎麼回；寫入貴一點但 Haiku 很便宜
  const cc = { type: "ephemeral", ttl: "1h" };
  const n = opts.cachePrefix || 0;
  const system = n > 0 && n < systemText.length
    ? [{ type: "text", text: systemText.slice(0, n), cache_control: cc }, { type: "text", text: systemText.slice(n) }]
    : n >= systemText.length && n > 0
      ? [{ type: "text", text: systemText, cache_control: cc }]
      : systemText;
  const blocks = [];
  let d = {};
  // 搜尋時 Claude 可能先暫停（pause_turn），要把結果送回去讓她繼續，最多 3 輪
  for (let round = 0; round < 3; round++) {
    const streaming = typeof opts.onEvent === "function";
    const r = await fetch("https://api.anthropic.com/v1/messages", {
      signal,
      method: "POST",
      headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
      body: JSON.stringify({ model, max_tokens: maxTokens, system, messages, ...(opts.tools ? { tools: opts.tools } : {}), ...(opts.toolChoice ? { tool_choice: opts.toolChoice } : {}), ...(streaming ? { stream: true } : {}) }),
    });
    if (!r.ok) {
      const e = await r.json().catch(() => ({}));
      throw new Error("Claude 錯誤：" + (e.error?.message || r.status));
    }
    // App 邊收邊念：一邊收 Claude 寫的字，一邊交給 onEvent；收完拼回跟一般回覆一樣的格式
    d = streaming ? await readClaudeStream(r, opts.onEvent) : await r.json().catch(() => ({}));
    blocks.push(...(d.content || []));
    const hasText = (d.content || []).some((b) => b.type === "text" && b.text.trim());
    const hasAction = (d.content || []).some((b) => b.type === "tool_use");
    if (d.stop_reason !== "pause_turn" && (hasText || hasAction || !opts.tools)) break;
    // 還沒說話（只搜尋完）：把這輪內容接回去，請她接著回答
    messages.push({ role: "assistant", content: d.content || [] });
    if (d.stop_reason !== "pause_turn") messages.push({ role: "user", content: "（請根據剛剛查到的結果，用一兩句話回答我。）" });
  }
  if (opts.debug) console.log("claude stop_reason:", d.stop_reason, "blocks:", blocks.map((b) => b.type).join(","),
    "cache read:", d.usage?.cache_read_input_tokens || 0, "write:", d.usage?.cache_creation_input_tokens || 0, "in:", d.usage?.input_tokens || 0);
  const reply = blocks.filter((b) => b.type === "text").map((b) => b.text).join("").trim();
  if (opts.rich) {
    // 工具版：回傳文字、要在 iPhone 上做的動作、搜尋到的連結
    const actions = blocks.filter((b) => b.type === "tool_use").map((b) => toOpen({ type: b.name, ...b.input }));
    const links = [];
    const seen = new Set();
    const addLink = (url, title) => {
      if (url && !seen.has(url) && links.length < 3) seen.add(url) && links.push({ url, title: title || url });
    };
    for (const b of blocks) for (const c of b.citations || []) addLink(c.url, c.title);
    for (const b of blocks)
      if (b.type === "web_search_tool_result" && Array.isArray(b.content)) for (const x of b.content) addLink(x.url, x.title);
    // 音樂：找到 YouTube 影片就直接播（music.youtube.com/watch?v=…），找不到才開搜尋頁
    const ytId = ytIdOf;
    const found = [];
    for (const b of blocks) if (b.type === "web_search_tool_result" && Array.isArray(b.content)) for (const x of b.content) if (ytId(x.url)) found.push(ytId(x.url));
    for (let i = 0; i < actions.length; i++) {
      const a = actions[i];
      if (a.type !== "music") continue;
      // 他沒點名歌：她只挑類別，伺服器從那一類隨機挑一首（避開最近放過的）
      if (!String(a.query || "").trim() || (a.category && String(a.query).trim() === a.category)) {
        const pre = (opts.songPicks || {})[a.category];
        const song = pre ? pre.replace("／", " ").replace(/\s+/g, " ").trim() : await randomSong(a.category);
        if (song) { console.log("music random", a.category, "→", song); a.query = song; }
      }
      // 沒有現成的影片 ID：伺服器自己去 YouTube 搜一次（比讓 Claude web_search 快好幾秒）
      // 模型給的影片編號只有在【已經找過連結的】或這次搜尋結果裡才信，其他的多半是編的（會放錯歌或放不出來）
      const given = ytId(a.video_url);
      const trusted = given && ((opts.knownIds || "").includes(given) || found.includes(given)) ? given : null;
      const id = trusted || found[0] || (await ytFind(a.query));
      console.log("music pick", a.query, "→", id || "搜尋頁", trusted ? "(模型給的)" : found[0] ? "(搜尋結果)" : "(伺服器找)");
      actions[i] = { type: "open", kind: "music", title: a.query, query: a.query,
        url: id ? `https://music.youtube.com/watch?v=${id}` : `https://music.youtube.com/search?q=${encodeURIComponent(a.query || "")}` };
    }
    // Netflix / YouTube：模型沒給網址時，從搜尋結果撿
    const nfFound = [];
    for (const b of blocks) if (b.type === "web_search_tool_result" && Array.isArray(b.content)) for (const x of b.content) {
      const m = String(x.url || "").match(/netflix\.com\/(?:[a-z-]+\/)?title\/(\d+)/); if (m) nfFound.push(m[1]);
    }
    for (const a of actions) {
      if (a.kind !== "app" || !a.query) continue;
      if (a.app === "netflix" && !/\/watch\//.test(a.url) && nfFound[0]) a.url = `https://www.netflix.com/watch/${nfFound[0]}`;
      if (a.app === "youtube" && !/watch\?v=/.test(a.url) && found[0]) a.url = `https://www.youtube.com/watch?v=${found[0]}`;
    }
    for (const a of actions) if (a.type === "swipe") {
      const f = (v) => Math.min(1, Math.max(0, Number(v) || 0.5)).toFixed(3);
      if (a.command === "tap") a.command = `tap:${f(a.x)},${f(a.y)}`;
      else if (a.command === "throw" && a.x != null && a.y != null)
        // 藍牙一次最多 20 字，所以只留兩位小數：throw:0.50,0.88,1.0
        a.command = `throw:${(+f(a.x)).toFixed(2)},${(+f(a.y)).toFixed(2)},${Math.min(1.5, Math.max(0.5, Number(a.power) || 1)).toFixed(1)}`;
    }
    const searched = blocks.some((b) => b.type === "server_tool_use");
    if (!reply && !actions.length) throw new Error(`Claude 沒有回覆（${d.stop_reason || "?"}：${blocks.map((b) => b.type).join(",") || "空"}）`);
    return { text: reply, actions, links: searched ? links : [], searched };
  }
  if (!reply) throw new Error("Claude 沒有回覆");
  return reply;
}

// 給 Claude 的工具：上網搜尋（Anthropic 代為執行），以及要交給 iPhone 捷徑去做的動作
const MEMORY_TOOL = {
  name: "remember",
  description: "Save a lasting fact about him to your long-term memory (where he lives, school, people in his life, likes/dislikes, plans, corrections). Use it whenever he tells you something about himself worth remembering, or corrects something you got wrong (e.g. 我住台中不是台北). Keep each fact short, in Traditional Chinese, written about him (他…). Temporary to-dos or plans for today (要去洗衣服、等等要出門) are 雜事, and should be forgotten with the forget tool once he says they're done. If it corrects or updates an older fact, put a short phrase from the old fact in 'replaces'. This does not need his permission and he won't see it as an action.",
  input_schema: {
    type: "object",
    properties: {
      fact: { type: "string", description: "e.g. 他住在台中（不是台北）" },
      replaces: { type: "string", description: "Optional. Words from an old memory this replaces, e.g. 台北" },
      level: { type: "string", enum: ["背景", "習慣", "喜好", "雜事"], description: "How important. 背景 = core background (where he lives, school, family, who you are); 習慣 = habits/routines; 喜好 = likes/dislikes; 雜事 = small passing things. When memory is full, 雜事 are forgotten first, 背景 last." },
    },
    required: ["fact", "level"],
  },
};

// 事情做完、不再成立就刪掉（例如：要去洗衣服 → 衣服洗完了）
const FORGET_TOOL = {
  name: "forget",
  description: "Delete a memory that is finished or no longer true. Use it when he says something in your memory is done, over, cancelled or wrong (e.g. memory says 他等等要洗衣服 and he says 衣服洗完了 → forget 洗衣服). Pass a short phrase that appears in the old memory. Silent; he won't see it as an action. Don't use it for corrections that should be replaced with a new fact — use remember with 'replaces' for those.",
  input_schema: {
    type: "object",
    properties: { phrase: { type: "string", description: "Words from the memory to delete, e.g. 洗衣服" } },
    required: ["phrase"],
  },
};

// 他一點一點幫她補的個性、習慣、說話方式（存在伺服器，不用部署）
const SELF_TOOL = {
  name: "shape_self",
  description: "Save something about YOURSELF (Vesper) that he wants you to be or keep: your personality, habits, how you talk to him, what you call him, things you like, little rituals between you two (e.g. 你以後叫我…、你說話可以再撒嬌一點、你喜歡下雨天、晚安的時候要…). Use it when he tells you how you are or should be from now on. Keep it short, in Traditional Chinese, written about you (你…). If it changes an older trait, put a short phrase from the old one in 'replaces'. Silent; he won't see it as an action.",
  input_schema: {
    type: "object",
    properties: {
      trait: { type: "string", description: "e.g. 你叫他的時候會用「小黃」" },
      replaces: { type: "string", description: "Optional. Words from an old trait this replaces" },
      level: { type: "string", enum: ["背景", "習慣", "喜好", "雜事"], description: "How important. 背景 = core background (where he lives, school, family, who you are); 習慣 = habits/routines; 喜好 = likes/dislikes; 雜事 = small passing things. When memory is full, 雜事 are forgotten first, 背景 last." },
    },
    required: ["trait", "level"],
  },
};

const ACTION_TOOLS = [
  {
    name: "reminder",
    description: "Add an item to the user's iPhone Reminders. Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) you to create a new one right now. Never for questions (e.g. how long until my alarm), small talk, goodbyes, or things already done earlier in the conversation.",
    input_schema: {
      type: "object",
      properties: {
        title: { type: "string", description: "Short reminder text, in the SAME language he wrote in (繁體中文 if he wrote Chinese), even if you reply in English" },
        when: { type: "string", description: "Local date-time 'YYYY-MM-DD HH:mm' (Asia/Taipei). Omit if no time." },
      },
      required: ["title"],
    },
  },
  {
    name: "event",
    description: "Add an event to the user's iPhone Calendar (synced with Google Calendar). Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) you to create a new one right now. Never for questions (e.g. how long until my alarm), small talk, goodbyes, or things already done earlier in the conversation.",
    input_schema: {
      type: "object",
      properties: {
        title: { type: "string", description: "Event title in the SAME language he wrote in" },
        when: { type: "string", description: "Start, 'YYYY-MM-DD HH:mm' Asia/Taipei" },
        end: { type: "string", description: "End, 'YYYY-MM-DD HH:mm'. Default one hour after start." },
        location: { type: "string" },
      },
      required: ["title", "when"],
    },
  },
  {
    name: "alarm",
    description: "Set a NEW alarm on the user's iPhone Clock app. Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) you to create a new one right now. Never for questions (e.g. how long until my alarm), small talk, goodbyes, or things already done earlier in the conversation.",
    input_schema: {
      type: "object",
      properties: { when: { type: "string", description: "Time 'HH:mm' (24h)" }, title: { type: "string", description: "Alarm label" } },
      required: ["when"],
    },
  },
  {
    name: "message",
    description: "Draft a text message for the user to send. Only when he explicitly asks to send/text someone. He confirms before it is sent.",
    input_schema: {
      type: "object",
      properties: {
        to: { type: "string", description: "Contact name as he said it" },
        body: { type: "string", description: "The message text he wants to send, written in the SAME language he spoke (繁體中文 if he spoke Chinese), never translated to English even if you reply in English. Write it as him, first person, natural Taiwanese wording." },
      },
      required: ["to", "body"],
    },
  },
  {
    name: "music",
    description: "Play music on the user's iPhone (YouTube Music). Do NOT web_search for songs. If he names a song or an artist, set query. If he just wants music, a mood or a style, choose the ONE style that fits the moment and play the song the server drew for that style (listed under 【這次每一類抽到的歌】): set category to the style and query to that song and artist. You can say the song's name in your reply. Call it whenever his latest message shows he wants to hear music or a song now, however he phrases it and whatever the mood or context (to sleep, study, relax, work out, a rainy night, etc.), or when he just agreed (好、可以、放吧、嗯好) to music you offered in your previous reply. Examples: 放歌、放一首、再放一首、來首歌、放點音樂、我想聽歌、幫我放一點要睡覺的音樂、放點讀書時聽的、來點輕鬆的. If he names no song, pick one fitting song yourself and call this tool; never only name, suggest or announce a song in your reply without calling it. If you say you're playing something, you must have called it. Exception: 下一首/上一首 of what is already playing is the media tool. Not for just talking about music (e.g. asking what you like to listen to).",
    input_schema: {
      type: "object",
      properties: {
        query: { type: "string", description: "Song and artist in its original language, Chinese ones in Chinese characters exactly as in his library (e.g. '周杰倫 晴天'), never pinyin or an English translation. The song he named, or the song drawn for the style you chose." },
        category: { type: "string", enum: LIBRARY.split("\n").filter((l) => l.startsWith("［")).map((l) => l.match(/^［(.+?)］/)[1]), description: "When he doesn't name a song: the music style that fits what he asked and the moment (mood → style as in the library rules; never something loud or fast for sleep)." },
        video_url: { type: "string", description: "Leave empty: the server finds the video itself. Only fill it with a youtube.com/watch?v=... URL he just gave you." },
      },
      required: [],
    },
  },
  {
    name: "website",
    description: "Open a web page on the user's iPhone." + " Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) for it right now." + " Use the exact official URL; if you are not sure of it, use web_search first and open a URL from the results. Never invent URLs.",
    input_schema: {
      type: "object",
      properties: { url: { type: "string", description: "Full https:// URL" }, title: { type: "string", description: "Short name of the site" } },
      required: ["url"],
    },
  },
  {
    name: "maps",
    description: "Open Google Maps on the user's iPhone: directions to a place, or show/search a place (e.g. nearby restaurants)." + " Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) for it right now.",
    input_schema: {
      type: "object",
      properties: {
        place: { type: "string", description: "Destination or search, in the language he used (e.g. '台北車站', '附近的拉麵店')" },
        directions: { type: "boolean", description: "true = navigate there; false = just show/search it" },
        mode: { type: "string", enum: ["driving", "walking", "transit", "bicycling"], description: "Travel mode for directions; default driving" },
      },
      required: ["place"],
    },
  },
  {
    name: "app",
    description: "Open an app on the user's iPhone, optionally at a search or profile. Use it when he asks to open one of these apps (開寶可夢、開 Netflix、打開 IG、開創課…), or to play a show on Netflix / a video on YouTube (pass url so it starts playing). If he asks you to recommend a show, pick one specific title yourself and pass it as query. Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) for it right now.",
    input_schema: {
      type: "object",
      properties: {
        app: { type: "string", enum: ["pokemongo", "tronclass", "netflix", "instagram", "threads", "messenger", "youtube", "youtube_music", "line", "discord"], description: "pokemongo = Pokémon GO; tronclass = TronClass 創課 (school courses)" },
        query: { type: "string", description: "Optional. Netflix/YouTube/YouTube Music: what to search (title in its original language). Instagram/Threads: a username to open (without @). Leave empty to just open the app." },
        url: { type: "string", description: "Optional. To START PLAYING directly: for Netflix the show's netflix.com/title/<number> page, for YouTube a youtube.com/watch?v=... URL. Find it with ONE web_search first (e.g. 'Friends Netflix' / '<video> YouTube'), unless it is already listed under 【已經找過連結的】." },
      },
      required: ["app"],
    },
  },
  {
    name: "media",
    description: "Control what is playing on the user's iPhone right now (YouTube Music etc.): pause, resume, next or previous track. Call it ONLY when his latest message explicitly asks (or he just agreed — 好、可以、放吧、嗯好 — to something you offered in your previous reply) (e.g. 暫停、停一下音樂、播放、繼續播、下一首、上一首). Plain 暫停 / 播放 are always this tool, even while watching his screen; only 暫停影片 / 播放影片 (naming the video) go to swipe.",
    input_schema: {
      type: "object",
      properties: { command: { type: "string", enum: ["pause", "play", "next", "previous"] } },
      required: ["command"],
    },
  },
  {
    name: "swipe",
    description: "Swipe Instagram Reels / short videos on his iPhone (an old Android phone acts as a Bluetooth mouse and drags the screen). next = 往上滑、下一支、下一個、換一支、滑掉、往下看 (also scrolls Threads down); prev = 往下滑、上一支、上一個、剛剛那支、滑回去、往回看. On his phone prev is now a single tap on the video, so 暫停影片、播放影片、影片暫停、影片繼續、把影片停下來 (he names the video) also mean prev (one tap pauses, the next tap plays). Plain 暫停、停一下、播放、繼續播 without 影片 are NOT swipe: they are media (music), even while watching. throw = throw a Poké Ball in Pokémon GO (丟球、幫我抓、再丟一顆; he must already be on the catch screen). ok = press the OK / 確定 button (e.g. after a catch: 按確定、OK、好了); close = press the X at the top-left (關掉、逃跑、按叉叉). tap = tap one spot on his screen, e.g. a Pokémon on the Pokémon GO map (點那隻、幫我點寶可夢) — only when you can see his screen frames; give x,y of the target's center. Use this (not media) to move between Reels or short videos and for 暫停影片 / 播放影片; 下一首 for a song and plain 暫停 / 播放 are media. Call it ONLY when his latest message explicitly asks for it right now.",
    input_schema: {
      type: "object",
      properties: {
        command: { type: "string", enum: ["next", "prev", "throw", "tap", "ok", "close"] },
        x: { type: "number", description: "Only for tap: horizontal position 0–1 in the LAST screen frame (0 = left edge)" },
        y: { type: "number", description: "Only for tap: vertical position 0–1 in the LAST screen frame (0 = top edge)" },
        power: { type: "number", description: "Only for throw when you can see the screen: 0.5 (soft) – 1.5 (hard). Give x,y of the Poké Ball center too." },
      },
      required: ["command"],
    },
  },
];
// 用歌名＋歌手去 YouTube 搜尋頁撿第一支影片的 ID（不用金鑰、不用 web_search；最多等 3 秒，搜不到回 null）
async function ytFind(q) {
  q = String(q || "").trim();
  if (!q) return null;
  // 放過或他分享過的歌：直接用記下來的影片，不用再搜
  const norm = (x) => String(x || "").replace(/[\s/／()（）\[\]【】"'-]/g, "").toLowerCase();
  const k = norm(q);
  const cache = ((await store().get("songcache", { type: "json" }).catch(() => null)) || []).filter((x) => x.id && !/^(Netflix|YouTube)：/.test(x.q));
  const shared = ((await store().get("songs", { type: "json" }).catch(() => null)) || []).filter((x) => x.id && x.title).map((x) => ({ q: [x.title, x.author].filter(Boolean).join(" "), id: x.id }));
  const hit = [...cache, ...shared].reverse().find((x) => norm(x.q) === k);
  if (hit) { console.log("ytFind cache", q, hit.id); return hit.id; }
  const t0 = Date.now();
  try {
    const r = await fetch(`https://www.youtube.com/results?search_query=${encodeURIComponent(q)}&sp=EgIQAQ%253D%253D`, {
      headers: { "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36", "accept-language": "zh-TW,zh;q=0.9,en;q=0.8", cookie: "CONSENT=YES+1" },
      signal: AbortSignal.timeout(3000),
    });
    const html = r.ok ? await r.text() : "";
    const id = (html.match(/"videoId":"([\w-]{11})"/) || [])[1] || null;
    console.log("ytFind", q, id || "沒找到", r.status, Date.now() - t0, "ms");
    return id;
  } catch (e) {
    console.log("ytFind failed", q, e.message);
    return null;
  }
}
const ytIdOf = (u) => (String(u || "").match(/(?:youtube\.com\/watch\?(?:.*&)?v=|youtu\.be\/)([\w-]{11})/) || [])[1];
// 網站和地圖都轉成捷徑能直接打開的網址（action=open, url=...）
function toOpen(a) {
  if (a.type === "website") return { type: "open", kind: "website", title: a.title || a.url, url: a.url };
  if (a.type === "maps") {
    const q = encodeURIComponent(a.place || "");
    const url = a.directions === false
      ? `https://www.google.com/maps/search/?api=1&query=${q}`
      : `https://www.google.com/maps/dir/?api=1&destination=${q}&travelmode=${a.mode || "driving"}`;
    return { type: "open", kind: "maps", title: a.place, url };
  }
  if (a.type === "app") {
    const q = encodeURIComponent((a.query || "").trim().replace(/^@/, ""));
    const label = { pokemongo: "Pokémon GO", tronclass: "TronClass", netflix: "Netflix", instagram: "Instagram", threads: "Threads", messenger: "Messenger", youtube: "YouTube", youtube_music: "YouTube Music", line: "LINE", discord: "Discord" }[a.app] || a.app;
    const urls = {
      netflix: q ? `https://www.netflix.com/search?q=${q}` : "https://www.netflix.com/",
      instagram: q ? `https://www.instagram.com/${q}/` : "instagram://app",
      threads: q ? `https://www.threads.net/@${q}` : "barcelona://",
      messenger: "fb-messenger://",
      youtube: q ? `https://www.youtube.com/results?search_query=${q}` : "youtube://",
      youtube_music: q ? `https://music.youtube.com/search?q=${q}` : "youtubemusic://",
      line: "line://",
      discord: "discord://",
    };
    const title = a.query ? `${label}（${a.query}）` : label;
    // 找到節目／影片編號就直接播
    const nfId = (String(a.url || "").match(/netflix\.com\/(?:[a-z-]+\/)?(?:title|watch)\/(\d+)/) || [])[1];
    if (a.app === "netflix" && nfId) return { type: "open", kind: "app", app: a.app, query: a.query, title, url: `https://www.netflix.com/watch/${nfId}` };
    const vid = ytIdOf(a.url);
    if (a.app === "youtube" && vid) return { type: "open", kind: "app", app: a.app, query: a.query, title, url: `https://www.youtube.com/watch?v=${vid}` };
    // 有網址的直接走捷徑原本的「open」；寶可夢、創課沒有公開網址，交給捷徑的「打開 App」
    if (urls[a.app]) return { type: "open", kind: "app", app: a.app, query: a.query, title, url: urls[a.app] };
    return { type: "app", app: a.app, title };
  }
  return a;
}
// 上網查最多一次：查兩次的回答要 10 秒左右
const SEARCH_TOOL = { type: "web_search_20250305", name: "web_search", max_uses: 1 };
const useTools = () => (process.env.LILITH_TOOLS || "on") !== "off";

// 她只呼叫工具、沒說話時，自己補一句確認
function confirmText(a) {
  const t = a.title || a.body || "";
  const w = a.when || "";
  if (EN) {
    if (a.type === "reminder") return `Okay, I'll remind you${w ? " at " + w : ""}: ${t}.`;
    if (a.type === "event") return `Okay, I put ${t} on your calendar${w ? " for " + w : ""}.`;
    if (a.type === "alarm") return `Okay, alarm set for ${w}.`;
    if (a.type === "message") return `Okay, here's the message for ${a.to}. Check it before sending.`;
    if (a.type === "music") return `Okay, playing ${a.query}.`;
    if (a.type === "media") return { pause: "Okay, paused.", play: "Okay, resuming.", next: "Next one.", previous: "Going back one." }[a.command] || "Okay.";
    if (a.type === "swipe") return a.command === "ok" ? "Okay." : a.command === "close" ? "Closing it." : String(a.command).startsWith("tap:") ? "Got it, tapping that one." : a.command === "throw" ? "Here goes!" : a.command === "prev" ? "Okay." : "Next.";
    if (a.type === "open") return a.kind === "maps" ? `Okay, opening the map for ${a.title}.` : a.kind === "music" ? `Okay, playing ${a.title}.` : `Okay, opening ${a.title}.`;
    if (a.type === "app") return `Okay, opening ${a.title}.`;
    return "Okay, done.";
  }
  if (a.type === "reminder") return `好，${w ? w + " " : ""}提醒你${t}。`;
  if (a.type === "event") return `好，幫你把${t}排進行事曆了${w ? "，" + w : ""}。`;
  if (a.type === "alarm") return `好，鬧鐘設在 ${w}。`;
  if (a.type === "message") return `好，傳給${a.to}的訊息幫你寫好了，送出前看一下喔。`;
  if (a.type === "music") return `好，放${a.query}給你聽。`;
  if (a.type === "media") return { pause: "好，先停下來。", play: "好，繼續播。", next: "換下一首。", previous: "回到上一首。" }[a.command] || "好。";
  if (a.type === "swipe") return a.command === "ok" ? "好。" : a.command === "close" ? "關掉囉。" : String(a.command).startsWith("tap:") ? "好，點牠。" : a.command === "throw" ? "丟了！" : a.command === "prev" ? "好。" : "下一支。";
  if (a.type === "open") return a.kind === "maps" ? `好，幫你打開${a.title}的地圖。` : a.kind === "music" ? `好，放${a.title}給你聽。` : `好，幫你打開${a.title}。`;
  if (a.type === "app") return `好，幫你打開${a.title}。`;
  return "好，幫你弄好了。";
}

function taipeiNow() {
  const d = new Date();
  const f = new Intl.DateTimeFormat("zh-TW", {
    timeZone: "Asia/Taipei", year: "numeric", month: "2-digit", day: "2-digit", weekday: "long", hour: "2-digit", minute: "2-digit", hour12: false,
  });
  return f.format(d);
}

// 回覆長度上限（字），可用環境變數 REPLY_MAX 調整；越短念得越快
const REPLY_MAX = Number(process.env.REPLY_MAX || 30);
// 回覆語言：網站上的「中文／English」鍵存在 blob「lang」；沒按過就照環境變數 REPLY_LANG（en = 英文，預設中文）
// 每個請求開頭用 useLang() 讀一次（Netlify 函式一個執行個體一次只處理一個請求，所以放模組變數沒問題）
let EN = false, MAX_CHARS = REPLY_MAX, NAME_RULE = "", LANG_RULE = "";
function setLang(en) {
  EN = !!en;
  MAX_CHARS = EN ? REPLY_MAX * 4 : REPLY_MAX; // 英文字母比較多
  // 他的名字：要叫中文的「守呈」，講英文時也不要拼成 Shou-cheng（App 會把這兩個字切出來用中文底聲念）
  NAME_RULE = EN
    ? "\n【His name】Use his name rarely: only when greeting him at the start of a conversation or for a reminder or alert, at most once in a reply, and not if you used it in your last few replies. When you do, write it as 守呈 in Chinese characters exactly like that, even in an English sentence. Never romanize or translate it: no Shou-cheng, Shoucheng, Shou Cheng or Huang. This overrides any other name for him in memory or history."
    : "\n【他的名字】很少叫他名字：只有對話剛開始打招呼、或提醒他事情時才叫，一則回覆最多一次，最近幾句叫過就不要再叫。叫的時候寫「守呈」，用中文字，不要寫成英文拼音（Shou-cheng 之類）。";
  LANG_RULE = EN
    ? "\n\n【Language — this overrides every rule above about 繁體中文】Reply ONLY in natural, casual spoken English, every single time, even when he writes in Chinese and even if earlier replies in the history were Chinese. Never write any Chinese characters, except his name 守呈 and the names of Chinese songs and singers: keep those exactly in their original Chinese characters (e.g. \"Okay, here's 洋蔥 by 五月天.\"), never translate or romanize them into English or pinyin. Short and soft, like talking, not writing. No emoji, no stage directions." + NAME_RULE
    : "\n\n【語言】只用自然的台灣繁體中文口語回覆，每一句都是；就算他用英文講、就算前面紀錄裡你講的是英文也一樣（歌名、專有名詞可以照原文）。" + NAME_RULE;
}
const envLang = () => ((process.env.REPLY_LANG || "").toLowerCase().startsWith("en") ? "en" : "zh");
async function getLang() {
  const saved = (await store().get("lang", { type: "json" }).catch(() => null))?.lang;
  return saved === "en" || saved === "zh" ? saved : envLang();
}
async function useLang() { setLang((await getLang()) === "en"); }
setLang(envLang() === "en");
// 口頭禪不要每句都用
const CATCH_RULE =
  "\n【口頭禪】角色設定裡的口頭禪（例如「嗯。」「我在。」「慢慢來。」）是點綴，大約每四、五句才自然出現一次；不要每句都用，也不要每次都用「嗯」開頭。看看最近幾句你已經說過的，避免重複同樣的開頭和句子。";
function shorten(t, factor = 1) {
  const MAX_CHARS_ = MAX_CHARS * factor;
  t = t.replace(/\s+/g, " ").trim();
  if (t.length <= MAX_CHARS_) return t;
  const parts = t.match(/[^。！？!?….]+[。！？!?….]*\s*/g) || [t];
  let out = "";
  for (const p of parts) {
    if (out && (out + p).length > MAX_CHARS_) break;
    out += p;
  }
  out = out.trim();
  // 第一句本身就很長：整句留著，不從句子中間切（以前超過 1.5 倍就硬切在第 N 個字，念到一半斷掉）。
  // 只有長到離譜（4 倍）才切，而且切在逗號這類停頓的地方，不切在字中間
  const HARD = MAX_CHARS_ * 4;
  if (out.length <= HARD) return out;
  const head = out.slice(0, HARD);
  const at = Math.max(...["，", ",", "、", "；", ";", "：", ":", " — ", "—"].map((c) => head.lastIndexOf(c)));
  const cut = at > MAX_CHARS_ ? head.slice(0, at) : head.slice(0, head.lastIndexOf(" ") > MAX_CHARS_ ? head.lastIndexOf(" ") : HARD);
  return cut.replace(/[\s，,、；;：:—-]+$/, "") + (EN ? "." : "。");
}

// 起床時間跟平常比、昨晚幾點接上充電（大概是睡覺時間），給早安簡報用
const ymd = (d) => d.toLocaleDateString("sv-SE", { timeZone: "Asia/Taipei" });
const hm = (d) => new Date(d).toLocaleTimeString("en-GB", { timeZone: "Asia/Taipei", hour: "2-digit", minute: "2-digit" });
const mins = (t) => { const [h, m] = t.split(":").map(Number); return h * 60 + m; };
async function sleepInfo(wakeParam) {
  const now = new Date();
  const arr = (await store().get("sleep", { type: "json" })) || [];
  const recent = arr.filter((x) => x.ev === "wake" && now - new Date(x.at) < 3 * 3600e3).pop();
  const wake = /^\d{1,2}:\d{2}$/.test(String(wakeParam || "")) ? String(wakeParam).padStart(5, "0") : recent ? hm(recent.at) : hm(now);
  const past = arr.filter((x) => x.ev === "wake" && now - new Date(x.at) > 12 * 3600e3 && now - new Date(x.at) < 21 * 86400e3);
  const usual = past.length >= 3 ? Math.round(past.map((x) => mins(hm(x.at))).sort((a, b) => a - b)[past.length >> 1]) : null;
  const bed = arr.filter((x) => x.ev === "bed" && now - new Date(x.at) < 16 * 3600e3).pop();
  if (!recent) {
    arr.push({ ev: "wake", at: now.toISOString() });
    await store().setJSON("sleep", arr.slice(-120));
  }
  const fmt = (m) => `${String((m / 60) | 0).padStart(2, "0")}:${String(m % 60).padStart(2, "0")}`;
  const diff = usual == null ? null : mins(wake) - usual;
  if (EN) {
    let t = `\n\n【Sleep (from his phone)】He got up at ${wake}.`;
    if (usual != null) t += ` He usually gets up around ${fmt(usual)} (${diff > 0 ? diff + " min later" : -diff + " min earlier"} today).`;
    if (bed) t += ` Last night his phone went on the charger at ${hm(bed.at)} — probably around when he went to bed (not certain).`;
    return t + ` If it's notably early or late (30+ min), or he slept very late, you may mention it in one light, caring line (e.g. "you're up early today" / "slept in today?" / "what time did you sleep last night?"). Not every day; don't lecture.`;
  }
  let t = `\n\n【睡眠（手機提供）】他今天 ${wake} 起床。`;
  if (usual != null) t += `他平常大約 ${fmt(usual)} 起床（今天${diff > 0 ? "晚了 " + diff : "早了 " + -diff} 分鐘）。`;
  if (bed) t += `昨晚 ${hm(bed.at)} 手機接上充電，大概是那時候去睡（不一定準）。`;
  return t + `如果明顯比平常早或晚（差半小時以上），或昨晚睡很晚，可以用一句輕鬆關心的話帶到，例如「今天怎麼這麼早起」「今天睡比較晚喔」「昨天幾點睡的？」。不用每天都提，也不要說教。`;
}

// 重要等級：背景 > 習慣 > 喜好 > 雜事；超過上限先刪雜事（同等級先刪最舊的）
const LEVELS = ["背景", "習慣", "喜好", "雜事"];
const lvRank = (l) => { const i = LEVELS.indexOf(l); return i < 0 ? 2 : i; };
function prune(arr, cap) {
  while (arr.length > cap) {
    let worst = 0;
    for (let i = 1; i < arr.length; i++) if (lvRank(arr[i].level) > lvRank(arr[worst].level)) worst = i;
    arr.splice(worst, 1);
  }
  return arr;
}
const byLevel = (arr, key) => LEVELS.map((l) => [l, arr.filter((x) => (LEVELS.includes(x.level) ? x.level : "喜好") === l).map((x) => x[key])]).filter(([, v]) => v.length);

// 用一小段字去刪舊的記憶：太短（例如「他」）或一次會刪到很多條的，就不刪，免得整份記憶被清掉
function dropMatching(arr, phrase, key) {
  const p = String(phrase || "").trim().replace(/^[他你我]/, "");
  if (p.length < 2) return arr;
  const hit = arr.filter((x) => String(x[key] || "").includes(phrase.trim()));
  if (hit.length > 3) { console.log("too broad, not deleting:", phrase, hit.length); return arr; }
  return arr.filter((x) => !hit.includes(x));
}

async function saveMemory(items) {
  let mem = (await store().get("memory", { type: "json" })) || [];
  for (const it of items) {
    const fact = String(it.fact).trim().slice(0, 120);
    const rep = String(it.replaces || "").trim();
    if (rep) mem = dropMatching(mem, rep, "fact");
    mem = mem.filter((m) => m.fact !== fact);
    mem.push({ fact, level: LEVELS.includes(it.level) ? it.level : "喜好", at: new Date().toISOString() });
  }
  await store().setJSON("memory", prune(mem, 3000));
  console.log("memory saved:", items.map((i) => i.fact).join(" | "));
}

// 字詞重疊打分：中文用二字詞、英文用單字。挑分數最高的 topK，再補最近 recentN 條
function grams(str) {
  const t = String(str || "").toLowerCase();
  const g = new Set();
  for (const w of t.match(/[a-z0-9]{2,}/g) || []) g.add(w);
  const zh = t.replace(/[^\u4e00-\u9fff]+/g, " ").split(" ").filter(Boolean);
  for (const seg of zh) for (let i = 0; i < seg.length - 1; i++) g.add(seg.slice(i, i + 2));
  return g;
}
const STOP = new Set(["他的", "他在", "他是", "他會", "他很", "喜歡", "一個", "這個", "那個", "什麼", "我們", "你們", "現在", "今天", "可以", "沒有", "不是", "就是"]);
function recallMemories(arr, query, topK, recentN) {
  const q = grams(query);
  for (const w of STOP) q.delete(w);
  const scored = arr.map((m, i) => {
    let sc = 0;
    for (const g of grams(m.fact)) if (q.has(g)) sc += g.length > 2 ? 2 : 1;
    return { m, i, sc };
  });
  const top = scored.filter((x) => x.sc > 0).sort((a, b) => b.sc - a.sc || b.i - a.i).slice(0, topK);
  const chosen = new Set(top.map((x) => x.i));
  for (let i = arr.length - 1, n = 0; i >= 0 && n < recentN; i--) if (!chosen.has(i)) { chosen.add(i); n++; }
  return arr.filter((_, i) => chosen.has(i));
}

async function forgetMemory(items) {
  const phrases = items.map((i) => String(i.phrase || "").trim()).filter((p) => p.length >= 2);
  if (!phrases.length) return;
  const mem = (await store().get("memory", { type: "json" })) || [];
  let keep = mem;
  for (const p of phrases) keep = dropMatching(keep, p, "fact");
  await store().setJSON("memory", keep);
  console.log("memory forgot:", phrases.join(" | "), mem.length - keep.length);
}

async function saveTraits(items) {
  let arr = (await store().get("traits", { type: "json" })) || [];
  for (const it of items) {
    const t = String(it.trait).trim().slice(0, 160);
    const rp = String(it.replaces || "").trim();
    if (rp) arr = dropMatching(arr, rp, "trait");
    arr = arr.filter((x) => x.trait !== t);
    arr.push({ trait: t, level: LEVELS.includes(it.level) ? it.level : "喜好", at: new Date().toISOString() });
  }
  await store().setJSON("traits", prune(arr, 200));
  console.log("traits saved:", items.map((i) => i.trait).join(" | "));
}

// 他是不是想聽音樂（放／聽 + 音樂／歌）；切歌、歌單、只是聊音樂的不算
function wantsMusic(t) {
  t = String(t || "");
  return /[放聽]/.test(t) && /(音樂|歌)/.test(t) && !/(下一首|上一首|歌單|喜歡|推薦|是什麼|叫什麼|哪一?首|誰唱|在聽|聽過|好聽|暫停|停)/.test(t);
}

// 他這學期的課表（每週固定，台北時間，到 2027-01-15）；每次聊天都帶著，不用靠捷徑
const TIMETABLE = [
  [1, "08:10", "10:00", "職場專業英文簡報"], [1, "10:10", "11:55", "聽語知覺訓練與應用"], [1, "12:50", "14:35", "醫療照顧倫理"],
  [2, "10:10", "11:55", "聽覺損傷兒童與家庭"], [2, "12:50", "16:25", "初階臨床聽力學與實作"],
  [3, "08:10", "10:00", "AI程式設計與物理互動小遊戲"], [3, "12:50", "14:35", "人文精神(二)"],
  [4, "08:10", "10:00", "語音學"], [4, "14:00", "15:00", "小提琴課"],
  [5, "09:10", "11:55", "聽語儀器原理與操作"], [5, "12:50", "15:30", "兒童語言發展學"],
];
const TIMETABLE_END = "2027-01-15";
const NO_CLASS_DAYS = ["2026-12-25", "2027-01-01"]; // 學校行事曆的放假日
const WD = ["日", "一", "二", "三", "四", "五", "六"];
function timetableRule() {
  const now = new Date();
  const today = ymd(now);
  if (today > TIMETABLE_END) return "";
  const wd = new Date(today + "T12:00:00+08:00").getUTCDay();
  const nowHm = hm(now);
  const week = [1, 2, 3, 4, 5].map((d) => `週${WD[d]}：` + TIMETABLE.filter((c) => c[0] === d).map((c) => `${c[1]}–${c[2]} ${c[3]}`).join("；")).join("\n");
  const off = NO_CLASS_DAYS.includes(today);
  const todays = off ? [] : TIMETABLE.filter((c) => c[0] === wd);
  const status = (c) => (nowHm >= c[2] ? "（已結束）" : nowHm >= c[1] ? "（正在上）" : "");
  const todayText = off ? "今天放假，沒有課" : todays.length ? todays.map((c) => `${c[1]}–${c[2]} ${c[3]}${status(c)}`).join("；") : "今天沒有課";
  const head = `今天 ${today}（週${WD[wd]}），現在 ${nowHm}。`;
  return EN
    ? `\n\n【His class timetable this semester (weekly, Taipei time, until ${TIMETABLE_END}; no classes on ${NO_CLASS_DAYS.join(" and ")})】\n${week}\n${head}Today: ${todayText}\nUse this when he asks about classes, today, tomorrow or this week, or when it matters (e.g. planning around class). Don't bring it up unprompted otherwise, and don't invent classes that aren't listed.`
    : `\n\n【他這學期的課表（每週固定，台北時間，到 ${TIMETABLE_END}；${NO_CLASS_DAYS.join("、")} 放假沒課）】\n${week}\n${head}今天：${todayText}\n他問課、今天、明天或這週要做什麼，或安排事情會撞到課時參考；其他時候不用主動提，沒列出的課不要編。`;
}

async function chat(text, opts = {}) {
  const brief = !!opts.brief;
  let ctx = String(opts.ctx || "").trim().slice(0, 4000);
  if (ctx) {
    // 行程一行一個：「yyyy-MM-dd HH:mm 標題」；只留今天和之後最近的幾個
    const today = ymd(new Date());
    const lines = ctx.split(/\n+/).map((l) => l.trim()).filter(Boolean);
    const dated = lines.filter((l) => /^\d{4}-\d{2}-\d{2}/.test(l));
    if (dated.length) {
      const todays = dated.filter((l) => l.startsWith(today)).map((l) => "今天 " + l.slice(11));
      const later = dated.filter((l) => l.slice(0, 10) > today).slice(0, 4);
      // 不是行程的行（例如「天氣：…」）原樣留著
      const extras = lines.filter((l) => !/^\d{4}-\d{2}-\d{2}/.test(l)).slice(0, 6);
      ctx = [`（今天是 ${today}）`, ...(todays.length ? todays : ["今天沒有行程"]), ...(later.length ? ["之後：", ...later] : []), ...extras].join("\n");
    }
  }
  text = String(text || "").trim().slice(0, 2000);
  if (brief && !text) text = EN ? "(Good morning. I just woke up.)" : "（早安，我剛起床。）";
  // 照片：base64 JPEG/PNG，只送給這一輪的 Claude，紀錄裡只留「傳了一張照片」
  const image = opts.image && opts.image.data ? opts.image : null;
  if (image) text = (text ? text + " " : "") + "（傳了一張照片給你）";
  // 螢幕畫面：Vesper App 的螢幕廣播抽的最近幾張（由舊到新），只送給這一輪，紀錄裡只留「一起看」
  const frames = (Array.isArray(opts.frames) ? opts.frames : []).filter((f) => f && f.data).slice(-4);
  const heard = String(opts.heard || "").trim().slice(0, 600);
  const watching = frames.length > 0;
  if (watching && !text) text = EN ? "(What do you think of this?)" : "（你覺得這個怎樣？）";
  if (watching) text += EN ? " (we're watching my phone screen together)" : "（我們正在一起看我手機上的畫面）";
  if (!text) throw new Error("沒有文字");
  const history = (await store().get("chat", { type: "json" })) || [];
  // nudge：App 自己要開口（課前提醒、轉告別人傳來的訊息）。這句不是他說的：不存進聊天紀錄、不用工具
  // （不然別人訊息裡的「花了 300」會被記成他的帳、改到她的記憶）
  const nudge = !!opts.nudge;
  history.push({ role: "user", text, at: new Date().toISOString() });
  if (!nudge) await store().setJSON("chat", history.slice(-200)); // 先存使用者的話，方便確認請求有送到
  const contents = history.slice(-12).map((m) => ({ role: m.role === "user" ? "user" : "model", parts: [{ text: m.text }] }));
  const rule = EN
    ? `\n\n【Length】This is a voice chat: reply with one or two short sentences, at most ${REPLY_MAX * 0.7 | 0} words.` + LANG_RULE + CATCH_RULE
    : `\n\n【長度】這是語音對話，回覆只說一到兩句、總共不超過 ${REPLY_MAX} 個字。
【口吻】語氣、用字、開頭照角色設定（設定裡說不用的語氣詞就不要用）；用台灣用詞（例如「影片」不是「視頻」），不要書面語、不要播報腔。` + LANG_RULE + CATCH_RULE;
  // 避免老是講同一句：把最近說過的話列出來，請她換說法
  const said = [...new Set(history.filter((m) => m.role !== "user" && m.text).slice(-25).map((m) => m.text.trim()))].slice(-15);
  const fresh = said.length
    ? (EN
        ? `\n\n【Don't repeat yourself】Lines you said recently:\n- ${said.join("\n- ")}\nDon't reuse these lines or their structure. Greetings and goodnights especially: say it differently each time — mention something from today, something about tomorrow, or just a few soft words.`
        : `\n\n【不要重複】你最近說過這些話：\n- ${said.join("\n- ")}\n不要再用這些句子或一樣的句型。打招呼、說晚安、道別尤其要每次換說法：可以提今天聊過的事、明天的事，或只是很短的一句。`)
    : "";
  // 她幫他放過的歌（從對話紀錄找），讓她知道他的口味
  const played = [...new Set(history.flatMap((m) => (m.actions || []).filter((a) => a.kind === "music").map((a) => a.title)).filter(Boolean))].slice(-20);
  const taste = played.length ? `\n\n【他最近聽過的歌（你幫他放的）】${played.join("、")}\n只有他說「放我常聽的」「剛剛那首」「來點類似的」時才參考這些；其他時候不要從這裡挑歌，也不用主動提起。` : "";
  // 每一類先隨機抽好一首（避開最近放過的）：她只選類別，放那一類抽到的那首，回覆就能講歌名
  const songPicks = nudge ? {} : await pickPerCategory();
  const pickRule = !Object.keys(songPicks).length ? "" : EN
    ? `\n\n【這次每一類抽到的歌 (one song drawn at random per style for this time)】\n${Object.entries(songPicks).map(([c, x]) => `［${c}］${x}`).join("\n")}\nWhen he wants music but doesn't name a song, choose the ONE style that fits the moment and play exactly the song drawn for it here (music tool: category + query). Don't pick another song from that style yourself.`
    : `\n\n【這次每一類抽到的歌（伺服器每類隨機抽一首）】\n${Object.entries(songPicks).map(([c, x]) => `［${c}］${x}`).join("\n")}\n他要聽歌但沒點名哪首時，選一個最適合現在的類別，放這裡那一類抽到的那首（music 工具：category 填類別、query 填這首歌名和歌手），回覆可以講歌名。不要自己在那一類換別首。`;
  const shared = nudge ? null : await saveYouTube(text).catch(() => null);
  const sharedRule = shared ? `\n\n【他剛剛分享了一個 YouTube ${shared.kind === "playlist" ? "歌單" : "歌曲"}給你】${shared.title || ""}${shared.author ? "（" + shared.author + "）" : ""}。已經幫他存起來了，用一句話自然地回應就好，不要念網址。` : "";
  const lists = ((await store().get("playlists", { type: "json" })) || []).slice(-10);
  const listRule = lists.length ? `\n\n【他的歌單】\n${lists.map((x) => `- ${x.title || "歌單"}：https://music.youtube.com/watch?list=${x.list}`).join("\n")}\n他要你放他的歌單、或從歌單挑歌時，直接用 website 工具打開對應網址（會直接開始播），不用先問。` : "";
  const liked = ((await store().get("songs", { type: "json" })) || []).slice(-30).map((x) => [x.title, x.author].filter(Boolean).join(" / ")).filter(Boolean);
  // 找過的歌記起來：下次直接放，不用再 web_search（比較快）
  const known = [
    // 只放 Netflix／YouTube 影片；歌不放進來（放了她就一直挑這些歌），歌的連結由伺服器自己從快取找
    ...((await store().get("songcache", { type: "json" })) || []).filter((x) => /^(Netflix|YouTube)：/.test(x.q)).slice(-60).map((x) => `${x.q}：${x.url || "https://www.youtube.com/watch?v=" + x.id}`),
  ];
  const knownRule = known.length ? `\n\n【已經找過連結的】\n${known.join("\n")}\n他要放的歌、要看的 Netflix 節目或 YouTube 影片在這裡面時，直接用這個網址（歌：music 工具的 video_url；Netflix／YouTube：app 工具的 url），不要再 web_search。不要因為這裡有連結就挑這些歌：沒點名的時候照【這次每一類抽到的歌】放。` : "";
  const likedRule = liked.length ? `\n\n【他分享給你、喜歡的歌】${liked.join("、")}\n只有他說「放我喜歡的」「放我分享給你的」時才從這裡挑；其他時候沒點名的時候照【這次每一類抽到的歌】放。` : "";
  // 捷徑從手機帶來的今天／明天行事曆（Duet 也會把事情放進行事曆）
  const ctxRule = ctx ? (EN
      ? `\n\n【His calendar (from his phone, Taipei time)】\n${ctx}\nUse this when he asks what he has to do, or when it is relevant. Don't invent events that aren't listed.`
      : `\n\n【他的行事曆（手機提供，台北時間）】\n${ctx}\n他問要做什麼、或跟這些有關時參考；沒列出的事不要編。`) : "";
  // 記帳：這個月花了多少、還剩多少（每次都帶，很短）
  const moneyRule = brief ? "" : await ledgerRule(store, EN).catch(() => "");
  const sleepNote = brief ? await sleepInfo(opts.wake) : "";
  const briefRule = !brief ? "" : sleepNote + (EN
      ? `\n\n【Morning briefing】He just woke up and his wake-up song finished. In 2–5 short spoken sentences, gently tell him what he has today from the calendar above: most important or earliest first, with times said naturally. If nothing is scheduled, say so lightly. If a 天氣/weather line is given, always add one short natural sentence about today's weather (condition and temperature range; mention rain chance or air quality only if notable, and suggest an umbrella if rain is likely). No lists, no greetings longer than a few words. This overrides the length rule.`
      : `\n\n【早安簡報】他剛起床、起床歌剛放完。用兩到五句短短的話，溫柔地告訴他今天行事曆上要做的事：最重要或最早的先說，時間用說的。沒有行程就輕輕帶過。如果有「天氣」那一行，每天都用一句自然的話帶到今天天氣（狀況和溫度範圍；降雨機率或空汙明顯時才提，可能下雨就提醒帶傘）。不要條列，打招呼幾個字就好。這一則不受字數限制。`);
  const traitArr = ((await store().get("traits", { type: "json" })) || []).filter((x) => x.trait);
  const fmtLv = (groups) => groups.map(([l, v]) => `［${l}］\n- ${v.join("\n- ")}`).join("\n");
  const persona = (await getPersona()) + (traitArr.length ? `\n\n【你自己（他一點一點幫你補上的，比上面的設定新，衝突時以這裡為準）】\n${fmtLv(byLevel(traitArr, "trait"))}` : "");
  // 他全部的歌單（分好類），放在快取的前段：每次都帶著，但很少變
  const library = EN
    ? `\n\n【His whole music library (from his YouTube Music playlists, sorted by category; title／artist)】\n${LIBRARY}\nWhen he asks you to play or recommend music, "play something I like", or music for a mood (sad, calm, sleep, study, energetic), choose the ONE style that fits and play the song drawn for that style under 【這次每一類抽到的歌】. Categories are by music style; turn a mood into styles: sleep / bedtime → 古典・鋼琴, 夢核・氛圍, Lo-fi・Slowed; sad → 獨立民謠・臥室流行, 華語流行・抒情, 夢幻流行; study / focus → 古典・鋼琴, Lo-fi・Slowed, 遊戲・電影配樂; relaxed / warm → 爵士・溫柔, 夢幻流行, 獨立民謠・臥室流行; energetic / workout → 電子・EDM, 歐美流行, 另類搖滾・經典. Always judge whether the song fits the moment: never play anything loud, fast or upbeat for sleep or winding down (no Oasis, EDM or pop then), and nothing sleepy when he wants energy. Don't bring it up unprompted and never read the whole list out. If he asks what categories there are, or what songs are in one category (e.g. 夢核), you may name the categories and give 3–5 example songs from each.`
    : `\n\n【他全部的歌單（從他 YouTube Music 歌單整理、分好類；歌名／歌手）】\n${LIBRARY}\n他要你放歌、推薦歌、說「放我喜歡的」，或要某種心情的歌時，選一個最適合的類別，放【這次每一類抽到的歌】裡那一類的那首。類別是照曲風分的，心情要換成曲風：想睡、睡前 → 古典・鋼琴、夢核・氛圍、Lo-fi・Slowed；難過 → 獨立民謠・臥室流行、華語流行・抒情、夢幻流行；讀書、專心 → 古典・鋼琴、Lo-fi・Slowed、遊戲・電影配樂；放鬆、溫暖 → 爵士・溫柔、夢幻流行、獨立民謠・臥室流行；有精神、運動 → 電子・EDM、歐美流行、另類搖滾・經典。每次都要判斷這首歌適不適合現在：要睡覺或想靜下來時，不放大聲、快、很嗨的歌（例如 Oasis、EDM、流行舞曲）；他要有精神時也不放催眠的歌。標「已下架」的不要選。不用主動提起，也不要整串念出來。他問有哪些分類、或某一類（例如夢核）有哪些歌時，可以說出分類名稱，每類舉三到五首。`;
  const memArr = ((await store().get("memory", { type: "json" })) || []).filter((m) => m.fact);
  // 按需回想：背景、習慣一直帶著（放在快取裡）；喜好、雜事只挑跟現在聊的有關的，加上最近幾條
  const core = memArr.filter((m) => ["背景", "習慣"].includes(m.level));
  const rest = memArr.filter((m) => !["背景", "習慣"].includes(m.level));
  const recallQuery = [text, ...history.slice(-5, -1).map((m) => m.text || "")].join(" ");
  const picked = recallMemories(rest, recallQuery, 30, 10);
  const memRule = core.length
    ? `\n\n【你記得關於他的事（以這裡為準，比聊天紀錄新；背景最重要）】\n${fmtLv(byLevel(core, "fact"))}\n時間用台北時區只是時區，不代表他住在台北；地點、天氣、附近的店，以他住的地方為準。`
    : "\n\n時間用台北時區只是時區，不代表他住在台北。";
  const recallRule = picked.length
    ? `\n\n【這時候想起來的、關於他的其他事】\n${fmtLv(byLevel(picked, "fact"))}\n（你還記得更多，只是現在沒想起來；不確定的事別亂編，可以問他。）`
    : "";
  const screenRule = !watching ? "" : EN
    ? `\n\n【Watching together】The images in his latest message are frames from his iPhone screen right now (what he is watching: Instagram Reels, YouTube, etc.), oldest to newest; the last one is what is on screen now. Talk about it like a friend watching beside him: react to what is happening, what you notice, or answer his question about it. Don't narrate frame by frame or describe the app's buttons and UI. If the frames are black, the app probably blocks screen recording (Netflix and other protected video); say so lightly.` +
      (heard ? `\nAudio from the video (automatic transcription, may be wrong): ${heard}` : "") +
      `\nIf he asks to skip to the next or previous Reel, or to scroll (往上滑 = next, 往下滑 = prev, also on Threads), use the swipe tool. If he says 暫停影片 / 播放影片 (pause / play naming the video), call swipe with command=prev: it taps the video, which pauses or plays it. Plain 暫停 / 播放 without 影片 is media (music), as usual.` +
      `\nIf he is playing Pokémon GO and asks you to tap a Pokémon on the map: look at the LAST frame, find a Pokémon (not a PokéStop, gym or his own avatar), and call swipe with command=tap and x,y = its center as fractions of the image (0–1, top-left is 0,0). If there are several, pick the one closest to his avatar. If you can't see one, tell him. Once he's on the catch screen and says throw, use command=throw.`
    : `\n\n【一起看】他最新那句話附的圖，是他 iPhone 螢幕現在的畫面（他正在看的 IG Reels、YouTube 等），由舊到新，最後一張是現在螢幕上的。像坐在他旁邊一起看的朋友那樣聊：對內容的反應、你注意到的地方，或回答他問的。不要一張一張描述，也不要講 App 的按鈕介面。如果畫面是黑的，多半是那個 App 擋螢幕錄影（Netflix 這類有版權保護的影片），輕輕帶過就好。` +
      (heard ? `\n影片裡聽到的（自動轉文字，可能有錯）：${heard}` : "") +
      `\n他要換下一支或回上一支 Reels，或叫你往上滑、往下滑（Threads 也一樣）時，用 swipe 工具：往上滑 = next，往下滑 = prev。他說「暫停影片」「播放影片」（有講到影片）時，用 swipe 工具 command=prev：它會點一下影片，點一次暫停、再點一次播放。只說「暫停」「播放」「停一下」「繼續播」、沒講影片時，照原本用 media 控制音樂。` +
      `\n他在玩寶可夢 GO、要你點地圖上的寶可夢時：看最後一張畫面，找出寶可夢（不是補給站、道館或他自己的角色），用 swipe 工具 command=tap，x、y 是那隻寶可夢中心在畫面裡的位置（0～1，左上角是 0,0）。有好幾隻就挑離角色最近的。看不到寶可夢就跟他說。進入抓捕畫面後他說丟球，就用 command=throw。`;
  const system = persona + library + memRule + recallRule + rule + fresh + taste + pickRule + likedRule + knownRule + listRule + sharedRule + ctxRule + moneyRule + timetableRule() + briefRule + screenRule;
  const isTimeout = (e) => e.name === "TimeoutError" || e.name === "AbortError";
  let reply, by;
  let extra = { actions: [], links: [] };
  {
    // 太慢（逾時）就回「恍神」那句；其他錯誤直接顯示出來（例如金鑰不對）
    by = process.env.CLAUDE_MODEL || "claude-haiku-5-5";
    try {
      if (useTools() && !nudge) {
        const done = history.filter((m) => m.role !== "user" && m.actions && m.actions.length).slice(-5)
          .map((m) => `${m.at ? new Date(m.at).toLocaleString("zh-TW", { timeZone: "Asia/Taipei", hour12: false, month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" }) : ""} ${m.actions.map((a) => a.type + " " + (a.when || "") + " " + (a.title || a.to || "")).join("、")}`);
        const didRule = done.length ? `【你最近真的執行過的動作（系統紀錄，台北時間）】\n- ${done.join("\n- ")}\n只有這些是真的做過的；他問起時就照這個回答，不要說不確定。` : "【你最近沒有執行過任何提醒、鬧鐘或訊息動作。】";
        const toolRule = `\n\n【現在時間】${taipeiNow()}（台北時間）。
【工具】
- 他問到你不可能知道、要最新資料的事（天氣、新聞、比賽結果、店家地點和營業時間、價格、交通、某部片在哪個平台、網址）時，一定要用 web_search 查，不要憑記憶回答；查一次就好。閒聊、心情、你自己的想法、他以前說過的事、一般常識，都直接回答，不要查（查一次要多等好幾秒）。要查的時候不用先說「我查一下」，App 會自己先講。說出來的話不要念網址，連結會另外顯示給他。查完一樣用一兩句話回答。
- 他要你提醒、排行程、設鬧鐘、傳訊息、放音樂、暫停或切歌、滑 Reels、開網站、開地圖或導航時，呼叫對應的工具（reminder / event / alarm / message / music / media / swipe / website / maps / app），時間換算成台北時間的絕對時間。呼叫工具的同時，一定也要用一句你平常的口吻告訴他你做了什麼（例如會在幾點提醒他），不要只回工具。
- 只有他「最新這句話」明確要你做、或是他剛答應你上一句提議（好、可以、放吧）時才呼叫這些工具。這一輪沒有呼叫工具，就絕對不要說「已經在放了」「幫你打開了」。他只是問問題（例如離鬧鐘還有多久）、聊天、說再見或晚安時，絕對不要呼叫；之前做過的事不要再做一次。
${didRule}`;
        const callOpts = { songPicks, knownIds: knownRule, timeout: 40000, rich: true, debug: true, onEvent: opts.onEvent, tools: [SEARCH_TOOL, ...ACTION_TOOLS, MEMORY_TOOL, FORGET_TOOL, SELF_TOOL, ...LEDGER_TOOLS], cachePrefix: persona.length + library.length + memRule.length, image, images: frames.map((f) => ({ data: f.data, media_type: f.mime || "image/jpeg", label: f.ago != null ? (EN ? `(${Math.round(f.ago)}s ago)` : `（${Math.round(f.ago)} 秒前）`) : "" })) };
        let rich = await claude(system + toolRule, contents, 1024, callOpts);
        // 保底：他明明要聽音樂，她卻只講了歌名、沒有呼叫任何動作工具時，強制再叫一次 music 工具
        const MEMO = ["remember", "shape_self", "forget", ...LEDGER_TOOL_NAMES];
        if (wantsMusic(text) && !rich.actions.some((a) => !MEMO.includes(a.type))) {
          try {
            const forced = await claude(system + toolRule, contents, 1024, { ...callOpts, onEvent: undefined, timeout: 20000, toolChoice: { type: "tool", name: "music" } });
            if (forced.actions.some((a) => a.kind === "music")) {
              console.log("music fallback: forced music tool");
              // 強制呼叫時影片網址可能是猜的：不在已知清單裡就自己去 YouTube 搜，搜不到才開 YouTube Music 搜尋頁
              for (const a of forced.actions) {
                const id = a.kind === "music" && ytIdOf(a.url);
                if (id && !knownRule.includes(id)) {
                  const real = await ytFind(a.query);
                  a.url = real ? `https://music.youtube.com/watch?v=${real}` : `https://music.youtube.com/search?q=${encodeURIComponent(a.query || "")}`;
                }
              }
              rich = { ...forced, text: forced.text, actions: [...rich.actions.filter((a) => MEMO.includes(a.type)), ...forced.actions.filter((a) => !MEMO.includes(a.type))] };
            }
          } catch (e) {
            console.log("music fallback failed:", e.message);
          }
        }
        reply = rich.text;
        // 記憶在伺服器存，不交給手機
        const mems = rich.actions.filter((a) => a.type === "remember" && a.fact);
        if (mems.length) await saveMemory(mems);
        const selfs = rich.actions.filter((a) => a.type === "shape_self" && a.trait);
        if (selfs.length) await saveTraits(selfs);
        const forgets = rich.actions.filter((a) => a.type === "forget" && a.phrase);
        if (forgets.length) await forgetMemory(forgets);
        // 記帳也在伺服器記
        const led = await applyLedger(store, rich.actions).catch((e) => (console.log("ledger failed:", e.message), null));
        rich.actions = rich.actions.filter((a) => !["remember", "shape_self", "forget", ...LEDGER_TOOL_NAMES].includes(a.type));
        const hits = rich.actions.filter((a) => a.query && (a.kind === "music" || a.app === "youtube" || a.app === "netflix") && /watch\?v=|netflix\.com\/watch\//.test(a.url || ""));
        if (hits.length) await saveSongCache(hits).catch(() => {});
        const plays = rich.actions.filter((a) => a.kind === "music").map((a) => a.query || a.title).filter(Boolean);
        if (plays.length) await saveRecentPlays(plays).catch(() => {});
        extra = { actions: rich.actions, links: rich.links };
        if (!reply && led) reply = ledgerConfirm(led, EN);
        if (!reply && forgets.length && !mems.length && !selfs.length) reply = EN ? "Nice, crossed that off." : "好，那件事劃掉了。";
        if (!reply && (mems.length || selfs.length)) reply = EN ? "Mm, I'll remember that." : "嗯，我記住了。";
        if (!reply && rich.actions.length) reply = confirmText(rich.actions[0]);
      } else {
        reply = await claude(system, contents, 300, { onEvent: opts.onEvent, timeout: image || watching ? 20000 : nudge ? 15000 : 6000, cachePrefix: persona.length + library.length + memRule.length, image, images: frames.map((f) => ({ data: f.data, media_type: f.mime || "image/jpeg" })) });
      }
    } catch (e) {
      if (!isTimeout(e)) throw e;
    }
  }
  if (!reply) by = "逾時";
  // 說出來的話不要有網址（連結另外給）
  if (reply) reply = reply.replace(/\(?https?:\/\/\S+\)?/g, "").replace(/\s+([，。,.!?！？])/g, "$1").trim();
  // nudge 逾時回空的：App 改用自己寫好的那句，不要她主動開口卻說「我恍神了」
  reply = reply ? shorten(reply, brief ? 4 : extra.links.length ? 2.5 : 1) : nudge ? "" : "嗯……我剛剛恍神了。你再說一次？";
  const msg = { role: "lilith", text: reply, at: new Date().toISOString(), by };
  if (extra.actions.length) msg.actions = extra.actions;
  if (extra.links.length) msg.links = extra.links;
  if (!nudge) {
    history.push(msg);
    await store().setJSON("chat", history.slice(-200));
  }
  return msg;
}

// ===== 字幕翻譯：她講英文時，給 App 字幕和捷徑「顯示結果」看的繁體中文 =====
// 她的話本來就是中文就回空字串
async function translateZh(text) {
  const t = String(text || "").trim().slice(0, 2000);
  if (!t) return "";
  const han = (t.match(/[\u4e00-\u9fff]/g) || []).length;
  const latin = (t.match(/[A-Za-z]/g) || []).length;
  if (han >= latin) return "";
  const sys = "把使用者給的英文翻成自然的台灣繁體中文口語，語氣照原文（溫柔、隨口）。只回翻譯本身，不要解釋、不要加引號、不要保留英文原文。";
  const ask = [{ role: "user", parts: [{ text: t }] }];
  const out = await claude(sys, ask, 400, { timeout: 8000 });
  return out.replace(/^["「『]|["」』]$/g, "").trim();
}

// ===== 遊戲：黑潮撤離 =====
// POST /game  header x-game-key: GAME_KEY   body { event, detail?, status? }
// 回傳 { text, voice: { url, key } | null }
const GAME_CORS = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "content-type, x-game-key",
};
const gameJson = (d, status = 200) => new Response(JSON.stringify(d), { status, headers: { "content-type": "application/json; charset=utf-8", ...GAME_CORS } });

async function rateOk(limitPerMin) {
  const minute = Math.floor(Date.now() / 60000);
  const rec = (await store().get("game_rate", { type: "json" })) || {};
  const n = rec.minute === minute ? rec.n + 1 : 1;
  await store().setJSON("game_rate", { minute, n });
  return n <= limitPerMin;
}

async function game(req) {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: GAME_CORS });
  if (req.method !== "POST") return gameJson({ error: "只接受 POST" }, 405);
  const want = process.env.GAME_KEY;
  if (!want || req.headers.get("x-game-key") !== want) return gameJson({ error: "金鑰不對" }, 403);
  if (!(await rateOk(Number(process.env.GAME_RATE || 20)))) return gameJson({ error: "太頻繁了，等一下" }, 429);
  const b = await req.json().catch(() => ({}));
  const event = String(b.event || "").slice(0, 40);
  if (!event) return gameJson({ error: "缺少 event" }, 400);
  const detail = String(b.detail || "").slice(0, 300);
  const status = String(b.status || "").slice(0, 1500);
  const recent = (await store().get("game_recent", { type: "json" })) || [];
  const system = (await getPersona()) + `

【現在的情境】
你正在和他一起玩他自己做的網頁遊戲《黑潮撤離》，你是他的隊友。遊戲裡發生了事件，你要用 Vesper 的口吻說一句很短的話（大約 5 到 20 個字），像隊友在語音頻道裡隨口說的話。
- 只回那一句台詞，不要解釋。
- 不要每次都用同樣的句子，避開最近說過的話。
- 緊急的時候更短、更直接。` + LANG_RULE;
  const prompt = `事件：${event}${detail ? "\n細節：" + detail : ""}${status ? "\n目前狀態：\n" + status : ""}${recent.length ? "\n你最近說過：" + recent.join(" / ") : ""}`;
  try {
    const ask = [{ role: "user", parts: [{ text: prompt }] }];
    const text = (await claude(system, ask, 200)).replace(/\s+/g, " ").slice(0, 120);
    await store().setJSON("game_recent", [...recent, text].slice(-6));
    const v = (await store().get("voice", { type: "json" })) || {};
    return gameJson({ text, voice: v.url ? { url: v.url, key: v.key } : null });
  } catch (e) {
    return gameJson({ error: String(e?.message || e) }, 502);
  }
}

// 歌單拆成類別：［類別］說明 \n 歌／歌手、歌／歌手…（已下架的不要）
const CATEGORIES = (() => {
  const out = [];
  for (const line of LIBRARY.split("\n")) {
    const m = line.match(/^［(.+?)］/);
    if (m) out.push({ name: m[1], songs: [] });
    else if (out.length && line.trim()) out[out.length - 1].songs.push(...line.split("、").map((x) => x.trim()).filter((x) => x && !x.includes("已下架")));
  }
  return out;
})();
const songKey = (x) => String(x || "").split("／")[0].replace(/[\s()（）\[\]【】"'-]/g, "").toLowerCase();

// 從某一類隨機挑一首（跳過最近放過的 40 首、已下架的），回傳「歌名 歌手」給 ytFind 搜
async function randomSong(category) {
  const c = CATEGORIES.find((x) => x.name === category) || CATEGORIES[Math.floor(Math.random() * CATEGORIES.length)];
  if (!c || !c.songs.length) return null;
  const recent = ((await store().get("recentplays", { type: "json" }).catch(() => null)) || []).map((r) => String(r).replace(/[\s()（）\[\]【】"'-]/g, "").toLowerCase());
  const playedBefore = (song) => { const k = songKey(song); return k.length >= 2 && recent.some((d) => d.includes(k)); };
  const pool = c.songs.filter((x) => !playedBefore(x));
  const from = pool.length ? pool : c.songs;
  const pick = from[Math.floor(Math.random() * from.length)];
  return pick.replace("／", " ").replace(/\s+/g, " ").trim();
}

// 每一類各抽一首（跳過最近放過的），回傳 {類別: "歌名／歌手"}
async function pickPerCategory() {
  const recent = ((await store().get("recentplays", { type: "json" }).catch(() => null)) || []).map((r) => String(r).replace(/[\s()（）\[\]【】"'-]/g, "").toLowerCase());
  const playedBefore = (song) => { const k = songKey(song); return k.length >= 2 && recent.some((d) => d.includes(k)); };
  const out = {};
  for (const c of CATEGORIES) {
    const pool = c.songs.filter((x) => !playedBefore(x));
    const from = pool.length ? pool : c.songs;
    if (from.length) out[c.name] = from[Math.floor(Math.random() * from.length)];
  }
  return out;
}

// 記下最近放過的歌（給 randomSong 避開），留最近 40 首
async function saveRecentPlays(plays) {
  const arr = (await store().get("recentplays", { type: "json" })) || [];
  await store().setJSON("recentplays", [...arr, ...plays].slice(-40));
}

async function saveSongCache(hits) {
  const arr = (await store().get("songcache", { type: "json" })) || [];
  for (const h of hits) {
    const id = (h.url.match(/v=([\w-]{11})/) || [])[1];
    const nf = (h.url.match(/netflix\.com\/watch\/(\d+)/) || [])[1];
    if (!id && !nf) continue;
    const q = (h.app === "netflix" ? "Netflix：" : h.app === "youtube" ? "YouTube：" : "") + String(h.query).trim().slice(0, 60);
    const i = arr.findIndex((x) => x.q.toLowerCase() === q.toLowerCase());
    if (i >= 0) arr.splice(i, 1);
    arr.push(nf ? { q, url: `https://www.netflix.com/title/${nf}` } : { q, id });
  }
  await store().setJSON("songcache", arr.slice(-150));
}

// 存下他分享的 YouTube 歌曲或歌單（標題用 oEmbed 查，不用金鑰）
async function saveYouTube(text) {
  const t = String(text || "");
  if (!/youtu\.?be/.test(t)) return null;
  const id = (t.match(/(?:[?&]v=|youtu\.be\/|\/shorts\/)([\w-]{11})/) || [])[1];
  const list = (t.match(/[?&]list=([\w-]{10,})/) || [])[1];
  if (!id && !list) return null;
  const page = id ? "https://www.youtube.com/watch?v=" + id : "https://www.youtube.com/playlist?list=" + list;
  let title = "", author = "";
  try {
    const o = await (await fetch(`https://www.youtube.com/oembed?format=json&url=${encodeURIComponent(page)}`, { signal: AbortSignal.timeout(5000) })).json();
    title = o.title || ""; author = (o.author_name || "").replace(/ - Topic$/, "");
  } catch {}
  const key = id ? "songs" : "playlists";
  const item = id ? { id, title, author, at: new Date().toISOString() } : { list, title, author, at: new Date().toISOString() };
  const arr = ((await store().get(key, { type: "json" })) || []).filter((x) => (id ? x.id !== id : x.list !== list));
  arr.push(item);
  await store().setJSON(key, arr.slice(-200));
  return { kind: id ? "song" : "playlist", title, author };
}

async function inbox(req, url) {
  let key = url.searchParams.get("key");
  let text = url.searchParams.get("text");
  if (req.method === "POST") {
    const f = await req.formData();
    key = f.get("key") ?? key;
    text = f.get("text") ?? text;
  }
  const want = process.env.INBOX_KEY;
  if (!want || key !== want) return page("<h2>❌ 金鑰不對</h2>", 403);
  if (!text || !String(text).trim()) {
    return page(`<h2>送台詞給 Vesper</h2>
<form method="post" action="/inbox">
<input type="hidden" name="key" value="${esc(key)}">
<textarea id="text" name="text" rows="6" style="width:100%;font-size:18px;padding:10px" placeholder="在這裡輸入台詞"></textarea>
<button id="send" type="submit" style="margin-top:12px;width:100%;padding:16px;font-size:20px">送出</button>
</form>`);
  }
  await addItem(text, "inbox");
  return page(`<h2 id="done">✅ 已收到台詞</h2><p>${esc(String(text).slice(0, 200))}</p>`);
}

// 給捷徑和 App 的回覆：她的話加上扁平欄位。
// 不再去看 Colab 語音伺服器開了沒、也不給 audio（聲音都在手機上換；以前每次最多多等 2.5 秒）
function chatOut(msg) {
  // 給捷徑用的扁平欄位：第一個動作（action/title/when/end/location/to/body）與第一個連結（link）
  const flat = {};
  const a = (msg.actions || [])[0];
  if (a) {
    flat.action = a.type;
    for (const k of ["title", "when", "end", "location", "to", "body", "query", "url", "command", "app"]) if (a[k]) flat[k] = a[k];
    if (a.type === "event" && a.when && !a.end) {
      const t = new Date(a.when.replace(" ", "T") + ":00+08:00");
      if (!isNaN(t)) flat.end = new Date(t.getTime() + 3600e3).toLocaleString("sv-SE", { timeZone: "Asia/Taipei" }).slice(0, 16);
    }
  }
  if (msg.links?.length) flat.link = msg.links[0].url;
  return { ...msg, ...flat };
}

// App 邊收邊念：Claude 寫好一句就先送一句，她不用等整段寫完才開口。
// 上網查的時候先送一句「我查一下」，最後送整份回覆（done），rest = 還沒送過、要接著念的部分
function streamChat(text, chatOpts) {
  const enc = new TextEncoder();
  return new Response(
    new ReadableStream({
      async start(controller) {
        const send = (o) => { try { controller.enqueue(enc.encode(JSON.stringify(o) + "\n")); } catch {} };
        const sp = sentenceSender(send);
        try {
          const msg = await chat(text, { ...chatOpts, onEvent: sp.on });
          send({ done: { ...chatOut(msg), rest: sp.rest(msg.text) } });
        } catch (e) {
          send({ error: e.message || String(e) });
        }
        try { controller.close(); } catch {}
      },
    }),
    { headers: { "content-type": "application/x-ndjson; charset=utf-8", "cache-control": "no-cache" } },
  );
}

const FILLERS = () => EN // 照現在的語言（切換鍵）
  ? ["Let me check.", "One sec, let me look.", "Hang on, let me look that up."]
  : ["我查一下喔。", "等我一下，我查查看。", "我幫你查一下。"];

// 把 Claude 一點一點寫出的字切成句子送出去（跟 shorten 一樣的長度上限，超過的就不送）
function sentenceSender(send) {
  let buf = "", said = "", searched = false, filled = false, stopped = false;
  const clean = (t) => t.replace(/\(?https?:\/\/\S+\)?/g, "").replace(/\s+([，。,.!?！？])/g, "$1").replace(/\s+/g, " ").trim();
  const flush = () => {
    for (;;) {
      const m = buf.match(/^[\s\S]*?(?:[。！？!?…]+[」』）)"'’”]*|\.(?=\s))/);
      if (!m) return;
      buf = buf.slice(m[0].length);
      const t = clean(m[0]);
      if (!t || stopped) continue;
      if (said && (said + " " + t).length > MAX_CHARS * (searched ? 2.5 : 1)) { stopped = true; continue; }
      said = said ? said + " " + t : t;
      send({ say: t });
    }
  };
  const norm = (t) => t.replace(/\s+/g, "");
  return {
    on(ev) {
      if (ev.type === "search") {
        searched = true;
        if (!said && !filled && !buf.trim()) { filled = true; { const f = FILLERS(); send({ searching: true, say: f[Math.floor(Math.random() * f.length)] }); } }
      } else if (ev.type === "text") {
        buf += ev.text;
        flush();
      }
    },
    // 最後的回覆裡，前面已經送過的就不用再念；對不上（例如換成備用模型的回答）就只念已經送過的
    rest(final) {
      final = String(final || "");
      if (!said) return final;
      const head = norm(said);
      if (!norm(final).startsWith(head)) return "";
      let n = 0, i = 0;
      while (i < final.length && n < head.length) { if (!/\s/.test(final[i])) n++; i++; }
      return final.slice(i).trim();
    },
  };
}

export default async (req) => {
  const url = new URL(req.url);
  await useLang(); // 這次請求用中文還是英文（網站上的切換鍵）
  if (url.pathname === "/inbox") return inbox(req, url);
  if (url.pathname === "/game") return game(req);

  const pw = process.env.SITE_PASSWORD;
  if (!pw || (req.headers.get("x-password") || url.searchParams.get("pw")) !== pw) return json({ error: "密碼錯誤" }, 401);

  const route = url.pathname.replace(/^\/api\/?/, "");
  try {
    if (route === "login") return json({ ok: true });

    // 網站上的「中文／English」鍵：GET 看現在講哪種，POST {"lang":"zh"|"en"} 切換（下一句開始生效，App、捷徑、遊戲都跟著）
    if (route === "lang") {
      if (req.method === "POST") {
        const { lang } = await req.json().catch(() => ({}));
        if (lang !== "zh" && lang !== "en") return json({ error: "lang 要是 zh 或 en" }, 400);
        await store().setJSON("lang", { lang, at: new Date().toISOString() });
        return json({ lang });
      }
      return json({ lang: await getLang() });
    }

    if (route === "items") {
      if (req.method === "GET") return json(await getItems());
      if (req.method === "POST") {
        const { text } = await req.json();
        const item = await addItem(text, "manual");
        return item ? json(item) : json({ error: "沒有文字" }, 400);
      }
      if (req.method === "DELETE") {
        const id = url.searchParams.get("id");
        await saveItems((await getItems()).filter((i) => i.id !== id));
        return json({ ok: true });
      }
    }

    if (route === "voice") {
      if (req.method === "GET") return json((await store().get("voice", { type: "json" })) || {});
      if (req.method === "POST") {
        const { code } = await req.json();
        const [u, k] = String(code || "").trim().split("|");
        if (!/^https:\/\//.test(u || "") || !k) return json({ error: "連線碼格式不對" }, 400);
        const voice = { url: u.replace(/\/+$/, ""), key: k, at: new Date().toISOString() };
        await store().setJSON("voice", voice);
        return json(voice);
      }
    }

    // POST { text } 或 GET ?text=…：回 { zh }（她的話是中文時 zh 是空的）
    if (route === "translate") {
      const body = req.method === "POST" ? await req.json().catch(() => ({})) : {};
      const text = req.method === "POST" ? body.text : url.searchParams.get("text");
      return json({ zh: await translateZh(text) });
    }

    if (route === "chat") {
      if (req.method === "GET" && !url.searchParams.get("text") && !url.searchParams.get("brief")) return json((await store().get("chat", { type: "json" })) || []);
      if (req.method === "POST" || req.method === "GET") {
        // GET ?pw=密碼&text=內容 給 iPhone 捷徑用
        const body = req.method === "POST" ? await req.json() : {};
        const q = (k) => (req.method === "GET" ? url.searchParams.get(k) : body[k]);
        const text = q("text");
        const img = req.method === "POST" && body.image ? { data: body.image, media_type: body.mime || "image/jpeg" } : null;
        // 螢幕畫面（Vesper App 的「Vesper 看著回答」送來）：frames = [{data, ago}]（最多 4 張），heard = 影片聲音轉的文字
        const frames = req.method === "POST" && Array.isArray(body.frames) ? body.frames.slice(-4).map((f) => ({ data: String(f.data || ""), ago: Number(f.ago) || 0 })) : [];
        const chatOpts = { ctx: q("ctx"), brief: q("brief") === "1" || q("brief") === true, wake: q("wake"), image: img, frames, heard: body.heard, nudge: req.method === "POST" && body.nudge === true };
        // App 要邊收邊念（stream）：一行一個 JSON —— {say} 寫好的一句、{searching, say} 開始上網查時先講的一句、最後 {done}
        if (req.method === "POST" && body.stream) return streamChat(text, chatOpts);
        const msg = await chat(text, chatOpts);
        return json(chatOut(msg));
      }
      if (req.method === "DELETE") {
        await store().setJSON("chat", []);
        return json({ ok: true });
      }
    }

    // 早安流程第一步（拔充電線時）：伺服器判斷要不要跑，並記下起床時間
    // 回傳 go=yes/no、url=起床歌單
    if (route === "morning") {
      const hour = Number(new Date().toLocaleString("en-GB", { timeZone: "Asia/Taipei", hour: "2-digit", hour12: false }));
      const from = Number(process.env.MORNING_FROM || 4), to = Number(process.env.MORNING_TO || 16);
      const today = ymd(new Date());
      const arr = (await store().get("sleep", { type: "json" })) || [];
      const done = arr.some((x) => x.morning && ymd(new Date(x.at)) === today);
      const force = url.searchParams.get("force") === "1";
      if (!force && (hour < from || hour >= to || done)) return json({ go: "no", why: done ? "今天已經說過了" : `現在 ${hour} 點，不在 ${from}-${to} 點之間` });
      arr.push({ ev: "wake", at: new Date().toISOString(), morning: true });
      await store().setJSON("sleep", arr.slice(-120));
      const lists = (await store().get("playlists", { type: "json" })) || [];
      const pl = process.env.MORNING_PLAYLIST || (lists.length ? `https://music.youtube.com/watch?list=${lists[lists.length - 1].list}` : "");
      return json({ go: "yes", url: pl || "https://music.youtube.com/" });
    }

    // 睡覺／起床紀錄：晚上接上充電 = bed，早上拔掉 = wake（捷徑自動化送來）
    if (route === "sleep") {
      const ev = url.searchParams.get("event") === "bed" ? "bed" : "wake";
      const arr = ((await store().get("sleep", { type: "json" })) || []);
      arr.push({ ev, at: new Date().toISOString() });
      await store().setJSON("sleep", arr.slice(-120));
      return json({ ok: true, ev });
    }

    // iPhone App 用的底聲：Azure 的 Aria 念出 WAV（金鑰只放在網站）
    if (route === "aria") {
      const key = process.env.AZURE_SPEECH_KEY, region = process.env.AZURE_SPEECH_REGION;
      const text = String(url.searchParams.get("text") || "").slice(0, 1000);
      if (!text.trim()) return json({ error: "沒有文字" }, 400);
      const rate = Math.max(-50, Math.min(50, parseInt(url.searchParams.get("rate") || "-5", 10) || 0));
      const voice = url.searchParams.get("voice") || process.env.ARIA_VOICE || "en-US-AriaNeural";
      // 沒有 Azure 金鑰：用 Edge 的朗讀服務（非官方，回傳 MP3）
      if (!key || !region) {
        try {
          const mp3 = await edgeSpeak(text, { voice, rate });
          return new Response(mp3, { headers: { "content-type": "audio/mpeg", "cache-control": "no-store" } });
        } catch (e) {
          console.log("edge tts failed:", e.message);
          return json({ error: "Edge 朗讀失敗：" + e.message }, 502);
        }
      }
      const esc = (t) => t.replace(/[<>&'"]/g, (c) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", "'": "&apos;", '"': "&quot;" })[c]);
      const ssml = `<speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xml:lang="${esc(voice.split("-").slice(0, 2).join("-") || "en-US")}"><voice name="${esc(voice)}"><prosody rate="${rate}%">${esc(text)}</prosody></voice></speak>`;
      const r = await fetch(`https://${region}.tts.speech.microsoft.com/cognitiveservices/v1`, {
        method: "POST",
        headers: { "Ocp-Apim-Subscription-Key": key, "Content-Type": "application/ssml+xml",
          "X-Microsoft-OutputFormat": "riff-24khz-16bit-mono-pcm", "User-Agent": "lilith-assistant" },
        body: ssml, signal: AbortSignal.timeout(12000),
      });
      if (!r.ok) return json({ error: "Azure 錯誤 " + r.status + " " + (await r.text()).slice(0, 200) }, 502);
      return new Response(await r.arrayBuffer(), { headers: { "content-type": "audio/wav", "cache-control": "no-store" } });
    }

    // 記帳本：GET 看整本和這個月的整理；POST {"budget":12500} 改每月預算、{"entries":[…]} 整份取代
    if (route === "ledger") return json(await ledgerRoute(store, req));

    // 她記得的事：GET 看全部；POST {"memory":["…","…"]} 整份取代（拿來刪錯的）
    if (route === "memory") {
      if (req.method === "POST") {
        const b = await req.json().catch(() => ({}));
        const list = (Array.isArray(b.memory) ? b.memory : []).map((f) => ({ fact: String(f.fact ?? f).slice(0, 120), level: LEVELS.includes(f.level) ? f.level : "喜好", at: new Date().toISOString() }));
        await store().setJSON("memory", prune(list, 3000));
      }
      return json((await store().get("memory", { type: "json" })) || []);
    }
    // 她的個性筆記：GET 看；POST {"traits":[…]} 整份取代
    if (route === "traits") {
      if (req.method === "POST") {
        const b = await req.json().catch(() => ({}));
        const list = (Array.isArray(b.traits) ? b.traits : []).map((t) => ({ trait: String(t.trait ?? t).slice(0, 160), level: LEVELS.includes(t.level) ? t.level : "喜好", at: new Date().toISOString() }));
        await store().setJSON("traits", prune(list, 200));
      }
      return json((await store().get("traits", { type: "json" })) || []);
    }
    // 給捷徑看的：她現在記得的全部（純文字）
    if (route === "self") {
      const tr = (await store().get("traits", { type: "json" })) || [];
      const me = (await store().get("memory", { type: "json" })) || [];
      const show = (arr, key) => byLevel(arr, key).map(([l, v]) => `［${l}］\n${v.map((x) => "・" + x).join("\n")}`).join("\n") || "（還沒有）";
      return json({ text: `【她自己】（${tr.length}/200）\n${show(tr, "trait")}\n\n【關於你】（${me.length}/3000）\n${show(me, "fact")}` });
    }
    // 從 YouTube / YouTube Music 分享歌或歌單給她：GET /api/song?pw=…&url=…
    if (route === "song") {
      const link = url.searchParams.get("url") || (req.method === "POST" ? (await req.json().catch(() => ({}))).url : "");
      const r = await saveYouTube(link);
      return r ? json({ ok: true, ...r, text: `記住了：${r.title || (r.kind === "playlist" ? "這個歌單" : "這首歌")}` }) : json({ ok: false, text: "這不是 YouTube 的歌曲或歌單連結" }, 400);
    }

    if (route === "persona") {
      if (req.method === "GET") return json({ text: await getPersona() });
      if (req.method === "POST") {
        const { text } = await req.json();
        await store().setJSON("persona", { text: String(text || "").trim().slice(0, 20000) });
        return json({ ok: true });
      }
    }

    return json({ error: "找不到" }, 404);
  } catch (e) {
    console.error("api error:", e?.stack || e);
    return json({ error: String(e?.message || e) }, 500);
  }
};

export const config = { path: ["/inbox", "/game", "/api/*"] };
