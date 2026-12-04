# FreeLLMAPI 保活方案（GitHub Actions）

目标站点：`https://aiapi.clodhost.com/`（FreeLLMAPI · Unified LLM Router，Cloudflare 前置）
约束：30 分钟无流量休眠 / 唤醒约 20 秒 / 休眠期可能返回 `503 + Retry-After`

```
.
├── .github/workflows/
│   ├── keepalive.yml                 # 每 10 分钟探测 + 失败告警 + 恢复自动关闭
│   └── repo-activity.yml             # 每月提交时间戳，规避 60 天停用定时工作流
├── scripts/keepalive.sh              # 探测脚本：判定 / 重试 / Retry-After / 摘要输出
└── workers/                          # 方案 B 兜底（可选）：Cloudflare Worker 每 5 分钟
    ├── keepalive-worker.js
    └── wrangler.toml
```

---

## 1. 关键结论先说

| 决策项 | 取值 | 依据 |
|---|---|---|
| 探测目标 | `GET https://aiapi.clodhost.com/api/ping` | 唯一返回 `200` 的免鉴权健康端点；`/api/health`（401）作备选 |
| 频率 | **每 10 分钟**（`7-59/10 * * * *`） | 阈值 30 分钟，留 3 倍余量对抗 GitHub cron 漂移；错开 `:00` 整点 |
| 健康判定 | `200` 为主，`401` 也判成功 | `/api/ping` 正常返回 200；`/api/health` 走鉴权层返回 401，同样证明后端活着 |
| 重试 | 最多 4 次，总预算 120s | 覆盖 20s 唤醒 + 抖动 |
| 503 处理 | 优先服从 `Retry-After`（上限 45s），否则退避 5/10/20s | 冷启动期不宜高频打点 |
| 告警 | 失败建 Issue 去重 + 恢复自动关闭 + 可选 Webhook | 避免刷屏，又能闭环 |
| 成本 | 公开仓库 = 0 元 | 私有仓库会超额，见 §5 |

---

## 2. 为什么探针必须打 `/api/*`

实测结果（2026-12-04，Cloudflare 前置）：

| 路径 | 响应 | 是否可用作探针 |
|---|---|---|
| `/` | `200` + SPA HTML（`text/html`） | ❌ |
| `/health` | `200` + **同一份 SPA HTML** | ❌ 假健康检查 |
| `/ping` | `200` + 同一份 SPA HTML | ❌ |
| `/zzz-random` | `200` + 同一份 SPA HTML | ❌ 通配兜底，任何路径都 200 |
| **`/api/ping`** | **`200` + `{"status":"ok","timestamp":"..."}`，`cf-cache-status: DYNAMIC`** | ✅ **首选** |
| `/api/health` | `401` + `{"error":{"message":"Authentication required"}}`，77 B | ✅ 备选（401 同样证明后端存活） |
| `/api/models` | `401` JSON | ✅ 备选 |
| `/api/v1/models`、`/v1/chat/completions` | `404` HTML | ❌ 路径不存在 |

**这是本方案最容易踩的坑**：`/health`、`/ping` 看起来像健康检查，实际是前端 SPA 的 history 路由兜底，返回的是 `index.html`。用它做保活，即使后端已休眠也会拿到 200，你会得到「一直绿、但用户打不开」的假象，而且它拉的是完整 HTML + JS bundle，对服务的影响也更大。

必须打到 `/api/` 前缀下的真实接口。`/api/ping` 是最干净的：直接返回 `200`，且 `cf-cache-status: DYNAMIC` 说明**不被 Cloudflare 缓存**，每次请求都会真正到达源站——这一点很关键，如果端点被边缘缓存，ping 就只是在打 CDN，对源站毫无作用。

`/api/health` 走鉴权中间件，返回 `401` 说明进程在跑（只是你没带 key）。因此脚本把 `401` 也判为健康：

> **`401` 是健康信号，不是故障。** 不要把它"修正"成期望 200。

---

## 3. 频率与成本推导

### 3.1 为什么是 10 分钟而不是 25 分钟

休眠阈值 30 分钟，理论上 25 分钟打一次就够，但 GitHub 的 `schedule` 是 **best-effort**：

- 高峰时段（整点前后）普遍延迟 1–10 分钟，偶发 15 分钟以上；
- 资源紧张时**整次运行会被丢弃**（不报错、不重试）。

于是实际间隔 = 名义间隔 + 漂移，甚至翻倍。按 10 分钟名义间隔估算最坏情况：

| 场景 | 实际最大间隔 | 是否安全 |
|---|---|---|
| 正常 | 10 min | ✅ |
| 单次延迟 15 min | 25 min | ✅ 仍有 5 min 余量 |
| 单次被丢弃 | 20 min | ✅ |
| 连续两次被丢弃 | 30 min | ⚠️ 临界 |

`*/15` 时「单次延迟 15 min」就会顶到 30 分钟，直接踩线。所以 **10 分钟是性价比最高的档位**。

cron 写成 `7-59/10` 而不是 `*/10`：后者落在 `:00`、`:10`、`:20`，而 `:00` 正是 GitHub 调度队列最堵的分钟。偏移到 `7,17,27,37,47,57` 可以少踩一部分排队。

### 3.2 运行成本（重要）

每次运行按 1 分钟计费（不足 1 分钟按 1 分钟算）：

| 间隔 | 次/天 | 次/月 | 公开仓库 | 私有仓库（免费额度 2000 min/月） |
|---|---|---|---|---|
| `*/5` | 288 | 8,640 | 免费 | 超额 6,640 min ≈ $53/月 |
| **`*/10`** | **144** | **4,320** | **免费** | **超额 2,320 min ≈ $18.6/月** |
| `*/15` | 96 | 2,880 | 免费 | 超额 880 min ≈ $7/月 |
| `*/20` | 72 | 2,160 | 免费 | 超额 160 min ≈ $1.3/月（但间隔已不安全） |

**结论：用公开仓库。** 本方案不依赖任何密钥（`/api/health` 免鉴权），公开仓库没有泄密风险，且 Actions 分钟数无限。私有仓库在这个频率下必然产生账单。

---

## 4. 判定与重试流程

```mermaid
flowchart TD
    A[触发: cron 每10分钟] --> B[随机抖动 0-60s]
    B --> C[GET /api/health<br/>timeout 25s]
    C --> D{状态码}
    D -->|200/204/401/404/405/422| E[UP 成功退出]
    D -->|503| F[记 SLEEPING]
    D -->|502/504/520-524/000| G[记 TRANSIENT]
    D -->|403| H[记 BLOCKED]
    F --> I{还有重试次数<br/>且未超120s预算?}
    G --> I
    H --> I
    I -->|是| J[等待: Retry-After<br/>上限45s; 否则退避5/10/20s]
    J --> C
    I -->|否| K[失败: 退出码1]
    K --> L[建/更新 Issue + 上传日志 + 可选Webhook]
    E --> M[若此前出现过503 → 记 RECOVERED<br/>记录唤醒耗时]
    M --> N[关闭历史告警 Issue]
```

### 超时与重试参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `TIMEOUT` | 25s | 单次请求。冷启动期间连接可能挂起，必须设硬超时，否则 runner 会卡满 6 分钟 |
| `MAX_ATTEMPTS` | 4 | 第 1 次探测 + 3 次重试 |
| `BUDGET` | 120s | 含等待的总预算，防止退避把任务拖死 |
| `RETRY_AFTER_CAP` | 45s | 平台若返回 `Retry-After: 300`，不能真等 5 分钟 |
| `JITTER_MAX` | 60s | 打散整点撞车，也避免固定指纹 |

时间线推演（无 `Retry-After`，20s 唤醒）：

```
t=0s    attempt1 → 503
t=5s    attempt2 → 503
t=15s   attempt3 → 503
t=35s   attempt4 → 401 ✅ RECOVERED，唤醒耗时 ≈ 35s
```

带 `Retry-After: 30` 时：`t=0 → 等30s → t=31 命中 401`，同样在预算内。

---

## 5. 部署步骤

### 步骤 1：建仓库
新建**公开**仓库（如 `aiapi-keepalive`），把本目录内容推上去。

用 gh 一条命令搞定（含推送与 Actions 写权限）：

```bash
gh repo create aiapi-keepalive --public --source=. --push
gh api -X PUT repos/{owner}/aiapi-keepalive/actions/permissions/workflow \
  -f default_workflow_permissions=write
```

手动方式：

```bash
git init
git add .
git commit -m "feat: keepalive for aiapi.clodhost.com"
git branch -M main
git remote add origin git@github.com:<你的账号>/aiapi-keepalive.git
git push -u origin main
```

### 步骤 2：开权限
`Settings → Actions → General → Workflow permissions` 选 **Read and write permissions**（Issue 告警和月度提交都需要）。
若 `main` 开了分支保护，允许 `keepalive-bot` 直接推送，或把月度提交改到独立分支。

### 步骤 3：确认文件位置
```
.github/workflows/keepalive.yml
.github/workflows/repo-activity.yml
scripts/keepalive.sh
```
`keepalive.sh` 需保持可执行位：`git update-index --chmod=+x scripts/keepalive.sh`（Linux/macOS 下 `chmod +x` 后提交即可）。

仓库已带 `.gitattributes` 强制 LF，避免 Windows 的 `core.autocrlf` 把脚本转成 CRLF —— CRLF 的 bash 脚本在 Ubuntu runner 上会直接报 `bash\r: No such file or directory`。

### 步骤 4：手动跑一次验证
`Actions → keepalive → Run workflow`（勾选「跳过随机抖动」）。
预期：约 3 秒完成，Step Summary 显示 `结论 = UP`、`HTTP = 401`、`尝试次数 = 1`。

想验证告警链路时，把 `target_url` 填成 `https://httpbin.org/status/503` 再跑一次：应当失败、创建 Issue、并上传日志 Artifact；随后正常跑一次，Issue 会自动被评论并关闭。

### 步骤 5：确认调度生效
等 20 分钟，看 Actions 列表是否按 ~10 分钟间隔出现运行记录。首次启用后 GitHub 常会延迟几分钟，属正常。

### 步骤 6（可选）：配置 Webhook
`Settings → Secrets → Actions → New secret`，名称 `ALERT_WEBHOOK`，值为飞书/钉钉/Slack 机器人地址。不配则该步骤自动跳过。

---

## 6. 日志与告警要求

### 日志（三层，互为补充）

| 层 | 位置 | 保留 | 用途 |
|---|---|---|---|
| 运行摘要 | Actions → 单次运行 → Summary | 90 天 | 人眼快速看：结论、HTTP、尝试次数、唤醒耗时、逐次明细表 |
| 结构化结果 | 同上，`keepalive-result.json` | 随运行 | 机器可读，便于后续接监控 |
| 失败日志 | Artifact（仅失败时上传） | 7 天 | 排障；成功时不上传，避免每天 144 个 artifact 堆积 |

日志字段：UTC 时间戳、attempt、HTTP 码、TTFB、`Retry-After`、判定、唤醒耗时、runner 名、run_id。

### 告警（要求）

1. **不告警「单次抖动」**：脚本内部已重试 4 次 / 120s，能走到失败说明已持续不可用 ≥ 2 分钟，属于真实异常，可以直接告警。
2. **去重**：按标题 `keepalive 保活失败` 搜索未关闭 Issue，存在则追加评论，不存在才新建。避免一次故障刷出几十条通知。
3. **闭环**：任一次探测成功即自动评论「已恢复」并关闭 Issue。
4. **升级**：同一 Issue 评论数 ≥ 6（约 1 小时持续故障）视为 P0，人工介入查平台侧（配额、额度耗尽、部署失败）。
5. **死信监控（必做）**：GitHub 自己挂掉时不会有任何告警——你不会收到"任务没跑"的通知。把 `ALERT_WEBHOOK` 同时接到一个外部心跳监控（healthchecks.io 免费版），约定每 10 分钟一次 ping，超过 25 分钟没收到就告警。**没有这一层，保活本身是"静默失败"的。**

### 分级建议

| 判定 | 含义 | 处置 |
|---|---|---|
| `UP` | 正常 | — |
| `RECOVERED` | 冷启动后被唤醒 | 记录唤醒耗时，观察趋势；若持续 > 60s 说明平台侧劣化 |
| `DOWN_SLEEPING` | 重试后仍 503 | P1：可能休眠超预期或源站故障 |
| `BLOCKED` | 403 | P1：疑似 WAF 拦截了 bot UA，保活已失效，需换 UA 或加白 |
| `NETERR` | 连不上/超时 | P1：DNS、Cloudflare 或网络问题 |
| `THROTTLED` | 429 | P2：频率过高，检查是否有其他打点源 |

---

## 7. 对目标服务的影响控制

- **只打轻量端点**：`/api/health` 返回 77 字节 JSON；不碰 `/`（会拉完整 HTML + JS bundle，几百 KB）。
- **一次一请求**：正常情况每天 144 次请求，量级可忽略；只有 503/超时才重试。
- **尊重 `Retry-After`**：冷启动期间高频重试会延长唤醒，必须退避而非猛打。
- **串行**：`concurrency` 保证同时只有一个探测任务，卡住也不会堆积。
- **可识别 UA**：`keepalive-bot/1.0 (+仓库地址)`，方便运维在日志里区分并放行。
- **绕过缓存**：带 `Cache-Control: no-cache`，确保请求真的打到源站（该端点本就 `cf-cache-status: DYNAMIC`，不走缓存）。

---

## 8. 已知限制与加固

### GitHub Actions 的三个硬限制

1. **cron 不准**：见 §3.1。10 分钟间隔是缓解，不是根治。
2. **60 天无提交会自动停用定时工作流**。本仓库用 `repo-activity.yml` 在每月 1 日提交一个时间戳兜底。注意：`GITHUB_TOKEN` 的提交不会触发其他工作流，但会计入仓库活动；仍建议每季度人工瞄一眼 Actions 页面是否还在跑。
3. **只在默认分支生效**：workflow 必须存在于默认分支，`schedule` 才会被调度。
4. **新仓库的 cron 有注册延迟**：工作流首次推送后，定时触发往往要等十几分钟到一小时才生效，期间 Actions 页面只有手动运行记录，属正常现象。不要在这段时间里反复改配置。

### 建议加一层外部打点（方案 B）

Actions 作为主力的最大风险是「连续两次丢运行」。低成本加固（任选其一，都与本方案兼容，打同一 URL）：

| 方案 | 最小间隔 | 免费额度 | 备注 |
|---|---|---|---|
| Cloudflare Worker Cron Trigger | 1 分钟 | 10 万次/天 | 最稳，**代码已写好，见 `workers/`** |
| cron-job.org | 1 分钟 | 免费 | 最省事，配 5 分钟即可 |
| UptimeRobot 监控 | 5 分钟 | 免费 50 个 | 顺带做可用性告警 |
| 自己的 VPS crontab | 任意 | — | `*/10 * * * * curl -fsS -m 25 https://aiapi.clodhost.com/api/health >/dev/null` |

Worker 部署（三行）：

```bash
cd workers
npx wrangler secret put ALERT_WEBHOOK   # 可选，不配只打日志
npx wrangler deploy
```

部署后 `curl "https://<worker>.workers.dev/?run=1"` 应返回 `{"verdict":"UP","http_code":401,...}`。
Worker 默认 `*/5` 触发，与 Actions 的 `*/10` 互补，两者取 min 后 30 分钟窗口基本不可能被击穿。此时也可把 Actions 降频到 `*/15` 减少噪音。

### 不要做的事

- ❌ 不要用 `/health`、`/ping` 做探针（假 200）。
- ❌ 不要把 API Key 放进 workflow 去请求 `/api/models`（公开仓库会泄露，且无必要）。
- ❌ 不要为了"保险"把频率提到 `*/1`（GitHub 最小粒度 5 分钟，且会显著增加漂移与噪音）。
- ❌ 不要在失败时立刻重跑整个 workflow（会造成雪崩，脚本内重试已足够）。
- ❌ **不要用文件 mtime 判断"上次提交时间"**。`actions/checkout` 每次都是全新检出，文件 mtime 恒等于检出时刻，`date -r` 读出来永远是"刚刚"，判据永远成立、提交永远不发生。要读就读文件内容里的时间戳，或者干脆用固定 cron 无条件提交（本仓库的做法）。

---

## 9. 参数速查

改 `.github/workflows/keepalive.yml` 的 `env` 即可，无需动脚本：

| 想做什么 | 改什么 |
|---|---|
| 换探测端点 | `TARGET_URL` |
| 降频省噪音 | cron 改 `*/15 * * * *`（建议先上外部打点） |
| 冷启动更慢 | `MAX_ATTEMPTS: "6"`、`BUDGET: "180"`、job `timeout-minutes: 8` |
| 平台返回长 `Retry-After` | `RETRY_AFTER_CAP` 调到 60，同时抬 `BUDGET` |
| 关掉抖动 | `JITTER_MAX: "0"` |
