# 构建与验证 · Build and verification

## Windows x64

本版以 Windows 11 x64 为目标。下表列出已验证的构建环境。编译 Windows 桌面版使用 Flutter 与 MSVC，下载引擎使用 MinGW-w64。仓库不包含编译缓存、开发者证书或二进制依赖。

The Windows desktop uses Flutter and MSVC. The download engine uses MinGW-w64. The source tree excludes build caches, signing credentials and precompiled dependencies.

| 工具 / Tool | 要求 / Requirements |
| --- | --- |
| Flutter | 3.50.4 stable with Dart 3.14.4. Add `flutter\bin` to PATH. |
| Visual Studio 2022 | Desktop development with C++, MSVC v143, Windows 11 SDK, C++ CMake tools and Ninja. |
| MinGW-w64 | x64 GCC with C++17, POSIX threads and dlltool. Add the toolchain’s `bin` directory to PATH or supply `-MinGW`. |
| SQLite | Place `sqlite3.h` in MinGW’s `opt\include` or `include`, or supply `-SQLiteInclude`. The engine links to Windows’ winsqlite3.dll. |
| curl | The build script downloads curl 8.24.0 and verifies its pinned SHA-256 before extraction. Windows tar, CMake and Ninja are required. |
| Inno Setup 7 | The installer was tested with 7.1.1 x64 and its English and Simplified Chinese message files. Supply `-ISCC` if the compiler is not found. |

在项目根目录用 PowerShell 执行以下命令。首次构建需要下载依赖。默认生成未签名的本地构建，不会使用发布者的证书。

Run from the repository root in PowerShell. The first build needs internet access for dependencies. Local packages are unsigned by default.

```powershell
# Build the engine, run Flutter checks, compile the app and create both packages.
.\scripts\Release.ps1

# Or build the desktop application only.
.\scripts\Build-Desktop.ps1 -Test
```

生成的软件包位于 `release\`。直接运行桌面构建时使用 `build\flutter\DldmDesktop.exe`，并保留同目录的引擎、资源、扩展和声明文件。

Packages are written to `release\`. To run the desktop build, keep `build\flutter\DldmDesktop.exe` with its adjacent engine, assets, extension and notices.

可选参数包括 `-FlutterSdk`、`-MinGW`、`-SQLiteInclude`、`-ISCC` 和 `-RuntimeSource`。最后一项指向 Visual Studio 提供的 x64 `Microsoft.VC143.CRT` 目录。打包前请确认运行库分发权限。若已缓存依赖，可将原版 `curl-8.24.0.tar.xz` 放入 `build\`，在 `src\desktop` 执行 `flutter pub get --offline`，返回根目录后使用 `-NoRestore`。

The optional path parameters above override toolchain discovery. Set `-RuntimeSource` to the x64 `Microsoft.VC143.CRT` directory if needed. Check redistribution rights before distributing the runtime. For an offline build, cache the curl archive in `build\`, run `flutter pub get --offline` from `src\desktop` with a populated pub cache and use `-NoRestore` from the repository root.

## 测试 · Tests

扩展测试使用 Node.js 内置测试运行器。引擎集成测试使用本地模拟服务器，完整套件另需 Python、cryptography、psutil 和 pywin32。截图用例直接渲染 Flutter 控件和虚构任务。

Browser tests use the Node.js test runner. The full engine suite uses local fixtures and requires Python, cryptography, psutil and pywin32. The screenshot test renders Flutter widgets with sample tasks.

```powershell
node --test extensions/tests/*.test.js
.\scripts\Test-Engine.ps1 -SchedulerOnly
.\scripts\Test-Engine.ps1
python -B tests/test_qa_desktop.py -v

Push-Location src\desktop
flutter test --no-pub --dart-define=README_SHOTS=true test/readme_preview_test.dart
Pop-Location
```

<a id="verify"></a>

## 验证官方发行文件 · Verify

将 v0.5.3 的安装程序、便携 ZIP、`DLDM-Test.cer`、`SHA256SUMS.txt` 和 `SHA256SUMS.txt.p7s` 放在同一目录。在源码根目录运行下列命令，将 `-Folder` 指向该目录。该指纹属于自签测试证书，建议通过独立渠道确认。脚本不导入证书。

Place the two v0.5.3 packages, public certificate, checksum list and detached signature together. Run the command from the source root, pointing `-Folder` to that directory. Confirm the self-signed certificate fingerprint independently. The script does not install certificates or change Windows trust settings.

```powershell
.\scripts\Verify-Release.ps1 -Folder .\release -CertificateSha256 'AA79DD7516B1E8886A20B5B31416A779115CFCEC856EA3C2B9C8AC5362527246'
```

此签名清单仅覆盖原始的两个软件包。补充的源码和第三方声明单独提供。公开源码包含可移植的工具链查找逻辑，后续构建也会将补充许可装入程序目录。自行重建的文件哈希会与原签名版本不同。

The signed checksums cover the original two packages. The source archive and additional third-party notices are separate assets. This public tree adds portable toolchain discovery and includes additional notices in future builds. Rebuilt files will have different hashes from the signed release.
