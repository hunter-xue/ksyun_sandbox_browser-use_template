#!/usr/bin/env bash
# ============================================================================
# security-audit.sh — 攻击面实测（修复前后各跑一遍做对照）
# 用法: ./security-audit.sh <host:ports> <KEY>
#   例: ./security-audit.sh 127.0.0.1:16080,19222,18931 audit-key-12345
# ============================================================================
set -u
P="$1"  # "HOST:NOVNC,CDP,MCP"
KEY="$2"
H="${P%%:*}"
PORTS="${P#*:}"
NV=$(echo "$PORTS" | cut -d, -f1)
CD=$(echo "$PORTS" | cut -d, -f2)
MC=$(echo "$PORTS" | cut -d, -f3)

pass=0; fail=0
ok()   { echo "  [SAFE] $*"; pass=$((pass+1)); }
bad()  { echo "  [VULN] $*"; fail=$((fail+1)); }
info() { echo "  [INFO] $*"; }

code() { curl -s -o /dev/null -w "%{http_code}" --max-time 5 "$@" 2>/dev/null; }

echo "========================================================"
echo " 安全审计  target=$H  novnc=$NV cdp=$CD mcp=$MC"
echo "========================================================"

echo
echo "--- A. noVNC 静态目录穿越 ---"
for p in "/../../etc/passwd" "/..%2f..%2fetc/passwd" "/%2e%2e/%2e%2e/etc/passwd" "/..%252f..%252fetc/passwd" "/vnc.html/../../../etc/passwd"; do
  C=$(code "http://$H:$NV$p")
  if [ "$C" = "200" ]; then bad "穿越成功: $p ($C)"; else ok "穿越被拦: $p ($C)"; fi
done

echo
echo "--- B. noVNC WebSocket 鉴权绕过尝试 ---"
ws_probe() {  # 期望 403；101 表示绕过成功
  curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Connection: Upgrade" -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    "http://$H:$NV$1" 2>/dev/null
}
for p in "/websockify" "/$KEY/Websockify" "/$KEY/websockify/extra" "/$KEY/websockify%00" "/%2f$KEY/websockify" "/..%2f$KEY/websockify"; do
  C=$(ws_probe "$p")
  if [ "$C" = "101" ]; then bad "WS 绕过成功: $p ($C)"; else ok "WS 被拦: $p ($C)"; fi
done
C=$(ws_probe "/$KEY/websockify")
[ "$C" = "101" ] && ok "合法 WS 路径可升级 ($C)" || info "合法 WS 路径状态 $C（代理场景下可能被网关终止）"

echo
echo "--- C. CDP Host 头注入（WS URL 重写 + 缓存投毒）---"
C_BODY=$(curl -s -D /tmp/sec-audit-hdrs --max-time 5 -H "Host: evil.example" "http://$H:$CD/$KEY/json/version" 2>/dev/null)
if echo "$C_BODY" | grep -q "evil.example"; then
  if grep -qi "cache-control: *no-store" /tmp/sec-audit-hdrs 2>/dev/null; then
    ok "Host 被重写进 URL 但响应带 no-store（缓存投毒路径已阻断；如需确定性 Host 用 CDP_PUBLIC_HOST）"
  else
    bad "Host 注入生效且无 no-store：webSocketDebuggerUrl 可被缓存投毒 → Key 随连接泄露"
    echo "$C_BODY" | head -c 160
  fi
else
  ok "Host 注入无效（CDP_PUBLIC_HOST 生效，重写未跟随攻击者 Host）"
fi

echo
echo "--- D. 危险 HTTP 方法 ---"
C=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -X TRACE "http://$H:$CD/$KEY/json/version" 2>/dev/null)
if [ "$C" = "405" ] || [ "$C" = "403" ] || [ "$C" = "501" ]; then ok "TRACE 处理: $C"; else info "TRACE 状态: $C（转发给上游，建议 405）"; fi
C=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -X CONNECT "http://$H:$CD/$KEY/json/version" 2>/dev/null)
if [ "$C" = "405" ] || [ "$C" = "403" ] || [ "$C" = "501" ]; then ok "CONNECT 处理: $C"; else info "CONNECT 状态: $C"; fi

echo
echo "--- E. 超大请求体（2MB 上限）---"
C=$(dd if=/dev/zero bs=1M count=4 2>/dev/null | curl -s -o /dev/null -w "%{http_code}" --max-time 8 \
  -X POST --data-binary @- "http://$H:$MC/$KEY/mcp" 2>/dev/null)
if [ "$C" = "000" ] || [ "$C" = "413" ] || [ "$C" = "400" ]; then ok "超大 body 被拒/断连 ($C)"; else bad "超大 body 返回 $C"; fi

echo
echo "--- F. 错误 Key 暴力破解限速（连续 40 次错 Key，阈值默认 30）---"
C429=0; C403=0
for i in $(seq 1 40); do
  C=$(code "http://$H:$CD/wrongkey$i/json/version")
  [ "$C" = "429" ] && C429=$((C429+1))
  [ "$C" = "403" ] && C403=$((C403+1))
done
if [ "$C429" -gt 0 ]; then ok "有限速（429×$C429, 403×$C403）"; else bad "无暴力破解限速（40 次全 403×$C403，可无限重试）"; fi

echo
echo "--- G. 响应头加固 ---"
HDRS=$(curl -s -D - -o /dev/null --max-time 5 "http://$H:$NV/" 2>/dev/null)
if echo "$HDRS" | grep -qi "x-content-type-options"; then ok "有 X-Content-Type-Options"; else bad "缺 X-Content-Type-Options: nosniff"; fi
if echo "$HDRS" | grep -qi "^server:"; then info "暴露 Server 头: $(echo "$HDRS" | grep -i '^server:')"; else ok "未暴露 Server 头"; fi
if echo "$HDRS" | grep -qi "cache-control: no-store"; then ok "错误响应带 no-store"; else info "错误响应无 no-store"; fi

echo
echo "--- H. 鉴权旁路探测 ---"
C=$(code -H "Authorization: Bearer $KEY" "http://$H:$CD/json/version")
if [ "$C" = "403" ]; then ok "Authorization 头旁路无效（403）"; else info "Authorization 头返回 $C"; fi
C=$(code "http://$H:$CD//$KEY/json/version")
if [ "$C" = "200" ]; then info "双斜杠路径返回 200（与正常路径等价）"; else ok "双斜杠: $C"; fi
C=$(code "http://$H:$CD/./$KEY/json/version")
if [ "$C" = "200" ]; then bad "/./KEY 形式绕过验证前标准化（200）"; else ok "/./KEY 路径: $C"; fi

echo
echo "========================================================"
echo " 结果: SAFE=$pass  VULN=$fail"
echo "========================================================"
