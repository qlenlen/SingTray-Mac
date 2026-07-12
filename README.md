# SingTray

SingTray 是一个用 Swift 和 AppKit 原生开发的 macOS 状态栏 sing-box 管理器。

## 功能

- 导入 sing-box JSON 配置
- 导入自定义 sing-box 内核
- 通过状态栏启动和停止 TUN 模式
- 查看 sing-box 运行日志
- 一键打开 WebUI

## 构建

```sh
make build
```

## 运行

```sh
make run
```

## 打包为 app

```sh
make bundle
open .build/release/SingTray.app
```

打包时会自动生成并嵌入应用图标。

## 打包发布文件

生成可分发的 `.zip` 和 `.dmg`：

```sh
make dist VERSION=0.1.0
```

产物会输出到：

```text
dist/
```

本项目默认使用 ad-hoc 签名，未做 Apple Developer ID 公证。用户从 GitHub 下载后，首次打开可能需要在「系统设置」里允许运行。

## GitHub Release

推送 tag 后会自动构建并发布：

```sh
git tag v0.1.0
git push origin v0.1.0
```

GitHub Actions 会上传：

- `SingTray-0.1.0-macos-arm64.zip`
- `SingTray-0.1.0-macos-arm64.dmg`

## 使用说明

1. 打开 SingTray 后，点击菜单栏里的图标。
2. 选择「导入 JSON 配置...」，选择 sing-box 配置文件。
3. 选择「导入 sing-box 内核...」，选择本机 sing-box 可执行文件。
4. 选择「启动 TUN 模式」。因为 TUN 通常需要系统权限，启动和停止时会弹出 macOS 管理员授权窗口。

导入后的文件保存在：

```text
~/Library/Application Support/SingTray/
```

日志文件为：

```text
~/Library/Application Support/SingTray/sing-box.log
```
