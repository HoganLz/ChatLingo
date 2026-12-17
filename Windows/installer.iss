[Setup]
AppId={{310A0F55-E4E4-4F3B-8882-A043C12ECA34}
AppName=ChatLingo
AppVersion=1.0.1
DefaultDirName={autopf}\ChatLingo
DefaultGroupName=ChatLingo
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist\windows-artifacts
OutputBaseFilename=ChatLingo-Setup-x64
Compression=lzma2
SolidCompression=yes

[Files]
Source: "..\dist\windows\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\ChatLingo"; Filename: "{app}\ChatLingo.exe"
Name: "{autodesktop}\ChatLingo"; Filename: "{app}\ChatLingo.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked

[Run]
Filename: "{app}\ChatLingo.exe"; Description: "Launch ChatLingo"; Flags: nowait postinstall skipifsilent
