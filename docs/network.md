# 网络访问与隐私

v 不收集、不上报任何数据：没有统计，没有遥测，作者的服务器上只放脚本本身。
下表是脚本会主动连接的地址，都只在用到对应功能时访问。

## 脚本本身

| 地址 | 什么时候 | 用途 |
|---|---|---|
| `sh.vauntlek.cc`（自建时是你的 `BASE_URL`） | 每次运行 `v` | 下载最新的 `v-core.sh` 和签名；安装启动器时下载 `v.sh` 和签名 |

## 按功能

| 地址 | 功能 | 用途 |
|---|---|---|
| 系统软件源（apt / apk） | 安装依赖、自动更新 | 安装 fail2ban、ufw、nginx、jq 等 |
| `github.com`、`api.github.com` | 2 添加公钥、24 重装 | 「从 GitHub 导入」时读 `github.com/用户名.keys` |
| `api.github.com`、`github.com` | 18 EasyTier、19 3x-ui、20 sing-box | 查最新版本、下载安装包（按 GitHub 给的 SHA256 校验） |
| `github.com`（Loyalsoldier、runetfreedom 的规则库） | 19 3x-ui 拦截规则 | 3x-ui 每天自动更新 geoip / geosite |
| `raw.githubusercontent.com`（SagerNet sing-geosite / sing-geoip） | 20 分流 | 下载规则集，每天 04:00 更新 |
| `deb.xanmod.org`、`dl.xanmod.org` | 16 BBRv3 | XanMod 内核软件源和签名公钥（软件源走 HTTP，由 APT 签名保护） |
| `tcpquality.ibsgss.uk` | 16 BBR 自动调优 | 取国内测速节点列表（对方能看到服务器 IP）；取不到时改用内置的三网节点 |
| `speed.cloudflare.com` | 16 BBR 自动调优 | 上传测速 |
| `www.cloudflare.com/cdn-cgi/trace` | 17 IPv6、20 节点 | 查本机公网 IP、WARP 是否生效 |
| `api.cloudflareclient.com` | 20 WARP 出站 | 注册 WARP 账号（与官方客户端相同的接口） |
| 候选的 Reality 目标网站 | 19 / 20 选目标网站 | TLS 握手测试和测延迟，不下载内容 |
| Let's Encrypt | 19 3x-ui 伪装站 / 订阅 | 申请、续期证书（不留邮箱） |
| `api.telegram.org` | 15 Telegram 通知 | 用你自己的 Bot 发消息，token 不出现在进程列表里 |
| `www.youtube.com/premium` | 15 通知里的「送中检测」 | 判断出口 IP 被 Google 定位到哪个地区 |
| `2606:4700:4700::1111` | 15 通知里的 IPv6 检测 | 探测 IPv6 是否通 |
| Debian 镜像（默认 `deb.debian.org`） | 24 重装 | 下载官方安装器，用 debian-archive-keyring 验签 |

## 网页（sh.vauntlek.cc）

- 首页、分流生成器是静态页，不收集数据。字体从 Google Fonts 加载，加载不到就用系统字体。
- `/ip` 页的探测都在浏览器里发起。查某个 IP 的归属时经本站 Worker 转查 ipquery.io、ipapi.is、ipwho.is、ip.sb，结果按网段缓存 12 小时；查上游前按来源 IP 限流。Worker 代码不写日志。

## 隐私提醒（给部署者）

- **Telegram 通知**会把登录来源 IP、公钥指纹、服务器状态发到你自己的 Bot。
- **3x-ui 用户监控**（菜单 15）会打开 Xray 访问日志，按用户统计访问的目标，用来发现扫描、BT、邮件滥发和账号共享。如果节点给别人用，请事先告知使用者，并遵守所在地关于日志和个人信息的规定。
- **AI 巡检 / 备份公钥**只能执行固定的只读命令：巡检拿摘要文本，备份导出 3x-ui 数据库（含所有用户的密钥），只给你自己信任的机器。
