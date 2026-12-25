<p align="center">
  <img src="installer/banner.png" alt="DLDM · Direct Link Download Manager" width="100%">
</p>

<p align="center">
  <a href="README.md">简体中文</a>　·　<strong>English</strong>
</p>

<p align="center">
  <strong>A lightweight, multi-threaded download manager for Windows 11</strong><br>
  Paste a direct link or send a download from Chrome or Edge. Resume transfers, track individual segments and set per-file speed limits.
</p>

<p align="center">
  <a href="https://github.com/KingRaindrop/DLDM/releases"><img src="docs/images/releases-en.svg" alt="Download DLDM from GitHub Releases" width="326"></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/queue-en-dark.png">
  <img src="docs/images/queue-en-light.png" alt="DLDM queue with five sample downloads, progress, parallel requests and time remaining" width="100%">
</picture>

<p align="center"><sub>Captured in the DLDM interface with sample tasks. Speeds and progress are illustrative.</sub></p>

## Download and resume

Press **Ctrl + N** and paste a direct HTTP or HTTPS link. Click a download in the queue to see which segments are on disk, how many requests are active and whether you can resume it.

- **Parallel transfers.** When the server supports range requests, DLDM downloads segments in parallel, reuses connections and adjusts the number of active requests up to 16 per file.
- **Resume interrupted downloads.** DLDM checks saved segments before fetching the missing parts. It warns you before you pause a transfer that cannot resume.
- **Replace an expired link.** For a paused or failed download that supports resuming, choose **Replace download link** and paste a new link to the same file. DLDM resumes if the checks pass.
- **Limit one download.** Enter `2048` in the **Speed limit (KiB/s)** field and select **Save speed limit** to cap that file at 2 MiB/s. Enter `0` to remove the limit.

| Segment progress and speed limits | Chrome and Edge integration |
| :---: | :---: |
| [![Saved segments, active requests and the speed limit for a download](docs/images/segments-en-dark.png)](docs/images/segments-en-dark.png) | [![Enable Chrome or Edge separately in Browser integration](docs/images/browser-en-light.png)](docs/images/browser-en-light.png) |

## Send downloads from your browser

Browser integration is off by default. Once you enable the extension, right-click a link and select **Download with DLDM**. You can also choose **Ask every time** or **Use rules**. For example, you can send only ZIP files of at least 100 MiB from a specific domain to DLDM.

The extension does not read browser cookies. Keep downloads that require a signed-in session in your browser. Plain HTTP links still require confirmation when rules are active.

<details>
<summary><strong>How to connect Chrome or Edge</strong></summary>

1. In DLDM, open **Browser integration**, enable the browser you use and select **Open extension folder**.
2. Visit `chrome://extensions/` or `edge://extensions/`. Enable **Developer mode**, choose **Load unpacked** and select the `chromium` folder next to the desktop executable.
3. In the extension options, select **Test connection** and choose how to handle downloads.

</details>

## Manage downloads and files

| Feature | How to use it |
| --- | --- |
| Background downloads | Close the window during a transfer and choose **Minimize to tray**. DLDM unloads the desktop interface while downloads continue. Click the tray icon to return. |
| Queue and history | Press **Ctrl + F** to search by file name or source domain. Clear individual records or several at once without deleting the files. |
| Proxies | Use the Windows system proxy or configure and test SOCKS5 in **Download defaults**. You can also choose a proxy for an individual download when you create it. |
| Disk space | When the file size is known, DLDM checks available space on the destination drive. If space runs low, free up space and resume the paused download. |
| File verification | Enter the publisher’s SHA-256 checksum when adding a download to verify it automatically on completion. You can also right-click a completed download and choose **Scan with Microsoft Defender**. |

## Download and verify DLDM

Choose the Windows x64 application under **Assets** on the Releases page. For a portable setup, extract the full archive to a writable folder and launch `DldmDesktop.exe`. Before upgrading, pause active transfers and exit DLDM from the tray.

The current release uses a self-signed test certificate. Windows may show an unknown publisher warning. You do not need to add the certificate to your trusted roots. See the [verification instructions](docs/BUILD.md#verify) to check signatures and SHA-256 hashes.

## Source and licenses

DLDM combines a [C++ download engine](src/core), [HTTP and proxy support](src/network), a [Flutter desktop interface](src/desktop) and a [Manifest V3 extension](extensions).

[Build and test](docs/BUILD.md) · [Browser extension](extensions/README.md) · [Third-party notices](THIRD_PARTY.md)
