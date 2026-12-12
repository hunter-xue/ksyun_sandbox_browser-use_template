# 浏览器沙箱镜像（AgentKit 版）

面向 AI Agent 的轻量远程浏览器沙箱：容器内运行 Chromium 浏览器，可通过 **noVNC** 实时查看并手动操作，通过 **Chrome CDP** 和 **Playwright MCP** 远程操控浏览器，支撑 browser-use 场景。内置 **envd** 平台服务，面向 **金山云 AgentKit** 沙箱平台（MicroVM）优化。

> **基于开源项目二次开发**
>
> 本项目基于 [hunter-xue/ksyun_sandbox_browser-use_template](https://github.com/hunter-xue/ksyun_sandbox_browser-use_template) 改造。
>
> 原始方案为「Debian + XFCE 桌面 + Nginx + supervisord」架构（~2.6 GB），本项目在其基础上完成了**大幅体积精简**与 **AgentKit MicroVM 环境适配**，精简手段与对比详见下文「体积」与「与原始方案的差异」章节。

---

## 功能特性

- 🌐 **noVNC 远程桌面**：浏览器访问 `/<KEY>/` 打开即自动连接，实时查看并手动操作；VNC WebSocket 强制 Key 鉴权
- 🎭 **Chrome CDP 接入**：Chromium 常驻运行，开放 CDP 调试端口，Playwright 等工具可远程操控
- 🤖 **Playwright MCP**：官方 `@playwright/mcp` 以 streamable HTTP 发布，AI Agent 可直接调用，与 CDP 共享浏览器登录态
- 🔐 **统一路径式鉴权**：三条通道（noVNC / CDP / MCP）唯一鉴权方式为 URL 路径首段携带 Key，无 Key 或 Key 错误一律 `403`；Key 比较使用 `crypto.timingSafeEqual` 防时序侧信道
- 🔄 **服务自愈**：所有服务崩溃自动拉起，`envd` 常驻保活；入口 `set -uo pipefail` fail-fast（envd 起不来 / X11 超时 / Key 格式非法直接退出并打印原因）
- 🔧 **envd 平台服务**：静态编译二进制（UPX 压缩），随容器启动，AgentKit 通过它管理沙箱生命周期
- 📦 **体积精简**：镜像压缩包约 **250 MB**，解包 rootfs 约 **556 MB**（`docker images` 磁盘占用约 905 MB，口径不同，详见「体积」章节）
- ⚡ **启动快、内存低**：容器启动到 CDP 就绪约 **1.5 秒**，常驻内存约 **290 MiB**

## 架构

```
tini (PID 1)
  └── entrypoint.sh
        ├── envd (常驻, 49983)         ← AgentKit 管理服务（UPX 压缩）
        ├── Xvnc (崩溃自动拉起)          ← 虚拟 X Server + VNC（UPX 压缩）
        ├── vncconfig                   ← 剪贴板同步
        ├── Chromium (崩溃自动拉起)      ← CDP 监听 127.0.0.1:9223
        ├── sandbox-proxy.js (单进程)    ← 三通道统一入口：
        │     :6080  noVNC 静态页 + VNC WebSocket（WS 需 /<KEY>/websockify）
        │     :9222  CDP   → 9223（重写 webSocketDebuggerUrl）
        │     :8931  MCP   → 8932（纯透传）
        └── playwright-mcp (8932)       ← MCP 内部服务
```

三个对外通道由**同一个 node 进程**承载（`sandbox-proxy.js`），CDP 与 MCP 的鉴权代理逻辑完全相同，仅差「是否重写 WS URL」，用工厂函数收敛。

## 目录结构

```
.
├── Dockerfile              # 多阶段构建（upx / builder / runtime 三阶段）
├── docker-compose.yml      # 本地/服务器部署编排
├── envd                    # AgentKit 平台管理服务二进制（Linux x86-64 静态编译）
├── scripts/                # 运行时脚本（COPY 进容器）
│   ├── entrypoint.sh       # 进程管理：envd 常驻 + 各服务崩溃自动拉起 + fail-fast
│   └── sandbox-proxy.js     # 三通道统一入口（noVNC + CDP + MCP，单进程）
├── tests/                  # 测试与审计（在宿主机运行，不进容器）
│   ├── verify.sh            # 部署后回归验证（24 项：鉴权/端口/渲染/进程）
│   └── security-audit.sh    # 攻击面实测（穿越/WS 绕过/Host 注入/限速/响应头）
└── tools/                  # 构建/发布工具（在宿主机运行）
    └── squash-image.sh      # 镜像摊平单层，发布包 250→236.5MB
```

## 端口说明

| 端口 | 服务 | 鉴权 | 说明 |
| :--- | :--- | :--- | :--- |
| `6080` | noVNC Web 桌面 | VNC WS 需 Key | 入口 `/<KEY>/`；静态页免鉴权（仅前端代码），控制通道 `/<KEY>/websockify` 强制 Key |
| `9222` | Chrome CDP | URL Key | browser-use / Playwright 接入 |
| `8931` | Playwright MCP | URL Key | AI Agent 接入 |
| `49983` | envd | 平台 token | AgentKit 常驻管理服务 |

> **安全提示**：`6080` / `9222` / `8931` / `49983` 均具备对浏览器或沙箱的控制能力。生产环境务必配置强随机 `ACCESS_KEY`（8-128 位 `[A-Za-z0-9._~-]`），并仅对可信网络开放（或置于内网/VPN 之后）。**镜像内不设默认 Key**：未配置时启动会生成一次性随机 Key 并打印 WARNING。

---

## 快速开始

### 前置要求

- Docker 23+（多阶段构建）
- docker compose 插件（或直接用 `docker run`）
- 构建上下文中 `envd` 二进制需为 **Linux x86-64 静态编译**版本

### 1. 构建镜像

```bash
docker build -t browser-sandbox:slim .

# 可选：node 也做 UPX 压缩（DISK 905→835MB，但启动 1.5s→3.6s、内存 290→453MiB）
docker build --build-arg NODE_UPX=1 -t browser-sandbox:slim .
```

### 2. 本地运行

**方式一：docker compose（推荐）**

```bash
export ACCESS_KEY=<你的强随机密钥>
docker compose up -d
```

**方式二：docker run**

```bash
docker run -d \
  --name browser-sandbox \
  --shm-size=2gb \
  -p 6080:6080 -p 9222:9222 -p 8931:8931 -p 49983:49983 \
  -e ACCESS_KEY=<你的强随机密钥> \
  browser-sandbox:slim
```

### 3. 访问入口

| 服务 | 地址 |
| :--- | :--- |
| noVNC 桌面 | `http://localhost:6080/<ACCESS_KEY>/`（302 到 vnc.html 并自动连接） |
| Chrome CDP | `http://localhost:9222/<ACCESS_KEY>/json/version` |
| Playwright MCP | `http://localhost:8931/<ACCESS_KEY>/mcp` |

> 不带 Key 访问 noVNC 根路径会返回 `401` 与提示；CDP / MCP 无 Key 返回 `403`。

### 4. 使用示例

**Playwright CDP 操控浏览器**：

```python
from playwright.sync_api import sync_playwright

ACCESS_KEY = "<你的密钥>"

with sync_playwright() as p:
    browser = p.chromium.connect_over_cdp(
        f"http://localhost:9222/{ACCESS_KEY}"
    )
    # 复用容器内已有浏览器上下文和标签页
    context = browser.contexts[0]
    page = context.pages[0] if context.pages else context.new_page()

    page.goto("https://www.ksyun.com")
    print(page.title())
    page.screenshot(path="screenshot.png")

    # 不要调用 browser.close()，否则会关闭容器内的 Chromium
```

**MCP 客户端接入**：

```json
{
  "mcpServers": {
    "playwright": {
      "url": "http://localhost:8931/<ACCESS_KEY>/mcp"
    }
  }
}
```

Claude Code 一行添加：

```bash
claude mcp add --transport http playwright http://localhost:8931/<ACCESS_KEY>/mcp
```

**鉴权只有一种形式**：URL 路径首段 = Key（`/<KEY>/...`）。Key 错误或缺失时返回 `403 Forbidden`。

> 为什么不用 Header：Playwright `connect_over_cdp()` 和 MCP 客户端都只接受 URL，无法注入自定义请求头；路径式是唯一能同时覆盖 HTTP 请求和 WebSocket 握手的方案。

---

## AgentKit 部署

本项目针对 **金山云 AgentKit** 沙箱平台（MicroVM）做了适配。平台地址：`https://mgr.cn-beijing-6.kbox.ksyun.com`。

### 部署步骤

1. **推送镜像**到镜像仓库（如 `hub-cn-beijing-6.kce.ksyun.com/<namespace>/browser-sandbox:slim`）。
2. 在 AgentKit 控制台**创建模板**，选择该镜像。
3. **声明监听端口**：`6080`、`9222`、`8931`、`49983`。
4. **配置环境变量**：设置 `ACCESS_KEY`（强随机密钥）。
5. 创建沙箱实例后，按平台返回的域名拼接访问地址。

### 访问地址格式

沙箱创建后，平台返回 `sandboxID` 与 `envdAccessToken`，按以下格式拼接：

```
noVNC : https://6080-<sandboxID>.<domain>/<ACCESS_KEY>/?access_token=<token>
CDP   : https://9222-<sandboxID>.<domain>/<ACCESS_KEY>/json/version?access_token=<token>
MCP   : https://8931-<sandboxID>.<domain>/<ACCESS_KEY>/mcp?access_token=<token>
```

> noVNC 的 `access_token` 由平台网关注入；进入容器后由 `sandbox-proxy.js` 剥离并转发，VNC WebSocket 的 Key 走路径段。

### ⚠️ AgentKit 注意事项

**这些是适配 AgentKit MicroVM 的关键点，部署/排查时务必注意：**

1. **envd 必须常驻**：AgentKit 通过镜像内的 `envd`（端口 `49983`）管理沙箱生命周期。如果 envd 未启动或退出，平台判定"无常驻服务"，会回收实例，所有端口返回 `504`。本项目 `entrypoint.sh` 已保证 envd **最先启动且常驻**（起不来直接 fail-fast）。

2. **MicroVM 不继承 Dockerfile 的 `ENV` 变量**：这是最常见的坑。本地 Docker 运行正常，部署到 AgentKit 后服务起不来、端口 `504`，多半是这个原因。`entrypoint.sh` 已为所有依赖变量（`DISPLAY`、`SCREEN_WIDTH`、`NODE_PATH` 等）加默认值兜底。**若新增环境变量，务必在脚本里用 `${VAR:-默认值}` 兜底**。

3. **`require` 全局 npm 模块用绝对路径**：`NODE_PATH` 可能不被继承，`require('ws')` 会报 `Cannot find module`。本项目已改为 `require('/usr/local/lib/node_modules/ws')`。

4. **Xvnc 残留锁**：X Server 异常退出会留下 `/tmp/.X99-lock`，导致重启后无法启动。`entrypoint.sh` 已在每次启动前清理残留锁，并加重启循环。

5. **Chromium CDP 只监听回环**：Chromium 136+ 出于安全考虑，CDP 强制绑定 `127.0.0.1`，不支持 `--remote-debugging-address=0.0.0.0`。本项目由 `sandbox-proxy.js` 在 `0.0.0.0:9222` 监听并转发到 `127.0.0.1:9223`。

6. **必须显式配置 `ACCESS_KEY`**：镜像内**没有**默认 Key。未配置时启动会生成一次性随机 Key 并打印 WARNING（重启即变，仅适合临时测试）。CDP/MCP/noVNC 通道具备完整浏览器控制能力，生产环境务必配置强随机密钥，且仅对可信网络开放。

---

## 验证清单

部署后可运行完整回归验证（24 项，含鉴权、端口、WS 握手、渲染、中文字形、进程存活）：

```bash
./tests/verify.sh <镜像名> <ACCESS_KEY>
```

功能验证之外，发布前跑一次安全审计：

```bash
./tests/security-audit.sh 127.0.0.1:6080,9222,8931 <ACCESS_KEY>
```

或手动快速验证：

```bash
KEY=<你的密钥>

# noVNC 根路径无 Key（应 401 + 提示）
curl -s -o /dev/null -w "%{http_code}" http://localhost:6080/

# noVNC 带 Key（应 302 到 vnc.html?autoconnect=true&path=<KEY>/websockify）
curl -s -o /dev/null -w "%{http_code} -> %{redirect_url}" http://localhost:6080/$KEY/

# CDP 无 Key（应 403）
curl -s -o /dev/null -w "%{http_code}" http://localhost:9222/json/version

# CDP 正确 Key（应 200，返回 Chrome 版本）
curl -s http://localhost:9222/$KEY/json/version

# MCP 无 Key（应 403）
curl -s -o /dev/null -w "%{http_code}" http://localhost:8931/mcp

# MCP 正确 Key（应 400，MCP 协议需带请求头，400 属正常）
curl -s -o /dev/null -w "%{http_code}" http://localhost:8931/$KEY/mcp
```

---

## 安全模型与加固

### 鉴权

三通道（noVNC / CDP / MCP）统一路径式 Key：`crypto.timingSafeEqual` 常量时间比较，
Key 格式 `^[A-Za-z0-9._~-]{8,128}$` 启动即校验，未配置生成一次性随机 Key 并告警。
noVNC 静态文件（vnc.html 等前端代码）免鉴权——不含敏感信息且不构成控制能力；
VNC WebSocket 强制 `/<KEY>/websockify`，是 noVNC 唯一控制通道。

### 服务端加固（sandbox-proxy.js）

| 机制 | 说明 |
| :--- | :--- |
| 暴力破解限速 | 按来源 IP 60s 滑动窗口，错误 Key 超阈值返回 429（`AUTH_FAIL_LIMIT`，默认 30，0=关闭） |
| Host 头注入 | 重写出的 WS URL 响应强制 `Cache-Control: no-store`（阻断缓存投毒）；对外 Host 可用 `CDP_PUBLIC_HOST` 显式指定 |
| HTTP 方法白名单 | 仅 GET/POST/PUT/DELETE/HEAD/OPTIONS，其余 405（TRACE 等不透传） |
| 请求体上限 | 2MB，超限 413 并断连 |
| 响应头 | 自有响应统一 `Cache-Control: no-store` + `Referrer-Policy: no-referrer` + `X-Content-Type-Options: nosniff` |
| 路径穿越 | 静态目录用 `path.resolve` 严格前缀校验，实测 `../`、`%2e%2e`、双重编码均被拦 |

### 部署加固（docker-compose.yml）

- 端口默认只绑 `127.0.0.1`——对外开放务必走 TLS 反代或平台网关
- `cap_drop: ALL` + `no-new-privileges`（chromium `--no-sandbox` 不需要任何 capability）
- 可选 `read_only` + tmpfs（更强隔离，但重启丢登录态，人机协同场景默认不开）

### 安全审计

```bash
./tests/security-audit.sh <host:ports> <KEY>   # 穿越/WS 绕过/Host 注入/限速/响应头 等 20+ 项
```

### 已知残余风险（发布即知情）

1. **Key 在 URL 路径中**：Playwright/MCP 客户端只接受 URL，无法用 Header。
   Key 会出现在网关访问日志与浏览器历史里，已用 no-store/no-referrer 缓解但无法根除。
2. **ACCESS_KEY = 完整控制权**：拿 Key 即可完全操控浏览器；CDP 还可 `file://` 读容器内
   文件（含 /proc/*/environ 里的 Key 本身）。Key 应按 root 凭据同等保管、定期轮换。
3. **chromium --no-sandbox**：容器内渲染进程不隔离，页面 RCE 理论上可扩权到容器。
   已用 cap_drop/no-new-privileges 收敛；再往上隔离要靠容器外（gVisor/Kata/独立 VM）。
4. **envd :49983 无本项目鉴权**：平台管理服务，靠平台网关管控，禁止直接暴露公网。
5. **传输层明文**：服务本身是 HTTP/WS，TLS 由网关/反代终结。

---

## 体积

镜像体积受统计口径影响差异很大，下表四种口径**不可混用**，对比时请确认口径一致：

| 口径 | 含义 | 原始方案 | slim 基线 | **本项目（v2）** |
| :--- | :--- | :--- | :--- | :--- |
| `docker images` 磁盘占用（DISK USAGE） | 镜像层落盘的块占用，按 4K 块对齐统计，小文件多时明显放大 | ~2.6 GB | 1.39 GB | **905 MB** |
| 镜像压缩包（`docker save` + gzip） | 用于传输/归档的镜像包，含各层与元数据 | — | ~353 MB | **~250 MB** |
| `docker export` 解包 rootfs（未压缩 tar） | 容器根文件系统展开后的原始文件字节 | ~2.6 GB | ~937 MB | **~556 MB** |
| 根文件系统压缩包（`docker export` + gzip） | 根文件系统 tar 再压缩后的体积 | — | ~346 MB | **~232 MB** |

> 说明：`docker images` 的 905 MB 是磁盘块占用，`docker export` 的 556 MB 是解包后的文件字节数，两者口径不同，不能互相换算。对外发布体积建议引用「镜像压缩包 ~250 MB」或「解包 rootfs ~556 MB」。

### 摊平单层再发布（squash）

`docker save` 里每层是独立 gzip blob，层与层之间没有跨层压缩。用 `tools/squash-image.sh` 把镜像摊平为单层后，gzip 能对整个 rootfs 一次性压缩：

```bash
./tools/squash-image.sh browser-sandbox-slim:v2 browser-sandbox-slim:v2-squashed
```

| 形态 | DISK | 发布包（save + gzip） |
| :--- | :--- | :--- |
| 分层（构建原样） | 905 MB | 250.3 MB |
| **摊平单层（推荐发布）** | **838 MB** | **236.5 MB** |

摊平后功能不变（`verify.sh` PASS=24 FAIL=0），Config 元数据（ENV / ENTRYPOINT exec 形式 / EXPOSE）由脚本自动还原。如交付通道支持 xz/zstd（如 registry 的 zstd media type），摊平后还能进一步到约 170-190 MB。

精简手段包括：去 XFCE 桌面、Node.js 官方二进制只解运行时路径并 strip、去编译工具链、字体只留文泉驿微米黑、`--no-install-recommends`、去 Nginx/supervisord/Python3、静态 noVNC、多阶段构建、Chromium/locale 清理、mesa/LLVM/Z3 软件渲染栈删除（~191MB）、perl 全家删除（~54MB）、Vulkan 软件渲染栈删除、apt/dpkg/openssl 及连带库删除、gconv/xkb/zoneinfo 白名单、playwright 非运行时代码删除、UPX 压缩 envd/Xtigervnc。

> UPX 的取舍：只压「exec 一次的小二进制」（envd 11.9M→3.5M、Xtigervnc 2.9M→1.0M）。chromium（317MB）与 node（82MB）不压——UPX 在 exec 时把整个镜像解压进内存且代码段变为匿名私有内存，chromium 解压必然超过 3 秒启动预算；node 压缩实测启动 1.5s→3.6s、内存 290→453MiB，留成构建开关 `NODE_UPX=1`，默认关闭。

## 与原始方案的差异

| 维度 | 原始方案 | 本项目 |
| :--- | :--- | :--- |
| 桌面环境 | XFCE4 桌面 | 无桌面，Chromium 直接运行 |
| 反向代理 | Nginx | 单进程 Node.js 脚本（sandbox-proxy.js 承载三通道） |
| 进程管理 | supervisord | entrypoint.sh 自管理（崩溃自动拉起 + fail-fast） |
| 虚拟显示 | Xvfb + x11vnc | TigerVNC (Xvnc) 单进程（UPX 压缩） |
| noVNC | Python websockify | Node.js（静态页 + WS 一体，VNC WS 强制 Key） |
| 自动连接 | 需手动点击 | 打开即自动连接 |
| 鉴权 | 无 | 三通道统一路径式 Key + timingSafeEqual |
| CDP WebSocket 地址 | `ws://` 固定 | 按 HTTPS 自动 `wss://`，可用 `CDP_WS_PROTO` 强制覆盖（docker-compose 默认 `ws`，适配本地直连 http；AgentKit HTTPS 网关下应不设或设 `wss`） |
| MCP 版本与上下文 | 固定版本、不共享 | 与上游对齐 `@playwright/mcp@0.0.86` + `--shared-browser-context` 共享登录态 |
| 目标环境 | 通用 Docker | 重点适配 AgentKit MicroVM |

## 常用运维

```bash
docker logs -f browser-sandbox          # 查看日志
docker exec browser-sandbox ps aux      # 查看进程
docker restart browser-sandbox          # 重启
docker exec browser-sandbox pkill -f chromium   # 重启单个服务（自愈会拉起）
```

## 参考

- 原始项目：[hunter-xue/ksyun_sandbox_browser-use_template](https://github.com/hunter-xue/ksyun_sandbox_browser-use_template)
- [Playwright](https://playwright.dev/) / [Playwright MCP](https://github.com/microsoft/playwright-mcp)
- [noVNC](https://github.com/novnc/noVNC)
