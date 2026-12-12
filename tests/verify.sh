#!/usr/bin/env bash
# ============================================================================
# verify.sh —— 镜像功能与安全回归验证
# 用法: ./tests/verify.sh <image-tag> [ACCESS_KEY]
# 覆盖: 体积 / 四端口 / 路径式鉴权 / noVNC WS 鉴权 / 路径穿越 / WS 重写 / 渲染 / 字形
# ============================================================================
set -uo pipefail

IMAGE="${1:-browser-sandbox-slim:extreme}"
KEY="${2:-extreme-slim-key-2026}"
NAME="slim-verify-$$"
PASS=0
FAIL=0

ok()   { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
info() { echo "  [INFO] $1"; }
code() { curl -s -o /dev/null -w "%{http_code}" --max-time 6 "$1" 2>/dev/null; }

echo "========================================================"
echo " 功能与安全回归验证  image=$IMAGE"
echo "========================================================"

echo
echo "--- 0. 镜像体积（三口径）---"
docker images "$IMAGE" --format "  DISK(块对齐)={{.Size}}"
CONTAINER_ID=$(docker create "$IMAGE" 2>/dev/null)
if [ -n "$CONTAINER_ID" ]; then
  ROOTFS_BYTES=$(docker export "$CONTAINER_ID" 2>/dev/null | wc -c | tr -d ' ')
  GZ_BYTES=$(docker export "$CONTAINER_ID" 2>/dev/null | gzip -c | wc -c | tr -d ' ')
  docker rm -f "$CONTAINER_ID" >/dev/null 2>&1
  info "解包 rootfs      : $((ROOTFS_BYTES/1024/1024)) MB"
  info "rootfs + gzip    : $((GZ_BYTES/1024/1024)) MB"
fi
SAVE_BYTES=$(docker save "$IMAGE" 2>/dev/null | gzip -c | wc -c | tr -d ' ')
info "镜像压缩包(发布) : $((SAVE_BYTES/1024/1024)) MB"

echo
echo "--- 1. 启动容器 ---"
docker rm -f "$NAME" >/dev/null 2>&1
docker run -d --name "$NAME" --shm-size=2gb \
  -p 16080:6080 -p 19222:9222 -p 18931:8931 -p 14983:49983 \
  -e ACCESS_KEY="$KEY" \
  "$IMAGE" >/dev/null || { bad "容器启动失败"; exit 1; }
ok "容器已启动"

echo
echo "--- 2. 等待服务就绪（CDP 200 且 MCP 上游可达）---"
# playwright-mcp 启动比 CDP 慢，只等 CDP 会偶发在 MCP 未监听时打到 502
CDP_OK=000; MCP_OK=000
for i in $(seq 1 40); do
  CDP_OK=$(code "http://127.0.0.1:19222/$KEY/json/version")
  MCP_OK=$(code "http://127.0.0.1:18931/$KEY/mcp")
  [ "$CDP_OK" = "200" ] && [ "$MCP_OK" != "502" ] && [ "$MCP_OK" != "000" ] && break
  sleep 1
done
info "等待 $i 秒后 CDP=$CDP_OK MCP=$MCP_OK（MCP 就绪判据：非 502/000）"

echo
echo "--- 3. CDP / MCP 路径式鉴权（唯一方式）---"
C=$(code "http://127.0.0.1:19222/json/version")
[ "$C" = "403" ] && ok "CDP 无 Key 返回 403" || bad "CDP 无 Key 返回 $C（期望 403）"

C=$(code "http://127.0.0.1:19222/wrongkey123/json/version")
[ "$C" = "403" ] && ok "CDP 错误 Key 返回 403" || bad "CDP 错误 Key 返回 $C（期望 403）"

C=$(code "http://127.0.0.1:19222/$KEY/json/version")
[ "$C" = "200" ] && ok "CDP 正确 Key 返回 200" || bad "CDP 正确 Key 返回 $C"

C=$(code "http://127.0.0.1:19222/json/version?key=$KEY")
[ "$C" = "403" ] && ok "CDP query 方式已移除（?key= 返回 403）" || bad "CDP query 方式仍可用，返回 $C"

C=$(code "http://127.0.0.1:18931/mcp")
[ "$C" = "403" ] && ok "MCP 无 Key 返回 403" || bad "MCP 无 Key 返回 $C（期望 403）"

C=$(code "http://127.0.0.1:18931/$KEY/mcp")
case "$C" in 200|400|406) ok "MCP 正确 Key 返回 $C" ;; *) bad "MCP 正确 Key 返回 $C" ;; esac

C=$(code "http://127.0.0.1:18931/mcp?key=$KEY")
[ "$C" = "403" ] && ok "MCP query 方式已移除（?key= 返回 403）" || bad "MCP query 方式仍可用，返回 $C"

C=$(code "http://127.0.0.1:14983/")
case "$C" in 200|404) ok "envd :49983 存活 ($C)" ;; *) bad "envd :49983 返回 $C" ;; esac

echo
echo "--- 4. noVNC 入口与静态资源 ---"
C=$(code "http://127.0.0.1:16080/")
[ "$C" = "401" ] && ok "根路径无 Key 返回 401 并给出提示" || bad "根路径返回 $C（期望 401）"

C=$(code "http://127.0.0.1:16080/vnc.html")
[ "$C" = "200" ] && ok "noVNC 静态页免鉴权可加载（前端代码不含敏感信息）" || bad "noVNC 静态页返回 $C"

C=$(code "http://127.0.0.1:16080/index.html")
[ "$C" = "200" ] && ok "index.html 符号链接有效（无断链）" || bad "index.html 返回 $C（符号链接可能断了）"

LOC=$(curl -s -o /dev/null -w "%{redirect_url}" --max-time 6 "http://127.0.0.1:16080/$KEY/" 2>/dev/null)
info "带 Key 入口跳转: $LOC"
case "$LOC" in
  *"autoconnect=true"*"path=$KEY%2Fwebsockify"*) ok "带 Key 入口 302，WS 路径指向 /$KEY/websockify" ;;
  *) bad "带 Key 入口跳转不正确: $LOC" ;;
esac

C=$(curl -s -o /dev/null -w "%{http_code}" --path-as-is --max-time 6 \
     "http://127.0.0.1:16080/../../etc/passwd" 2>/dev/null)
case "$C" in 403|404) ok "静态目录穿越被拦截 ($C)" ;; *) bad "静态目录穿越返回 $C（期望 403/404）" ;; esac

C=$(curl -s -o /dev/null -w "%{http_code}" --path-as-is --max-time 6 \
     "http://127.0.0.1:16080/..%2f..%2fetc%2fpasswd" 2>/dev/null)
case "$C" in 403|404) ok "编码后的目录穿越被拦截 ($C)" ;; *) bad "编码目录穿越返回 $C（期望 403/404）" ;; esac

echo
echo "--- 5. noVNC WebSocket 鉴权（唯一控制通道）---"
cat > /tmp/slim-ws-test.js <<'JSEOF'
const WebSocket = require('ws');
const KEY = process.argv[2];
const out = [];

function probe(path, expectOpen) {
  return new Promise((resolve) => {
    const ws = new WebSocket(`ws://127.0.0.1:6080${path}`, ['binary']);
    let done = false;
    const finish = (ok, note) => {
      if (done) return; done = true;
      out.push(`${ok ? 'PASS' : 'FAIL'} ${path} (${note})`);
      try { ws.terminate(); } catch {}
      resolve();
    };
    ws.on('open', () => {
      if (!expectOpen) return finish(false, '不应建立连接却连上了');
      ws.once('message', (d) => finish(d.toString().startsWith('RFB'), `收到 ${d.toString().slice(0, 11)}`));
      setTimeout(() => finish(false, '未收到 RFB 握手'), 3000);
    });
    ws.on('unexpected-response', (req, res) => finish(!expectOpen && res.statusCode === 403, `HTTP ${res.statusCode}`));
    ws.on('error', (e) => finish(!expectOpen, e.message));
    setTimeout(() => finish(false, '超时'), 5000);
  });
}

(async () => {
  await probe('/websockify', false);
  await probe(`/${KEY}/websockify`, true);
  console.log(out.join('\n'));
  process.exit(out.every((l) => l.startsWith('PASS')) ? 0 : 1);
})();
JSEOF
docker cp /tmp/slim-ws-test.js "$NAME:/tmp/slim-ws-test.js" >/dev/null 2>&1
WS_OUT=$(docker exec "$NAME" timeout 30 node /tmp/slim-ws-test.js "$KEY" 2>&1)
echo "$WS_OUT" | sed 's/^/  | /'
if echo "$WS_OUT" | grep -q "PASS /websockify"; then
  ok "无 Key 的 WS 升级被拒绝"
else
  bad "无 Key 的 WS 升级未被拒绝"
fi
if echo "$WS_OUT" | grep -q "PASS /$KEY/websockify"; then
  ok "带 Key 的 WS 升级成功并收到 RFB 握手"
else
  bad "带 Key 的 WS 升级失败"
fi

echo
echo "--- 6. CDP webSocketDebuggerUrl 重写 ---"
WS_URL=$(curl -s "http://127.0.0.1:19222/$KEY/json/version" 2>/dev/null | grep -o '"webSocketDebuggerUrl":"[^"]*"' | head -1)
info "WS URL: $WS_URL"
case "$WS_URL" in
  *"/$KEY/devtools"*) ok "WS 地址已重写为带 Key 的外部地址" ;;
  *) bad "WS 地址未正确重写: $WS_URL" ;;
esac

echo
echo "--- 7. 真实渲染（容器内 node + ws 走 CDP）---"
cat > /tmp/slim-render.js <<'JSEOF'
const http = require('http');
const WebSocket = require('ws');

const getJSON = p => new Promise((res, rej) => {
  http.get('http://127.0.0.1:9223' + p, r => {
    let d = ''; r.on('data', c => d += c);
    r.on('end', () => { try { res(JSON.parse(d)); } catch (e) { rej(e); } });
  }).on('error', rej);
});

(async () => {
  const list = await getJSON('/json/list');
  const page = list.find(t => t.type === 'page');
  if (!page) { console.log('FAIL no page target'); process.exit(1); }

  const ws = new WebSocket(page.webSocketDebuggerUrl);
  let id = 0; const pending = new Map();
  const send = (method, params = {}) => new Promise((res, rej) => {
    const i = ++id; pending.set(i, { res, rej });
    ws.send(JSON.stringify({ id: i, method, params }));
  });
  ws.on('message', m => {
    const msg = JSON.parse(m);
    if (msg.id && pending.has(msg.id)) {
      const { res, rej } = pending.get(msg.id); pending.delete(msg.id);
      msg.error ? rej(new Error(msg.error.message)) : res(msg.result);
    }
  });
  await new Promise((res, rej) => { ws.on('open', res); ws.on('error', rej); });

  await send('Page.enable');
  await send('Page.navigate', { url: "data:text/html;charset=utf-8,<html><body style='background:%231a73e8;color:%23fff;font-size:48px;font-family:sans-serif'><h1>SLIM-RENDER-OK</h1><p>中文渲染测试 12345</p></body></html>" });
  await new Promise(r => setTimeout(r, 1500));

  const text = (await send('Runtime.evaluate', {
    expression: 'document.body.innerText', returnByValue: true })).result.value;

  // 字形检测：画「中」与缺字符 U+FFFF，比对像素量，不同即说明有真实中文字形
  const glyph = (await send('Runtime.evaluate', {
    expression: `(() => {
      const c = document.createElement('canvas'); c.width = 64; c.height = 64;
      const g = c.getContext('2d');
      const draw = ch => { g.clearRect(0,0,64,64); g.font = '32px sans-serif'; g.fillStyle = '#000';
        g.fillText(ch, 8, 44); const d = g.getImageData(0,0,64,64).data; let s = 0;
        for (let i = 3; i < d.length; i += 4) s += d[i]; return s; };
      return JSON.stringify({ zhong: draw('中'), tofu: draw('\\uFFFF'), latin: draw('A') });
    })()`, returnByValue: true })).result.value;

  const shot = await send('Page.captureScreenshot', { format: 'png' });
  console.log('TEXT ' + JSON.stringify((text || '').slice(0, 60)));
  console.log('GLYPH ' + glyph);
  console.log('SHOT ' + Buffer.from(shot.data, 'base64').length);
  ws.close();
  process.exit(0);
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
JSEOF

docker cp /tmp/slim-render.js "$NAME:/tmp/slim-render.js" >/dev/null 2>&1
RENDER=$(docker exec "$NAME" timeout 45 node /tmp/slim-render.js 2>&1)
echo "$RENDER" | sed 's/^/  | /'

if echo "$RENDER" | grep -q "SLIM-RENDER-OK" && echo "$RENDER" | grep -q "中文渲染测试"; then
  ok "页面导航 + DOM 文本正常"
else
  bad "页面渲染失败"
fi

ZH=$(echo "$RENDER" | grep '^GLYPH' | sed 's/.*"zhong":\([0-9]*\).*/\1/')
TF=$(echo "$RENDER" | grep '^GLYPH' | sed 's/.*"tofu":\([0-9]*\).*/\1/')
if [ -n "$ZH" ] && [ -n "$TF" ] && [ "$ZH" -gt 0 ] && [ "$ZH" != "$TF" ]; then
  ok "中文字形真实渲染（非豆腐块）zhong=$ZH tofu=$TF"
else
  bad "中文字形异常 zhong=${ZH:-?} tofu=${TF:-?}"
fi

SHOT=$(echo "$RENDER" | grep '^SHOT' | awk '{print $2}')
if [ -n "$SHOT" ] && [ "$SHOT" -gt 5000 ]; then
  ok "截图已生成 (${SHOT} bytes)"
else
  bad "截图异常 (${SHOT:-0} bytes)"
fi

echo
echo "--- 8. 进程存活（扫 /proc，镜像内无 ps）---"
PROC_LIST=$(docker exec "$NAME" sh -c 'for p in /proc/[0-9]*; do tr "\0" " " < "$p/cmdline" 2>/dev/null; echo; done' 2>/dev/null)
echo "$PROC_LIST" | grep -oE "(Xvnc|/usr/lib/chromium/chromium|sandbox-proxy\.js|cli\.js|envd)" | sort | uniq -c | sed 's/^/  [INFO] /'
SRV_COUNT=$(echo "$PROC_LIST" | grep -cE "Xvnc|chromium|sandbox-proxy|envd")
[ "$SRV_COUNT" -ge 5 ] && ok "核心进程数=$SRV_COUNT" || bad "核心进程数不足: $SRV_COUNT"

echo
echo "--- 9. 非法 Key 快速失败 ---"
docker rm -f "$NAME-badkey" >/dev/null 2>&1
docker run -d --name "$NAME-badkey" -e ACCESS_KEY='bad key/with?chars' "$IMAGE" >/dev/null 2>&1
sleep 4
BAD_STATE=$(docker inspect "$NAME-badkey" --format '{{.State.Status}} exit={{.State.ExitCode}}' 2>/dev/null)
BAD_LOG=$(docker logs "$NAME-badkey" 2>&1 | grep -c "FATAL")
docker rm -f "$NAME-badkey" >/dev/null 2>&1
case "$BAD_STATE" in
  *"exit=78"*) ok "非法 Key 直接退出（$BAD_STATE）" ;;
  *) bad "非法 Key 未快速失败（$BAD_STATE）" ;;
esac
[ "$BAD_LOG" -ge 1 ] && ok "退出前打印了明确的 FATAL 原因" || bad "未打印 FATAL 原因"

echo
echo "========================================================"
echo " 结果: PASS=$PASS  FAIL=$FAIL"
echo "========================================================"
[ "$FAIL" -eq 0 ] && echo " 全部通过 ✓" || echo " 存在失败项 ✗"
echo " 容器保留: $NAME（可 docker logs / docker exec 排查）"
exit "$FAIL"
