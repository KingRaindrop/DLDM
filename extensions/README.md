# DLDM 下载助手

这是 Direct Link Download Manager（DLDM）的浏览器扩展。

Chrome 和 Edge 共用 `chromium` 目录下的 Manifest V3 扩展。两款浏览器各自保存设置，默认仅提供右键菜单。扩展通过 Native Messaging 与当前用户的本地下载程序通信。安装和使用此扩展不需要启动桌面窗口。

## 界面语言与主题色

设置页提供 16 种主题色，默认为琥珀黄。选择后立即保存到当前浏览器，已打开的下载确认窗口会同步更新。扩展与桌面程序分别保存偏好，颜色变化不会重置确认倒计时。

扩展默认跟随浏览器界面语言。中文浏览器使用简体中文，其余语言使用英语。在设置页右上角的“界面语言”（Language）中可以单独选择简体中文或 English，选择后立即保存，无需点击“保存设置”。浏览器各自保存选择，桌面程序的语言设置独立。切换语言不会提交未保存的接管规则，也不会中断当前的下载确认倒计时。浏览器管理页中的扩展名称、说明和浏览器自身的权限提示仍跟随浏览器语言。

开发者添加语言时，复制 `chromium/locales/en.js` 并翻译各字段，保留占位符，将新字典导入 `chromium/i18n.js` 并加入 `catalogs`。语言列表和浏览器语言匹配自动读取该表。浏览器管理页的文本在 `chromium/_locales/<语言代码>/messages.json` 中单独提供。

## 开发版安装

使用 Flutter 桌面版时，直接在 DLDM 的“浏览器集成”中注册宿主，点击“打开扩展所在目录”，从第 3 步开始操作并选用程序旁的 `chromium` 文件夹。以下脚本供单独使用命令行引擎时选择。两种注册方法使用同一宿主名称，请只选一种。切换时先从原位置注销。

1. 在项目根目录运行 `.\scripts\Build.ps1`，生成 `build\dldm.exe`。
2. 为要使用的浏览器注册通信宿主。下列两行按需执行，注册仅影响当前用户。想先预览操作，可在命令末尾加 `-WhatIf`。

   ```powershell
   .\scripts\Register-Browser.ps1 -Browser Chrome
   .\scripts\Register-Browser.ps1 -Browser Edge
   ```

3. 在 Chrome 中打开 `chrome://extensions`，或在 Edge 中打开 `edge://extensions`。开启开发者模式，点击“加载已解压的扩展程序”，选择 **`extensions\chromium`**。开发版 ID 应为 `joklcacfcndbkoimedhlknndiochioog`。
4. 点击浏览器扩展菜单中的“DLDM 下载助手”，进入设置页，选择“测试连接”。显示连接正常后，在公开文件链接上点击右键，选择“使用 DLDM 下载”。可在项目根目录用 `.\build\dldm.exe list` 查看队列、状态和目标路径。

移动项目目录前，请先从旧位置注销。移除浏览器中的扩展后，按需运行以下命令注销当前用户的通信宿主。

```powershell
.\scripts\Register-Browser.ps1 -Browser Chrome -Unregister
.\scripts\Register-Browser.ps1 -Browser Edge -Unregister
```

## 接管模式

| 模式 | 行为 |
| --- | --- |
| 关闭 | 不再接管新下载，隐藏右键菜单。 |
| 仅右键 | 用户主动发送 HTTP(S) 链接。去除片段标识，保留查询参数。不会创建浏览器下载，失败时请重新用浏览器下载。 |
| 每次询问 | 仅对符合安全条件的下载弹窗。选择浏览器、关闭弹窗或 15 秒超时后尝试继续原任务。若已有弹窗，其他同时开始的下载留给浏览器。 |
| 按规则自动接管 | 必须设置允许的下载域名。默认最小文件为 10 MiB。可限定后缀，留空表示不按后缀过滤。 |

询问和自动模式要申请下载管理权限。域名匹配包含其子域名，同时检查原始和最终下载地址，排除优先。例子为允许 `example.com`，排除 `private.example.com`，扩展名填 `zip, 7z, tar.gz`。两种模式均保留右键入口，右键发送不受域名和大小规则限制。

原始或最终链接使用 HTTP 时，即使开启自动接管，DLDM 也会在请求文件前提示明文风险。右键发送时，取消、关闭弹窗或 15 秒超时都会放弃下载。浏览器已开始下载时，选择浏览器、关闭弹窗或超时会尝试恢复原任务，HTTP 连接仍可能被窃听或篡改。弹窗仅显示站点和可用的文件信息，隐藏链接路径和查询参数。

### 边界与恢复

- 询问和自动模式跳过隐私窗口、危险或待扫描下载、由其他扩展启动的任务、IP 地址和明显的本地域名、带查询参数的链接、常见脚本和可执行文件、HTML、未知长度及缺少文件名等情况。右键可发送本地 HTTP 测试链接。扩展不读取 Cookie、表单或网页内容。
- [浏览器下载事件](https://developer.chrome.com/docs/extensions/reference/api/downloads#event-onCreated)触发时文件已开始传输，少量数据可能重复请求。浏览器接口不提供完整原始请求，无法可靠识别所有 POST、登录或一次性链接。请将此类站点加入排除列表。
- 浏览器暂停后，本地程序验证链接和保存条件，并保存待接管记录。扩展再次核对后才请求取消原下载。原任务提前完成则撤销待接管记录。确认取消后才提交新任务。取消前失败时只尝试恢复本次已暂停的下载。
- 取消后无法保证浏览器能恢复。通信超时后扩展使用同一交接 ID 重试提交，状态不明或多次失败则在设置页显示“待核对的下载”。先检查浏览器下载记录和 DLDM 队列，再决定是否重新交付。中途撤销权限、禁用或卸载扩展可能需要手动恢复暂停中的下载。
- 本地宿主名称为 `com.dldm.bridge`。浏览器通过 [Chrome Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging) 或 [Edge Native Messaging](https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/native-messaging) 启动本地进程。若连接失败，检查扩展 ID、浏览器注册项和 `build\dldm.exe` 位置是否与当前项目匹配。

## 测试

从项目根目录运行，使用 Node.js 22 或更新版本，无需安装 npm 依赖。

```powershell
node --test extensions/tests/*.test.js
node --test extensions/tests/native.integration.js
```

第一条命令测试语言回退、切换时的状态保留、筛选规则、权限变化、询问和回退、重复事件、断连恢复及交接状态。浏览器接口由测试替身提供。第二条命令需先构建 Windows 可执行文件。它在独立临时目录启动本地 HTTP 服务，向真实宿主发送带长度前缀的消息，检查拒绝错误元数据、取消预备任务、幂等提交、文件名和文件内容。测试不向系统注册宿主。

实际浏览器验收需各自侧载扩展。验证首次右键、权限拒绝和撤销、询问拒绝和超时、规则命中和排除、原任务先完成、下载中关闭浏览器、重启后核对待处理记录等情形。
