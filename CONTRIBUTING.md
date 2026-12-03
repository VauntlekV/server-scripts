# 开发

## 结构

```
public/            Cloudflare Worker 静态资源，push 到 main 自动部署到 sh.vauntlek.cc
  v-core.sh        构建产物，不要直接修改
  v.sh             快捷命令 v 的启动器（构建产物，源码是 src/launcher.sh）
  index.html       首页
src/
  core/            公共库
  modules/         功能模块，一个菜单项一个文件
  templates/       写到服务器上的服务文件、脚本、配置
  menu.sh          菜单注册表
  main.sh
  launcher.sh      快捷命令 v 的启动器
build.sh           按顺序拼接 src/，生成 public/v-core.sh 和 public/v.sh；发布地址 BASE_URL 在这里
tests/             回归测试
```

源码按模块拆分，发布时合并为单个文件。

## 流程

```sh
git config core.hooksPath .githooks   # 启用 pre-commit 检查（克隆后执行一次）
./build.sh
./tests/run.sh                        # --fetch：下载 sing-box 校验节点配置
```

测试不需要 root，不修改本机。shellcheck：`pip install shellcheck-py`。

## 约定

- **菜单项 / 直达参数**：只改 `src/menu.sh` 的 `menu_items`。已有编号不要变动，新增项往后排。
- **界面**：标题用 `title`，菜单项用 `ui_item 编号 "标题（说明）"`，输入用 `ui_prompt 变量`；结尾的（说明）自动以暗色单独显示。
  主菜单标题宽度不超过 22（一个汉字算 2）。
- **模板**：`src/templates/` 中的文件原样嵌入脚本，占位符写作 `@@NAME@@`，由 `tpl_render` 填充。
  修改服务文件模板后，确认 `tests/golden/` 的差异符合预期，再执行 `tests/render-units.sh public/v-core.sh tests/golden` 更新。
- **新模块**：在 `src/modules/` 新建文件，常量放在文件开头，并加入 `build.sh` 的 `FILES`；函数使用模块前缀（`ld_`、`xui_` 等）。
- 写到服务器上的文件名、服务名和注释标记中的 `server-harden` 用于识别已部署内容，不要修改。
- **发布地址**：不要写死域名。脚本里用 `$BASE_URL`（或 `$SCRIPT_URL`、`$LAUNCHER_URL`），启动器里写 `@@BASE_URL@@`，构建时填入 `build.sh` 的 `BASE_URL`；网页和 Worker 用访问时的域名。
