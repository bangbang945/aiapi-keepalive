#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# keepalive.sh — 对目标服务执行一次带冷启动重试的保活探测
#
# 判定语义（针对 https://aiapi.clodhost.com/ 实测校准）：
#   200 / 204 / 401 / 404 / 405 / 422  -> UP        后端进程已应答（/api/ping 正常返回 200）
#   503                               -> SLEEPING  平台休眠/冷启动，等待后重试
#   502 504 520 521 522 523 524       -> TRANSIENT 边缘层抖动，重试
#   403                               -> BLOCKED   疑似 WAF 拦截，重试后仍失败则告警
#   429                               -> THROTTLED 尊重 Retry-After
#   000                               -> NETERR    连接失败/超时/DNS
#
# 退出码：0 = 可用（含冷启动后恢复）；1 = 不可用
# ---------------------------------------------------------------------------
set -uo pipefail

TARGET_URL="${TARGET_URL:-https://aiapi.clodhost.com/api/ping}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-4}"      # 总尝试次数
TIMEOUT="${TIMEOUT:-25}"               # 单次请求超时（秒）
JITTER_MAX="${JITTER_MAX:-60}"         # 启动随机抖动上限（秒）
BUDGET="${BUDGET:-120}"                # 含重试的总时间预算（秒）
RETRY_AFTER_CAP="${RETRY_AFTER_CAP:-45}"  # Retry-After 等待上限（秒）
SKIP_JITTER="${SKIP_JITTER:-0}"        # 1 = 跳过抖动（手动测试）

# UA 自动带上仓库地址（便于目标服务运维识别与放行），本地运行则标记 local
if [ -n "${UA:-}" ]; then
  :
elif [ -n "${GITHUB_REPOSITORY:-}" ]; then
  UA="keepalive-bot/1.0 (+${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY})"
else
  UA="keepalive-bot/1.0 (local)"
fi
RESULT_FILE="${RESULT_FILE:-keepalive-result.json}"
LOG_FILE="${LOG_FILE:-keepalive.log}"
ALERT_FILE="${ALERT_FILE:-alert.md}"

START=$(date +%s)
: >"$LOG_FILE"
: >"$ALERT_FILE" 2>/dev/null || true

log() { printf '%s\n' "$*" | tee -a "$LOG_FILE"; }
iso_now() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# 解析 Retry-After：支持「秒数」和「HTTP-date」两种格式
parse_retry_after() {
  local v="${1:-}" ts now d
  v="$(printf '%s' "$v" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [ -z "$v" ] && return 1
  if [[ "$v" =~ ^[0-9]+$ ]]; then printf '%s' "$v"; return 0; fi
  ts=$(date -d "$v" +%s 2>/dev/null) || return 1
  now=$(date +%s)
  d=$(( ts - now )); (( d < 0 )) && d=0
  printf '%s' "$d"
}

classify() {
  case "$1" in
    200|204)                         printf 'UP' ;;
    401)                             printf 'UP' ;;        # 鉴权层应答 = 后端存活（本站预期结果）
    404|405|422)                     printf 'UP' ;;        # 路由已应答
    403)                             printf 'BLOCKED' ;;
    429)                             printf 'THROTTLED' ;;
    503)                             printf 'SLEEPING' ;;
    502|504|520|521|522|523|524)     printf 'TRANSIENT' ;;
    5??)                             printf 'DOWN' ;;
    000|"")                          printf 'NETERR' ;;
    *)                               printf 'UNEXPECTED' ;;
  esac
}

verdict=""
code="000"
attempts=0
wake_s=0
saw_503=0
ATTEMPTS_TSV=""

# ---- 随机抖动：把并发/固定节奏打散，避免整点撞车 -------------------------
if [ "$SKIP_JITTER" != "1" ] && [ "${JITTER_MAX:-0}" -gt 0 ]; then
  j=$(( RANDOM % (JITTER_MAX + 1) ))
  log "[$(iso_now)] jitter ${j}s"
  sleep "$j"
fi

log "[$(iso_now)] target=$TARGET_URL max_attempts=$MAX_ATTEMPTS budget=${BUDGET}s"

for (( i=1; i<=MAX_ATTEMPTS; i++ )); do
  attempts=$i
  elapsed=$(( $(date +%s) - START ))
  if [ "$elapsed" -ge "$BUDGET" ]; then
    log "总预算 ${BUDGET}s 用尽，停止重试"
    break
  fi

  HDR=$(mktemp); BODY=$(mktemp); ERR=$(mktemp)
  out=$(curl -sS --max-time "$TIMEOUT" -o "$BODY" -D "$HDR" -A "$UA" \
          -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' \
          -H 'Accept: application/json' \
          -w '%{http_code} %{time_total}' "$TARGET_URL" 2>"$ERR") || true

  code="${out%% *}"; ttfb="${out##* }"
  if [ -z "$code" ] || [ "$code" = "$out" ]; then code="000"; ttfb="0"; fi
  if [ "$code" = "000" ]; then
    log "curl: $(tr '\n' ' ' <"$ERR" | head -c 200)"
  fi

  ra_raw=$(grep -i '^retry-after:' "$HDR" 2>/dev/null | tail -1 | cut -d: -f2- || true)
  ra_s=$(parse_retry_after "$ra_raw" || true)
  v=$(classify "$code")

  log "[$(iso_now)] attempt=$i http=$code ttfb=${ttfb}s verdict=$v retry_after=${ra_s:-none}"
  ATTEMPTS_TSV="${ATTEMPTS_TSV}${i}|${code}|${v}|${ttfb}|${ra_s:-none}"$'\n'

  case "$v" in
    UP)
      verdict="UP"
      if [ "$saw_503" = "1" ]; then
        verdict="RECOVERED"
        wake_s=$(( $(date +%s) - START ))
      fi
      ;;
    SLEEPING)  saw_503=1 ;;
    *)         : ;;
  esac

  if [ -n "$verdict" ]; then rm -f "$HDR" "$BODY" "$ERR"; break; fi

  if [ "$i" -ge "$MAX_ATTEMPTS" ]; then
    case "$v" in
      SLEEPING)  verdict="DOWN_SLEEPING" ;;
      BLOCKED)   verdict="BLOCKED" ;;
      THROTTLED) verdict="THROTTLED" ;;
      NETERR)    verdict="NETERR" ;;
      *)         verdict="DOWN" ;;
    esac
    rm -f "$HDR" "$BODY" "$ERR"
    break
  fi

  # 等待策略：优先服从 Retry-After，否则指数退避 5/10/20s
  if [ -n "${ra_s:-}" ]; then
    wait_s=$ra_s
    [ "$wait_s" -gt "$RETRY_AFTER_CAP" ] && wait_s=$RETRY_AFTER_CAP
    why="Retry-After=${ra_s}s"
  else
    wait_s=$(( 5 * (1 << (i - 1)) ))
    [ "$wait_s" -gt 20 ] && wait_s=20
    why="退避"
  fi
  remaining=$(( BUDGET - ( $(date +%s) - START ) ))
  [ "$wait_s" -gt "$remaining" ] && wait_s=$remaining
  if [ "$wait_s" -gt 0 ]; then
    log "等待 ${wait_s}s 后重试（依据：${why}）"
    sleep "$wait_s"
  fi
  rm -f "$HDR" "$BODY" "$ERR"
done

[ -z "$verdict" ] && verdict="DOWN"

END=$(date +%s); total=$(( END - START ))
ok=0
if [ "$verdict" = "UP" ] || [ "$verdict" = "RECOVERED" ]; then ok=1; fi

cat >"$RESULT_FILE" <<EOF
{
  "timestamp": "$(iso_now)",
  "target": "$TARGET_URL",
  "verdict": "$verdict",
  "ok": $ok,
  "http_code": "$code",
  "attempts": $attempts,
  "wake_seconds": $wake_s,
  "total_seconds": $total,
  "runner": "${RUNNER_NAME:-local}",
  "run_id": "${GITHUB_RUN_ID:-local}"
}
EOF

log "verdict=$verdict ok=$ok attempts=$attempts wake=${wake_s}s total=${total}s"

# ---- 运行摘要 -------------------------------------------------------------
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### keepalive 探测"
    echo ""
    echo "| 项目 | 值 |"
    echo "|---|---|"
    echo "| 目标 | \`$TARGET_URL\` |"
    echo "| 结论 | **$verdict** |"
    echo "| 最后 HTTP | \`$code\` |"
    echo "| 尝试次数 | $attempts |"
    echo "| 冷启动唤醒耗时 | ${wake_s}s |"
    echo "| 总耗时 | ${total}s |"
    echo ""
    echo "| # | HTTP | 判定 | TTFB | Retry-After |"
    echo "|---|---|---|---|---|"
    printf '%s' "$ATTEMPTS_TSV" | while IFS='|' read -r a b c d e; do
      [ -z "$a" ] && continue
      echo "| $a | $b | $c | ${d}s | $e |"
    done
  } >>"$GITHUB_STEP_SUMMARY"
fi

# ---- 失败时生成告警正文 ---------------------------------------------------
if [ "$ok" = "0" ]; then
  cat >"$ALERT_FILE" <<EOF
**保活探测失败**

| 项目 | 值 |
|---|---|
| 时间 (UTC) | $(iso_now) |
| 目标 | \`$TARGET_URL\` |
| 结论 | \`$verdict\` |
| 最后 HTTP | \`$code\` |
| 尝试次数 | $attempts |
| 总耗时 | ${total}s |

最近日志：

\`\`\`
$(tail -n 20 "$LOG_FILE")
\`\`\`

运行记录：${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-OWNER/REPO}/actions/runs/${GITHUB_RUN_ID:-0}
EOF
  exit 1
fi

exit 0
