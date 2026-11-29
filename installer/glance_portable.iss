; Glance portable package (Inno Setup 6).
; Extracts beside the package into Glance\ and starts glance.exe.
; User data lives in Glance\userdata\; no uninstaller is registered.
; Compile with tool\build_release.bat to supply the pubspec version.

#define AppName "Glance 一瞥"
#define AppNameEn "Glance"
#define AppExe "glance.exe"
#define SrcDir "..\build\windows\x64\runner\Release"

#ifndef AppVersion
  #define AppVersion "0.0.0.0-dev"
#endif

[Setup]
AppId={{C1522C3A-7782-42CE-A7EC-4C48431FD1D2}}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} v{#AppVersion} 便携版
AppPublisher=KiriharaReina
DefaultDirName={src}\{#AppNameEn}
PrivilegesRequired=lowest
OutputDir=out
OutputBaseFilename={#AppNameEn}-{#AppVersion}-portable
SetupIconFile=..\windows\runner\resources\app_icon.ico
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
Uninstallable=no
CreateUninstallRegKey=no
UpdateUninstallLogAppName=no
UsePreviousAppDir=no
DisableWelcomePage=yes
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableFinishedPage=yes
ShowLanguageDialog=no
CloseApplications=yes

[Languages]
Name: "chinese"; MessagesFile: "ChineseSimplified.isl"

[Files]
Source: "{#SrcDir}\{#AppExe}"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SrcDir}\*.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SrcDir}\native_assets.json"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
Source: "{#SrcDir}\data\*"; DestDir: "{app}\data"; Flags: ignoreversion recursesubdirs createallsubdirs

[Run]
; Must also run during silent updates: do not add postinstall/skipifsilent.
Filename: "{app}\{#AppExe}"; Flags: nowait runasoriginaluser
