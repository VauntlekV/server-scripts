# 开发

安全漏洞不要发 issue 或 PR，按 [SECURITY.md](SECURITY.md) 私下报告。

## 结构

```
public/            Cloudflare Worker 静态资源，push 到 main 自动部署到 sh.vauntlek.cc
  v-core.sh(.sig)  已发布的脚本和签名，只由 release.sh 更新，不要直接修改
  v.sh(.sig)       已发布的快捷命令 v 启动器和签名（源码是 src/launcher.sh）
  index.html       首页（终端示意里的版本号由 release.sh 更新）
src/
  core/            公共库
  modules/         功能模块，一个菜单项一个文件
  templates/       写到服务器上的服务文件、脚本、配置
  menu.sh          菜单注册表
  main.sh
  launcher.sh      快捷命令 v 的启动器
build.sh           按顺序拼接 src/，生成 dist/v-core.sh 和 dist/v.sh（不进仓库）；发布地址 BASE_URL 在这里
release.sh         发布：测试、签名、把 dist/ 的结果放进 public/、打 tag、推送
release.pub        发布公钥，构建时嵌进脚本和启动器
CHANGELOG.md       每次发布由 release.sh 追加
docs/              改动清单与撤销（footprint.md）、网络访问与隐私（network.md）、
                   AI 巡检与备份（remote-digest.md）、Reality 目标网站（reality-targets.md）
  images/          README 截图，由 tools/screenshots.sh 生成
tools/             截图生成（screenshots.sh + ansi2svg.py，需要 python3）、Release 说明（release-notes.sh）
tests/             回归测试（.github/workflows/test.yml 在每次 push / PR 时运行）
.github/workflows/release.yml  推送发布 tag 时建 GitHub Release，说明取 CHANGELOG，附签名文件
```

源码按模块拆分，构建时合并为单个文件。PR 只改 `src/` 等源码，不用改 `public/` 里的发布文件。

## 流程

```sh
git config core.hooksPath .githooks   # 启用 pre-commit 检查（克隆后执行一次）
./build.sh
./tests/run.sh                        # --fetch：下载 sing-box 校验节点配置
```

测试不需要 root，不修改本机。shellcheck：`pip install shellcheck-py`。

PR 要通过 GitHub Actions 的 `test` 才能合并；main 不能强推、不能删除，发布 tag（`v*`）推上去后不能改、不能删。

发布（维护者）：在干净的 main 上运行 `./release.sh`（`minor` / `major` / 指定版本号见 `--help`）。
它会改版本号、按上次 tag 以来的提交写 CHANGELOG、跑测试、通过 ssh-agent 用发布私钥签名（密码管理器会弹窗确认）、
提交「发布 vX.Y.Z」、打 tag、推送，并等到线上生效；tag 推上去后 GitHub Actions 自动建 Release。
版本号只能往上走：启动器不接受比本机缓存还旧的版本。

## 约定

- **菜单项 / 直达参数**：只改 `src/menu.sh` 的 `menu_items`。已有编号不要变动，新增项往后排。
- **界面**：标题用 `title`，菜单项用 `ui_item 编号 "标题（说明）"`，输入用 `ui_prompt 变量`；结尾的（说明）自动以暗色单独显示。
  主菜单标题宽度不超过 22（一个汉字算 2）。
- **模板**：`src/templates/` 中的文件原样嵌入脚本，占位符写作 `@@NAME@@`，由 `tpl_render` 填充。
  修改服务文件模板后，确认 `tests/golden/` 的差异符合预期，再执行 `tests/render-units.sh dist/v-core.sh tests/golden` 更新。
- **新模块**：在 `src/modules/` 新建文件，常量放在文件开头，并加入 `build.sh` 的 `FILES`；函数使用模块前缀（`ld_`、`xui_` 等）。
- 写到服务器上的文件名、服务名和注释标记中的 `server-harden` 用于识别已部署内容，不要修改。
- **启动器**：改了 `src/launcher.sh` 的行为就把 `LAUNCHER_VER`（`src/core/header.sh`）和启动器里的版本标记一起 +1，已装的启动器才会被换掉。
  换发布密钥不用改版本号：内置公钥变了，启动器也会被换掉。
- **文档**：新功能往服务器上写文件 / 服务，或要连接新的外部地址，同步更新 `docs/footprint.md`、`docs/network.md`。
  主菜单有变化时运行 `tools/screenshots.sh` 更新截图（发布时也会自动重新生成）。
- **发布地址**：不要写死域名。脚本里用 `$BASE_URL`（或 `$SCRIPT_URL`、`$LAUNCHER_URL`），启动器里写 `@@BASE_URL@@`，构建时填入 `build.sh` 的 `BASE_URL`；网页和 Worker 用访问时的域名。
