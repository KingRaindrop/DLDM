<p align="center">
  <img src="installer/banner.png" alt="DLDM · Direct Link Download Manager" width="100%">
</p>

<p align="center">
  <strong>简体中文</strong>　·　<a href="README.en.md">English</a>
</p>

<p align="center">
  <strong>适用于 Windows 11 的轻量多线程下载器</strong><br>
  A lightweight download manager for Windows 11 with resumable transfers and optional browser integration.
</p>

<p align="center">
  <a href="https://github.com/KingRaindrop/DLDM/releases"><img src="docs/images/releases-zh.svg" alt="下载 DLDM · 前往 GitHub Releases" width="290"></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/queue-zh-dark.png">
  <img src="docs/images/queue-zh-light.png" alt="DLDM 下载队列，显示五个演示任务的进度、并发数和剩余时间" width="100%">
</picture>

<p align="center"><sub>截图使用演示任务，速度和进度仅用于展示界面。</sub></p>

## 从一条链接开始

按 **Ctrl + N** 粘贴 HTTP 或 HTTPS 直链，即可新建任务。点开正在下载的文件，可以查看哪些分段已经写入磁盘，也可以单独为它限速。

- **动态分段**　服务器支持范围请求时，DLDM 会拆分任务、复用连接，并根据传输情况调整并发。每个任务最多 16 路。
- **断点续传**　恢复下载前校验已保存的分段。临时链接过期后可以更换地址，确认是同一文件后继续。无法续传的任务在暂停前会提示。
- **后台下载**　关闭窗口时选择“最小化到托盘”，DLDM 会释放桌面界面，下载继续运行。点击托盘图标即可返回。
- **代理与队列**　可跟随系统代理或设置 SOCKS5。按 **Ctrl + F** 搜索文件名或来源，单条或批量清除历史记录都会保留下载文件。

| 查看分段进度 | 选择语言与主题色 |
| :---: | :---: |
| [![任务详情中的分段进度和并发数](docs/images/segments-zh-dark.png)](docs/images/segments-zh-dark.png) | [![设置中的语言、明暗模式和 16 种主题色](docs/images/colors-zh-light.png)](docs/images/colors-zh-light.png) |

## 从浏览器发送下载

Chrome 和 Edge 的接管功能默认关闭。可以只在链接上点右键时使用 DLDM，也可以设置为每次询问或按规则自动接管。

<details>
<summary><strong>查看浏览器集成步骤和截图</strong></summary>

1. 在 DLDM 的「浏览器集成」中开启对应浏览器，点击「打开扩展所在目录」。
2. 在浏览器地址栏输入 `chrome://extensions/` 或 `edge://extensions/`。开启开发者模式，选择「加载已解压的扩展程序」，选中程序旁的 `chromium` 文件夹。
3. 打开「DLDM 下载助手」的选项，点击「测试连接」，选择接管方式。

<img src="docs/images/browser-zh-light.png" width="720" alt="DLDM 的浏览器集成设置，Chrome 和 Edge 均默认关闭">

扩展不读取浏览器 Cookie。需要登录的下载建议留在浏览器中。即使启用自动接管，HTTP 明文链接仍会询问。

</details>

## 下载与校验

在 Releases 页的 **Assets** 中选择 Windows x64 程序。使用便携包时，完整解压到可写目录并启动 `DldmDesktop.exe`。使用旧版的用户请先暂停下载并退出托盘，再升级。

当前版本使用自签测试证书，Windows 可能提示未知发布者。无需将证书导入系统信任库。可按[校验说明](docs/BUILD.md#verify)核对签名和 SHA-256。

## 源码与许可

DLDM 使用 [C++ 下载引擎](src/core)、[HTTP 与代理模块](src/network)、[Flutter 桌面界面](src/desktop)和 [Manifest V3 扩展](extensions)。桌面界面采用 Material 3，支持简体中文、英语、明暗模式和 16 种主题色。

[构建与测试](docs/BUILD.md)　·　[浏览器扩展](extensions/README.md)　·　[第三方许可与署名](THIRD_PARTY.md)
