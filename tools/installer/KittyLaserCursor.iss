; KittyLaserCursor - Windows Installer Script (x64 & ARM64)
; Build via tools\build.ps1 or:
;   ISCC.exe /DAppVersion=2.0.1 /DAppArch=arm64 /DSourceExe=..\..\dist\arm64\KittyLaserCursor.exe /DOutputDir=..\..\dist KittyLaserCursor.iss

#ifndef AppVersion
  #define AppVersion "2.0.1"
#endif

#ifndef AppArch
  #define AppArch "arm64"
#endif

#if AppArch == "arm64"
  #define ArchLabel "ARM64"
  #define ArchAllowed "arm64"
  #define Arch64Bit "arm64"
#elif AppArch == "x64"
  #define ArchLabel "x64"
  #define ArchAllowed "x64compatible"
  #define Arch64Bit "x64compatible"
#else
  #error Unsupported AppArch (expected arm64 or x64)
#endif

#ifndef SourceExe
  #define SourceExe "..\..\dist\" + AppArch + "\KittyLaserCursor.exe"
#endif

#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif

#define MyAppName "KittyLaserCursor"
#define MyAppExeName "KittyLaserCursor.exe"
#define MyAppPublisher "KittyLaserCursor"
#define MyAppURL "https://github.com/saladfinger123/KittyLaserCursor"

[Setup]
AppId={{E3F8A241-6B4C-4D2E-9F1A-7C8B5E2D4A91}
AppName={#MyAppName}
AppVersion={#AppVersion}
AppVerName={#MyAppName} {#AppVersion} ({#ArchLabel})
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=commandline
ArchitecturesAllowed={#ArchAllowed}
ArchitecturesInstallIn64BitMode={#Arch64Bit}
OutputDir={#OutputDir}
OutputBaseFilename=KittyLaserCursor-{#AppVersion}-Setup-{#AppArch}
SetupIconFile=..\..\Assets\AppIcon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppName} ({#ArchLabel})
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
ShowLanguageDialog=auto
CloseApplications=yes
RestartApplications=no
VersionInfoVersion={#AppVersion}.0
VersionInfoProductName={#MyAppName}
VersionInfoProductVersion={#AppVersion}
VersionInfoDescription={#MyAppName} {#AppVersion} ({#ArchLabel}) Installer

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
chinesesimplified.RestoreCursorShortcut=恢复系统指针
english.RestoreCursorShortcut=Restore System Cursors
chinesesimplified.UninstallShortcut=卸载 KittyLaserCursor
english.UninstallShortcut=Uninstall KittyLaserCursor
chinesesimplified.AutoStartTask=开机自动启动 KittyLaserCursor
english.AutoStartTask=Start KittyLaserCursor automatically when Windows starts

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"
Name: "autostart"; Description: "{cm:AutoStartTask}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceExe}"; DestDir: "{app}"; DestName: "{#MyAppExeName}"; Flags: ignoreversion
Source: "..\..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\README.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#MyAppName}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"
Name: "{autoprograms}\{#MyAppName}\{cm:RestoreCursorShortcut}"; Filename: "{app}\{#MyAppExeName}"; Parameters: "--restore"; WorkingDir: "{app}"
Name: "{autoprograms}\{#MyAppName}\{cm:UninstallShortcut}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Registry]
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "KittyLaserCursor"; ValueData: """{app}\{#MyAppExeName}"""; Tasks: autostart; Flags: uninsdeletevalue
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueName: "CatCursor"; Flags: deletevalue uninsdeletevalue

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#MyAppName}}"; Flags: nowait postinstall skipifsilent
Filename: "{app}\{#MyAppExeName}"; Flags: nowait postinstall; Check: IsAutoUpdateMode

[UninstallRun]
Filename: "{app}\{#MyAppExeName}"; Parameters: "--restore"; RunOnceId: "RestoreSystemCursor"; Flags: runhidden

[Code]
const
  WM_CLOSE = $0010;
  CLASS_NEW = 'KittyLaserCursor.Blood.D2D';
  CLASS_OLD = 'CatCursor.Blood.D2D.ARM64';
  MUTEX_NEW = 'Local\KittyLaserCursor.Windows';
  MUTEX_OLD = 'Local\CatCursor.Windows';

function IsInstanceRunning(): Boolean;
begin
  Result := CheckForMutexes(MUTEX_NEW)
    or CheckForMutexes(MUTEX_OLD)
    or (FindWindowByClassName(CLASS_NEW) <> 0)
    or (FindWindowByClassName(CLASS_OLD) <> 0);
end;

procedure StopRunningInstance(const InstalledExe: String);
var
  Hwnd: HWND;
  WaitMs: Integer;
  ResultCode: Integer;
begin
  Hwnd := FindWindowByClassName(CLASS_NEW);
  if Hwnd <> 0 then PostMessage(Hwnd, WM_CLOSE, 0, 0);
  Hwnd := FindWindowByClassName(CLASS_OLD);
  if Hwnd <> 0 then PostMessage(Hwnd, WM_CLOSE, 0, 0);

  WaitMs := 0;
  while (WaitMs < 2000) and IsInstanceRunning() do
  begin
    Sleep(100);
    WaitMs := WaitMs + 100;
  end;

  if IsInstanceRunning() then
  begin
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM KittyLaserCursor.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM CatCursor.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Sleep(300);
    if (InstalledExe <> '') and FileExists(InstalledExe) then
      Exec(InstalledExe, '--restore', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

function IsAutoUpdateMode(): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 1 to ParamCount do
  begin
    if CompareText(ParamStr(I), '/AUTOUPDATE') = 0 then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  StopRunningInstance(ExpandConstant('{app}\{#MyAppExeName}'));
  Result := '';
end;

function InitializeUninstall(): Boolean;
begin
  StopRunningInstance(ExpandConstant('{app}\{#MyAppExeName}'));
  Result := True;
end;
