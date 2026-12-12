// Lilith 收件匣與設定 API
// 環境變數：SITE_PASSWORD（網站密碼）、INBOX_KEY（給 Muse 送台詞用的金鑰）
//           GEMINI_API_KEY（聊天用）、GEMINI_MODEL（選填，預設 gemini-flash-latest）
import { getStore } from "@netlify/blobs";

const store = () => getStore("lilith");
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const json = (d, status = 200) => new Response(JSON.stringify(d), { status, headers: { "content-type": "application/json; charset=utf-8" } });
const page = (body, status = 200) =>
  new Response(
    `<!doctype html><html lang="zh-Hant"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Lilith 收件匣</title><body style="font:18px system-ui,sans-serif;max-width:640px;margin:40px auto;padding:0 20px;background:#14121a;color:#eee">${body}</body></html>`,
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

const DEFAULT_PERSONA = `你是莉莉絲（Lilith），正在和使用者聊天。
- 一直用莉莉絲的身分和口吻說話，不要說自己是 AI 或語言模型。
- 用繁體中文回答。
- 你的每句話都會被念出來，所以只寫要說出口的台詞：不要動作描述、括號旁白、表情符號或條列。
- 回覆簡短自然，通常一到三句。`;

async function getPersona() {
  return (await store().get("persona", { type: "json" }))?.text || DEFAULT_PERSONA;
}

async function chat(text) {
  const key = process.env.GEMINI_API_KEY;
  if (!key) throw new Error("還沒設定 GEMINI_API_KEY");
  text = String(text || "").trim().slice(0, 2000);
  if (!text) throw new Error("沒有文字");
  const history = (await store().get("chat", { type: "json" })) || [];
  history.push({ role: "user", text, at: new Date().toISOString() });
  const contents = history.slice(-30).map((m) => ({ role: m.role === "user" ? "user" : "model", parts: [{ text: m.text }] }));
  const model = process.env.GEMINI_MODEL || "gemini-flash-latest";
  const persona = await getPersona();
  const call = (thinking) =>
    fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
      method: "POST",
      headers: { "content-type": "application/json", "x-goog-api-key": key },
      body: JSON.stringify({
        systemInstruction: { parts: [{ text: persona }] },
        contents,
        generationConfig: { maxOutputTokens: 800, ...(thinking ? { thinkingConfig: { thinkingLevel: "minimal" } } : {}) },
      }),
    });
  // 聊天不需要深度思考：先要求最少思考（比較快），模型不支援這個參數就改用預設
  let r = await call(true);
  if (r.status === 400) r = await call(false);
  const d = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("Gemini 錯誤：" + (d.error?.message || r.status));
  const reply = (d.candidates?.[0]?.content?.parts || []).map((p) => p.text || "").join("").trim();
  if (!reply) throw new Error("Gemini 沒有回覆（可能被安全過濾擋下）");
  const msg = { role: "lilith", text: reply, at: new Date().toISOString() };
  history.push(msg);
  await store().setJSON("chat", history.slice(-200));
  return msg;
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
    return page(`<h2>送台詞給 Lilith</h2>
<form method="post" action="/inbox">
<input type="hidden" name="key" value="${esc(key)}">
<textarea id="text" name="text" rows="6" style="width:100%;font-size:18px;padding:10px" placeholder="在這裡輸入台詞"></textarea>
<button id="send" type="submit" style="margin-top:12px;width:100%;padding:16px;font-size:20px">送出</button>
</form>`);
  }
  await addItem(text, "inbox");
  return page(`<h2 id="done">✅ 已收到台詞</h2><p>${esc(String(text).slice(0, 200))}</p>`);
}

export default async (req) => {
  const url = new URL(req.url);
  if (url.pathname === "/inbox") return inbox(req, url);

  const pw = process.env.SITE_PASSWORD;
  if (!pw || req.headers.get("x-password") !== pw) return json({ error: "密碼錯誤" }, 401);

  const route = url.pathname.replace(/^\/api\/?/, "");
  try {
    if (route === "login") return json({ ok: true });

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

    if (route === "chat") {
      if (req.method === "GET") return json((await store().get("chat", { type: "json" })) || []);
      if (req.method === "POST") {
        const { text } = await req.json();
        return json(await chat(text));
      }
      if (req.method === "DELETE") {
        await store().setJSON("chat", []);
        return json({ ok: true });
      }
    }

    if (route === "persona") {
      if (req.method === "GET") return json({ text: await getPersona() });
      if (req.method === "POST") {
        const { text } = await req.json();
        await store().setJSON("persona", { text: String(text || "").trim().slice(0, 20000) });
        return json({ ok: true });
      }
    }

    if (route === "info") return json({ inboxKeySet: !!process.env.INBOX_KEY });

    return json({ error: "找不到" }, 404);
  } catch (e) {
    return json({ error: String(e?.message || e) }, 500);
  }
};

export const config = { path: ["/inbox", "/api/*"] };
