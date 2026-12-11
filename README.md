# print-bridge

把 macOS 本地文件通过一台 Windows 中转机提交到 Ricoh 打印机队列的命令行工具。

Windows 侧使用已有的 Ricoh Windows 打印队列，因此设备会识别为 Windows 登录用户。macOS 侧只负责把 PDF、JPG、PNG 转成固定尺寸的 JPG，通过 SSH 上传，再调用 Windows 的 System.Drawing.Printing 提交打印。

## 安装

```bash
go install github.com/cyruss648/print-bridge/cmd/print-bridge@latest
```

本地开发：

```bash
go build -o print-bridge ./cmd/print-bridge
```

## 配置

默认配置文件路径：

```text
~/.config/print-bridge/config.json
```

也可以设置 PRINT_BRIDGE_CONFIG 或使用 --config。

密码不会写入配置文件。支持两种方式：

- ssh.password_env：从环境变量读取 SSH 密码
- ssh.password_file：从本机文件读取密码，建议权限 0600

示例见 config.example.json。

## 使用

预览转换结果：

```bash
print-bridge --dry-run /path/to/file-or-directory
```

实际打印：

```bash
export PRINT_BRIDGE_PASSWORD='...'
print-bridge /path/to/file-or-directory
```

常用参数：

- --dry-run：只转换并列出任务，不上传、不打印
- --no-verify：提交打印后不查询设备作业历史
- --verify-tries N：查询作业历史的次数，默认 6 次
- --json：输出 JSON
- --keep-work：保留本机临时转换文件

## 输出文件

每个 PDF 页会生成一张 A4 纵向 JPG。图片会根据原始宽高比自动使用 A4 纵向或横向。转换时统一使用白色画布并居中。

## 设备作业历史校验

如果配置了 verify.base_url 和 verify.history_path，工具会轮询设备 Web Image Monitor 的打印机作业历史，确认文档名、用户和状态为“打印完成”。

## 安全说明

仓库中不包含账号密码。密码只通过环境变量或本机密码文件读取。SSH HostKey 当前默认接受目标机返回的密钥，适合已知内网中转机场景。
