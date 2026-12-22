# Changelog

## 0.1.2

- 插件脚本改为带 BOM 的 UTF-8，避免 Windows PowerShell 5.1 按系统默认编码误读中文并导致语法错误。
- 已加载开发插件时，重新拉取后需要重新加载该插件。

## 0.1.1

- 第一次连接时由插件弹出主机指纹确认窗口，确认后写入 PuTTY 信任记录再上传。
- 拒绝或关闭确认时不写入信任记录。已保存指纹不一致时直接拒绝。

## 0.1.0

- 第一期：编辑区和文件树右键上传单个文件。
- 读取 `.vscode/sftp.json` 的 host、port、username、password、remotePath 和 context。
