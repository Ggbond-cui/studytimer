# StudyTimer

极简 macOS 菜单栏专注计时器，附带本地网络线路管理。单实例互斥、矢量菜单栏双态图标、360×460 控制面板、退出时自动恢复系统网络设置。

## 功能

- 菜单栏专注计时双态图标（专注中 / 已暂停），可一键暂停与恢复
- 内嵌本地网络内核，经 Unix Socket 控制，不开放网络端口
- 一键测速与线路切换（菜单栏与面板共用数据源）
- 配置导入（本地文件 / 链接），导入时自动附加安全基线并做内核校验
- 更新配置链接（配置菜单，仅手动触发；来源链接本地记录，无任何定时器）
- 打开诊断面板（配置菜单，随用随起的本地桥，退出即消失）
- 内核升级检查脚本 `tools/check-kernel-update.sh`（手动运行，只比对版本提示，不自动替换）
- 程序坞显示开关（默认纯菜单栏，需要时再显示）
- 自动适配所有活跃网络服务（Wi-Fi、以太网、扩展坞、雷电链路等）

## 安装

1. 双击 `dist/StudyTimer-1.0-arm64.dmg`，将 StudyTimer 拖入「应用程序」；
2. 首次打开若提示「无法验证开发者」，在终端执行：

   ```bash
   xattr -cr /Applications/StudyTimer.app
   ```

   然后再打开即可。

## 导入配置

首次启动为空白模板（仅直连），界面保持干净：不预置任何「默认方案」，导入入口收在菜单栏「配置」菜单与面板线路区的低调小按钮里。

点击菜单栏图标 →「配置」→「导入本地文件…」或「从链接导入…」（面板空态的「导入配置…」小按钮或方案行「＋」同效），导入自己的 YAML 配置后即可选择线路。个人配置保存在 `~/Library/Application Support/StudyTimer/config.yaml`，与应用包分离，更新应用不影响配置。

## 本地构建（更新本机已安装版本）

```bash
scripts/build-local.sh
```

编译 `src/main.swift` 并同步资源到 `/Applications/StudyTimer.app`，随后以本机证书 `cui-local-dev` 重签；`StudyTimerCore` 会先独立重签，确保其 SHA-256 哈希与公开发布版不同。脚本不会改动个人配置文件。

## 打包分发（生成给别人用的 DMG）

```bash
scripts/build-release.sh
```

在临时目录组装全新 `StudyTimer.app`：包内只放空白模板配置（零个人信息），使用 ad-hoc 签名（他人电脑可直接校验），产物为 `dist/StudyTimer-1.0-arm64.dmg`。

## 观测面板（随用随起）

App 本身不常驻任何面板端口，保持最小暴露面。入口有两种：菜单「配置」→「打开诊断面板」（App 内起桥，随用随起），或终端临时起桥：

```bash
st-panel            # 等价于 python3 tools/st-panel.py，Ctrl+C 即关
```

桥把 unix 控制 socket（`.ctl.sock`）与本地 metacubexd 面板（`~/.local/share/st-panel/panel`）伺服在同一个回环端口 `127.0.0.1:37221`，仅本机可见；退出后端口与进程全部消失。首次打开在面板设置页填后端地址 `http://127.0.0.1:37221`（密钥留空），之后浏览器会记住。面板资产为 MetaCubeXD 官方 release 静态文件，更新方式：下载新 `compressed-dist.tgz` 解压覆盖该目录。

## 目录结构

```
src/main.swift                  主程序（Swift 单文件，AppKit）
assets/                         Info.plist 与应用图标
resources/StudyTimerCore        本地内核（不入库）
resources/geoip.metadb          Geo 数据（不入库）
resources/geosite.dat           Geo 数据（不入库）
resources/config.template.yaml  脱敏空白配置模板
scripts/build-local.sh          本机一键更新
scripts/build-release.sh        一键生成分发 DMG
tools/st-panel.py               观测面板桥（随用随起，标准库零依赖）
tools/check-kernel-update.sh    内核升级检查（手动运行，仅比对版本）
dist/                           构建产物（不入库）
```
