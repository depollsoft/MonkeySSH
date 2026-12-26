[Setup]
AppId=xyz.depollsoft.monkeyssh
AppName=MonkeySSH
AppVersion={#AppVersion}
AppPublisher=DepollSoft
AppPublisherURL=https://github.com/depollsoft/MonkeySSH
VersionInfoVersion={#AppVersion}.0
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
DefaultDirName={localappdata}\Programs\MonkeySSH
DisableProgramGroupPage=yes
SetupIconFile=runner\resources\app_icon.ico
UninstallDisplayIcon={app}\monkeyssh.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Files]
Source: "{#Bundle}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\MonkeySSH"; Filename: "{app}\monkeyssh.exe"; AppUserModelID: "xyz.depollsoft.monkeyssh"
