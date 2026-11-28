# v

新服务器初始化工具箱：SSH 加固、防火墙、Telegram 通知、代理节点、组网。

## 安装

```bash
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh)
```

安装后用 `v` 打开菜单，每次运行自动使用最新版。

## 功能

- **SSH 加固** — 端口、公钥、禁用密码登录；变更未确认时自动回滚
- **系统防护** — Fail2ban、UFW（按监听端口自动同步规则）、自动安全更新、sysctl 加固、BBR
- **Telegram 通知** — 登录、服务异常、资源占用、证书到期、月流量、每日摘要、3x-ui 代理用户滥用（扫描、BT / 邮件、共享、流量）；AI 巡检（受限公钥只能取只读摘要、滥用告警全文、按用户的访问日志统计）
- **sing-box 节点** — SS-2022、VLESS-Reality、AnyTLS、Hysteria2；NAT 端口映射、端口跳跃、中转、WARP 出站、分流（[规则生成器](https://sh.vauntlek.cc/route)）
- **Reality 目标网站** — VPS 在美西 / 日本 / 香港 / 新加坡时，从预设库（当地大学、本地企业官网，不走 CDN）测速，自动挑延迟最低的作默认值；sing-box 节点、3x-ui、S-UI 通用
- **3x-ui** — Reality（可带伪装站 + 订阅，也可只填 Reality 目标域名）；拦截规则（内网、BT、邮件端口、恶意 / 钓鱼 / 挖矿），规则库每周自动更新
- **S-UI** — sing-box 面板，流程同 3x-ui（可带伪装站 + 订阅）；订阅带分流规则（国内直连、广告拦截），拦截 BT、25 端口、内网；和 3x-ui 二选一
- **EasyTier** — 私有组网 / 中继
- **其它** — Swap、日志大小上限、IPv6 管理、重装 Debian 13

## 用法

```sh
v                # 菜单
v nat            # 节点管理
v nat --info     # 节点链接与客户端配置
sb               # 同 v nat（部署节点后自动安装；sb --info 同 v nat --info）
v --relay        # 设为中转
v --route '…'    # 分流（命令在 sh.vauntlek.cc/route 生成）
v --status       # 安全状态
v --ufw-sync     # UFW 按监听端口放行，清掉没服务的端口
v --help         # 全部参数
```

## 支持系统

Debian 12 / 13 · Ubuntu 24.04 / 26.04 · Alpine 3.18+

## 开发

```sh
./build.sh       # src/ → public/v-core.sh
./tests/run.sh   # 测试
```

见 [CONTRIBUTING.md](CONTRIBUTING.md)。
