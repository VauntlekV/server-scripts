# server-scripts

服务器脚本，经 Cloudflare Worker 发布到 <https://sh.vauntlek.cc>，push 到 main 自动部署。

## 使用

```bash
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh)                 # 交互菜单（首次运行后输入 v 即可）
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --status        # 安全状态
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --reinstall     # 重装为 Debian 13
```

不要用 `curl ... | bash`：脚本是交互式的，管道会占用 stdin。

## 功能

- SSH：改端口、公钥（粘贴 / GitHub 导入）、关闭密码登录、加固参数，改动带定时自动回滚
- Fail2ban、UFW（含 Docker 端口绕过 UFW 修复）、自动安全更新、sysctl 加固、BBR
- SSH 登录 Telegram 通知
- 用 Debian 官方网络安装器一键重装为 Debian 13（签名校验、仅下次启动生效、可撤销）

## 结构

- `public/server-harden.sh` — 脚本本体
- `public/_headers`、`public/_redirects` — 以纯文本返回 `.sh`，根路径跳转到脚本
- `wrangler.jsonc` — Worker 配置，绑定自定义域名 sh.vauntlek.cc
