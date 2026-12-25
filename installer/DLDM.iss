; Build with scripts/Release.ps1. All sources are taken from a clean staging directory.
#if Ver < EncodeVer(7,0,0)
  #error Inno Setup 7 is required
#endif
#ifndef Version
  #error Missing Version
#endif
#ifdef Token
  #ifndef TestRoot
    #error Missing test directory
  #endif
  #define Id "DLDM.TEST." + Token
  #define Product Id
  #define Software "Software\DLDM.Installer.Tests\" + Token
  #define DefaultPath TestRoot + "\DLDM"
  #define Profile TestRoot + "\profile\DLDM"
  #define Desktop TestRoot + "\Desktop"
  #define Programs TestRoot + "\Programs"
#else
  #define Id "DLDM.DirectLinkDownloadManager"
  #define Product "Direct Link Download Manager"
  #define Software "Software"
  #define DefaultPath "{localappdata}\Programs\DLDM"
  #define Profile "{localappdata}\DLDM"
  #define Desktop "{userdesktop}"
  #define Programs "{userprograms}"
#endif

[Setup]
#ifdef DLDM_SIGNED
SignedUninstaller=yes
SignTool=dldm
SignToolRetryCount=0
#endif
AppId={#Id}
AppName=DLDM
AppVerName=DLDM {#Version}
AppPublisher=Direct Link Download Manager
AppVersion={#Version}
VersionInfoVersion={#Version}.0
VersionInfoProductName={#Product}
VersionInfoDescription=DLDM {#Version} Setup
DefaultDirName={#DefaultPath}
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableWelcomePage=yes
DisableReadyPage=yes
DisableFinishedPage=no
DisableStartupPrompt=yes
DirExistsWarning=no
UsePreviousAppDir=yes
UsePreviousTasks=yes
UsePreviousLanguage=no
ShowLanguageDialog=no
LanguageDetectionMethod=uilanguage
SetupArchitecture=x64
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.19041
PrivilegesRequired=lowest
#ifndef Token
UninstallDisplayName=Direct Link Download Manager (DLDM)
#endif
UninstallDisplayIcon={app}\DldmDesktop.exe
SetupIconFile=..\src\desktop\windows\runner\resources\app_icon.ico
OutputBaseFilename=DLDM-{#Version}-Setup-x64
Compression=lzma2/ultra64
SolidCompression=yes
InternalCompressLevel=ultra
LZMAUseSeparateProcess=yes
WizardStyle=modern light
WizardSizePercent=120,135
WizardResizable=no
CloseApplications=no
RestartApplications=no
ChangesAssociations=yes
SetupMutex={#Id}.Setup
Uninstallable=yes
#ifdef Token
UninstallDisplayName=DLDM.TEST.{#Token}
#endif

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "zhcn"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:Desktop}"
Name: "starticon"; Description: "{cm:StartMenu}"
Name: "context"; Description: "{cm:Explorer}"; Flags: unchecked
Name: "localcrt"; Description: "{cm:Runtime}"; Flags: unchecked

[Files]
Source: "banner.png"; Flags: dontcopy
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#Runtime}\*.dll"; DestDir: "{app}"; Tasks: localcrt; Flags: ignoreversion uninsneveruninstall

[Icons]
Name: "{#Desktop}\DLDM"; Filename: "{app}\DldmDesktop.exe"; WorkingDir: "{app}"; Tasks: desktopicon; Flags: uninsneveruninstall
Name: "{#Programs}\DLDM"; Filename: "{app}\DldmDesktop.exe"; WorkingDir: "{app}"; Tasks: starticon; Flags: uninsneveruninstall

[Registry]
#define Verb Software + "\Classes\Directory\shell\DLDM"
#define BgVerb Software + "\Classes\Directory\Background\shell\DLDM"
Root: HKCU; Subkey: "{#Verb}"; ValueType: string; ValueData: "{cm:Here}"; Tasks: context
Root: HKCU; Subkey: "{#Verb}"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\DldmDesktop.exe"",0"; Tasks: context
Root: HKCU; Subkey: "{#Verb}\command"; ValueType: string; ValueData: """{app}\DldmDesktop.exe"" --download-here ""%1"""; Tasks: context
Root: HKCU; Subkey: "{#BgVerb}"; ValueType: string; ValueData: "{cm:Here}"; Tasks: context
Root: HKCU; Subkey: "{#BgVerb}"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\DldmDesktop.exe"",0"; Tasks: context
Root: HKCU; Subkey: "{#BgVerb}\command"; ValueType: string; ValueData: """{app}\DldmDesktop.exe"" --download-here ""%V"""; Tasks: context

[CustomMessages]
en.Desktop=Desktop shortcut
zhcn.Desktop=桌面快捷方式
en.StartMenu=Start menu shortcut
zhcn.StartMenu=开始菜单快捷方式
en.Explorer=Show “Download here with DLDM” in File Explorer
zhcn.Explorer=在资源管理器右键菜单添加「用 DLDM 下载到此处」
en.Here=Download here with DLDM
zhcn.Here=用 DLDM 下载到此处
en.Runtime=Include a private copy of the Visual C++ x64 runtime
zhcn.Runtime=在程序目录中安装独立的 Visual C++ x64 运行库
en.Found=System runtime detected. The local copy is optional.
zhcn.Found=已检测到系统运行库，可按需安装独立副本。
en.Missing=No compatible runtime found. This copy is required to start DLDM.
zhcn.Missing=未检测到兼容的系统运行库，启动 DLDM 需要独立副本。
en.Folder=Install location
zhcn.Folder=安装位置
en.Options=Shortcuts & integration
zhcn.Options=快捷方式与集成
en.Addons=Additional components
zhcn.Addons=附加组件
en.Select=Browse…
zhcn.Select=浏览…
en.Install=Install
zhcn.Install=安装
en.Repair=Repair
zhcn.Repair=修复
en.Upgrade=Upgrade
zhcn.Upgrade=升级
en.Space=Requires about %1 MiB    ·    %2 GiB available
zhcn.Space=预计占用 %1 MiB    ·    可用空间 %2 GiB
en.Insufficient=There is not enough free space. Select another drive or free up space.
zhcn.Insufficient=磁盘空间不足，请释放空间或更换安装位置。
en.PathError=Choose a writable local folder. Avoid drive roots, junctions, data folders and long paths.
zhcn.PathError=请选择可写的本地文件夹，避开磁盘根目录、目录链接、数据目录和过长的路径。
en.Busy=Close DLDM, including the tray and active downloads, then try again.
zhcn.Busy=请先暂停下载并退出 DLDM（包括托盘程序），然后重试。
en.Conflict=This location or shortcut belongs to another program. Choose an empty folder or deselect the conflicting option.
zhcn.Conflict=安装目录、快捷方式或菜单项已被占用，请选择空目录或取消冲突的选项。
en.NoDowngrade=A newer version of DLDM is already installed. No changes were made.
zhcn.NoDowngrade=已经安装了更高版本的 DLDM。为避免降级，本次安装已停止。
en.SamePath=Upgrade or repair DLDM in its existing folder.
zhcn.SamePath=请在原有安装目录中升级或修复 DLDM。
en.Scope=Current user
zhcn.Scope=仅当前用户
en.Working=Installing DLDM
zhcn.Working=正在安装 DLDM
en.Estimate=Estimating time remaining…
zhcn.Estimate=正在估算剩余时间…
en.Seconds=About %1 s remaining
zhcn.Seconds=预计剩余 %1 秒
en.Finalizing=Finishing installation…
zhcn.Finalizing=正在完成安装…
en.Done=DLDM is ready
zhcn.Done=安装完成
en.Open=Open DLDM
zhcn.Open=启动 DLDM
en.Unsafe=An installation folder has been redirected. Restore it before uninstalling.
zhcn.Unsafe=安装目录中有被重定向的文件夹，请恢复原目录后再卸载。
en.Kept=An unfinished or unrecognized download queue was kept in %1. Downloaded files were preserved.
zhcn.Kept=检测到未完成或无法识别的队列，已保留在 %1。下载文件不受影响。

[Code]
#include "ownership.iss"
#include "wizard.iss"

