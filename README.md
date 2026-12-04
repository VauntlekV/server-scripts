# vkit

新服务器初始化工具箱：SSH 加固、防火墙、Telegram 通知、代理节点、组网。一条命令装好，之后用 `v` 打开菜单。

![vkit 主菜单](docs/images/menu.svg)

## 安装

```bash
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh)
```

安装后用 `v` 打开菜单，每次运行自动使用最新版。`v` 已被别的程序占用（如 V 语言）时，快捷命令装成 `vkit`，用法一样。

首次运行会问一次系统时区（回车 = 新加坡，也可选北京、东京、洛杉矶等或直接输入时区名），日志、定时任务和通知里的时间都按它；之后不再询问，也不会再改。

### 签名校验

线上的 `v-core.sh` 和启动器都带签名（`.sig`）。快捷命令 `v` 每次更新都用内置的发布公钥验签，签名不对就丢弃、改用本地缓存；比本机已有版本还旧的也不用，防止被换回有漏洞的旧版。脚本安装启动器前也会验签。
每个版本对应一个 git tag 和 [Release](https://github.com/VauntlekV/vkit/releases)（附签过名的文件），改动见 [CHANGELOG.md](CHANGELOG.md)。

首次安装前想自己验证（需要 OpenSSH 8.1+）：

```bash
curl -fsSL -O https://sh.vauntlek.cc/v-core.sh -O https://sh.vauntlek.cc/v-core.sh.sig
echo 'v-release namespaces="v-release" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtR9/lKw1Acgbd7lwjQ717Qteu9CXIHRH7CTnwtlTZo v-release' >signers
ssh-keygen -Y verify -f signers -I v-release -n v-release -s v-core.sh.sig <v-core.sh && bash v-core.sh
```

## 改动与隐私

vkit 只在你选了某个功能时才改系统，不收集、不上报任何数据。

- [改动清单与撤销](docs/footprint.md)：每个功能写了哪些文件、服务，怎么撤销
- [网络访问与隐私](docs/network.md)：脚本会连接哪些地址，部署给别人用时的隐私提醒

进阶：

- [AI 巡检与备份](docs/remote-digest.md)：受限公钥怎么用，定时取摘要交给 AI、备份 3x-ui
- [Reality 目标网站怎么选](docs/reality-targets.md)：挑选规则、预设库，怎么加一个地区

## 功能

- **SSH 加固** — 端口、公钥、禁用密码登录；变更未确认时自动回滚
- **系统防护** — Fail2ban、UFW（按监听端口自动同步规则）、自动安全更新、sysctl 加固、BBR
- **Telegram 通知** — 登录、服务异常、资源占用、证书到期、月流量、每日摘要、3x-ui 多用户节点的异常使用提醒（扫描、BT / 邮件、账号共享、流量）；[AI 巡检](docs/remote-digest.md)（受限公钥只能取只读摘要）
- **sing-box 节点** — SS-2022、VLESS-Reality、AnyTLS、Hysteria2；NAT 端口映射、端口跳跃、中转、WARP 出站、[分流](#分流)
- **Reality 目标网站** — 测速长流量库（Mozilla、Steam、NVIDIA、Debian 等下载站，可走 CDN 但不走 Cloudflare），VPS 在美西 / 日本 / 香港 / 新加坡时再加上就近库（当地大学、本地企业官网，不走 CDN），自动挑延迟最低的作默认值；sing-box 节点、3x-ui 通用，菜单 19 / 20 里可单独测试（[详细说明](docs/reality-targets.md)）
- **3x-ui** — Reality 四种部署：自己的域名做伪装站 + 订阅；只借别人的网站、给分享链接；借别人的网站当节点 + 自己的域名发订阅；443 按 SNI 分流（自己的伪装站和借来的网站都在 443，只开 80 / 443）；拦截规则（内网、BT、邮件端口、恶意 / 钓鱼 / 挖矿），规则库每天自动更新（Geodata Auto-Update）；超额断连看门狗（`ss -K` 截断禁用账号残留长连接）
- **EasyTier** — 私有组网 / 中继
- **其它** — Swap、日志大小上限、IPv6 管理、重装 Debian 13

## 用法

```sh
v                # 菜单
v nat            # 节点管理
v nat --info     # 节点链接与客户端配置
sb               # 同 v nat（部署节点后自动安装；sb --info 同 v nat --info）
v --relay        # 设为中转
v --route '…'    # 添加分流规则组；不带参数打开分流菜单
v --status       # 安全状态
v --ufw-sync     # UFW 按监听端口放行，清掉没服务的端口
v --help         # 全部参数
```

## 分流

在 [sh.vauntlek.cc/route](https://sh.vauntlek.cc/route) 勾选要分流的服务，复制生成的结果：

- **sing-box（`v nat` 节点）** — 生成 `v --route` 命令，在服务器上运行后粘贴出口节点链接，或选 WARP / 直连 / 拦截
- **3x-ui** — 生成 Xray 路由规则 JSON，粘贴到面板的 `routing.rules`

可选的 geosite / geoip 按分类排好，每类最前面是 `category` 合集；默认什么都不勾。
「节点测速 / 延迟测试」一类包含 FlClash、Bettbox、Clash、sing-box、v2rayN 的默认测速地址，勾上后客户端测出的是这个出口的延迟和速度。

```sh
v --route 'name:流媒体 geosite:netflix,disney geoip:jp suffix:example.com exit:warp'
```

| 写法 | 匹配 |
|---|---|
| `geosite:名称` | 社区规则集（SagerNet sing-geosite / v2fly） |
| `geoip:国家代码` | 目标 IP 所在国家 |
| `suffix:域名` | 域名及子域名 |
| `domain:域名` | 完整域名 |
| `keyword:词` | 域名包含该词 |
| `ip:网段` | IP / CIDR |
| `name:组名` | 规则组名称，菜单里显示 |
| `exit:direct\|warp\|block` | 出口；不写则运行时粘贴节点链接 |

可以添加多组，每组一个出口；没命中的流量走默认出站。
sing-box 节点的 geosite / geoip 规则集每天 04:00（系统时区）自动更新，下载失败时沿用本机已有的版本；3x-ui 用面板自带的规则库。
旧版的 `template:` 站点模板已下线，运行 `v` 时会自动从已有规则组里去掉。

## 支持系统

Debian 12 / 13 · Ubuntu 24.04 / 26.04 · Alpine 3.18+

## 开发

```sh
./build.sh       # src/ → dist/（不进仓库）
./tests/run.sh   # 测试
./release.sh     # 发布：版本号 +1、更新日志、测试、签名、打 tag、推送、等线上生效
tools/screenshots.sh  # 重新生成 README 截图
```

push 到 main 只更新网页；服务器上运行的脚本只在 `./release.sh` 发布时更新。

自建：改 `build.sh` 里的 `BASE_URL` 和 `wrangler.jsonc` 的 `routes`，生成自己的发布密钥换掉 `release.pub`（见 `./release.sh --help`，README 里的公钥和 SECURITY.md 里的指纹也换掉），再部署到自己的 Cloudflare Worker；网页和 Worker 按访问的域名自适应。

见 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告，不要发公开 issue。

## 免责声明

- 脚本以 root 运行，会改 SSH、防火墙、内核参数等系统配置；重装功能会清空系统盘。建议先在新机器上使用，并留着服务商控制台（VNC）作为后备登录方式。
- SSH 加固按「root + 公钥登录、关闭密码」设计，适合一个人管理的 VPS；需要多人登录或审计的机器，请另建普通用户并用 sudo。
- 代理与组网功能请在遵守当地法律法规和服务商条款的前提下使用。节点给别人用时，见 [隐私提醒](docs/network.md#隐私提醒给部署者)。
- 按 MIT 许可提供，不附带任何担保。

## 许可

[MIT](LICENSE)。国旗图标来自 [flag-icons](https://github.com/lipis/flag-icons)（MIT，见 [public/flags/LICENSE](public/flags/LICENSE)）。
