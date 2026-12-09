#define MyAppName "ARCHIVE 7"
#define MyAppVersion "7.14.0"
#define MyAppPublisher "ARCHIVE 7"
#define MyAppExeName "archive7.exe"

[Setup]
; AppId uniquely identifies this application for upgrade/uninstall tracking.
AppId={{EB9D13A-069D-42D5-94A4-90A33EA53E31}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={localappdata}\Programs\ARCHIVE7
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir=..\dist\windows
OutputBaseFilename=archive7-{#MyAppVersion}-windows-x64-setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
#if GetEnv("A7_SIGNTOOL_COMMAND") != ""
SignTool={#GetEnv("A7_SIGNTOOL_COMMAND")}
SignedUninstaller=yes
#endif
CloseApplications=yes
CloseApplicationsFilter=archive7.exe
RestartApplications=no
SetupLogging=yes
VersionInfoVersion=7.14.0.0
VersionInfoProductName={#MyAppName}
VersionInfoProductVersion={#MyAppVersion}
VersionInfoCompany={#MyAppPublisher}
VersionInfoDescription={#MyAppName} {#MyAppVersion} Setup
VersionInfoCopyright=Copyright (C) 2026 ARCHIVE 7

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"
Name: "{group}\卸载 {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#MyAppName}}"; Flags: nowait postinstall skipifsilent

[Code]
var
  BackupDir: String;
  InstallSucceeded: Boolean;
  KillResult: Integer;

function GetBackupStamp: String;
begin
  Result := GetDateTimeString('yyyymmdd-hhnnss', '-', ':');
end;

// app 与备份是同卷兄弟目录；cmd.exe move 可避免跨卷复制留下半份安装。
function MoveDirectory(Source, Destination: String; var MoveResult: Integer): Boolean;
var
  Command: String;
begin
  Command := '/c move /Y ' + AddQuotes(Source) + ' ' + AddQuotes(Destination);
  if not Exec(ExpandConstant('{win}\System32\cmd.exe'), Command, '', SW_HIDE,
    ewWaitUntilTerminated, MoveResult) then
  begin
    Result := False;
    Exit;
  end;
  Result := MoveResult = 0;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  CurrentAppDir: String;
  MoveResult: Integer;
begin
  Result := '';
  NeedsRestart := False;
  InstallSucceeded := False;
  BackupDir := '';
  CurrentAppDir := ExpandConstant('{app}');
  if FileExists(CurrentAppDir + '\{#MyAppExeName}') then
  begin
    // 单实例进程可能已僵滞且没有窗口，RESTART MANAGER 无法可靠关闭它。
    // taskkill /T 同时结束本应用拉起的 sidecar 子进程，避免文件占用。
    Exec('taskkill.exe', '/IM {#MyAppExeName} /T /F', '', SW_HIDE,
      ewWaitUntilTerminated, KillResult);
    BackupDir := CurrentAppDir + '.backup-' + GetBackupStamp();
    if DirExists(BackupDir) then
      DelTree(BackupDir, True, True, True);
    if not MoveDirectory(CurrentAppDir, BackupDir, MoveResult) then
    begin
      Result := '无法备份当前安装，安装已取消。' + Chr(13) + Chr(10) + CurrentAppDir +
        Chr(13) + Chr(10) + SysErrorMessage(MoveResult);
      BackupDir := '';
    end
    else
      RegWriteStringValue(HKCU, 'Software\ARCHIVE7', 'LastBackupPath', BackupDir);
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    if (BackupDir <> '') and DirExists(BackupDir) then
      RegWriteStringValue(HKCU, 'Software\ARCHIVE7', 'LastBackupPath', BackupDir);
  end;
  if CurStep = ssDone then
    InstallSucceeded := True;
end;

procedure DeinitializeSetup;
var
  CurrentAppDir: String;
  PartialDir: String;
  MoveResult: Integer;
  Suffix: Integer;
begin
  if InstallSucceeded or (BackupDir = '') or not DirExists(BackupDir) then
    Exit;

  CurrentAppDir := ExpandConstant('{app}');
  if DirExists(CurrentAppDir) then
  begin
    PartialDir := CurrentAppDir + '.failed-' + GetBackupStamp();
    Suffix := 0;
    while DirExists(PartialDir) do
    begin
      Inc(Suffix);
      PartialDir := CurrentAppDir + '.failed-' + GetBackupStamp() + '-' + IntToStr(Suffix);
    end;
    if not MoveDirectory(CurrentAppDir, PartialDir, MoveResult) then
    begin
      // 部分安装无法让位时绝不能删除唯一备份。
      RegWriteStringValue(HKCU, 'Software\ARCHIVE7', 'LastBackupPath', BackupDir);
      Exit;
    end;
  end;

  if MoveDirectory(BackupDir, CurrentAppDir, MoveResult) then
    RegDeleteValue(HKCU, 'Software\ARCHIVE7', 'LastBackupPath')
  else
    // 恢复失败时保留可人工恢复的路径，供下次启动或用户处理。
    RegWriteStringValue(HKCU, 'Software\ARCHIVE7', 'LastBackupPath', BackupDir);
end;
