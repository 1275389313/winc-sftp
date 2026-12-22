# winc-sftp

Winc 的 SFTP 上传插件。插件目录是 [`plugins/winc-sftp-upload`](plugins/winc-sftp-upload)。

## 安装插件

1. 安装 PuTTY，确保本机有 `pscp.exe` 和 `psftp.exe`。插件会在运行前检查这两个程序。若不在 PATH 中，脚本会查找 `C:\Program Files\PuTTY\`。
2. 打开 Winc「设置 → 插件 → 添加插件」。
3. 开发时选择「加载开发插件」，指向 `plugins/winc-sftp-upload`。也可以选择该插件目录，或用 `winc plugin pack plugins/winc-sftp-upload` 打成 ZIP 再安装。
4. 启用插件，批准启动 `powershell`、`pscp`、`psftp`。

若你已经加载过开发插件，先重新拉取本仓库，再在 Winc 里重新加载该开发插件。仍看到旧脚本时，移除后再加载同一目录。插件脚本现为带 BOM 的 UTF-8，这样 Windows PowerShell 5.1 能按 UTF-8 解析中文。

## 怎么用

项目里放好 `.vscode/sftp.json` 后：

- 可在编辑区、文件树或标签页对一个文件右键，选择「SFTP：上传此文件」。没有这份配置时，上传菜单和命令不出现。
- 在文件树对一个文件夹右键，选择「SFTP：上传此文件夹」。只上传当前这一个文件夹，并保留目录层级。文件夹上传会遵守 `ignore`；若配置了存在的 `ignoreFile`，也会读取其中的规则。
- 若配置里 `uploadOnSave` 为 `true`，保存文件后会自动上传该文件。为 `false` 或未写时不自动上传。成功通知是较短的「已上传 相对路径」。
- 上传进行中，打开「设置 → 插件 → SFTP 上传」：该页「后台命令」显示「正在后台运行」；「输出记录」点「查看」可看到开始上传、百分比和文件夹已完成数量。Winc 0.3.978 没有单独的上传进度条，成功或失败通知在命令结束后才出现。

配置至少需要 `host`、`username`、`password`、`remotePath`。`port` 缺省 22。有 `context` 时，相对路径相对该子目录计算。远程落点是 `remotePath` 加上这段相对路径。

`uploadOnSave` 为 `true` 但配置缺字段或不合法时，保存后会提示失败，提示里不含密码。配置是数组、带有 `profiles`，或 `uploadOnSave` 不是布尔值时，保存上传也会失败并说明原因。已信任的主机在保存上传时也直接上传，不会每次额外读取指纹。单文件右键 `.vscode/sftp.json` 会拒绝上传。缺少 PuTTY 时，插件会在运行前要求 `pscp` 和 `psftp`。

第一次连接时，插件会显示主机、端口和指纹，确认后才写入 PuTTY 信任记录并上传。已经信任时直接上传，不再每次先额外读取指纹。已保存指纹若与当前主机不一致，pscp 会先失败，插件再读取当前指纹并弹出确认窗口，同时显示主机、端口、已保存指纹和当前指纹。确认替换后才改写记录并继续上传；取消或关闭则失败，已保存指纹保持不变。确认后会再次读取完整主机公钥；若 ssh-keyscan 失败，会改用 SSH 握手。确认窗口返回后如果上传失败或脚本异常，仍会显示原因。远程目录已存在时不会先跑建目录。

更完整的说明见插件内的 [README](plugins/winc-sftp-upload/README.md)。

## 本地检查

不连接真实服务器：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-WincSftp.ps1
winc plugin check .\plugins\winc-sftp-upload
```

本地检查会确认 `HostKey.ps1`、`HostKeyFetch.ps1`、`HostKeyDialog.ps1`、`upload.ps1`、`WincSftp.ps1` 带 UTF-8 BOM，并且能被 PowerShell 解析。
