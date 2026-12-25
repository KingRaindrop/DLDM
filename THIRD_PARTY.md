# 第三方许可与署名 · Third-party notices

以下许可适用于各自的组件。DLDM 自有代码暂未声明开源许可证。

The licenses below apply to their respective components. No open-source license has been specified for DLDM’s own code.

## 原文 · License texts

- [THIRD-PARTY-NOTICES.txt](LICENSE/THIRD-PARTY-NOTICES.txt) 包含本次构建依赖、运行库、图标字体、安装工具以及开发和测试包随附的许可原文。The file groups the original notices by component, including development and test packages.
- [Flutter-NOTICES.txt](LICENSE/Flutter-NOTICES.txt) 是 Windows 发行包内 `data/flutter_assets/NOTICES.Z` 的完整解压文本。This is the uncompressed Flutter notice bundle from the Windows release, including engine and transitive notices.
- [curl.txt](LICENSE/curl.txt) 与本次构建使用的 curl 源码包中的 `COPYING` 一致。This file is an exact copy of the license shipped with the curl sources.

## 组件 · Components

| 组件 / Component | 使用位置 / Use | 上游与声明 / Upstream |
| --- | --- | --- |
| Flutter 3.50.4 | 桌面界面、Windows runner 模板、引擎 / UI, Windows runner templates and engine | [Flutter license](https://github.com/flutter/flutter/blob/fd84ba6db81a704a5cc59ea539c3ecc244c930b3/LICENSE) · [Patent grant](https://github.com/flutter/flutter/blob/fd84ba6db81a704a5cc59ea539c3ecc244c930b3/PATENT_GRANT) |
| Dart 3.14.4 | 桌面端与本地化 / Desktop logic and localization | [Dart SDK](https://github.com/dart-lang/sdk) · [Locked package versions](src/desktop/pubspec.lock) |
| Material UI, Cupertino UI, intl and other Dart packages | 控件与本地化 / Widgets and localization | [material_ui](https://pub.dev/packages/material_ui) · [cupertino_ui](https://pub.dev/packages/cupertino_ui) · [intl](https://pub.dev/packages/intl) |
| Material Icons by Google | Flutter 构建时提取所用字形 / Font subset produced by Flutter | [Material Design Icons](https://github.com/google/material-design-icons) · [CC BY 4.0 text supplied with the Flutter font](https://creativecommons.org/licenses/by/4.0/) |
| libcurl 8.24.0 | 网络传输 / Network transfers | [curl copyright](https://curl.se/docs/copyright.html) |
| SQLite | 使用头文件并调用系统 winsqlite3.dll / API header and the Windows SQLite library | [SQLite copyright](https://sqlite.org/copyright.html) |
| MinGW-w64 runtime, winpthreads | C++ 引擎的静态运行库 / Runtime code linked into the engine | [MinGW-w64](https://www.mingw-w64.org/) · [winpthreads notices](https://github.com/mingw-w64/mingw-w64/blob/master/mingw-w64-libraries/winpthreads/COPYING) |
| GCC 8.1.0 runtime | GCC 运行库 / GCC runtime libraries | [GCC Runtime Library Exception 3.1](https://www.gnu.org/licenses/gcc-exception-3.1.html) · [GNU GPL v3](https://www.gnu.org/licenses/gpl-3.0.html) |
| Inno Setup 7.1.1 | 安装和卸载 / Setup and uninstall | [Inno Setup by Jordan Russell and Martijn Laan](https://jrsoftware.org/isinfo.php) · [License](https://jrsoftware.org/files/is/license.txt) |

Windows API、系统组件和 Microsoft Visual C++ 运行库遵循微软各自的使用及分发条款。仓库不包含 Windows SDK、Visual Studio、编译器或可再发行运行库二进制文件。

Windows system components and the Microsoft Visual C++ runtime are governed by Microsoft’s applicable terms. This source tree does not ship the Windows SDK, Visual Studio, compilers or redistributable DLLs.

测试和开发工具由开发者自行安装。重新生成品牌素材时使用 Pillow，运行额外测试可能需要 Python、cryptography、psutil 和 Node.js。更换依赖或工具链版本后，发布前请核对并更新相应许可。

Development tools are installed separately. Artwork generation uses Pillow. Additional tests use Python, cryptography, psutil and Node.js. Review the notices when changing dependencies or toolchain versions.
