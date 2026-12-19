// 記帳：他用講的告訴 Vesper 花了什麼，她記在伺服器（Netlify Blobs「ledger」），
// 每次聊天把這個月的帳整理成一小段給她看，問「這個月花多少、還剩多少」就答得出來。
// 存在伺服器：不另外花錢、重裝 App 也不會不見，App 和捷徑都通。
// 資料：{ budget: 每月預算（元）, entries: [{ id, date: "YYYY-MM-DD"（台北）, amount, item, cat, at }] }

export const LEDGER_CATS = ["吃飯", "飲料點心", "交通", "日用品", "娛樂", "學校", "其他"];
const DEFAULT_BUDGET = 12500; // 他說一個月打工加生活費大約 12500（2026-12-19）；可以用講的改
const MAX_ENTRIES = 3000;

const ymd = (d = new Date()) => d.toLocaleDateString("sv-SE", { timeZone: "Asia/Taipei" });
const money = (n) => Math.round(Number(n) || 0).toLocaleString("en-US");

export async function getLedger(store) {
  const l = (await store().get("ledger", { type: "json" }).catch(() => null)) || {};
  return { budget: Number(l.budget) > 0 ? Number(l.budget) : DEFAULT_BUDGET, entries: Array.isArray(l.entries) ? l.entries : [] };
}
export async function saveLedger(store, l) {
  await store().setJSON("ledger", { budget: l.budget, entries: l.entries.slice(-MAX_ENTRIES) });
}

// 給 Claude 的工具（伺服器自己處理，不交給手機）
export const LEDGER_TOOLS = [
  {
    name: "spend",
    description: "Record money he ALREADY spent in his ledger (記帳). Use it when his latest message says he spent / paid / bought something and gives the price (早餐 60、搭車 30 塊、買了一杯珍奶 55). One call per item; if he lists several items, call it several times. Never for things he only wants or plans to buy, prices he's asking about, or items already recorded earlier in the conversation. If he didn't say how much, don't call it: ask him the amount. Silent; he won't see it as an action.",
    input_schema: {
      type: "object",
      properties: {
        amount: { type: "number", description: "NT$ amount as a plain number, e.g. 120 for 一百二" },
        item: { type: "string", description: "Short name in Traditional Chinese, e.g. 早餐、捷運、洗髮精" },
        category: { type: "string", enum: LEDGER_CATS, description: "吃飯 = meals; 飲料點心 = drinks, snacks, desserts; 交通 = bus/MRT/train/gas/parking; 日用品 = toiletries, groceries for home, household; 娛樂 = games, movies, hobbies, subscriptions; 學校 = books, printing, school fees; 其他 = anything else" },
        date: { type: "string", description: "Optional 'YYYY-MM-DD' (Asia/Taipei) if it was not today, e.g. 昨天 → yesterday's date" },
      },
      required: ["amount", "item", "category"],
    },
  },
  {
    name: "unspend",
    description: "Delete a wrong ledger entry, when he says one was recorded by mistake or the amount was wrong (剛剛那筆記錯了、早餐是 50 不是 60). Pass words from the item; leave phrase empty to delete the most recent entry. To fix an amount, call unspend and then spend with the right one. Silent.",
    input_schema: {
      type: "object",
      properties: { phrase: { type: "string", description: "Words from the item to delete, e.g. 早餐. Empty = the latest entry." } },
    },
  },
  {
    name: "budget",
    description: "Change his monthly budget, only when he tells you a new monthly amount (我一個月預算改成 10000). Silent.",
    input_schema: {
      type: "object",
      properties: { amount: { type: "number", description: "NT$ per month" } },
      required: ["amount"],
    },
  },
];
export const LEDGER_TOOL_NAMES = LEDGER_TOOLS.map((t) => t.name);

// 這個月的整理，放進系統提示（每次聊天都帶，很短）
function summarize(l, now = new Date()) {
  const today = ymd(now);
  const month = today.slice(0, 7);
  const [y, m, d] = today.split("-").map(Number);
  const daysInMonth = new Date(y, m, 0).getDate();
  const daysLeft = daysInMonth - d + 1; // 含今天
  const mine = l.entries.filter((e) => e.date && e.date.startsWith(month));
  const spent = mine.reduce((s, e) => s + e.amount, 0);
  const left = l.budget - spent;
  const byCat = LEDGER_CATS.map((c) => [c, mine.filter((e) => e.cat === c).reduce((s, e) => s + e.amount, 0)]).filter(([, v]) => v > 0).sort((a, b) => b[1] - a[1]);
  const todays = mine.filter((e) => e.date === today);
  const recent = [...l.entries].sort((p, q) => (p.date + p.at < q.date + q.at ? -1 : 1)).slice(-6);
  // 前兩個月的總數
  const prev = [1, 2].map((k) => {
    const pd = new Date(y, m - 1 - k, 1);
    const key = `${pd.getFullYear()}-${String(pd.getMonth() + 1).padStart(2, "0")}`;
    const items = l.entries.filter((e) => e.date && e.date.startsWith(key));
    return items.length ? [`${pd.getMonth() + 1} 月`, items.reduce((s, e) => s + e.amount, 0)] : null;
  }).filter(Boolean);
  return { today, m, daysLeft, spent, left, perDay: left > 0 ? Math.floor(left / daysLeft) : 0, byCat, todays, recent, prev, count: mine.length };
}

export async function ledgerRule(store, EN) {
  const l = await getLedger(store);
  const s = summarize(l);
  const items = (arr, withDate) => arr.map((e) => `${withDate ? e.date.slice(5) + " " : ""}${e.item} ${money(e.amount)}`).join("、");
  if (EN) {
    return `\n\n【His ledger (his own money, NT$, Taipei time; kept on your server)】Month ${s.m}: budget ${money(l.budget)}, spent ${money(s.spent)} (${s.count} entries), left ${money(s.left)}; ${s.daysLeft} days left including today, about ${money(s.perDay)} a day.` +
      (s.byCat.length ? `\nBy category: ${s.byCat.map(([c, v]) => `${c} ${money(v)}`).join(", ")}` : "") +
      `\nToday: ${s.todays.length ? items(s.todays) : "nothing recorded yet"}` +
      (s.recent.length ? `\nLatest entries: ${items(s.recent, true)}` : "") +
      (s.prev.length ? `\nEarlier months: ${s.prev.map(([k, v]) => `${k} ${money(v)}`).join(", ")}` : "") +
      `\nWhen he says he spent money, call spend (ask the amount if he didn't say). After recording, say in one short sentence what you recorded and how much is left this month (left above minus the new amount). When he asks what he spent, how much is left, or where the money went, answer from these numbers only; don't invent entries and do the arithmetic carefully. If something was recorded wrong, use unspend. Don't bring up money unprompted; if he is clearly over budget, you may mention it gently once, never lecture.`;
  }
  return `\n\n【他的記帳（他自己的錢，新台幣，台北時間；存在你的伺服器）】${s.m} 月預算 ${money(l.budget)} 元，已經花 ${money(s.spent)} 元（${s.count} 筆），還剩 ${money(s.left)} 元；月底前含今天還有 ${s.daysLeft} 天，平均一天可以花 ${money(s.perDay)} 元。` +
    (s.byCat.length ? `\n分類：${s.byCat.map(([c, v]) => `${c} ${money(v)}`).join("、")}` : "") +
    `\n今天：${s.todays.length ? items(s.todays) : "還沒記"}` +
    (s.recent.length ? `\n最近幾筆：${items(s.recent, true)}` : "") +
    (s.prev.length ? `\n之前：${s.prev.map(([k, v]) => `${k}花了 ${money(v)} 元`).join("、")}` : "") +
    `\n他說花了錢、買了東西時，用 spend 記下來（沒講多少錢就問他，不要猜）。記完用一句話說記了什麼、這個月還剩多少（上面的「還剩」再減掉這筆）。他問花了多少、還剩多少、錢花去哪時，只照這些數字回答，不要編，算數要算對。記錯了用 unspend。他沒聊到錢就不要主動提帳；明顯超支時可以輕輕提一次，不要說教。`;
}

// 套用這一輪她呼叫的記帳工具；回傳記了什麼（沒說話時用來補一句）
export async function applyLedger(store, actions) {
  const calls = actions.filter((a) => LEDGER_TOOL_NAMES.includes(a.type));
  if (!calls.length) return null;
  const l = await getLedger(store);
  const added = [];
  for (const a of calls) {
    if (a.type === "spend") {
      const amount = Math.round(Math.abs(Number(a.amount)));
      if (!amount || amount > 1000000) continue;
      const date = /^\d{4}-\d{2}-\d{2}$/.test(a.date || "") && a.date <= ymd() ? a.date : ymd();
      const e = { id: Date.now().toString(36) + Math.random().toString(36).slice(2, 6), date, amount, item: String(a.item || "其他").trim().slice(0, 40), cat: LEDGER_CATS.includes(a.category) ? a.category : "其他", at: new Date().toISOString() };
      l.entries.push(e);
      added.push(e);
    } else if (a.type === "unspend") {
      const p = String(a.phrase || "").trim();
      let i = -1;
      for (let k = l.entries.length - 1; k >= 0; k--) if (!p || l.entries[k].item.includes(p) || p.includes(l.entries[k].item)) { i = k; break; }
      if (i >= 0) l.entries.splice(i, 1);
    } else if (a.type === "budget") {
      const b = Math.round(Number(a.amount));
      if (b > 0 && b < 10000000) l.budget = b;
    }
  }
  await saveLedger(store, l);
  const s = summarize(l);
  return { added, left: s.left, budget: l.budget };
}

// 只呼叫了記帳工具、沒說話時補的一句
export function ledgerConfirm(r, EN) {
  if (!r) return "";
  if (!r.added.length) return EN ? "Okay, fixed it." : "好，改好了。";
  const what = r.added.map((e) => `${e.item} ${money(e.amount)}`).join(EN ? ", " : "、");
  return EN ? `Got it, ${what}. ${money(r.left)} left this month.` : `記好了，${what}，這個月還剩 ${money(r.left)} 元。`;
}

// /api/ledger：GET 看整本帳和這個月的整理；POST {budget} 改預算、{entries:[…]} 整份取代（拿來修錯）
export async function ledgerRoute(store, req) {
  const l = await getLedger(store);
  if (req.method === "POST") {
    const b = await req.json().catch(() => ({}));
    if (Number(b.budget) > 0) l.budget = Math.round(Number(b.budget));
    if (Array.isArray(b.entries))
      l.entries = b.entries
        .filter((e) => e && Number(e.amount) > 0 && /^\d{4}-\d{2}-\d{2}$/.test(e.date || ""))
        .map((e) => ({ id: String(e.id || Date.now().toString(36)), date: e.date, amount: Math.round(Number(e.amount)), item: String(e.item || "其他").slice(0, 40), cat: LEDGER_CATS.includes(e.cat) ? e.cat : "其他", at: e.at || new Date().toISOString() }));
    await saveLedger(store, l);
  }
  const s = summarize(l);
  return { budget: l.budget, month: { spent: s.spent, left: s.left, perDay: s.perDay, byCategory: Object.fromEntries(s.byCat) }, entries: l.entries };
}
