#!/usr/bin/env bash
# ============================================================================
# entrypoint.sh — 无 Nginx、无 supervisord
# 进程: envd(常驻) + Xvnc + Chromium + sandbox-proxy(三通道单进程) + playwright-mcp
# 端口: 6080 noVNC / 9222 CDP / 8931 MCP / 49983 envd
#
# 鉴权（唯一方式）：URL 路径首段 = ACCESS_KEY
#   noVNC http://host:6080/<KEY>/        （WS: /<KEY>/websockify）
#   CDP   http://host:9222/<KEY>/json/version
#   MCP   http://host:8931/<KEY>/mcp
# ============================================================================
set -uo pipefail

export NODE_PATH=/usr/local/lib/node_modules
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

die() { echo "[entrypoint] FATAL: $*" >&2; exit 78; }

# ---- AgentKit MicroVM 不继承 Dockerfile ENV，全部给默认值兜底 ----
export DISPLAY="${DISPLAY:-:99}"
export SCREEN_WIDTH="${SCREEN_WIDTH:-1920}"
export SCREEN_HEIGHT="${SCREEN_HEIGHT:-1080}"
export SCREEN_DEPTH="${SCREEN_DEPTH:-24}"
export VNC_PORT="${VNC_PORT:-5900}"
export NOVNC_PORT="${NOVNC_PORT:-6080}"
export CDP_PORT="${CDP_PORT:-9222}"
export MCP_PORT="${MCP_PORT:-8931}"
export TZ="${TZ:-Asia/Shanghai}"
export CDP_WS_PROTO="${CDP_WS_PROTO:-}"

# ---- Key：绝不使用固定默认值；未配置则生成一次性随机 Key ----
# 路径式鉴权要求 Key 不含 / ? # 空格等字符，长度 8-128。
ACCESS_KEY="${ACCESS_KEY:-${VNC_PASSWORD:-}}"
if [ -z "$ACCESS_KEY" ]; then
  ACCESS_KEY="$(node -e 'process.stdout.write(require("crypto").randomBytes(24).toString("base64url"))')"
  echo "[entrypoint] WARNING: 未设置 ACCESS_KEY，已生成一次性随机 Key: $ACCESS_KEY"
  echo "[entrypoint] WARNING: 生产环境必须通过环境变量显式设置 ACCESS_KEY"
fi
if [[ ! "$ACCESS_KEY" =~ ^[A-Za-z0-9._~-]{8,128}$ ]]; then
  die "ACCESS_KEY 必须是 8-128 位 [A-Za-z0-9._~-]（不能含 / ? # 空格等字符）"
fi
export ACCESS_KEY

rm -f "/tmp/.X${DISPLAY#:}-lock" "/tmp/.X11-unix/X${DISPLAY#:}" /tmp/.X99-lock /tmp/.X11-unix/X99
mkdir -p /run/dbus /root/chromium-profile
dbus-uuidgen > /var/lib/dbus/machine-id 2>/dev/null || true

echo "========================================================================="
echo " Browser Sandbox (no nginx / no supervisord)"
echo " envd   : :49983 (resident)"
echo " noVNC  : :6080/<KEY>/"
echo " CDP    : :9222/<KEY>/json/version"
echo " MCP    : :8931/<KEY>/mcp"
echo "========================================================================="

# ---- 0. envd 最先启动（AgentKit 常驻管理服务），起不来直接失败 ----
/usr/local/bin/envd -port 49983 -isnotfc &
ENVD_PID=$!
sleep 0.5
kill -0 "$ENVD_PID" 2>/dev/null || die "envd 启动失败"
echo "[entrypoint] envd started pid=$ENVD_PID"

# ---- 1. TigerVNC（崩溃自动拉起，每次启动前清理残留锁）----
run_xvnc() {
    while true; do
        rm -f "/tmp/.X${DISPLAY#:}-lock" "/tmp/.X11-unix/X${DISPLAY#:}" 2>/dev/null
        Xvnc "${DISPLAY}" \
            -geometry "${SCREEN_WIDTH}x${SCREEN_HEIGHT}" \
            -depth "${SCREEN_DEPTH}" \
            -rfbport "${VNC_PORT}" \
            -localhost -SecurityTypes None -AlwaysShared \
            -AcceptPointerEvents -AcceptKeyEvents
        echo "[entrypoint] Xvnc exited, restart in 1s"
        sleep 1
    done
}
run_xvnc &

X11_READY=0
for _ in $(seq 1 50); do
    if [ -S "/tmp/.X11-unix/X${DISPLAY#:}" ]; then X11_READY=1; break; fi
    sleep 0.2
done
[ "$X11_READY" = 1 ] || die "Xvnc 10 秒内未就绪"
echo "[entrypoint] X11 ready"

# ---- 2. 剪贴板同步（可选组件，缺失不影响启动）----
if command -v vncconfig >/dev/null 2>&1; then vncconfig -nowin & fi

# ---- 3. Chromium（崩溃自动拉起）----
run_chromium() {
    while true; do
        chromium --no-sandbox --disable-dev-shm-usage --disable-gpu \
            --disable-crash-reporter --disk-cache-size=52428800 \
            --no-first-run --disable-infobars --disable-session-crashed-bubble \
            --lang=zh-CN --window-position=0,0 \
            --window-size="${SCREEN_WIDTH},${SCREEN_HEIGHT}" --start-maximized \
            --user-data-dir=/root/chromium-profile \
            --remote-debugging-address=127.0.0.1 --remote-debugging-port=9223 \
            about:blank
        echo "[entrypoint] chromium exited, restart in 1s"
        sleep 1
    done
}
run_chromium &

# ---- 4. 三通道统一入口（单进程：noVNC 6080 + CDP 9222 + MCP 8931）----
# 合并前是 websockify + 2×auth-proxy 三个 node 进程，各加载一份 85MB 的 node；
# 合并后只有一份，省内存也省启动时间。
run_loop() {   # $1=名称，其余为要执行的命令
    local name=$1; shift
    while true; do
        "$@"
        echo "[entrypoint] $name exited, restart in 1s"
        sleep 1
    done
}

run_loop sandbox-proxy node /usr/local/bin/sandbox-proxy.js &

# ---- 6. Playwright MCP（回环 8932）----
run_loop playwright-mcp node /usr/local/lib/node_modules/@playwright/mcp/cli.js \
    --host 127.0.0.1 --port 8932 --cdp-endpoint "http://127.0.0.1:9223" --shared-browser-context &

echo "[entrypoint] all background services launched"

# ---- 常驻等待：envd 退出才触发容器退出 ----
wait "$ENVD_PID"
CODE=$?
echo "[entrypoint] envd exited code=$CODE, shutting down"
kill 0 2>/dev/null
exit $CODE
