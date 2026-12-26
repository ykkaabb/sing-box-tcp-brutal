# sing-box-tcp-brutal

专为 **UDP 被严重 QoS、家宽动态 IP（无公网 CGNAT）/ 手机 5G** 场景打造的一键部署与运维脚本，同时覆盖 **单机直连** 与 **双机内网中转（线路机 `realm` + 落地机 `sing-box`）** 两种架构：

* **协议栈**：`sing-box`（官方 APT 源）+ **`VLESS + xtls-rprx-vision + REALITY`**（免域名、免证书、防主动探测、抗 TLS-in-TLS）
* **中转层**：[`zhboner/realm`](https://github.com/zhboner/realm) 官方静态 `musl` 二进制（极低开销 TCP 转发，支持多端口规则管理）
* **加速层**：[`HyNetworks/tcp-brutal`](https://github.com/HyNetworks/tcp-brutal) v2（内核模块 + `brutalctl` 分组共享带宽池）+ `sbb-brutal-auto` 动态追踪家宽/5G 出口 IP
* **全主流客户端开箱即用**：**无需客户端支持 `sing-mux brutal`**，直接输出：
  * **Clash / Mihomo**（Clash Verge Rev / FlClash / Stash）单行紧凑节点（直接粘到 `proxies:` 下）
  * **通用 `vless://` 分享链接 + 终端扫码二维码**（iOS 小火箭 Shadowrocket / v2rayN / Karing / Hiddify / Loon）
  * **sing-box 客户端**（SFI / SFA / SFM）Outbound JSON

---

## 三种部署模式

| 模式 | 命令参数 | 安装组件 | 适用场景 |
| :--- | :--- | :--- | :--- |
| **双机 · 落地机** | `--landing` | 仅 `sing-box`（**不装** `tcp-brutal`） | 同机房内网落地机（可只监听内网 IP，直接输出连向线路机的客户端配置 + 线路机一键命令） |
| **双机 · 线路机** | `--relay` | `realm` + `tcp-brutal` v2 + `sbb-brutal-auto` | 同机房中转线路机（转发到落地机内网 IP，并对线路机 → 家宽公网段启用 Brutal 加速） |
| **单机一体** | `--standalone` | `sing-box` + `tcp-brutal` v2 + `sbb-brutal-auto` | 单台 VPS 直连 |

---

## 环境要求

* **系统**：Debian 11 / 12 / 13 或 Ubuntu 20.04 / 22.04 / 24.04（推荐 Debian 12+ / Ubuntu 22.04+）
* **架构**：`amd64` / `arm64`
* **内核**：需要启用 `tcp-brutal` 的机器（单机或线路机）要求 Linux Kernel **≥ 5.10**（KVM / 独服，支持 DKMS 内核模块；OpenVZ / 非特权 LXC 不可用）

---

## 快速开始

### 场景 A：双机同机房内网中转（推荐两步一次配好）

```text
[小火箭 / Clash] <=== 公网 (tcp-brutal v2 加速) ===> [线路机 realm] <=== 机房内网 ===> [落地机 sing-box REALITY]
```

**第 1 步：在【落地机】运行（仅装 `sing-box`，建议只监听内网 IP）**
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh) --landing
```
或非交互一键：
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh) --landing \
  --listen 10.0.0.2 \
  --port 443 \
  --client-host <线路机公网IP> \
  --client-port 443 \
  --sni www.microsoft.com \
  --remark "🇯🇵 日本 专线" \
  --yes
```
落地机跑完后会**直接打印**：
1. 指向**线路机公网 IP** 的 Clash 单行节点、小火箭链接/二维码、sing-box JSON；
2. 一条填好落地机内网地址的 **线路机一键部署命令**。

**第 2 步：把落地机打印出的命令复制到【线路机】执行（自动装 `realm` + `tcp-brutal` v2）**
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh) --relay \
  --port 443 \
  --remote 10.0.0.2:443 \
  --rate 150 \
  --yes
```
执行完毕即全链路打通，客户端直接导入第 1 步输出的配置即可！

---

### 场景 B：单机直连模式

交互式向导（可自由选单机 / 落地机 / 线路机）：
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh)
```

或非交互一键单机安装：
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh) --standalone \
  --port 443 \
  --sni www.microsoft.com \
  --rate 150 \
  --remark "🇯🇵 日本 专线" \
  --yes
```

---

## 安装后输出的配置示例

* **Clash / Mihomo 单行格式**（直接粘入 `proxies:` 下，**不要开 `smux`**）：
  ```yaml
  - {name: "🇯🇵 日本 专线", type: vless, server: 1.2.3.4, port: 443, uuid: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx, network: tcp, tls: true, udp: true, flow: xtls-rprx-vision, servername: www.microsoft.com, client-fingerprint: chrome, reality-opts: {public-key: xxxxx, short-id: "0123456789abcdef"}}
  ```
* **iOS 小火箭 / v2rayN / Karing / Hiddify / Loon**：标准 `vless://...` 链接 + 终端扫码二维码（**保持 Mux 关闭**）
* **sing-box 客户端（SFI / SFA / SFM）**：单行 Outbound JSON

---

## 日常管理命令（`sbb`）

安装完成后，随时输入 `sbb` 打开对应模式的交互菜单，或直接调用子命令：

| 命令 | 适用模式 | 说明 |
| :--- | :---: | :--- |
| `sbb` | 全部 | 打开交互式管理菜单 |
| `sbb info` | 单机 / 落地 | 查看 Clash 单行、小火箭链接/二维码、sing-box JSON（落地机附带线路机一键命令） |
| `sbb status` | 全部 | 查看服务状态、`realm` 规则、`brutalctl list` 与 `ss -ti` 实时拥塞控制校验 |
| `sbb rate 120` | 单机 / 线路 | 将 Brutal 下行目标速率改为 `120 Mbps`（在线连接即时生效） |
| `sbb relay list` | 线路 | 查看所有 `realm` 转发规则 |
| `sbb relay add 8443 10.0.0.3:443` | 线路 | 新增 `realm` 转发规则并自动纳入 `tcp-brutal` 追踪 |
| `sbb relay del 8443` | 线路 | 删除指定端口的 `realm` 转发规则 |
| `sbb port 8443` | 单机 / 落地 | 修改本机 `sing-box` 监听端口 |
| `sbb endpoint <IP> <端口>` | 落地 | 更新导出配置使用的线路机公网入口 |
| `sbb sni gateway.icloud.com` | 单机 / 落地 | 更换 REALITY 伪装域名并探测 TLS 1.3 |
| `sbb remark "🇯🇵 日本 专线"` | 单机 / 落地 | 修改节点备注名称并刷新客户端配置 |
| `sbb update` | 全部 | 更新本机对应组件（`sing-box` / `realm` / `tcp-brutal`）与 `sbb` 脚本自身 |
| `sbb logs` | 全部 | 查看近期服务日志 |
| `sbb uninstall` | 全部 | 完整卸载并 `brutalctl flush` 清理内核路由规则 |

---

## 调速与排错要点

* **速率不要填得过高**：`--rate` / `sbb rate` 应设为**晚高峰家宽到线路机真实可跑出带宽上限的 80%–100%**（精品优化线路机建议先从 `80`–`100` 保守测试，普通高丢包线路机从 `100`–`150` 起步）。
* **如何确认 TCP Brutal 真正生效**：客户端连上节点开始测速/看 4K 视频，在**线路机**（或单机 VPS）运行 `sbb status`，若 `ss -ti` 输出中出现 **`brutal`** 字样且 `brutalctl list` 显示活跃连接数 > 0，即已生效。
* **动态 IP 首次切换延迟**：家宽刚重拨换 IP 或手机刚切 5G 时，最初约 3 秒内建立的第 1 条连接走 BBR；3 秒后 `sbb-brutal-auto` 自动添加该出口 IP 规则，后续所有新建连接立刻走 TCP Brutal。
* **内网防火墙**：落地机只监听内网 IP 时，确保机房内网安全组放行线路机访问落地机对应 TCP 端口即可；公网只需要放行**线路机**的 `realm` 对外端口。
* **安全说明**：本仓库不包含任何硬编码密钥、UUID 或 IP，所有密钥均在你的 VPS 本机实时生成并保存在 `/etc/sing-box/config.json` 与 `/etc/sing-box-brutal/`（权限 `600`/`640`）。
