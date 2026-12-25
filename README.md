# DLDM · Direct Link Download Manager

适用于 Windows 11 x64 的 HTTP(S) 直链下载工具。可单独使用，也可以让 Chrome 或 Edge 将选中的下载交给 DLDM。

**[下载 Windows 安装版](https://github.com/KingRaindrop/DLDM/releases/download/v0.5.3/DLDM-0.5.3-Setup-x64.exe)**　·　**[下载便携版](https://github.com/KingRaindrop/DLDM/releases/download/v0.5.3/DLDM-0.5.3-Portable-x64.zip)**　·　[版本说明与校验文件](https://github.com/KingRaindrop/DLDM/releases/tag/v0.5.3)

## 选择版本

| v0.5.3 | 如何使用 |
| --- | --- |
| 安装版 · 11.66 MiB | 运行 `DLDM-0.5.3-Setup-x64.exe`，安装到当前 Windows 账户。可选桌面快捷方式、开始菜单和资源管理器右键菜单。 |
| 便携版 · 12.83 MiB | 完整解压到可写目录，保留 `DLDM.portable`，启动 `DldmDesktop.exe`。队列和偏好存放在解压目录下的 `DLDM` 文件夹中。 |

本仓库用于分发 Windows 版本。GitHub 自动生成的 **Source code** 压缩包只包含仓库文档。要运行 DLDM，请选择上面的安装版或便携版。

## 使用 DLDM

- **新建下载**　按 `Ctrl+N` 粘贴直链。服务器支持分段时，DLDM 会动态划分区间、复用连接并调整并发，每个任务最多 16 路。
- **暂停与续传**　遇到无法续传的任务，暂停前会给出提示。临时链接过期时可更换地址，验证原文件后再继续。
- **后台下载**　下载时关闭窗口并选择“最小化到托盘”，可释放桌面界面占用的资源。点击托盘图标恢复。
- **下载设置**　支持限速、SOCKS5 代理、中英文界面和 16 种主题色。
- **文件管理**　可单条或批量清除历史记录，保留已下载文件。完成后可从任务菜单选择“使用 Defender 扫描”。

## 让 DLDM 接管 Chrome 或 Edge 的下载

浏览器集成默认关闭。在需要使用的浏览器中分别设置。

1. 打开 DLDM 的“浏览器集成”，选择浏览器并注册本机通信宿主，点击“打开扩展所在目录”。
2. 在地址栏输入 `chrome://extensions/` 或 `edge://extensions/`。开启开发者模式，选择“加载已解压的扩展程序”，选中程序旁的 `chromium` 文件夹。
3. 打开“DLDM 下载助手”的选项，点击“测试连接”。默认仅显示右键菜单，也可选择每次询问或按规则自动接管。

HTTP 链接会提示明文传输风险。扩展不读取浏览器 Cookie，需要登录会话的下载建议保留在浏览器中。

## 校验下载文件

本版使用 **DLDM Test Signing 自签测试证书**。Windows 可能提示未知发布者。无需导入证书或修改系统信任设置。

在下载文件所在目录打开 PowerShell，运行对应命令，将输出与 [SHA256SUMS.txt](https://github.com/KingRaindrop/DLDM/releases/download/v0.5.3/SHA256SUMS.txt) 中的同名记录比对。

```powershell
Get-FileHash .\DLDM-0.5.3-Setup-x64.exe -Algorithm SHA256
Get-FileHash .\DLDM-0.5.3-Portable-x64.zip -Algorithm SHA256
```

发行附件还提供公钥证书 `DLDM-Test.cer` 和清单分离签名 `SHA256SUMS.txt.p7s`。证书 SHA-256 指纹为 `AA79DD7516B1E8886A20B5B31416A779115CFCEC856EA3C2B9C8AC5362527246`。
