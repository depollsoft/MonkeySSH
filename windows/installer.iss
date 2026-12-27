[Setup]
AppId=xyz.depollsoft.monkeyssh
AppName=MonkeySSH
AppMutex=Local\DepollSoft.MonkeySSH
Uninstallable=not Portable
CreateUninstallRegKey=not Portable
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
Source: "{#Bundle}\data\desktop-version"; DestDir: "{app}\data"; DestName: "installed"; Flags: ignoreversion; Check: not Portable

[Icons]
Name: "{autoprograms}\MonkeySSH"; Filename: "{app}\monkeyssh.exe"; AppUserModelID: "xyz.depollsoft.monkeyssh"; Check: not Portable

[Code]
function Portable: Boolean;
begin
  Result := ExpandConstant('{param:PORTABLE|0}') = '1';
end;
