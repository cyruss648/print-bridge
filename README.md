# print-bridge

把 macOS 本地文件通过 Windows 中转机提交到 Ricoh 打印机队列的命令行工具。

## 配置文件

将程序放在 `bin/print-bridge`，将私有配置放在同级的 `config/config.json`，权限设为 `0600`。从任意工作目录启动都能按程序位置找到配置。路径优先级为 `--config`、`PRINT_BRIDGE_CONFIG`、程序所在 bin 目录的 `../config/config.json`、`~/.config/print-bridge/config.json`。密码写入 `ssh.password`。示例见 [config.example.json](config.example.json)。

Windows OpenSSH 需启用 SFTP，登录用户需具备远程目录写入和队列打印权限。每个文件经 SFTP 上传并核对大小，全部成功后才通过 PowerShell 按页序提交，长命令会分批执行。`print.timeout_seconds` 默认 120 秒，分别限制 SFTP 初始化、每份文件上传和每批提交。提交超时后先查询队列和设备历史，避免重复打印。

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

## 智能排版

默认逐页分析 PDF 渲染结果与校正 EXIF 方向后的图片。程序按非白内容的外接矩形选择横纵向。空白页、内容外接矩形面积小于页面 5%、短边小于纸张短边 5% 或长短边相差不超过 5% 时沿用页面方向。混合方向的 PDF 按原页序提交。

默认使用 A4、等比例适配、居中和 10 mm 安全边距。方向一致时先按整页等比缩放，再重新分配外围纯白区域以居中。方向冲突时先去除外围纯白区域，再按内容范围缩放。方向识别容差只用于判断方向，浅色印章和文字仍保留。Windows 端要求驱动提供 A4 纸型。旧配置会自动使用这些默认值。设置零边距时仍受设备可打印范围限制。

在 [config.example.json](config.example.json) 中查看 `layout`。命令行参数优先于打印机配置，打印机配置优先于全局配置。

| 参数 | 用法 |
| --- | --- |
| `orientation` | `auto` 逐页判断，`portrait` 或 `landscape` 固定纸张方向 |
| `scale` | `fit` 等比适配，`original` 只缩小超出范围的图像 |
| `margin_mm` | 以毫米计，实际范围还受 `convert.max_width` 和 `max_height` 限制 |
| `allow_upscale` | 是否允许放大小图，默认开启 |
| `detect_content` | 默认开启。关闭后按页面宽高判断，并保留原版面偏移 |
| `auto_crop` | 默认关闭。开启后所有非空页均在缩放前去除纯白外边 |

## 使用

```bash
print-bridge --dry-run /path/to/file-or-directory
print-bridge --dry-run --keep-work --orientation auto --scale fit /path/to/file.pdf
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

仓库不含真实账号、密码和内网地址。请将真实配置保存在仓库外。
