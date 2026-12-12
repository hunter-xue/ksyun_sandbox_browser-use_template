#!/usr/bin/env bash
# ============================================================================
# squash-image.sh — 把多层镜像摊平为单层，让 gzip 对整个 rootfs 一次性压缩
#
# 背景：docker save 里每层是独立 gzip blob，层与层之间没有跨层压缩。
#      实测 v2 镜像：分层 gzip = 250MB，整个 rootfs 一次 gzip = 232MB（-7%）。
#      摊平后如再用 xz/zstd 压缩 tar，还能进一步到 ~170-190MB（视交付通道）。
#
# 用法：
#   ./tools/squash-image.sh <源镜像> [输出标签]
#   例：./tools/squash-image.sh browser-sandbox-slim:v2 browser-sandbox-slim:v2-squashed
#
# 原理：docker export（导出合并 rootfs）→ docker import（导入为单层）
#      Config 元数据（ENV/ENTRYPOINT/EXPOSE/CMD/WORKDIR/USER/LABEL）
#      从源镜像 inspect 提取后用 --change 还原。
#
# 注意：export/import 会丢失原镜像的层历史（这正是 squash 的目的），
#      也会丢失原镜像的 build cache 关联；单层镜像重建时不复用旧层缓存。
# ============================================================================
set -euo pipefail

SRC="${1:?用法: $0 <源镜像> [输出标签]}"
DST="${2:-${SRC}-squashed}"

log() { echo "[squash] $*"; }

# ---- 1. 提取源镜像 Config ----
CONFIG=$(docker inspect "$SRC" --format '{{json .Config}}')

CHANGES=()
# ENV（转成 KEY="VAL" 形式）
ENV_LINES=$(echo "$CONFIG" | python3 -c '
import json, sys, shlex
cfg = json.load(sys.stdin)
parts = []
for kv in cfg.get("Env") or []:
    k, _, v = kv.partition("=")
    parts.append(k + "=" + shlex.quote(v))
print("\n".join(parts))
')
if [ -n "$ENV_LINES" ]; then
  # 每个 ENV 单独一条 --change（避开值里带空格/引号时的拼接问题）
  while IFS= read -r line; do
    [ -n "$line" ] && CHANGES+=("--change" "ENV $line")
  done <<< "$ENV_LINES"
fi

# EXPOSE
EXPOSES=$(echo "$CONFIG" | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
print(" ".join(sorted(cfg.get("ExposedPorts") or {})))
')
[ -n "$EXPOSES" ] && CHANGES+=("--change" "EXPOSE $EXPOSES")

# ENTRYPOINT / CMD / WORKDIR / USER / STOPSIGNAL
# ENTRYPOINT/CMD 必须用 JSON exec 形式还原（shell 形式会多套一层 /bin/sh -c，
# tini 就不再是 PID 1，信号转发与僵尸回收语义会变）
JSON_FIELDS=$(echo "$CONFIG" | python3 -c '
import json, sys, shlex
cfg = json.load(sys.stdin)
out = []
for key, instr in [("Entrypoint","ENTRYPOINT"), ("Cmd","CMD")]:
    v = cfg.get(key)
    if v:
        out.append(instr + " " + json.dumps(v))
for key, instr in [("WorkingDir","WORKDIR"), ("User","USER"), ("StopSignal","STOPSIGNAL")]:
    v = cfg.get(key)
    if v:
        out.append(instr + " " + shlex.quote(v))
labels = cfg.get("Labels") or {}
for k, v in labels.items():
    out.append("LABEL " + shlex.quote(k) + "=" + shlex.quote(v))
print("\n".join(out))
')
if [ -n "$JSON_FIELDS" ]; then
  while IFS= read -r line; do
    [ -n "$line" ] && CHANGES+=("--change" "$line")
  done <<< "$JSON_FIELDS"
fi

log "源镜像: $SRC"
log "输出:   $DST"

# ---- 2. export → import（单层）----
log "摊平 rootfs 中……"
CID=$(docker create "$SRC")
trap 'docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT

docker export "$CID" | docker import "${CHANGES[@]}" - "$DST" >/dev/null
docker rm -f "$CID" >/dev/null 2>&1 || true
trap - EXIT

# ---- 3. 校验：层数必须是 1 ----
LAYERS=$(docker inspect "$DST" --format '{{len .RootFS.Layers}}')
if [ "$LAYERS" != "1" ]; then
  echo "[squash] FATAL: 输出镜像层数=$LAYERS（应为 1）" >&2
  exit 1
fi

# ---- 4. 对比体积 ----
report() {
  local img=$1
  local disk save
  disk=$(docker images "$img" --format '{{.Size}}')
  save=$(docker save "$img" | gzip -c | wc -c | awk '{printf "%.1fMB", $1/1048576}')
  printf "  %-40s DISK=%-8s 发布包(gzip)=%s\n" "$img" "$disk" "$save"
}
log "体积对比（DISK / docker save + gzip）："
report "$SRC"
report "$DST"

log "完成。验证：./tests/verify.sh $DST <ACCESS_KEY>"
