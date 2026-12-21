# SFTP 上传

按当前项目的 `.vscode/sftp.json`，把一个文件上传到服务器。第一期只做右键上传。

## 安装

1. 安装 [PuTTY](https://www.chiark.greenend.org.uk/~sgtatham/putty/)，确认存在 `pscp.exe`。默认路径是 `C:\Program Files\PuTTY\pscp.exe`。
2. 打开 Winc「设置 → 插件 → 添加插件」。
3. 选择「加载开发插件」，指向本仓库的 `plugins/winc-sftp-upload` 目录；或选择该目录 / 打包后的 ZIP 安装。
4. 启用插件，并批准它启动 `powershell`、`pscp` 和 `psftp`。

本插件面向 Winc 0.3.978 及以上，仅支持 Windows。

## 配置

在项目中放置 `.vscode/sftp.json`，单个对象，至少包含：

- `host`：服务器主机名或地址
- `username`：账号
- `password`：密码
- `remotePath`：远程基准目录

可选字段：

- `port`：缺省 `22`
- `protocol`：若填写，必须是 `sftp`
- `context`：本地基准子目录。有此字段时，相对路径相对该目录计算

配置是数组，或带有 `profiles` 时，第一期会提示暂不支持。

## 使用

在编辑区或文件树中，对一个文件右键，选择「SFTP：上传此文件」。

- 只上传当前这一个文件。
- 远程路径 = `remotePath` + 本地相对路径。Windows 路径分隔符会改成 `/`。
- 文件不在本地基准目录内时拒绝上传。
- 若文件有未保存修改，会先保存再上传。
- 服务器上已有同名文件时直接覆盖。
- 远程父目录不存在时，会尽量先创建再上传。
- 成功和失败都会通知。失败不会显示成成功。

主机指纹沿用 PuTTY 已信任记录。未知指纹不会被静默接受，需要先用 PuTTY 或 `pscp` 连接并确认。

密码只写入临时文件，通过 `pscp -pwfile` 传入，用完删除。提示和日志不会显示密码。

## 第一期不做

保存时自动上传、下载、同步、忽略规则、文件夹上传、多选上传、profiles。
