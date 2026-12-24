; Inno Setup script. Run through:  .\windows\build.ps1 -Installer
; Installs for the current user only (no administrator prompt). Chats, settings, keys and models live in
; Documents\Zigvee and %LOCALAPPDATA%\Zigvee; nothing here touches them, including on uninstall.

#ifndef AppVersion
  #error Build this through windows\build.ps1 -Installer
#endif

[Setup]
AppId={{7D0C4B1E-52A6-4E0B-9C3F-2A61D8E5F417}
AppName=Zigvee
AppVersion={#AppVersion}
AppPublisher=Zigvee LLC (Brandon McClain)
VersionInfoVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\Zigvee
DisableProgramGroupPage=yes
DisableDirPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
LicenseFile=..\LICENSE
SetupIconFile=zigvee.ico
UninstallDisplayIcon={app}\ZigveeApp.exe
UninstallDisplayName=Zigvee
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
OutputDir=..\dist
OutputBaseFilename=Zigvee-{#AppVersion}-Setup
; Setup and uninstall ask the user to close Zigvee first while this is held.
AppMutex=Local\ZigveeDesktopApp

[Tasks]
Name: desktopicon; Description: "Create a &desktop shortcut"; Flags: unchecked

[Files]
Source: "..\dist\Zigvee-windows-x64\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Zigvee"; Filename: "{app}\ZigveeApp.exe"; WorkingDir: "{%USERPROFILE}"; AppUserModelID: "Zigvee.Desktop"; Comment: "Private AI chat and studios"
Name: "{autodesktop}\Zigvee"; Filename: "{app}\ZigveeApp.exe"; WorkingDir: "{%USERPROFILE}"; AppUserModelID: "Zigvee.Desktop"; Tasks: desktopicon

[Run]
Filename: "{app}\ZigveeApp.exe"; Description: "Open Zigvee"; Flags: nowait postinstall skipifsilent
