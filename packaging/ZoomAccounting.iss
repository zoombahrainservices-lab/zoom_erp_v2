#define MyAppName "Zoom Accounting"
#define MyAppVersion "1.0.0"
#define MyAppPublisher "Zoom Accounting"
#define MyAppId "{{8F4E2C1A-6B7D-4E9A-9C3F-1A2B4D6E8F01}"

[Setup]
AppId={#MyAppId}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={localappdata}\Programs\ZoomAccounting
DefaultGroupName=Zoom Accounting
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=..\dist
OutputBaseFilename=ZoomAccounting-Setup
SetupIconFile=..\desktop\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\app\zoom_accounting.exe
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
InfoBeforeFile=READ-ME.txt
CloseApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Messages]
ConfirmUninstall=Uninstall Zoom Accounting? The program will be removed. The books already stored on this computer will be kept.

[Files]
Source: "..\dist\stage\ZoomAccounting\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\Zoom Accounting"; Filename: "{sys}\wscript.exe"; Parameters: "//nologo ""{app}\Start Zoom Accounting.vbs"""; WorkingDir: "{app}"; IconFilename: "{app}\app\zoom_accounting.exe"; Comment: "Zoom Accounting"
Name: "{autodesktop}\Zoom Accounting"; Filename: "{sys}\wscript.exe"; Parameters: "//nologo ""{app}\Start Zoom Accounting.vbs"""; WorkingDir: "{app}"; IconFilename: "{app}\app\zoom_accounting.exe"; Comment: "Zoom Accounting"

[Run]
Filename: "{sys}\wscript.exe"; Parameters: "//nologo ""{app}\Start Zoom Accounting.vbs"""; WorkingDir: "{app}"; Description: "Start Zoom Accounting"; Flags: postinstall nowait skipifsilent
