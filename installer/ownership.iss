{ Only remove exact app-owned entries. Do not walk user download directories. }
const
  UninstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{#Id}_is1';
  ProfileFolder = '{#Profile}';
  Verb = '{#Verb}';
  BgVerb = '{#BgVerb}';
  DesktopLink = '{#Desktop}\DLDM.lnk';
  MenuLink = '{#Programs}\DLDM.lnk';

function Attr(Path: String): LongWord;
  external 'GetFileAttributesW@kernel32.dll stdcall';
function OpenFileW(Path: String; Access, Share: LongWord; SA: NativeInt;
  OpenMode, Flags: LongWord; Template: NativeInt): NativeInt;
  external 'CreateFileW@kernel32.dll stdcall';
function CloseFileHandle(H: NativeInt): Boolean;
  external 'CloseHandle@kernel32.dll stdcall';

function IsLink(const Path: String): Boolean;
var A: LongWord;
begin
  A := Attr(Path);
  Result := (A <> $FFFFFFFF) and ((A and $400) <> 0);
end;

function SafeTree(const Path: String): Boolean;
var P: String;
begin
  P := RemoveBackslashUnlessRoot(ExpandFileName(Path));
  Result := False;
  while Length(P) > 3 do begin
    if IsLink(P) then Exit;
    P := ExtractFileDir(P);
  end;
  Result := True;
end;

function SafePayload(const Path: String): Boolean;
begin
  Result := SafeTree(Path);
  if not Result then Exit;
#include "directories.inc"
end;

function NotInUse(const FileName: String): Boolean;
var H: NativeInt;
begin
  Result := not FileExists(FileName);
  if Result then Exit;
  H := OpenFileW(FileName, $10000, 0, 0, 3, $200000, 0);
  Result := H <> -1;
  if Result then CloseFileHandle(H);
end;

function Ready(const Dir: String): Boolean;
var Home: String;
begin
  Home := ExpandConstant(ProfileFolder);
  Result := NotInUse(Dir + '\DldmDesktop.exe') and NotInUse(Dir + '\DldmTray.exe') and
    NotInUse(Dir + '\dldm.exe') and NotInUse(Home + '\desktop.session') and
    NotInUse(Home + '\tray.session') and NotInUse(Home + '\worker.lock') and
    NotInUse(Home + '\queue.db');
end;

function Same(const A, B: String): Boolean;
begin
  Result := CompareText(A,B) = 0;
end;

function OwnShortcut(const Shortcut, Dir: String): Boolean;
var Shell, Link: Variant;
begin
  Result := False;
  try
    if FileExists(Shortcut) and not IsLink(Shortcut) then begin
      Shell := CreateOleObject('WScript.Shell');
      Link := Shell.CreateShortcut(Shortcut);
      Result := Same(Link.TargetPath,Dir+'\DldmDesktop.exe') and (Link.Arguments = '');
    end;
  except
    Log('Could not verify shortcut ownership');
  end;
end;

function OwnVerb(const Key, Arg, Dir: String): Boolean;
var Cmd: String;
begin
  Result := RegQueryStringValue(HKCU,Key+'\command','',Cmd) and
    Same(Cmd, '"'+Dir+'\DldmDesktop.exe" --download-here "'+Arg+'"');
end;

procedure ClearVerb(const Key, Arg, Dir: String);
var S: String;
begin
  if not OwnVerb(Key,Arg,Dir) then Exit;
  RegDeleteValue(HKCU,Key+'\command','');
  RegDeleteKeyIfEmpty(HKCU,Key+'\command');
  if RegQueryStringValue(HKCU,Key,'Icon',S) and Same(S,'"'+Dir+'\DldmDesktop.exe",0') then
    RegDeleteValue(HKCU,Key,'Icon');
  if RegQueryStringValue(HKCU,Key,'',S) and
     ((S='Download here with DLDM') or (S='用 DLDM 下载到此处')) then
    RegDeleteValue(HKCU,Key,'');
  RegDeleteKeyIfEmpty(HKCU,Key);
end;

procedure DropOptions(const Dir: String; Desktop, StartMenu, Context: Boolean);
var L: String;
begin
  L := ExpandConstant(DesktopLink);
  if Desktop and OwnShortcut(L,Dir) then DeleteFile(L);
  L := ExpandConstant(MenuLink);
  if StartMenu and OwnShortcut(L,Dir) then DeleteFile(L);
  if Context then begin
    ClearVerb(Verb,'%1',Dir);
    ClearVerb(BgVerb,'%V',Dir);
  end;
end;

{ SQLite is part of Windows 10/11. Open read-only, query only a real table.
  Unrecognized databases, errors and nonterminal downloads all fail closed. }
function DBOpen(Name: AnsiString; var DB: NativeInt; Flags: Integer; VFS: NativeInt): Integer;
  external 'sqlite3_open_v2@winsqlite3.dll cdecl delayload';
function DBClose(DB: NativeInt): Integer;
  external 'sqlite3_close@winsqlite3.dll cdecl delayload';
function DBPrepare(DB: NativeInt; SQL: AnsiString; N: Integer; var Stmt: NativeInt;
  Tail: NativeInt): Integer; external 'sqlite3_prepare_v2@winsqlite3.dll cdecl delayload';
function DBStep(Stmt: NativeInt): Integer;
  external 'sqlite3_step@winsqlite3.dll cdecl delayload';
function DBFinish(Stmt: NativeInt): Integer;
  external 'sqlite3_finalize@winsqlite3.dll cdecl delayload';

function RetiredQueue(const Path: String): Boolean;
var DB, Stmt: NativeInt; Sql: AnsiString;
begin
  Result := False;
  { Leave an interrupted transaction or unknown preexisting sidecar untouched.
    A cleanly closed DLDM queue normally has none. }
  if IsLink(Path) or (Attr(Path+'-wal') <> $FFFFFFFF) or
     (Attr(Path+'-shm') <> $FFFFFFFF) or (Attr(Path+'-journal') <> $FFFFFFFF) then Exit;
  DB := 0;
  try
    try
      if DBOpen(Utf8Encode(Path),DB,1,0) <> 0 then Exit;
      Sql := 'SELECT 1 WHERE EXISTS(SELECT 1 FROM sqlite_master WHERE type=''table'' AND name=''jobs'') '+
        'AND EXISTS(SELECT 1 FROM sqlite_master WHERE type=''table'' AND name=''queue_catalog'') '+
        'AND NOT EXISTS(SELECT id,path,positions,resumable,done,size,secret,effective,segments FROM jobs WHERE state IS NULL OR '+
        'NOT(state=''completed'' OR (state IN (''canceled'',''failed'') AND coalesce(filekey,'''')='''')))';
      if DBPrepare(DB,Sql,-1,Stmt,0) <> 0 then Exit;
      try
        Result := DBStep(Stmt) = 100;
      finally
        DBFinish(Stmt);
      end;
    finally
      if DB <> 0 then DBClose(DB);
    end;
  except
    Log('Queue identity could not be established');
    Result := False;
  end;
end;

procedure DropFile(const Name: String);
begin
  if FileExists(Name) and not IsLink(Name) then DeleteFile(Name);
end;

// Persist the hashes of local runtime copies, never claim the system CRT.
function OwnRuntime(const Dir, Name: String): Boolean;
var Hash: String;
begin
  Result := RegQueryStringValue(HKCU,UninstallKey,'DLDM.'+Name,Hash) and
    FileExists(Dir+'\'+Name) and not IsLink(Dir+'\'+Name) and
    Same(Hash,GetSHA256OfFile(Dir+'\'+Name));
end;

var PreviousCRT, PreviousCpp, PreviousAux: String;

function SnapshotRuntime(const Dir, Name: String): String;
begin
  Result := '';
  if OwnRuntime(Dir,Name) then Result := GetSHA256OfFile(Dir+'\'+Name);
end;

procedure SnapshotRuntimes(const Dir: String);
begin
  PreviousCRT := SnapshotRuntime(Dir,'vcruntime140.dll');
  PreviousCpp := SnapshotRuntime(Dir,'msvcp140.dll');
  PreviousAux := SnapshotRuntime(Dir,'vcruntime140_1.dll');
end;

procedure RuntimeOption(const Dir, Name, PreviousHash: String; Keep: Boolean);
begin
  if Keep then begin
    if not RegWriteStringValue(HKCU,UninstallKey,'DLDM.'+Name,GetSHA256OfFile(Dir+'\'+Name)) then
      Log('Could not record app-local runtime ownership');
  end else if (PreviousHash<>'') and FileExists(Dir+'\'+Name) and not IsLink(Dir+'\'+Name)
    and Same(PreviousHash,GetSHA256OfFile(Dir+'\'+Name)) then begin
    DropFile(Dir+'\'+Name);
    RegDeleteValue(HKCU,UninstallKey,'DLDM.'+Name);
  end;
end;

procedure ManageRuntime(const Dir: String; Keep: Boolean);
begin
  RuntimeOption(Dir,'msvcp140.dll',PreviousCpp,Keep);
  RuntimeOption(Dir,'vcruntime140.dll',PreviousCRT,Keep);
  RuntimeOption(Dir,'vcruntime140_1.dll',PreviousAux,Keep);
end;

function FileBytes(H: NativeInt; var Size: Int64): Boolean;
  external 'GetFileSizeEx@kernel32.dll stdcall';
function ReadBytes(H: NativeInt; Buffer: AnsiString; Count: LongWord;
  var Actual: LongWord; Overlapped: NativeInt): Boolean;
  external 'ReadFile@kernel32.dll stdcall';
function SetDisposition(H: NativeInt; InfoClass: Integer; var Remove: Byte;
  Size: LongWord): Boolean;
  external 'SetFileInformationByHandle@kernel32.dll stdcall';

function ReadSmall(H: NativeInt; MaxSize: Integer; var Data: AnsiString): Boolean;
var N: Int64; Actual: LongWord;
begin
  Result := False;
  if not FileBytes(H,N) or (N<1) or (N>MaxSize) then Exit;
  SetLength(Data,N);
  Result := ReadBytes(H,Data,N,Actual,0) and (Actual=N);
end;

{ Only the app writes this stream on a fresh temporary file, before rename.
  Never infer ownership from a name or a plausible settings value. In particular
  retain old unmarked files, user edits, and downloads whose history was cleared.
  Hold the file against replacement from verification through deletion. }
procedure DropProfileFile(const Path: String);
var H, Tag: NativeInt; Data, Hash: AnsiString; Remove: Byte;
begin
  if not FileExists(Path) or IsLink(Path) then Exit;
  H := OpenFileW(Path,$80010000,1,0,3,$200000,0);
  if H=-1 then Exit;
  try
    Tag := OpenFileW(Path+':DLDM.Profile.1',$80000000,5,0,3,$200000,0);
    if Tag=-1 then Exit;
    try
      if not ReadSmall(Tag,64,Hash) or (Length(Hash)<>64) then Exit;
    finally
      CloseFileHandle(Tag);
    end;
    if not ReadSmall(H,16384,Data) or not Same(String(Hash),GetSHA256OfString(Data)) then Exit;
    Remove := 1;
    SetDisposition(H,4,Remove,1);
  finally
    CloseFileHandle(H);
  end;
end;

procedure DropTemps(const Prefix: String);
var R: TFindRec; Id: String;
begin
  if FindFirst(Prefix+'.*.tmp',R) then try
    repeat
      Id := Copy(R.Name,Length(ExtractFileName(Prefix))+2,Length(R.Name)-Length(ExtractFileName(Prefix))-5);
      if (StrToIntDef(Id,0)>0) and (IntToStr(StrToIntDef(Id,0))=Id) then
        DropProfileFile(ExtractFilePath(Prefix)+R.Name);
    until not FindNext(R);
  finally
    FindClose(R);
  end;
end;

procedure DropBrowser(const Dir, Browser, Key: String);
var Manifest, FullKey, Current: String; Data: AnsiString;
begin
  Manifest := Dir+'\com.dldm.bridge.'+Browser+'.json';
  FullKey := '{#Software}\'+Key+'\NativeMessagingHosts\com.dldm.bridge';
  if RegQueryStringValue(HKCU,FullKey,'',Current) and Same(Current,Manifest) then begin
    RegDeleteValue(HKCU,FullKey,'');
    RegDeleteKeyIfEmpty(HKCU,FullKey);
  end;
  if not IsLink(Manifest) and LoadStringFromFile(Manifest,Data) and
     (Pos('com.dldm.bridge',String(Data))>0) and (Pos('dldm.exe',Lowercase(String(Data)))>0) then
    DropFile(Manifest);
  DropTemps(Manifest);
end;

procedure CleanProfile;
var Home, DB: String;
begin
  Home := ExpandConstant(ProfileFolder);
  if not SafeTree(Home) then Exit;
  DB := Home+'\queue.db';
  if FileExists(DB) then begin
    if RetiredQueue(DB) and NotInUse(DB) then begin
      DropFile(DB);
      if not FileExists(DB) then begin
        DropFile(DB+'-wal'); DropFile(DB+'-shm'); DropFile(DB+'-journal');
      end;
    end;
    if FileExists(DB) then begin
      Log(FmtMessage(CustomMessage('Kept'),[Home]));
      if not UninstallSilent then MsgBox(FmtMessage(CustomMessage('Kept'),[Home]),mbInformation,MB_OK);
    end;
  end;
  DropProfileFile(Home+'\theme.txt'); DropProfileFile(Home+'\accent.txt'); DropProfileFile(Home+'\language.txt');
  DropProfileFile(Home+'\downloads.dat'); DropProfileFile(Home+'\diagnostics.txt');
  { Normal application shutdown retires locks and consumes crash markers.
    A remaining unmarked file cannot be distinguished from old user data. }
  DropTemps(Home+'\theme.txt'); DropTemps(Home+'\accent.txt'); DropTemps(Home+'\language.txt');
  DropTemps(Home+'\downloads.dat'); DropTemps(Home+'\diagnostics');
  RemoveDir(Home);
end;

function InitializeUninstall: Boolean;
var Dir, Err: String;
begin
  Dir := ExpandConstant('{app}');
  Err := '';
  if not SafePayload(Dir) then Err := CustomMessage('Unsafe')
  else if not Ready(Dir) then Err := CustomMessage('Busy');
  Result := Err='';
  if not Result then SuppressibleMsgBox(Err,mbError,MB_OK,IDOK);
end;

procedure CurUninstallStepChanged(Step: TUninstallStep);
var Dir: String;
begin
  if Step<>usUninstall then Exit;
  Dir := ExpandConstant('{app}');
  DropOptions(Dir,True,True,True);
  SnapshotRuntimes(Dir);
  ManageRuntime(Dir,False);
  DropBrowser(Dir,'Chrome','Google\Chrome');
  DropBrowser(Dir,'Edge','Microsoft\Edge');
  CleanProfile;
end;
