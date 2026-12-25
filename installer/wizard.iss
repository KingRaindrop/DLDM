var
  Banner: TBitmapImage;
  OptionsBox, TransferBox: TPanel;
  Folder: TNewEdit;
  Browse: TNewButton;
  DesktopCheck, MenuCheck, ContextCheck, PrivateCheck, RunBox: TNewCheckBox;
  SpaceText, Foot, ActionText, TimeText, PercentText, StatusText: TNewStaticText;
  Track: TBitmapImage;
  LastPercent: Integer;
  Existing, PreviousDir: String;
  StartMs: Int64;
  SeenTasks, SystemCRT, Delayed: Boolean;

function ClockTicks: Int64;
  external 'GetTickCount64@kernel32.dll stdcall';
function T(const Name: String): String;
begin
  Result := CustomMessage(Name);
end;

function RuntimeFound(const Name: String): Boolean;
var V: String; N: Int64;
begin
  Result := GetVersionNumbersString(ExpandConstant('{sys}\')+Name,V) and
    StrToVersion(V,N) and (ComparePackedVersion(N,PackVersionComponents(14,44,0,0))>=0);
end;

function Installed(const Dir: String): String;
var Ver: String; A, B, C, D: Word; N: Int64;
begin
  Result := Existing;
  if Result<>'' then Exit;
  if FileExists(Dir+'\dldm.exe') and FileExists(Dir+'\flutter_windows.dll') and
     GetVersionNumbersString(Dir+'\DldmDesktop.exe',Ver) and StrToVersion(Ver,N) then begin
    UnpackVersionComponents(N,A,B,C,D);
    Result := Format('%d.%d.%d',[A,B,C]);
  end;
end;

function CompareRelease(const V: String): Integer;
var A, B: Int64;
begin
  Result := 1;
  if StrToVersion(V,A) and StrToVersion('{#Version}',B) then Result := ComparePackedVersion(A,B);
end;

function InitializeSetup: Boolean;
begin
  RegQueryStringValue(HKCU,UninstallKey,'DisplayVersion',Existing);
  RegQueryStringValue(HKCU,UninstallKey,'Inno Setup: App Path',PreviousDir);
  Result := (Existing='') or (CompareRelease(Existing)<=0);
  if not Result then SuppressibleMsgBox(T('NoDowngrade'),mbError,MB_OK,IDOK);
end;

function DiskStatus(const Dir: String; var Info: String): String;
var Free, Total, Need: Int64; Parent: String;
begin
  Result := T('PathError');
  Info := Result;
  if (Trim(Dir)<>Dir) or (Length(Dir)<4) or (Length(Dir)>165) or (Copy(Dir,2,2)<>':\') then Exit;
  if (not Same(RemoveBackslashUnlessRoot(ExpandFileName(Dir)),RemoveBackslashUnlessRoot(Dir))) or
     (Length(RemoveBackslashUnlessRoot(Dir))<4) or (Pos(':',Copy(Dir,3,Length(Dir)))>0) then Exit;
  Parent := Dir;
  while (Length(Parent)>3) and not DirExists(Parent) do Parent := ExtractFileDir(Parent);
  if not GetSpaceOnDisk64(Parent,Free,Total) then Exit;
  Need := {#PayloadBytes} + 2097152;
  if PrivateCheck.Checked then Need := Need + {#RuntimeBytes};
  Result := '';
  Info := FmtMessage(T('Space'),[IntToStr((Need+1048575) div 1048576), Format('%.1f',[Free/1073741824.0])]);
  if Free<Need then begin Result := T('Insufficient'); Info := Result; end;
end;

function EmptyDir(const Dir: String): Boolean;
var R: TFindRec;
begin
  Result := True;
  if FindFirst(Dir+'\*',R) then try
    repeat
      if (R.Name<>'.') and (R.Name<>'..') then begin Result := False; Exit; end;
    until not FindNext(R);
  finally
    FindClose(R);
  end;
end;

function Preflight(const Dir: String): String;
var Info, Old, L: String;
begin
  Result := DiskStatus(Dir,Info);
  if Result<>'' then Exit;
  Result := T('PathError');
#ifdef Token
  if Pos(Lowercase('{#TestRoot}\'),Lowercase(ExpandFileName(Dir)))<>1 then Exit;
#endif
  if not SafePayload(Dir) or (Pos(Lowercase(ExpandConstant(ProfileFolder)+'\'),Lowercase(Dir+'\'))=1) or
     Same(Dir,ExpandConstant('{win}')) or Same(Dir,ExpandConstant('{sys}')) then Exit;
  Result := T('SamePath');
  if (PreviousDir<>'') and not Same(Dir,PreviousDir) then Exit;
  Old := Installed(Dir);
  Result := T('NoDowngrade');
  if (Old<>'') and (CompareRelease(Old)>0) then Exit;
  Result := T('Conflict');
  if FileExists(Dir+'\DLDM.portable') then Exit;
  if (Old='') and DirExists(Dir) and not EmptyDir(Dir) then Exit;
  if WizardIsTaskSelected('localcrt') and (
    (FileExists(Dir+'\msvcp140.dll') and not OwnRuntime(Dir,'msvcp140.dll')) or
    (FileExists(Dir+'\vcruntime140.dll') and not OwnRuntime(Dir,'vcruntime140.dll')) or
    (FileExists(Dir+'\vcruntime140_1.dll') and not OwnRuntime(Dir,'vcruntime140_1.dll'))) then Exit;
  L := ExpandConstant(DesktopLink);
  if WizardIsTaskSelected('desktopicon') and FileExists(L) and not OwnShortcut(L,Dir) then Exit;
  L := ExpandConstant(MenuLink);
  if WizardIsTaskSelected('starticon') and FileExists(L) and not OwnShortcut(L,Dir) then Exit;
  if WizardIsTaskSelected('context') and
    ((RegKeyExists(HKCU,Verb) and not OwnVerb(Verb,'%1',Dir)) or
     (RegKeyExists(HKCU,BgVerb) and not OwnVerb(BgVerb,'%V',Dir))) then Exit;
  Result := T('Busy');
  if not Ready(Dir) then Exit;
  Result := '';
end;

procedure UpdateInfo(Sender: TObject);
var Old, Mode, Info: String;
begin
  WizardForm.DirEdit.Text := Folder.Text;
  if DiskStatus(Trim(Folder.Text),Info)<>'' then SpaceText.Font.Color := $2321AA
    else SpaceText.Font.Color := $505B68;
  SpaceText.Caption := Info;
  Old := Installed(Trim(Folder.Text));
  Mode := T('Install');
  if Old<>'' then begin
    if CompareRelease(Old)=0 then Mode := T('Repair')
    else Mode := T('Upgrade');
  end;
  WizardForm.NextButton.Caption := Mode;
  if (Old<>'') and (Old<>'{#Version}') then Old := Old+'  →  ' else Old := '';
  Foot.Caption := Old+'{#Version}   ·   x64   ·   '+T('Scope');
end;

procedure ChooseFolder(Sender: TObject);
var S: String;
begin
  S := Folder.Text;
  if BrowseForFolder(T('Folder'),S,True) then Folder.Text := S;
end;

procedure ChooseTask(const Id: String; Enabled: Boolean);
begin
  if Enabled then WizardSelectTasks(Id) else WizardSelectTasks('!'+Id);
end;

procedure ApplyChoices;
begin
  ChooseTask('desktopicon', DesktopCheck.Checked);
  ChooseTask('starticon', MenuCheck.Checked);
  ChooseTask('context', ContextCheck.Checked);
  ChooseTask('localcrt', PrivateCheck.Checked or not SystemCRT);
end;


function NextButtonClick(ID: Integer): Boolean;
begin
  Result := True;
  if (ID=wpSelectTasks) and SeenTasks then ApplyChoices;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  if SeenTasks then ApplyChoices
  else if not SystemCRT then WizardSelectTasks('localcrt');
  Result := Preflight(WizardDirValue);
  if Result='' then SnapshotRuntimes(WizardDirValue);
end;

procedure CurStepChanged(Step: TSetupStep);
var Dir: String;
begin
  if Step=ssInstall then StartMs := ClockTicks;
  if Step=ssPostInstall then begin
    Dir := ExpandConstant('{app}');
    ManageRuntime(Dir,WizardIsTaskSelected('localcrt'));
    DropOptions(Dir,not WizardIsTaskSelected('desktopicon'),not WizardIsTaskSelected('starticon'),
      not WizardIsTaskSelected('context'));
  end;
end;

function PanelAt(Y,H: Integer): TPanel;
begin
  Result := TPanel.Create(WizardForm);
  Result.Parent := WizardForm;
  Result.BevelOuter := bvNone;
  Result.Color := clWhite;
  Result.SetBounds(ScaleX(24),ScaleY(Y),ScaleX(560),ScaleY(H));
  Result.Visible := False;
end;

function LabelAt(Owner: TWinControl; X,Y,W,H,Pt: Integer; Strong: Boolean; const Title: String): TNewStaticText;
begin
  Result := TNewStaticText.Create(WizardForm);
  Result.Parent := Owner;
  Result.AutoSize := False;
  Result.SetBounds(ScaleX(X),ScaleY(Y),ScaleX(W),ScaleY(H));
  Result.ShowAccelChar := False;
  Result.Font.Size := Pt;
  Result.Font.Color := $202832;
  if Strong then Result.Font.Style := [fsBold];
  Result.Caption := Title;
end;

function Choice(Owner: TWinControl; X,Y,W: Integer; const Title: String): TNewCheckBox;
begin
  Result := TNewCheckBox.Create(WizardForm);
  Result.Parent := Owner;
  Result.SetBounds(ScaleX(X),ScaleY(Y),ScaleX(W),ScaleY(25));
  Result.Font.Size := 10;
  Result.Caption := Title;
end;

procedure SizeBar(Pct: Integer);
var W,H: Integer;
begin
  if Pct=LastPercent then Exit;
  LastPercent := Pct;
  H := Track.Height;
  W := (Track.Width*Pct+50) div 100;
  with Track.Bitmap.Canvas do begin
    Brush.Color := clWhite;
    Pen.Color := clWhite;
    Rectangle(0,0,Track.Width,H);
    Brush.Color := $DCEBFA;
    Pen.Color := Brush.Color;
    RoundRect(0,0,Track.Width,H,H,H);
    if W>0 then begin
      Brush.Color := $0097F2;
      Pen.Color := Brush.Color;
      RoundRect(0,0,W,H,H,H);
    end;
  end;
  Track.Invalidate;
  PercentText.Caption := IntToStr(Pct)+'%';
end;

procedure InitializeWizard;
var Hint: TNewStaticText;
begin
  SystemCRT := RuntimeFound('msvcp140.dll') and RuntimeFound('vcruntime140.dll') and
    RuntimeFound('vcruntime140_1.dll');
  if ActiveLanguage='zhcn' then WizardForm.Font.Name := 'Microsoft YaHei UI'
  else WizardForm.Font.Name := 'Segoe UI';
  WizardForm.ClientWidth := ScaleX(608);
  WizardForm.ClientHeight := ScaleY(523);
  WizardForm.Color := clWhite;
  ExtractTemporaryFile('banner.png');
  Banner := TBitmapImage.Create(WizardForm);
  Banner.Parent := WizardForm;
  Banner.SetBounds(ScaleX(24),ScaleY(19),ScaleX(560),ScaleY(116));
  Banner.Stretch := True;
  Banner.PngImage.LoadFromFile(ExpandConstant('{tmp}\banner.png'));
  OptionsBox := PanelAt(151,301);
  LabelAt(OptionsBox,2,0,540,23,11,True,T('Folder'));
  Folder := TNewEdit.Create(WizardForm);
  Folder.Parent := OptionsBox;
  Folder.Font.Size := 11;
  Folder.SetBounds(ScaleX(2),ScaleY(31),ScaleX(459),ScaleY(28));
  Browse := TNewButton.Create(WizardForm);
  Browse.Parent := OptionsBox;
  Browse.SetBounds(ScaleX(471),ScaleY(28),ScaleX(87),ScaleY(30));
  Browse.Caption := T('Select');
  Browse.OnClick := @ChooseFolder;
  SpaceText := LabelAt(OptionsBox,3,65,550,22,9,False,'');
  LabelAt(OptionsBox,2,100,540,24,11,True,T('Options'));
  DesktopCheck := Choice(OptionsBox,3,128,245,T('Desktop'));
  MenuCheck := Choice(OptionsBox,265,128,290,T('StartMenu'));
  ContextCheck := Choice(OptionsBox,3,159,552,T('Explorer'));
  LabelAt(OptionsBox,2,204,540,24,11,True,T('Addons'));
  PrivateCheck := Choice(OptionsBox,3,232,552,T('Runtime'));
  Hint := LabelAt(OptionsBox,22,260,532,37,9,False,'');
  Hint.Font.Color := $505B68;
  if SystemCRT then Hint.Caption := T('Found')
  else begin Hint.Caption := T('Missing'); PrivateCheck.Enabled := False; end;
  Foot := LabelAt(WizardForm,26,474,328,25,9,False,'');
  Foot.Font.Color := $465869;
  TransferBox := PanelAt(160,275);
  ActionText := LabelAt(TransferBox,4,36,445,40,16,True,T('Working'));
  PercentText := LabelAt(TransferBox,452,36,102,40,16,True,'0%');
  PercentText.Alignment := taRightJustify;
  PercentText.Font.Color := $004785;
  Track := TBitmapImage.Create(WizardForm);
  Track.Parent := TransferBox;
  Track.SetBounds(ScaleX(5),ScaleY(100),ScaleX(548),ScaleY(10));
  Track.Bitmap.Width := Track.Width;
  Track.Bitmap.Height := Track.Height;
  LastPercent := -1;
  TimeText := LabelAt(TransferBox,5,133,548,28,10,False,T('Estimate'));
  StatusText := LabelAt(TransferBox,5,168,548,58,9,False,'');
  StatusText.WordWrap := True;
  StatusText.Font.Color := $505B68;
  RunBox := Choice(TransferBox,5,226,540,T('Open'));
  RunBox.Visible := False;
  RunBox.Checked := False;
end;

procedure CurPageChanged(ID: Integer);
var Custom: Boolean;
begin
  Custom := (ID=wpSelectTasks) or (ID=wpInstalling) or (ID=wpFinished);
  WizardForm.OuterNotebook.Visible := not Custom;
  WizardForm.Bevel.Visible := not Custom;
  Banner.Visible := Custom;
  Foot.Visible := Custom;
  OptionsBox.Visible := ID=wpSelectTasks;
  TransferBox.Visible := (ID=wpInstalling) or (ID=wpFinished);
  if not Custom then Exit;
  WizardForm.BackButton.Visible := False;
  WizardForm.NextButton.SetBounds(ScaleX(378),ScaleY(467),ScaleX(98),ScaleY(34));
  WizardForm.CancelButton.SetBounds(ScaleX(486),ScaleY(467),ScaleX(98),ScaleY(34));
  if ID=wpSelectTasks then begin
    if not SeenTasks then begin
      Folder.Text := WizardForm.DirEdit.Text;
      Folder.ReadOnly := PreviousDir<>'';
      Browse.Enabled := not Folder.ReadOnly;
      DesktopCheck.Checked := WizardIsTaskSelected('desktopicon');
      MenuCheck.Checked := WizardIsTaskSelected('starticon');
      ContextCheck.Checked := WizardIsTaskSelected('context');
      PrivateCheck.Checked := WizardIsTaskSelected('localcrt') or not SystemCRT;
      Folder.OnChange := @UpdateInfo;
      PrivateCheck.OnClick := @UpdateInfo;
      SeenTasks := True;
    end;
    UpdateInfo(nil);
  end;
  if ID=wpInstalling then begin
    StatusText.Caption := Folder.Text;
    SizeBar(0);
  end;
  if ID=wpFinished then begin
    SizeBar(100);
    TimeText.Caption := WizardDirValue;
    StatusText.Caption := '';
    ActionText.Caption := T('Done');
    WizardForm.NextButton.Left := ScaleX(486);
#ifndef Token
    RunBox.Visible := True;
#endif
  end;
end;

procedure CurInstallProgressChanged(CurProgress, MaxProgress: Integer);
var Pct, Seconds, Elapsed: Int64;
begin
  if (MaxProgress<=0) or WizardSilent then Exit;
  Pct := CurProgress;
  Pct := Pct * 100 div MaxProgress;
  if Pct>100 then Pct := 100;
  Elapsed := ClockTicks-StartMs;
  SizeBar(Pct);
  if Pct>=100 then TimeText.Caption := T('Finalizing')
  else if (CurProgress>0) and (Elapsed>50) then begin
    Seconds := (Elapsed*(MaxProgress-CurProgress) div CurProgress+999) div 1000;
    if Seconds<1 then Seconds := 1;
    TimeText.Caption := FmtMessage(T('Seconds'),[IntToStr(Seconds)]);
  end;
#ifdef Token
  if (not Delayed) and (Pct>25) and (Pct<100) then begin
    Delayed := True;
    WizardForm.Update;
    Sleep(500);
  end;
#endif
end;

procedure DeinitializeSetup;
var Code: Integer;
begin
#ifndef Token
  if (not WizardSilent) and Assigned(RunBox) and RunBox.Visible and RunBox.Checked then
    Exec(ExpandConstant('{app}\DldmDesktop.exe'),'',ExpandConstant('{app}'),SW_SHOWNORMAL,ewNoWait,Code);
#endif
end;
