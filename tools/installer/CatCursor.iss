; CatCursor Blood Edition - Windows Installer Script (x64 & ARM64)
; Build via tools\build.ps1 or:
;   ISCC.exe /DAppVersion=2.0.0 /DAppArch=arm64 /DSourceExe=..\..\dist\arm64\CatCursor.exe /DOutputDir=..\..\dist CatCursor.iss

#ifndef AppVersion
  #define AppVersion "2.0.0"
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
  #define SourceExe "..\..\dist\" + AppArch + "\CatCursor.exe"
#endif

#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif

#define MyAppName "猫猫光标"
#define MyAppEnName "CatCursor"
#define MyAppExeName "CatCursor.exe"
#define MyAppPublisher "KittyLaserCursor (Blood Edition)"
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
DefaultDirName={autopf}\{#MyAppEnName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=commandline
ArchitecturesAllowed={#ArchAllowed}
ArchitecturesInstallIn64BitMode={#Arch64Bit}
OutputDir={#OutputDir}
OutputBaseFilename=CatCursor-{#AppVersion}-Setup-{#AppArch}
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
VersionInfoProductName={#MyAppEnName}
VersionInfoProductVersion={#AppVersion}
VersionInfoDescription={#MyAppEnName} {#AppVersion} ({#ArchLabel}) Installer

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
chinesesimplified.RestoreCursorShortcut=恢复系统指针
english.RestoreCursorShortcut=Restore System Cursors
chinesesimplified.UninstallShortcut=卸载猫猫光标
english.UninstallShortcut=Uninstall CatCursor
chinesesimplified.AutoStartTask=开机自动启动猫猫光标
english.AutoStartTask=Start CatCursor automatically when Windows starts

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
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "CatCursor"; ValueData: """{app}\{#MyAppExeName}"""; Tasks: autostart; Flags: uninsdeletevalue

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#MyAppName}}"; Flags: nowait postinstall skipifsilent
Filename: "{app}\{#MyAppExeName}"; Flags: nowait postinstall; Check: IsAutoUpdateMode

[UninstallRun]
Filename: "{app}\{#MyAppExeName}"; Parameters: "--restore"; RunOnceId: "RestoreSystemCursor"; Flags: runhidden

[Code]
const
  WM_CLOSE = $0010;
  CATCURSOR_CLASS = 'CatCursor.Blood.D2D.ARM64';
  CATCURSOR_MUTEX = 'Local\CatCursor.Windows';

procedure StopRunningCatCursor(const InstalledExe: String);
var
  Hwnd: HWND;
  WaitMs: Integer;
  ResultCode: Integer;
begin
  Hwnd := FindWindowByClassName(CATCURSOR_CLASS);
  if Hwnd <> 0 then
  begin
    PostMessage(Hwnd, WM_CLOSE, 0, 0);
    WaitMs := 0;
    while (WaitMs < 2000) and (CheckForMutexes(CATCURSOR_MUTEX) or (FindWindowByClassName(CATCURSOR_CLASS) <> 0)) do
    begin
      Sleep(100);
      WaitMs := WaitMs + 100;
    end;
  end;

  if CheckForMutexes(CATCURSOR_MUTEX) or (FindWindowByClassName(CATCURSOR_CLASS) <> 0) then
  begin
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
  StopRunningCatCursor(ExpandConstant('{app}\{#MyAppExeName}'));
  Result := '';
end;

function InitializeUninstall(): Boolean;
begin
  StopRunningCatCursor(ExpandConstant('{app}\{#MyAppExeName}'));
  Result := True;
end;
