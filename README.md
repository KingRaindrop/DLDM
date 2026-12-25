<p align="center">
  <img src="installer/banner.png" alt="DLDM · Direct Link Download Manager" width="100%">
</p>

<p align="center">
  <strong>简体中文</strong>　·　<a href="README.en.md">English</a>
</p>

<p align="center">
  <strong>适用于 Windows 11 的轻量多线程下载器</strong><br>
  粘贴直链，或从 Chrome、Edge 发送下载。支持动态分段、断点续传和单任务限速。
</p>

<p align="center">
  <a href="https://github.com/KingRaindrop/DLDM/releases"><img src="docs/images/releases-zh.svg" alt="下载 DLDM · 前往 GitHub Releases" width="290"></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/queue-zh-dark.png">
  <img src="docs/images/queue-zh-light.png" alt="DLDM 下载队列，显示五个演示任务的进度、并发数和剩余时间" width="100%">
</picture>

<p align="center"><sub>截图使用演示任务，速度和进度仅用于展示界面。</sub></p>

## 下载与续传

按 **Ctrl + N** 新建任务，粘贴 HTTP 或 HTTPS 直链。点击队列中的任务，即可查看分段写入进度、当前并发数和续传状态。

- **动态分段**　服务器支持范围请求时，DLDM 会把文件拆成多段并行下载，复用连接，并根据传输情况自动调整并发数。每个任务最多 16 路。
- **断点续传**　恢复时先校验已保存的分段，再下载缺失部分。如果服务器不支持续传，DLDM 会在暂停前提醒你。
- **更换过期链接**　对已暂停或失败的可续传任务，选择「更换下载链接」，粘贴同一文件的新地址。验证通过后继续下载。
- **单任务限速**　在任务详情的「限速（KiB/s）」中填入 `2048`，点击「保存限速」，即可将该任务限制在 2 MiB/s。填 `0` 取消限制。

| 分段进度与限速 | Chrome 和 Edge 浏览器接管 |
| :---: | :---: |
| [![任务详情中的分段写入进度、并发数和限速设置](docs/images/segments-zh-dark.png)](docs/images/segments-zh-dark.png) | [![在浏览器集成中分别启用 Chrome 或 Edge](docs/images/browser-zh-light.png)](docs/images/browser-zh-light.png) |

## 从浏览器发送下载

浏览器接管默认关闭。启用扩展后，右键点击链接，选择「使用 DLDM 下载」即可发送单个任务。也可以选择「每次询问」或「按规则自动接管」，例如只接管指定域名下 100 MiB 以上的 ZIP 文件。

扩展不读取浏览器 Cookie。需要登录的下载建议留在浏览器中。即使启用自动接管，HTTP 明文链接仍会询问。

<details>
<summary><strong>如何连接 Chrome 或 Edge</strong></summary>

1. 在 DLDM 的「浏览器集成」中开启对应浏览器，点击「打开扩展所在目录」。
2. 在浏览器地址栏输入 `chrome://extensions/` 或 `edge://extensions/`。开启开发者模式，选择「加载已解压的扩展程序」，选中程序旁的 `chromium` 文件夹。
3. 打开「DLDM 下载助手」的选项，点击「测试连接」，选择接管方式。

</details>

## 管理队列与文件

| 功能 | 用法 |
| --- | --- |
| 后台下载 | 下载期间关闭窗口，选择「最小化到托盘」。DLDM 会释放桌面界面并继续下载，点击托盘图标即可返回。 |
| 队列与历史 | 按 **Ctrl + F** 搜索文件名或来源域名。可单条或批量清除记录，保留已下载的文件。 |
| 下载代理 | 跟随 Windows 系统代理，或在「下载默认设置」中配置并测试 SOCKS5。新建任务时也可单独指定代理。 |
| 磁盘空间 | 文件大小已知时，DLDM 会提前检查目标盘的剩余空间。空间不足时会暂停，腾出空间后可继续。 |
| 文件校验 | 新建任务时可填入发布方提供的 SHA-256，下载完成后自动核对。也可以右键点击已完成的任务，选择「使用 Defender 扫描」。 |

## 获取并校验 DLDM

在 Releases 页的 **Assets** 中选择 Windows x64 程序。使用便携包时，完整解压到可写目录并启动 `DldmDesktop.exe`。使用旧版的用户请先暂停下载并退出托盘，再升级。

当前版本使用自签测试证书，Windows 可能提示未知发布者。无需将证书导入系统信任库。可按[校验说明](docs/BUILD.md#verify)核对签名和 SHA-256。

## 源码与许可

DLDM 使用 [C++ 下载引擎](src/core)、[HTTP 与代理模块](src/network)、[Flutter 桌面界面](src/desktop)和 [Manifest V3 扩展](extensions)。

[构建与测试](docs/BUILD.md)　·　[浏览器扩展](extensions/README.md)　·　[第三方许可与署名](THIRD_PARTY.md)
