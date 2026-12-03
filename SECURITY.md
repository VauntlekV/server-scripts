# 安全策略

vkit 以 root 运行，会改 SSH、防火墙和系统服务，安全问题请先私下报告，不要发公开 issue。

## 怎么报告

用 GitHub 的私密漏洞报告：[Security → Report a vulnerability](https://github.com/VauntlekV/vkit/security/advisories/new)。
只有维护者能看到，之后的沟通和修复也在那里进行。

请尽量写清：

- 版本号（菜单标题里的版本，或 `grep SCRIPT_VERSION= /root/.server-harden/v-core.sh`）和系统（如 Debian 13）；
- 用到的功能（菜单编号或直达参数）；
- 复现步骤，以及能造成什么后果；
- 修复建议（有的话）。

收到后会尽快回复。确认后修复并发布新版本，服务器上的 `v` 下次运行时自动更新；修复发布后再公开细节，愿意的话会在 Release 说明里致谢。

## 支持的版本

只维护最新版。快捷命令 `v` 每次运行都会更新到最新版，修复不会回补到旧版本。

## 范围

**在范围内**：

- 脚本本身（`v-core.sh`）和快捷命令启动器（`v`）；
- 脚本写到服务器上的文件：通知脚本、定时任务、服务文件、配置模板（见 [docs/footprint.md](docs/footprint.md)）；
- 发布签名的校验流程（见 README 的[签名校验](README.md#签名校验)）；
- 网站 sh.vauntlek.cc 和它的 Worker（分流生成器、IP 检测、`/api/ip`）。

例如：普通用户或远程访问者借脚本装的东西拿到 root、读到密钥 / 节点凭据；签名校验能被绕过；脚本的输入校验漏洞导致在服务器上执行命令；通知或 AI 巡检摘要泄露 UUID、密码、密钥。

**不在范围内**：

- 第三方组件本身的漏洞（sing-box、3x-ui / Xray、EasyTier、Fail2ban、XanMod 等），请报给上游；
- 需要已经有 root 权限才能利用的问题；
- 对 sh.vauntlek.cc 的流量型攻击（DoS）、限流阈值高低；
- 按设计如此的行为：SSH 加固采用「root + 公钥登录」（理由见 README 的免责声明）。

测试请用你自己的服务器，不要拿别人的机器或节点验证；也不要对 sh.vauntlek.cc 做大量自动扫描。

## 发布密钥

线上脚本和启动器都用下面这把密钥签名（`ssh-keygen -lf release.pub`）：

```
SHA256:xfQrM06p6BynLM7QMMeFk2PaGNSJiADbgJYP13G9HSs v-release (ED25519)
```

如果怀疑发布私钥泄露，也按上面的方式报告。万一要更换密钥，会在 Release 说明和 README 里写明新公钥；已装的服务器需要重新运行一次安装命令。
