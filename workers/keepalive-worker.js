/**
 * aiapi-keepalive — Cloudflare Worker 定时保活（方案 B：GitHub Actions 之外的兜底）
 *
 * 部署：wrangler deploy
 * 触发：Cron Trigger，默认每 5 分钟（见 wrangler.toml）
 * 手动：GET https://<worker>.workers.dev/?run=1
 *
 * 判定语义与 scripts/keepalive.sh 保持一致：
 *   200/204/401/404/405/422 -> UP      后端进程已应答（401 是本站正常结果）
 *   503                     -> SLEEPING 冷启动，按 Retry-After 等待后重试
 *   403                     -> BLOCKED  疑似 WAF 拦截
 *   429                     -> THROTTLED
 *   502/504/520-524         -> TRANSIENT
 */

const TARGET = "https://aiapi.clodhost.com/api/health";
const MAX_ATTEMPTS = 3;
const TIMEOUT_MS = 25_000;
const BUDGET_MS = 120_000;
const RETRY_AFTER_CAP_MS = 45_000;
const UA = "keepalive-bot/1.0 (cloudflare-worker)";

const UP_CODES = new Set([200, 204, 401, 404, 405, 422]);
const TRANSIENT_CODES = new Set([502, 504, 520, 521, 522, 523, 524]);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function classify(code) {
  if (UP_CODES.has(code)) return "UP";
  if (code === 503) return "SLEEPING";
  if (code === 403) return "BLOCKED";
  if (code === 429) return "THROTTLED";
  if (TRANSIENT_CODES.has(code)) return "TRANSIENT";
  if (code >= 500) return "DOWN";
  return "UNEXPECTED";
}

/** 解析 Retry-After：秒数或 HTTP-date，统一转成毫秒 */
function parseRetryAfter(v) {
  if (!v) return null;
  const s = v.trim();
  if (/^\d+$/.test(s)) return Number(s) * 1000;
  const ts = Date.parse(s);
  if (Number.isNaN(ts)) return null;
  return Math.max(0, ts - Date.now());
}

async function probeOnce() {
  const t0 = Date.now();
  try {
    const res = await fetch(TARGET, {
      method: "GET",
      headers: {
        "Cache-Control": "no-cache",
        Pragma: "no-cache",
        Accept: "application/json",
        "User-Agent": UA,
      },
      signal: AbortSignal.timeout(TIMEOUT_MS),
      redirect: "manual",
    });
    // 必须消费掉 body，否则连接不会及时释放
    await res.text().catch(() => "");
    return {
      code: res.status,
      retryAfterMs: parseRetryAfter(res.headers.get("retry-after")),
      ms: Date.now() - t0,
    };
  } catch (err) {
    return { code: 0, retryAfterMs: null, ms: Date.now() - t0, error: String(err) };
  }
}

async function probeAll() {
  const start = Date.now();
  let sawSleep = false;
  const trail = [];

  for (let i = 1; i <= MAX_ATTEMPTS; i++) {
    if (Date.now() - start >= BUDGET_MS) break;

    const r = await probeOnce();
    const verdict = classify(r.code);
    trail.push({ attempt: i, code: r.code, verdict, ms: r.ms });

    if (verdict === "UP") {
      return {
        verdict: sawSleep ? "RECOVERED" : "UP",
        http_code: r.code,
        attempts: i,
        wake_seconds: sawSleep ? Math.round((Date.now() - start) / 1000) : 0,
        total_seconds: Math.round((Date.now() - start) / 1000),
        trail,
      };
    }
    if (verdict === "SLEEPING") sawSleep = true;

    if (i === MAX_ATTEMPTS) {
      return {
        verdict:
          verdict === "SLEEPING" ? "DOWN_SLEEPING"
          : verdict === "BLOCKED" ? "BLOCKED"
          : verdict === "THROTTLED" ? "THROTTLED"
          : r.code === 0 ? "NETERR"
          : "DOWN",
        http_code: r.code,
        attempts: i,
        wake_seconds: 0,
        total_seconds: Math.round((Date.now() - start) / 1000),
        trail,
      };
    }

    let waitMs = r.retryAfterMs ?? 5_000 * 2 ** (i - 1);
    waitMs = Math.min(waitMs, RETRY_AFTER_CAP_MS);
    const remaining = BUDGET_MS - (Date.now() - start);
    if (waitMs > remaining) waitMs = Math.max(0, remaining);
    if (waitMs > 0) await sleep(waitMs);
  }

  return { verdict: "DOWN", http_code: 0, attempts: trail.length, trail };
}

function buildPayload(kind, text) {
  switch (kind) {
    case "slack":
      return { text };
    case "dingtalk":
      return { msgtype: "text", text: { content: text } };
    case "raw":
      return { text };
    case "feishu":
    default:
      return { msg_type: "text", content: { text } };
  }
}

async function notify(env, text) {
  if (!env.ALERT_WEBHOOK) return;
  try {
    await fetch(env.ALERT_WEBHOOK, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(buildPayload(env.WEBHOOK_KIND, text)),
      signal: AbortSignal.timeout(10_000),
    });
  } catch (err) {
    console.error("webhook failed:", err);
  }
}

async function run(env) {
  const result = await probeAll();
  const ok = result.verdict === "UP" || result.verdict === "RECOVERED";

  const prev = env.STATE ? await env.STATE.get("last") : null;
  if (!ok) {
    await notify(
      env,
      `🚨 保活失败：${result.verdict} HTTP=${result.http_code} 尝试 ${result.attempts} 次 / ${result.total_seconds}s`,
    );
  } else if (prev === "fail") {
    await notify(env, `✅ 保活已恢复（唤醒 ${result.wake_seconds}s）`);
  }
  if (env.STATE) {
    await env.STATE.put("last", ok ? "ok" : "fail", { expirationTtl: 86400 });
  }

  console.log(JSON.stringify(result));
  return result;
}

export default {
  async scheduled(controller, env, ctx) {
    ctx.waitUntil(run(env));
  },

  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.searchParams.get("run") === "1") {
      return Response.json(await run(env));
    }
    return new Response(
      "aiapi-keepalive worker\n\nGET /?run=1  立即执行一次探测并返回 JSON\n",
      { headers: { "content-type": "text/plain; charset=utf-8" } },
    );
  },
};
