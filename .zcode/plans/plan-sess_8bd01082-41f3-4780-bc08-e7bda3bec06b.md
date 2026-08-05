## 目标
根治"偶尔还要输密码"：把现在基于「进程内 AuthorizationRef 授权缓存」的提权方式，改为基于 **sudoers NOPASSWD 白名单** 的持久化免密机制。一次性写入白名单后，启动/停止全部走 `sudo -n`，不再弹任何密码框。保留当前 ad-hoc 签名、未公证的现状，改动仅限 main.swift 与 wrapper.c（wrapper 只需新增一个首次安装辅助函数，或以现有 API 复用）。

## 根因
`main.swift:27` 的 `authRef` 是进程内缓存。`kAuthorizationFlagPreAuthorize` 只把凭证缓存在当前 `AuthorizationRef` 里，随 app 进程结束而销毁。每次重启 SingTray 都从 nil 重建 → 每次会话第一次提权必弹密码。没有 sudoers、没有特权助手，无法跨进程/跨启动持久化。

## 实现方案

### 1. 一次性安装（首次使用，仍会输一次密码）
新增 `ensureSudoers()`：
- 检测 `/etc/sudoers.d/zz-singtray` 是否存在且内容可解析（用 `visudo -cf` 校验）。
- 若不存在，用现有 `AuthorizationExecuteWithPrivileges`（wrapper.c 现成能力）一次性写入：
  - 内容：一组 `单引号包裹用户` 的用户 + `NOPASSWD:` 前缀 + 精确命令白名单（见下）。
  - 写入方式：`printf '%s\n' '<lines>' > /tmp/... && visudo -cf /tmp/... && install -o root -g wheel -m 0440 /tmp/... /etc/sudoers.d/zz-singtray && rm -f /tmp/...`。保证校验通过才落盘、权限为 0440、为 root:wheel。
- 写入前先确认当前用户（`NSUserName()`），支持 homebrew/域用户等场景。

### 2. 白名单内容（尽量收窄）
只放三条稳定、无动态参数的脚本入口，避免把 `/bin/sh -c ALL` 或动态内核路径放进 sudoers：
- 维护一个 root 属主的启动助手脚本 `singtray-run` 与停止助手脚本 `singtray-stop`（写入 appSupport，chown root:wheel, mode 755）：
  - `singtray-run`：封装 startTunMode 的 shell（cd、trap '' HUP、后台启 sing-box、写 pid、sleep、kill -0）。
  - `singtray-stop`：封装 stop 的 PID 路径（kill/sleep/kill -9/rm pid）。launchd 路径的 `launchctl kickstart` 单列一行。
- sudoers 最终类似：
  ```
  <user> ALL=(root) NOPASSWD: /bin/launchctl bootstrap system /Library/LaunchDaemons/com.singtray.sing-box.plist, /bin/launchctl bootout system/com.singtray.sing-box, /bin/launchctl kill * system/com.singtray.sing-box
  <user> ALL=(root) NOPASSWD: <appSupport>/singtray-run, <appSupport>/singtray-stop
  ```
  （launchctl kill 用 `*` 匹配 SIGTERM/SIGKILL 两个实例，仍可接受。）

### 3. 运行时改为 `sudo -n`
- 新增 `runPrivilegedShell(command)` 的 sudo 实现：用 `Process` 跑 `/usr/bin/sudo -n -- <cmd>`（绝对路径 + `?` 通配固定的 appSupport 路径，确保 sudoers 命中）。`-n` 保证不弹密码、不给 TTY。
- 若 `sudo -n` 返回非 0（说明白名单未安装/被删/权限变化），则调用 `ensureSudoers()` 重新安装后再试一次；仍失败才报错。
- `startViaLaunchd`、`installLaunchDaemon`、`uninstallLaunchDaemon`、`stop` 的 PID 兜底分支，全部改走 `sudo -n`。
- `stopViaLaunchd` 本就无特权，且 launchd 路径的 SIGTERM 也可复用 sudoers 里的 `launchctl kill`（可选）。

### 4. 还原清理
- 新增「撤销免密权限」处理：退出时可选，或在设置菜单提供，删除 `/etc/sudoers.d/zz-singtray` 与两个助手脚本，恢复正常提权模式。

### 5. 错误分支
- `sudo -n` 报「密码/权限被拒」时，明确提示（如未安装免密白名单将弹窗授权一次）。

## 涉及文件
- `Sources/SingTray/main.swift`：`ensureSudoers()`、`runPrivilegedShell()` 改造、`startTunMode`/`stop`/launchd 三方法改走 sudo、撤销清理、菜单项。
- `Sources/CSecurityHelper/wrapper.c` 与 `include/wrapper.h`：**无需改动**（首次安装可复用现成 `singtray_auth_create`+`singtray_auth_exec`；如需更精细可在 Swift 侧直接跑 osascript 一次性提权，尽量不动 C 层）。

## 安全权衡（明示）
- 授予当前用户对「既定 sing-box 启动/停止脚本 + 该 launchd 服务」的 root 免密权限。白名单精确到脚本路径与服务名，不开放任意 shell。这属于常见、可控的 sudoers 模式；作为代价，持有该用户会话 access 者无需密码即可启停 sing-box。
- 不做 `ALL` 或通配 shell 白名单，避免提权面失控。

## 验证
- `make build` 编译通过。
- 手动全流程：首次启动触发一次性授权 → 之后反复 启动/停止/重启 均无密码框。
- 撤销后应恢复需密码提示。