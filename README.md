# print-bridge

把 macOS 本地文件通过 Windows 中转机提交到 Ricoh 打印机队列的命令行工具。

## 配置文件

默认配置文件是 ~/.config/print-bridge/config.json，必须保持 0600 权限。密码直接写在配置文件的 ssh.password 字段中。仓库示例见 config.example.json。路径也可通过 --config 指定。

配置文件支持多个命名打印机。每个 printers.<name> 保存一套完整的 Windows 中转机、打印队列、远程目录和打印机校验地址。default_printer 指定默认项，也可以运行时通过 --printer 选择。

示例结构：

```json
{
  "default_printer": "office-ricoh",
  "printers": {
    "office-ricoh": {
      "ssh": {"host": "WINDOWS_RELAY_HOST", "port": 22, "user": "YOUR_AD_USER", "password": "YOUR_SSH_PASSWORD"},
      "print": {"printer_name": "QUEUE_NAME", "remote_dir": "C:\\Users\\YOUR_AD_USER\\print-bridge-temp"},
      "verify": {"base_url": "http://PRINTER_HOST", "history_path": "/web/guest/cn/webprinter/jobHistory.cgi"}
    }
  },
  "convert": {"pdftoppm": "/opt/homebrew/bin/pdftoppm", "magick": "/opt/homebrew/bin/magick", "identify": "/opt/homebrew/bin/identify"}
}
```

## 使用

```bash
print-bridge --dry-run /path/to/file-or-directory
print-bridge /path/to/file-or-directory
print-bridge --printer office-ricoh /path/to/file-or-directory
```

参数：

- --dry-run：只转换并列出任务
- --printer：按配置中的打印机名称选择配置
- --no-verify：跳过打印机作业历史校验
- --verify-tries：校验次数，默认 6
- --json：输出 JSON
- --keep-work：保留临时转换文件

## 安全

仓库不含真实账号、密码和内网地址。真实配置只保存在本机 ~/.config/print-bridge/config.json。
