# sing-box-tcp-brutal

专为 **UDP 被严重 QoS、家宽动态 IP（无公网 CGNAT）/ 手机 5G** 场景打造的一键部署与维护脚本：

* **协议栈**：`sing-box`（官方 APT 源）+ **`VLESS + xtls-rprx-vision + REALITY`**（免域名、免证书、防主动探测、抗 TLS-in-TLS）
* **加速层**：[`HyNetworks/tcp-brutal`](https://github.com/HyNetworks/tcp-brutal) v2（内核模块 + `brutalctl` 分组共享带宽池）
* **动态 IP 适配**：内置轻量 `sbb-brutal-auto` 守护服务，自动追踪连入代理端口的运营商出口 IPv4/IPv6 并管理 `brutalctl` 规则，超时自动清理，不污染 VPS 其他出站流量
* **全主流客户端兼容**：**无需客户端支持 `sing-mux brutal`**，安装完成后直接输出常见客户端可用配置：
  * **Clash / Mihomo**（Clash Verge Rev / FlClash / Stash）单行紧凑节点（直接粘到 `proxies:` 下）
  * **通用 `vless://` 分享链接 + 终端二维码**（iOS 小火箭 Shadowrocket / v2rayN / Karing / Hiddify / Loon）
  * **sing-box 客户端**（SFI / SFA / SFM）Outbound JSON

---

## 环境要求

* **系统**：Debian 11 / 12 / 13 或 Ubuntu 20.04 / 22.04 / 24.04（推荐 Debian 12+ / Ubuntu 22.04+）
* **架构**：`amd64` / `arm64`
* **内核**：Linux Kernel **≥ 5.10**（KVM / 独立服务器，需允许加载 DKMS 内核模块；OpenVZ / 非特权 LXC 不可用）

---

## 一键安装

在 VPS 上以 `root` 运行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh)
```

或者下载后本地执行（安装后均会自动注册 `sbb` 快捷管理命令）：

```bash
curl -fsSL https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh -o install.sh
sudo bash install.sh
```

### 非交互式快速安装（支持传参）

```bash
sudo bash install.sh --install \
  --port 443 \
  --sni www.microsoft.com \
  --rate 150 \
  --remark "🇯🇵 日本 专线" \
  --yes
```

---

## 安装后输出的配置示例

安装完毕（或随时运行 `sbb info`）会直接打印常见客户端开箱即用的配置：

* **Clash / Mihomo 单行格式**（直接粘入 `proxies:` 下）：
  ```yaml
  - {name: "🇯🇵 日本 专线", type: vless, server: 1.2.3.4, port: 443, uuid: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx, network: tcp, tls: true, udp: true, flow: xtls-rprx-vision, servername: www.microsoft.com, client-fingerprint: chrome, reality-opts: {public-key: xxxxx, short-id: "0123456789abcdef"}}
  ```
* **iOS 小火箭 / v2rayN / Karing / Hiddify / Loon**：标准 `vless://...` 链接 + 终端扫码二维码
* **sing-box 客户端（SFI / SFA / SFM）**：单行 Outbound JSON

---

## 日常管理命令（`sbb`）

安装完成后，随时输入 `sbb` 呼出交互式菜单，也可直接使用子命令：

| 命令 | 说明 |
| :--- | :--- |
| `sbb` | 打开交互式管理菜单 |
| `sbb info` | 查看 Clash 单行配置、小火箭 `vless://` 链接与二维码、sing-box JSON |
| `sbb status` | 查看服务状态、`brutalctl list` 生效规则与 `ss -ti` 实时拥塞控制校验 |
| `sbb rate 120` | 将 Brutal 下行目标速率改为 `120 Mbps`（在线连接即时生效） |
| `sbb port 8443` | 修改监听端口并同步刷新配置 |
| `sbb sni gateway.icloud.com` | 更换 REALITY 伪装域名并探测 TLS 1.3 |
| `sbb remark "🇯🇵 日本 专线"` | 修改节点备注名称并刷新客户端配置 |
| `sbb update` | 更新 `sing-box`、`tcp-brutal` 与 `sbb` 脚本自身 |
| `sbb logs` | 查看 `sing-box` 与 `sbb-brutal-auto` 近期日志 |
| `sbb uninstall` | 完整卸载并 `brutalctl flush` 清理内核路由规则 |

---

## 客户端导入注意事项

1. **iOS Shadowrocket（小火箭）**：
   * 扫描终端二维码或复制 `vless://...` 链接导入；
   * 保持节点内的 **Mux（多路复用）关闭**（Vision 流控与 Mux 冲突，且服务端已通过 `tcp-brutal` v2 透明加速）。
2. **Clash 系列（Clash Verge Rev / FlClash / Mihomo）**：
   * 直接粘贴输出的 YAML 节点到 `proxies:` 下即可；
   * **不要开启 `smux`**（`tcp-brutal` v2 原生支持多连接分组共享总带宽池，无需客户端复用）。

---

## 调速与排错要点

* **速率不要填得过高**：`--rate` / `sbb rate` 应设为**晚高峰你家到这台 VPS 真实可跑出带宽上限的 80%–100%**（建议先从 `100`–`150` 起步测试，再逐步微调）。填得远超链路极限只会引发大量丢包重传，反而降速。
* **如何确认 TCP Brutal 已真正生效**：连上节点开始测速或播放 4K 视频，在 VPS 执行 `sbb status`，若 `ss -ti` 输出中出现 **`brutal`** 字样且 `brutalctl list` 显示活跃连接数 > 0，即已生效。
* **动态 IP 首次切换延迟**：家宽刚重拨换 IP 或手机刚切 5G 时，最初约 3 秒内建立的第 1 条连接走 BBR；3 秒后 `sbb-brutal-auto` 自动添加该出口 IP 规则，后续所有新建连接立刻走 TCP Brutal。
* **静态固定 IP 补充（可选）**：如后续有固定 IP 中转机，可在 `/etc/sing-box-brutal/settings.env` 中填写 `EXTRA_PREFIXES="1.2.3.4/32"` 并重启 `sbb-brutal-auto`。

---

## 安全说明

* 本仓库脚本**不包含任何硬编码密钥、UUID 或服务器信息**，所有密钥均在你的 VPS 本机调用 `sing-box generate` 实时生成，仅保存在 `/etc/sing-box/config.json` 与 `/etc/sing-box-brutal/`（权限 `600`/`640`）。
* 公开托管在 GitHub 上完全安全，方便随时 `curl` 拉取与长期维护。
