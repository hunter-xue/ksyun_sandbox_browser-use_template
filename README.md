# Debian XFCE + noVNC + Chromium 远程浏览器镜像

基于 Debian 13 (trixie) 的一体化远程浏览器环境：容器内运行 Openbox 极简桌面与无边框全屏 Chromium，可通过浏览器（noVNC）实时观察桌面，同时通过 CDP 调试端口用 Playwright 等工具远程操控浏览器。内置 envd 平台服务，全部由 supervisord 托管，崩溃自动重启。

## 功能特性

- 🖥️ **轻量桌面环境**：Xvfb 虚拟显示 + Openbox 窗口管理器（无边框全屏 Chromium），预装中文字体（文泉驿 / Noto CJK / Emoji，中文全覆盖）
- 🌐 **noVNC 网页桌面**：无需安装客户端，浏览器直接访问，支持 URL 传参免弹窗直连
- 🎭 **Playwright CDP 接入**：Chromium 常驻运行并开放调试端口，Nginx 反向代理 + URL Key 鉴权
- 🤖 **Playwright MCP**：官方 @playwright/mcp 以 streamable HTTP 发布（8931 端口），共享浏览器登录态，与 CDP 同一套 Key 鉴权
- 🔄 **服务自愈**：所有服务由 supervisord 托管，`autorestart=true`，进程退出后自动拉起
- 🔧 **envd 平台服务**：静态编译二进制，随容器启动，端口 49983

## 快速开始

### 前置要求

- Docker 23+（需 BuildKit，支持 `COPY --chmod`）
- docker compose 插件（不使用 compose 时可用 `docker run`，见方式二）
- 构建上下文中的 `envd` 二进制需为 **Linux x86-64 静态编译**版本

### 方式一：docker compose（推荐）

```bash
docker compose build
docker compose up -d
```

### 方式二：docker run（不使用 compose）

```bash
# 构建镜像
docker build -t browser-use-debian-xfce-playwright:latest .

# 启动容器（与 compose 配置完全等价）
docker run -d \
  --name debian-xfce-playwright \
  --shm-size=2gb \
  --restart unless-stopped \
  -p 5900:5900 \
  -p 6080:6080 \
  -p 9222:9222 \
  -p 8931:8931 \
  -p 49983:49983 \
  -e SCREEN_WIDTH=1920 \
  -e SCREEN_HEIGHT=1080 \
  -e SCREEN_DEPTH=24 \
  -e ACCESS_KEY=mysecretkey \
  browser-use-debian-xfce-playwright:latest
```

`SCREEN_*` 和 `ACCESS_KEY` 在 Dockerfile 中均有默认值，省略全部 `-e` 参数即为最简启动；生产环境请通过 `-e ACCESS_KEY='强随机密钥'` 修改默认密钥。

compose 与 docker run 参数对照：

| docker-compose.yml | docker run |
|---|---|
| `container_name` | `--name` |
| `shm_size: '2gb'` | `--shm-size=2gb` |
| `ports` | `-p 宿主机端口:容器端口` |
| `environment` | `-e KEY=VALUE` |
| `restart: unless-stopped` | `--restart unless-stopped` |

```bash
# 方式二的容器管理
docker logs -f debian-xfce-playwright   # 查看日志
docker stop debian-xfce-playwright      # 停止
docker start debian-xfce-playwright     # 再次启动（配置保留）
docker rm -f debian-xfce-playwright     # 删除容器
```

### 端口说明

| 端口 | 协议 | 用途 | 是否必须开放 |
|---|---|---|---|
| 6080 | HTTP/WS | noVNC 网页桌面 | 需要可视化桌面时开放 |
| 5900 | RFB | 传统 VNC 客户端 | 可选，仅用 noVNC 可不开 |
| 9222 | HTTP/WS | Playwright CDP 远程操控 | 使用 CDP 时开放 |
| 8931 | HTTP | Playwright MCP（streamable HTTP） | 使用 MCP 时开放 |
| 49983 | HTTP | envd 平台服务 | 平台调用时开放 |

- 以上对外端口均带 `ACCESS_KEY` 鉴权；纯 API 场景（仅 MCP）最小化可只开放 `8931`
- 容器内部端口 `9223`（Chromium CDP）、`8932`（MCP 后端）仅绑定回环，**不要**对外映射
- 云服务器部署时请同步在安全组/防火墙放行对应端口

### 访问入口

| 服务 | 地址 | 说明 |
|---|---|---|
| noVNC 网页桌面 | `http://localhost:6080/vnc.html?autoconnect=true&password=mysecretkey` | 免弹窗直连，密钥见下方配置 |
| VNC 客户端 | `localhost:5900` | 传统 VNC 客户端，密码同上 |
| Playwright CDP（方式 A，推荐） | `http://localhost:9222/mysecretkey` | URL 路径携带密钥 |
| Playwright CDP（方式 B） | `http://localhost:9222/json/version?key=mysecretkey` | Query 参数携带密钥，适用于直接访问 CDP HTTP 端点 |
| Playwright MCP | `http://localhost:8931/mysecretkey/mcp` | 官方 MCP server，streamable HTTP，同一密钥 |
| envd | `localhost:49983` | 平台服务端口 |

> ⚠️ `mysecretkey` 为默认密钥，生产环境务必通过 `ACCESS_KEY` 修改。

## 带认证信息访问与远程操控

以下用法均已通过端到端实测（noVNC 1.6.0 + Chromium 156 + Playwright）。

### 打开 noVNC 桌面（URL 携带认证信息）

浏览器直接访问（将 `mysecretkey` 替换为你的 `ACCESS_KEY`）：

```
http://localhost:6080/vnc.html?autoconnect=true&password=mysecretkey
```

| URL 参数 | 作用 |
|---|---|
| `autoconnect=true` | 页面加载后自动发起连接，无需手动点击“连接” |
| `password=<KEY>` | 自动完成 VNC 认证，全程不弹密码输入框 |

noVNC 会自动读取上述参数，向 x11vnc 完成 RFB 认证并直接进入桌面。若省略参数访问 `http://localhost:6080/vnc.html`，则需手动点击连接并输入密码。

> 注意：URL 中的密码会留存在浏览器历史记录中；VNC 的 RFB 认证仅密码**前 8 个字节**参与校验（详见安全建议）。

### 通过 Playwright 操控浏览器

客户端只需安装 Python 包，**无需 `playwright install` 下载浏览器**（连接的是容器内的 Chromium）：

```bash
pip install playwright
```

```python
from playwright.sync_api import sync_playwright

KEY = "mysecretkey"  # 与容器 ACCESS_KEY 一致

with sync_playwright() as p:
    # 方式 A：路径带 Key，一步完成 HTTP 发现与 WebSocket 鉴权握手
    browser = p.chromium.connect_over_cdp(f"http://localhost:9222/{KEY}")

    # 复用容器内已有的浏览器上下文和标签页
    context = browser.contexts[0]
    page = context.pages[0] if context.pages else context.new_page()

    # 常规 Playwright 操作
    page.goto("https://example.com")
    print(page.title())
    page.screenshot(path="screenshot.png")

    # 更多示例：
    # page.click("text=More information")        # 点击
    # page.fill("input[name=q]", "browser-use")  # 输入
    # print(page.evaluate("document.title"))     # 执行 JS

    # 不要调用 browser.close()，否则会关闭容器内的 Chromium
    # （被关闭后 supervisord 会自动重新拉起，但当前会话会断开）
```

`connect_over_cdp` 的完整鉴权流程（对客户端透明）：

1. Playwright 请求 `http://localhost:9222/<KEY>/json/version` 做 HTTP 发现
2. Nginx 校验路径中的 Key，代理到 Chromium 的 `127.0.0.1:9223`
3. 返回的 `webSocketDebuggerUrl` 已被 `sub_filter` 重写为 `ws://<Host>/<KEY>/devtools/browser/<id>`
4. Playwright 按该地址发起 WebSocket 握手，Key 随 URL 携带，**无需额外鉴权头**

连接后可同时打开 noVNC 页面，实时观察自动化操作过程。

> - Playwright 连接请使用**方式 A**；方式 B（`?key=`）适用于 `curl` 等直接访问 CDP HTTP 端点的场景
> - Key 错误或缺失时 Nginx 返回 `403 Forbidden`，连接将失败

### 云端 HTTPS 网关（wss + access_token）场景

当 CDP 通过**云端 HTTPS 域名**暴露、且平台网关要求 `?access_token=` 鉴权时（例如金山云 kbox 实例域名），默认的 `connect_over_cdp("https://<域名>/<KEY>")` 会在第二步 WebSocket 握手失败，原因：

- 重写后的 `webSocketDebuggerUrl` 仍为 `ws://`（云端需要 `wss://`）
- URL 中未保留平台 `access_token`

**MCP 不受此问题影响**（streamable HTTP 无 WebSocket 升级，token 随 query 透传），仅使用 MCP 时无需任何特殊处理。

此时**无需修改服务端**，客户端手动完成 HTTP 发现、修正协议并拼接 token 即可（`connect_over_cdp` 支持直接传 WebSocket URL）：

```python
import requests
from playwright.sync_api import sync_playwright

BASE = "https://<你的CDP域名>"   # 如 https://9222-xxxx.cn-beijing-6.instance.kbox.ksyun.com
KEY = "mysecretkey"             # 与容器 ACCESS_KEY 一致
TOKEN = "<平台 access_token>"

# ① 手动 HTTP 发现
info = requests.get(f"{BASE}/{KEY}/json/version", params={"access_token": TOKEN}).json()

# ② 修正协议为 wss 并保留平台 token，直接以 WS URL 连接
ws_url = info["webSocketDebuggerUrl"].replace("ws://", "wss://") + f"?access_token={TOKEN}"

with sync_playwright() as p:
    browser = p.chromium.connect_over_cdp(ws_url)
    context = browser.contexts[0]
    page = context.pages[0] if context.pages else context.new_page()
    page.goto("https://example.com")
    print(page.title())
```

> 内网 HTTP 场景（`http://IP:9222/<KEY>`）不受此问题影响，仍可按上文一步式 `connect_over_cdp` 直接连接。

## 通过 MCP 操控浏览器（streamable HTTP）

镜像内置官方 [`@playwright/mcp`](https://github.com/microsoft/playwright-mcp)，以 **streamable HTTP** 对外发布，与 CDP 共用同一套 URL Key 鉴权（已实测：initialize / tools/list / browser_navigate 全流程）。

MCP 通过 `--cdp-endpoint` 接管容器内桌面 Chromium，并启用 `--shared-browser-context`：**所有客户端共享同一浏览器上下文**（Cookie、登录态、标签页），操作过程可通过 noVNC 实时观察。

### MCP 端点

```
http://localhost:8931/mysecretkey/mcp        # 方式 A：路径带 Key（推荐）
http://localhost:8931/mcp?key=mysecretkey    # 方式 B：Query 带 Key
```

### 客户端配置

通用 MCP 客户端配置（将 `mysecretkey` 替换为你的 `ACCESS_KEY`）：

```json
{
  "mcpServers": {
    "playwright": {
      "url": "http://localhost:8931/mysecretkey/mcp"
    }
  }
}
```

Claude Code 一行添加：

```bash
claude mcp add --transport http playwright http://localhost:8931/mysecretkey/mcp
```

默认开启官方 **core 工具集**（`browser_navigate`、`browser_click`、`browser_type`、`browser_snapshot`、`browser_take_screenshot` 等 25 个工具）。

调用链路：`MCP 客户端 → Nginx(8931，Key 鉴权) → playwright-mcp(8932) → CDP(9223) → Chromium`

> - 多个客户端共享同一浏览器状态，同时操作时可能互相影响标签页，建议错峰使用
> - Key 错误或缺失返回 `403 Forbidden`

## 环境变量配置

在 `docker-compose.yml` 的 `environment` 中覆盖：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `ACCESS_KEY` | `mysecretkey` | 统一认证密钥，同时用于 noVNC 密码和 CDP URL 鉴权 |
| `VNC_PASSWORD` | — | `ACCESS_KEY` 的备选写法，优先级低于 `ACCESS_KEY` |
| `SCREEN_WIDTH` | `1920` | 虚拟屏幕宽度 |
| `SCREEN_HEIGHT` | `1080` | 虚拟屏幕高度 |
| `SCREEN_DEPTH` | `24` | 色深 |
| `VNC_PORT` | `5900` | x11vnc 端口 |
| `NOVNC_PORT` | `6080` | noVNC Web 端口 |
| `CDP_PORT` | `9222` | 对外 CDP 代理端口（Nginx） |
| `MCP_PORT` | `8931` | 对外 MCP 代理端口（Nginx，streamable HTTP） |
| `TZ` | `Asia/Shanghai` | 时区 |

修改端口后需同步调整 `docker-compose.yml` 中的 `ports` 映射。envd 的端口（49983）目前定义在 `supervisord.conf` 的启动命令中。

## 项目结构

```
.
├── Dockerfile           # 镜像构建：系统组件安装 + envd 拷贝
├── docker-compose.yml   # 编排：端口映射、shm_size、环境变量、重启策略
├── entrypoint.sh        # 容器入口：清理 X11 锁、配置 VNC 密码、生成 Nginx 鉴权配置
├── supervisord.conf     # 全部服务的托管配置
├── envd                 # envd 二进制（Linux x86-64 静态编译）
└── README.md
```

## 服务架构

容器启动流程：`entrypoint.sh` 完成初始化后 `exec supervisord`，由它按 priority 顺序拉起全部服务：

| 服务 | priority | 说明 |
|---|---|---|
| envd | 5 | `/usr/local/bin/envd -port 49983 -isnotfc`，平台服务 |
| xvfb | 10 | 虚拟显示 `:99` |
| openbox | 20 | 极简窗口管理器（替代 XFCE，窗口无边框最大化） |
| autocutsel | 25 | X11 PRIMARY/CLIPBOARD 剪贴板桥接（保障 VNC 复制粘贴） |
| x11vnc | 30 | VNC 服务 |
| novnc | 40 | Web 端 VNC（websockify） |
| chromium | 50 | 常驻浏览器，CDP 监听 `127.0.0.1:9223` |
| playwright-mcp | 55 | 官方 @playwright/mcp，CDP 接管 Chromium，监听 `127.0.0.1:8932`，共享浏览器上下文 |
| cdp-auth-proxy | 60 | Nginx，CDP `9222`→`9223`、MCP `8931`→`8932`，URL Key 鉴权 |

CDP 鉴权的两种 URL 形式（由 `entrypoint.sh` 动态生成 Nginx 配置，已实测验证）：

- **方式 A（路径带 Key，推荐）**：`http://<host>:9222/<KEY>/...`
  - Nginx 去除 Key 前缀后代理到 Chromium，并通过 `sub_filter` 将返回 JSON 中的 `ws://127.0.0.1:9223/...` 整体重写为 `ws://<外部Host>/<KEY>/...`（Host 取自客户端请求头），确保 Playwright 后续 WebSocket 握手自动携带 Key
- **方式 B（Query 带 Key）**：`http://<host>:9222/json/version?key=<KEY>`
  - 适用于直接访问 CDP HTTP 端点；裸访问 `/?key=<KEY>` 返回 404 属正常现象（Chromium 无 `/` 端点，说明已通过鉴权）
  - 此方式下返回的 WebSocket 地址同样被重写为 `/<KEY>/` 前缀形式，WS 握手实际也走路径带 Key 通道
- Key 错误或缺失时，Nginx 直接返回 `403 Forbidden`，请求不会到达 Chromium

## 常用运维操作

```bash
# 查看容器日志（所有服务的 stdout/stderr 均输出到容器日志）
docker logs -f debian-xfce-playwright

# 查看服务进程
docker exec debian-xfce-playwright ps aux

# 重启单个服务：直接 kill 进程，supervisord 会自动拉起
docker exec debian-xfce-playwright pkill -x envd
docker exec debian-xfce-playwright pkill -f /usr/bin/chromium

# 停止 / 启动
docker compose down
docker compose up -d
```

## 安全建议

1. **必须修改默认密钥** `mysecretkey`，尤其是端口对公网暴露时
2. CDP 与 MCP 端口均具备完整浏览器控制能力，建议仅对可信网络开放，或置于内网/VPN 之后
3. Chromium 真实调试端口 `9223` 仅绑定 `127.0.0.1`，外部只能经过带鉴权的 Nginx 代理访问
4. envd 的 49983 端口若无外部调用需求，可移除 compose 中的端口映射，仅保留容器网络内访问
5. URL 中的 Key/密码会留存在浏览器历史与各类访问日志中，注意日志脱敏，分享截图时留意地址栏
6. noVNC/VNC 的 RFB 认证协议仅使用密码**前 8 个字节**参与校验，请保证 `ACCESS_KEY` 前 8 个字符足够随机（CDP 鉴权为完整字符串比较，不受此限制）

## FAQ

**Q: 桌面上的 Chromium 关不掉，关掉又自动打开？**
这是设计行为。Chromium 是 supervisord 托管的常驻服务（`autorestart=true`），作为 CDP 远程操控的目标必须一直运行。如需关闭自启，将 `supervisord.conf` 中 `[program:chromium]` 的 `autorestart` 改为 `false` 并添加 `autostart=false`，但 CDP 功能将随之失效。

**Q: 浏览器数据（Cookie、登录态）如何持久化？**
Chromium 用户数据目录为容器内 `/root/chromium-profile`，容器重建后丢失。如需持久化，在 compose 中挂载卷：

```yaml
volumes:
  - chromium-profile:/root/chromium-profile
```

**Q: 桌面没有任务栏/开始菜单？**
为减小镜像体积，桌面采用 Openbox 极简窗口管理器而非完整 XFCE：noVNC 中看到的是无边框全屏 Chromium，无任务栏与桌面终端，属预期形态。容器内操作请使用 `docker exec -it debian-xfce-playwright bash`。浏览器的显示、CDP、MCP、剪贴板等功能与完整桌面版一致。

**Q: 如何修改分辨率？**
修改 `SCREEN_WIDTH` / `SCREEN_HEIGHT` 环境变量并重建容器，noVNC 页面会自动适配。
