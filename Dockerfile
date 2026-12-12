# ============================================================================
# 多阶段构建：无 Nginx、无 supervisord 的极简浏览器沙箱 —— 极限瘦身版 v2
# 直连端口: 6080 noVNC / 9222 CDP / 8931 MCP / 49983 envd
#
# 相对 v1（perf/extreme-slim）追加：
#   1. 三通道合并为单进程 sandbox-proxy.js（node 进程 3 → 1）
#      少加载两份 85MB 的 node 运行时，省内存也省启动时间。
#   2. UPX 压缩「只 exec 一次的小二进制」：envd 11.9M→3.6M、Xtigervnc 2.9M→1.0M
#      chromium / node 不压缩：UPX 在 exec 时要把整个镜像解压进内存，
#      chromium 317MB 解压必然超过 3 秒启动预算；node 每次 exec 额外吃 85MB 私有内存。
#   3. 文件级清理（零运行时代价）：
#      Noto CJK 字体 19M、apt/dpkg/sqv/openssl + libcrypto/libssl/libapt 15M、
#      gconv 字符集模块 7M、Vulkan 软件渲染栈 5.7M、playwright vite+babelBundle 6.6M、
#      xkb 键盘布局 / zoneinfo / PAM 模块 / shadow 工具 / dbus 守护进程 / /usr/sbin 8M
#
# 注意：清理必须与 apt-get install 写在同一 RUN，否则被删文件仍留在历史层；
#      RUN 内不用 # 注释（行续接时会被 shell 注释掉后续命令），改用 : "..." 空操作。
# ============================================================================
FROM debian:trixie-slim AS upx

# UPX 静态二进制（GitHub 直连在构建机上超时，走国内代理）
ARG UPX_VERSION=5.0.1
RUN printf 'Acquire::http::Timeout "25";\nAcquire::Retries "5";\n' > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && curl -fsSL "https://ghfast.top/https://github.com/upx/upx/releases/download/v${UPX_VERSION}/upx-${UPX_VERSION}-amd64_linux.tar.xz" -o /tmp/upx.tar.xz \
    && tar -xJf /tmp/upx.tar.xz -C /usr/local/bin --strip-components=1 "upx-${UPX_VERSION}-amd64_linux/upx" \
    && /usr/local/bin/upx --version | head -1 \
    && rm -rf /var/lib/apt/lists/* /tmp/upx.tar.xz

# ============================================================================
FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive
ARG NODE_VERSION=20.19.2
ARG PLAYWRIGHT_MCP_VERSION=0.0.86
# node 是否 UPX：0=否（默认，零启动开销） 1=是（省 63MB，每次 exec 多 ~1s 与 85MB 私有内存）
ARG NODE_UPX=0

COPY --from=upx /usr/local/bin/upx /usr/local/bin/upx

# apt 抗弱网：超时 + 重试，避免半开连接把构建挂死
RUN printf 'Acquire::http::Timeout "25";\nAcquire::https::Timeout "25";\nAcquire::Retries "5";\nAcquire::http::Pipeline-Depth "0";\n' \
        > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
    && sed -i 's|http://security.debian.org/debian-security|http://mirrors.tuna.tsinghua.edu.cn/debian-security|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils binutils \
    && rm -rf /var/lib/apt/lists/*

# Node：只解出运行时需要的路径，立即 strip 符号表（可选 UPX）
RUN curl -fsSL "https://npmmirror.com/mirrors/node/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz \
    && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
        "node-v${NODE_VERSION}-linux-x64/bin/node" \
        "node-v${NODE_VERSION}-linux-x64/bin/npm" \
        "node-v${NODE_VERSION}-linux-x64/lib/node_modules/npm" \
    && rm /tmp/node.tar.xz \
    && strip --strip-unneeded /usr/local/bin/node \
    && npm config set registry https://registry.npmmirror.com \
    && if [ "$NODE_UPX" = "1" ]; then upx --best --lzma /usr/local/bin/node; fi \
    && echo "node: $(du -h /usr/local/bin/node | cut -f1)"

# Playwright MCP + ws，并清理非运行时文件
RUN npm install -g "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" ws \
    && npm cache clean --force \
    && find /usr/local/lib/node_modules -type f \( -name "*.d.ts" -o -name "*.map" -o -name "*.md" -o -name "LICENSE*" \) -delete \
    && find /usr/local/lib/node_modules -type d \( -name "test" -o -name "tests" -o -name "docs" \) -exec rm -rf {} + 2>/dev/null || true \
    && : "===== playwright 瘦身：trace viewer 的 vite 打包产物 + test runner 的 babel 转换 =====" \
    && rm -rf /usr/local/lib/node_modules/@playwright/mcp/node_modules/playwright-core/lib/vite \
    && rm -f /usr/local/lib/node_modules/@playwright/mcp/node_modules/playwright/lib/transform/babelBundle.js \
             /usr/local/lib/node_modules/@playwright/mcp/node_modules/playwright-core/lib/utilsBundle.js.LICENSE \
    && echo "playwright: $(du -sh /usr/local/lib/node_modules/@playwright | cut -f1)"

# 纯静态 noVNC（apt-get download 不引入 Python3）
RUN printf 'Acquire::http::Timeout "25";\nAcquire::https::Timeout "25";\nAcquire::Retries "5";\n' \
        > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && mkdir -p /tmp/novnc-deb /opt/novnc \
    && cd /tmp/novnc-deb \
    && apt-get download novnc \
    && dpkg-deb -x ./*.deb /tmp/novnc-deb \
    && cp -a /tmp/novnc-deb/usr/share/novnc/. /opt/novnc/ \
    && ln -sf vnc.html /opt/novnc/index.html \
    && rm -rf /tmp/novnc-deb /var/lib/apt/lists/*

# envd：AgentKit 常驻服务，只 exec 一次，UPX 压缩收益高、代价可忽略
COPY envd /tmp/envd
RUN upx --best --lzma -o /opt/envd /tmp/envd \
    && rm -f /tmp/envd /usr/local/bin/upx \
    && echo "envd: $(du -h /opt/envd | cut -f1)"

# ============================================================================
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive \
    DISPLAY=:99 \
    SCREEN_WIDTH=1920 \
    SCREEN_HEIGHT=1080 \
    SCREEN_DEPTH=24 \
    VNC_PORT=5900 \
    NOVNC_PORT=6080 \
    CDP_PORT=9222 \
    MCP_PORT=8931 \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=Asia/Shanghai \
    NODE_PATH=/usr/local/lib/node_modules
# 注意：故意不设 ACCESS_KEY 默认值。镜像内的固定 Key 等于公开，
#       entrypoint.sh 在未提供时生成一次性随机 Key。

# ---- 安装 + 极限清理：必须同一 RUN，否则删除无效（层残留）----
RUN printf 'Acquire::http::Timeout "25";\nAcquire::https::Timeout "25";\nAcquire::Retries "5";\nAcquire::http::Pipeline-Depth "0";\n' \
        > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
    && sed -i 's|http://security.debian.org/debian-security|http://mirrors.tuna.tsinghua.edu.cn/debian-security|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        tini \
        ca-certificates tzdata \
        tigervnc-standalone-server tigervnc-tools \
        chromium \
        libnss3 libatk-bridge2.0-0t64 libdrm2 libxkbcommon0 libgbm1 libasound2t64 \
        fonts-wqy-microhei fontconfig \
        upx-ucl \
    && ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone \
    && fc-cache -fv >/dev/null \
    && mkdir -p /root/chromium-profile /run/dbus \
    && : "===== 1. mesa/LLVM/Z3 软件渲染栈 (~191MB) =====" \
    && rm -f /usr/lib/x86_64-linux-gnu/libLLVM.so* \
             /usr/lib/x86_64-linux-gnu/libLLVM-*.so* \
             /usr/lib/x86_64-linux-gnu/libgallium-*.so* \
             /usr/lib/x86_64-linux-gnu/libz3.so* \
    && rm -rf /usr/lib/x86_64-linux-gnu/dri \
    && : "===== 2. perl 全家 (~54MB) =====" \
    && rm -rf /usr/share/perl /usr/share/perl5 /etc/perl \
              /usr/lib/x86_64-linux-gnu/perl \
              /usr/lib/x86_64-linux-gnu/perl-base \
    && rm -f /usr/bin/perl* /usr/lib/x86_64-linux-gnu/libperl.so* \
    && : "===== 2b. 残留的 perl 脚本（解释器已删，纯死文件）=====" \
    && (for f in /usr/bin/*; do head -c 64 "$f" 2>/dev/null | grep -q '^#!.*perl' && rm -f "$f"; done; true) \
    && : "===== 3. Vulkan 全栈（验证层 + 软件渲染，chromium 不硬链接）~29MB =====" \
    && rm -f /usr/lib/chromium/libVkLayer_khronos_validation.so \
             /usr/lib/chromium/libVkICD_mock_icd.so \
             /usr/lib/chromium/libvk_swiftshader.so \
             /usr/lib/chromium/libvulkan.so.1 \
             /usr/lib/chromium/libvulkan.so.1.TOC \
             /usr/lib/chromium/vk_swiftshader_icd.json \
    && : "===== 3b. crashpad handler 必须保留原二进制 =====" \
    && : "  分组还原实验证实：stub（sleep infinity / exit 0）会让 Chromium 卡死在启动早期，" \
    && : "  DevTools 永不绑定（进程数 4 vs 基线 13）。Chromium 必须 posix_spawn 它并等握手。" \
    && : "===== 3c. 字体只留文泉驿微米黑（Noto CJK 19MB + DejaVu 2.5MB 删掉）=====" \
    && rm -rf /usr/share/fonts/opentype/noto /usr/share/fonts/truetype/dejavu \
    && fc-cache -f >/dev/null 2>&1 \
    && : "===== 3d. 纯死文件：bash 补全脚本、许可证全文、容器里用不到的二进制 =====" \
    && rm -rf /usr/share/bash-completion /usr/share/common-licenses \
    && rm -f /usr/bin/tar /usr/bin/lsblk /usr/bin/lscpu /usr/bin/vdir /usr/bin/diff \
    && : "===== 4. 包管理 / openssl / coreutils 哈希 + 连带库 (~15MB) =====" \
    && rm -f /usr/bin/apt /usr/bin/apt-* /usr/bin/dpkg /usr/bin/dpkg-* /usr/bin/sqv \
             /usr/bin/systemctl /usr/bin/localedef /usr/bin/openssl \
             /usr/bin/sha1sum /usr/bin/sha224sum /usr/bin/sha256sum \
             /usr/bin/sha384sum /usr/bin/sha512sum /usr/bin/md5sum /usr/bin/cksum \
             /usr/lib/x86_64-linux-gnu/libapt-pkg.so* \
             /usr/lib/x86_64-linux-gnu/libapt-private.so* \
             /usr/lib/x86_64-linux-gnu/libcrypto.so.3 \
             /usr/lib/x86_64-linux-gnu/libssl.so.3 \
    && rm -rf /var/lib/dpkg /var/lib/apt /var/cache/apt /var/cache/debconf \
              /usr/share/mime /usr/share/gtk-3.0 \
              /usr/lib/systemd /lib/systemd /etc/systemd \
              /usr/lib/x86_64-linux-gnu/systemd \
    && rm -f /usr/bin/systemd-* /usr/bin/tini-static \
    && : "===== 4a. 断链死文件：systemd 客户端工具（libsystemd-shared 已删）与 mesa GLX 残留 =====" \
    && rm -f /usr/bin/busctl /usr/bin/hostnamectl /usr/bin/journalctl /usr/bin/kernel-install \
             /usr/bin/localectl /usr/bin/loginctl /usr/bin/networkctl /usr/bin/timedatectl \
             /usr/bin/varlinkctl /usr/bin/systemd-escape /usr/bin/systemd-ask-password \
             /usr/lib/x86_64-linux-gnu/libGLX_indirect.so.0 \
             /usr/lib/x86_64-linux-gnu/libGLX_mesa.so.0 \
             /usr/lib/x86_64-linux-gnu/libGLX_mesa.so.0.0.0 \
    && : "===== 4b. PAM 模块与 shadow 工具（Xvnc 链接 libpam，但 -SecurityTypes None 下不认证）=====" \
    && rm -rf /etc/pam.d /usr/lib/x86_64-linux-gnu/security \
    && rm -f /usr/bin/login /usr/bin/chfn /usr/bin/chsh /usr/bin/chpasswd /usr/bin/passwd \
             /usr/bin/newgrp /usr/bin/su /usr/bin/sg /usr/bin/gpasswd /usr/bin/expiry \
    && : "===== 4c. dbus 守护进程（保留 libdbus-1 与 dbus-uuidgen）=====" \
    && rm -f /usr/bin/dbus-daemon /usr/bin/dbus-launch /usr/bin/dbus-monitor /usr/bin/dbus-send \
             /usr/bin/dbus-update-activation-environment /usr/bin/dbus-cleanup-sockets \
             /usr/bin/dbus-test-tool \
    && : "===== 4d. /usr/sbin 全是 fsck/getty/dpkg 之类，容器里用不到 =====" \
    && rm -rf /usr/sbin/* \
    && : "===== 5. gconv 字符集转换模块白名单（chromium/node 用 ICU，不走 glibc iconv）=====" \
    && find /usr/lib/x86_64-linux-gnu/gconv -type f \
         ! -name 'gconv-modules*' ! -name 'UTF-*.so' ! -name 'UNICODE.so' \
         ! -name 'ISO8859-1.so' ! -name 'ISO8859-15.so' \
         ! -name 'GB18030.so' ! -name 'GBK.so' ! -name 'EUC-CN.so' \
         -delete \
    && : "===== 6. xkb 键盘布局裁剪（只留常用，Xvnc 启动时用 xkbcomp 编译 keymap）=====" \
    && find /usr/share/X11/xkb/symbols -type f \
         ! -name 'pc' ! -name 'us' ! -name 'inet' ! -name 'group' ! -name 'ctrl' \
         ! -name 'altwin' ! -name 'keypad' ! -name 'capslock' ! -name 'shift' \
         ! -name 'level3' ! -name 'srvr_ctrl' ! -name 'bksp' ! -name 'terminate' \
         ! -name 'nbsp' ! -name 'typo' ! -name 'compose' ! -name 'cn' ! -name 'de' \
         -delete \
    && find /usr/share/X11/xkb/rules -type f ! -name 'evdev*' -delete \
    && : "===== 7. 时区数据裁剪（JS Date/Intl 用 ICU 自带 tzdata，不依赖系统 zoneinfo）=====" \
    && find /usr/share/zoneinfo -mindepth 1 -maxdepth 1 -type d \
         ! -name 'Asia' ! -name 'Etc' -exec rm -rf {} + \
    && find /usr/share/zoneinfo/Asia -mindepth 1 -maxdepth 1 ! -name 'Shanghai' -delete 2>/dev/null || true \
    && find /usr/share/zoneinfo/Etc -mindepth 1 -maxdepth 1 ! -name 'UTC' -delete 2>/dev/null || true \
    && find /usr/share/zoneinfo -maxdepth 1 -type f \
         ! -name 'UTC' ! -name 'zone.tab' ! -name 'zone1970.tab' ! -name 'iso3166.tab' \
         -delete 2>/dev/null || true \
    && : "===== 8. 文档 / 主题 / locale 白名单 =====" \
    && find /usr/lib/chromium/locales -type f ! -name 'zh-CN.pak' ! -name 'en-US.pak' -delete 2>/dev/null || true \
    && rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/* \
        /usr/share/icons/* /usr/share/themes/* \
    && find /usr/share/locale -mindepth 1 -maxdepth 1 \
        ! -name 'en*' ! -name 'zh*' ! -name 'locale.alias' \
        -exec rm -rf {} + 2>/dev/null || true \
    && : "===== 9. UPX：只压 exec 一次的小二进制 =====" \
    && upx --best --lzma /usr/bin/Xtigervnc \
    && rm -f /usr/bin/upx /usr/bin/upx-ucl \
    && : "===== 体积自检 =====" \
    && echo "SLIM REPORT:" \
    && du -sh /usr/lib/chromium /usr/lib/x86_64-linux-gnu /usr/local /usr/share /usr/bin 2>/dev/null \
    && du -sh / 2>/dev/null | tail -1

COPY --from=builder /usr/local/bin/node /usr/local/bin/node
COPY --from=builder /usr/local/lib/node_modules/@playwright /usr/local/lib/node_modules/@playwright
COPY --from=builder /usr/local/lib/node_modules/ws /usr/local/lib/node_modules/ws
COPY --from=builder /opt/novnc /usr/share/novnc

COPY scripts/sandbox-proxy.js /usr/local/bin/sandbox-proxy.js
COPY scripts/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
COPY --from=builder /opt/envd /usr/local/bin/envd
RUN chmod +x /usr/local/bin/envd

EXPOSE 6080 9222 8931 49983
ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]
