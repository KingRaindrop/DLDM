<p align="center">
  <img src="installer/banner.png" alt="DLDM · Direct Link Download Manager" width="100%">
</p>

<p align="center">
  <a href="README.md">简体中文</a>　·　<strong>English</strong>
</p>

<p align="center">
  <strong>A lightweight, multi-threaded download manager for Windows 11</strong><br>
  支持多线程下载、断点续传和可选的浏览器接管。
</p>

<p align="center">
  <a href="https://github.com/KingRaindrop/DLDM/releases"><img src="docs/images/releases-en.svg" alt="Download DLDM from GitHub Releases" width="326"></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/queue-en-dark.png">
  <img src="docs/images/queue-en-light.png" alt="DLDM queue with five sample downloads, progress, parallel requests and time remaining" width="100%">
</picture>

<p align="center"><sub>Captured in the DLDM interface with sample tasks. Speeds and progress are illustrative.</sub></p>

## Start with a link

Press **Ctrl + N** and paste a direct HTTP or HTTPS link. Open a download to see which parts have reached the disk or set a speed limit for that file.

- **Parallel downloads.** When the server supports range requests, DLDM splits the file into segments, reuses connections and adapts concurrency as the transfer progresses. Each download supports up to 16 parallel requests.
- **Resume after a break.** DLDM checks saved ranges before resuming. If a link expires, supply a replacement and DLDM will check that it points to the same file. You get a warning before pausing a transfer that cannot resume.
- **Download in the background.** Choose **Minimize to tray** when closing the window. DLDM releases the desktop interface while transfers continue. Click the tray icon to return.
- **Proxies and history.** Use your system proxy or configure SOCKS5. Press **Ctrl + F** to search by name or source. Clear one or more history entries without removing the downloaded files.

| Inspect each segment | Choose your language and colors |
| :---: | :---: |
| [![Segment map and active requests](docs/images/segments-en-dark.png)](docs/images/segments-en-dark.png) | [![Language, appearance and 16 accent colors](docs/images/colors-en-light.png)](docs/images/colors-en-light.png) |

## Send downloads from your browser

Chrome and Edge integration is off by default. Choose **Right-click only**, **Ask every time** or **Use rules** to decide which downloads go to DLDM.

<details>
<summary><strong>Show setup steps and screenshot</strong></summary>

1. In DLDM, open **Browser integration**, enable the browser you use and select **Open extension folder**.
2. Visit `chrome://extensions/` or `edge://extensions/`. Enable **Developer mode**, choose **Load unpacked** and select the `chromium` folder next to the desktop executable.
3. In the extension options, select **Test connection** and choose how to handle downloads.

<img src="docs/images/browser-en-light.png" width="720" alt="Browser integration with Chrome and Edge disabled by default">

The extension does not read browser cookies. Keep downloads that require a signed-in session in your browser. Plain HTTP links always require confirmation.

</details>

## Download and verify

Choose the Windows x64 application under **Assets** on the Releases page. For a portable setup, extract the full archive to a writable folder and launch `DldmDesktop.exe`. Before upgrading, pause active transfers and exit DLDM from the tray.

The current release uses a self-signed test certificate. Windows may show an unknown publisher warning. You do not need to add the certificate to your trusted roots. See the [verification instructions](docs/BUILD.md#verify) to check signatures and SHA-256 hashes.

## Source and licenses

DLDM combines a [C++ download engine](src/core), [HTTP and proxy support](src/network), a [Flutter desktop interface](src/desktop) and a [Manifest V3 extension](extensions). The Material 3 interface offers English and Simplified Chinese, light and dark modes and 16 accent colors.

[Build and test](docs/BUILD.md) · [Browser extension](extensions/README.md) · [Third-party notices](THIRD_PARTY.md)
