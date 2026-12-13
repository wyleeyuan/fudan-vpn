# FudanVPN

在校园网外连回复旦内网的轻量 **macOS 原生菜单栏客户端**（macOS 13+，Apple Silicon）。

核心特点：**智能分流、不开虚拟网卡（TUN）、不和 Clash / 梯子打架**——只有复旦域名、校内网段和按学校出口授权的学术库走复旦隧道，其余流量（Google、ChatGPT、GitHub、国内站点等）照常走你原本的网络或代理。

![FudanVPN 架构与分流原理](Resources/architecture.jpg)

---

## 一、工作原理（三句话看懂）

1. **纯本地代理，不开 TUN**：连上后只在本机开 `127.0.0.1:1082`（SOCKS5 分流口），不改系统路由表，因此不会和其他 VPN 的 TUN 模式抢路由。
2. **浏览器自动接管，命令行按需指向**：勾选“让浏览器走智能分流”后，系统代理指向 `1082`，浏览器开箱即用；`ssh` / `curl` / 终端脚本默认不看系统代理，需显式走 `1082`。
3. **底层隧道强绑物理网卡**：发往 `vpn.fudan.edu.cn` 的加密隧道直接绑定在物理网卡（如 `en0`）上，天然绕过 Clash / iKuuuVPN 等 `utun` 虚拟网卡，避免回环。

### 本地端口说明

| 端口 | 协议 | 用途 |
| :---: | :---: | :--- |
| **`1082`** | SOCKS5 | **智能分流口（日常用这个）**：按 `rules.conf` 判断走复旦隧道还是直连/上游代理 |
| `1080` | SOCKS5 | 裸隧道口：所有流量一律进复旦隧道，仅排错时用 |
| `1081` | HTTP | 同 `1080`，HTTP 代理协议 |

---

## 二、安装与使用

### 安装

1. 下载 `FudanVPN-x.y.z.dmg`（或本地 `./build.sh && ./Tools/install.sh` 构建），将 `FudanVPN.app` 拖入「应用程序」。
2. 因无 Apple 开发者公证，首次打开请 **右键 → 打开**；若提示「应用已损坏」，执行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/FudanVPN.app
   ```

### 使用

1. 点击菜单栏图标 → **登录**，在内置窗口扫码完成复旦统一身份认证。
2. **只需首次扫码**：本地会在 `~/Library/Application Support/FudanVPN/client_data.json`（权限 `0600`）缓存服务端会话，之后打开 App 自动续连；服务端会话过期时按钮会自动切回「扫码登录」。
3. **关窗口不等于断开**：点红叉只是收起窗口，隧道继续在后台运行。

| 菜单栏图标颜色 | 状态 |
| :---: | :--- |
| 黑 / 白（跟随系统） | 未连接 |
| 橙色 | 正在连接 |
| **浅蓝色** | 已连接 |
| 红色 | 连接失败（打开窗口查看日志） |

---

## 三、和 Clash / TUN 梯子共存

核心原则只有一条：**不要让两个软件同时开启“系统代理”**，否则会互相覆盖设置。

### 方式 A：FudanVPN 当总入口（默认，最省事）

适合绝大多数人（含 Clash 代理模式、iKuuuVPN / Clash TUN 模式）：

- **FudanVPN**：窗口里的两个复选框都保持**勾选**
  - `[x]` 让浏览器走智能分流（接管系统代理到 `1082`）
  - `[x]` 非校内流量借本机代理出去（自动探测 `7890` 等本地代理端口；若梯子是纯 TUN 模式，直连流量也会自然落入 `utun`）
- **你的梯子**：**关闭“系统代理”开关**（只保留 TUN 模式，或仅保留本地代理端口如 `7890`）。

### 方式 B：Clash 当总入口

适合“Clash 常驻系统代理、校园网偶尔按需开”：

1. **FudanVPN**：两个复选框**全部取消勾选**（既不抢系统代理，也切断上游回环）。
2. **Clash 覆写规则**：把复旦域名和校内网段指向 `1082`：
   ```yaml
   proxies:
     - {name: 复旦VPN, type: socks5, server: 127.0.0.1, port: 1082, udp: false}

   prepend-rules:
     # 登录与门户必须直连，放最前面
     - DOMAIN,id.fudan.edu.cn,DIRECT
     - DOMAIN,vpn.fudan.edu.cn,DIRECT
     - DOMAIN-SUFFIX,fudan.edu.cn,复旦VPN
     - IP-CIDR,10.0.0.0/8,复旦VPN,no-resolve
     - IP-CIDR,172.16.0.0/12,复旦VPN,no-resolve
     - IP-CIDR,202.120.224.0/19,复旦VPN,no-resolve
   ```

---

## 四、连接校内服务器（SSH / VS Code）

先确认隧道能到目标机器（把 IP 换成实际地址）：

```bash
nc -v -z -w 5 -X 5 -x 127.0.0.1:1082 10.x.x.x 22
```

- 返回 `succeeded`：链路畅通。
- 返回 `SOCKS error 3 / 5`：复旦隧道已通，但目标端口超时或被拒（内网地址失败不会错误回落直连，报错即真实状态）。

在 `~/.ssh/config` 中配置跳板（VS Code Remote-SSH 同样生效）：

```sshconfig
Host lab
    HostName 10.x.x.x
    User your-username
    ProxyCommand nc -X 5 -x 127.0.0.1:1082 %h %p
```

> 命令行临时走分流口：`ALL_PROXY=socks5h://127.0.0.1:1082 curl https://icourse.fudan.edu.cn`

---

## 五、自定义分流规则

菜单栏点击 **编辑分流规则**（文件位于 `~/Library/Application Support/FudanVPN/rules.conf`），**保存后 2 秒内自动热加载**，无需重启。

规则自上而下匹配，命中第一条生效，动作只有 `TUNNEL`（进复旦隧道）和 `DIRECT`（直连 / 交由上游代理）：

```text
DOMAIN,id.fudan.edu.cn,DIRECT
DOMAIN-SUFFIX,fudan.edu.cn,TUNNEL
IP-CIDR,10.0.0.0/8,TUNNEL,no-resolve
DOMAIN-SUFFIX,cnki.net,TUNNEL
MATCH,DIRECT
```

---

## 六、常见排错与本地构建

### 三条命令快速自检

```bash
# 1. 看系统代理指向谁（方式 A 应为 127.0.0.1:1082）
networksetup -getsocksfirewallproxy Wi-Fi

# 2. 看分流口有没有在监听
lsof -nP -iTCP:1082 -sTCP:LISTEN

# 3. 测校内专有域名（返回 200 / 302 说明隧道与校内 DNS 均正常）
curl -x socks5h://127.0.0.1:1082 -o /dev/null -s -w "%{http_code}\n" https://icourse.fudan.edu.cn
```

### 高频问题

- **Ping 不通 / UDP 用不了**：设计如此，仅代理 TCP，测连通请用 `nc -vz` 或直接连服务。
- **App 被强杀后浏览器上不了网**：系统代理停留在 `1082`，执行 `networksetup -setsocksfirewallproxystate Wi-Fi off`（或切回你的 Clash 端口）即可恢复。
- **彻底卸载**：退出 App，删除 `/Applications/FudanVPN.app` 和 `~/Library/Application Support/FudanVPN/`，无任何后台守护进程或系统扩展残留。

### 本地自行构建

需要 Xcode Command Line Tools + Go：

```bash
./build.sh              # Apple Silicon (arm64)；Intel Mac 用 ARCHS=x86_64 ./build.sh
./Tools/install.sh      # 干净安装到 /Applications/FudanVPN.app
```

---

## 七、隐私与许可

- **不存学号密码**，不读写系统钥匙串，无任何统计上报。
- 隧道协议引擎位于 `engine/`，基于 [Mythologyli/zju-connect](https://github.com/Mythologyli/zju-connect)，按 **AGPL-3.0** 协议发布，详见 [LICENSE](LICENSE)。
