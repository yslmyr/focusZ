; focusZ Windows installer (Inno Setup).
; Build:  tools\make-installer.ps1  (runs ISCC after zig build)
; Output: installer\focusZ-<version>-setup.exe
;
; Payload: the exe is self-contained (Fira Code embedded); themes ship as
; loose files because the theme picker lists them from disk at runtime.
; focused.session/theme/lang are per-user runtime files written next to the
; exe's working directory (the app resolves them CWD/exe-relative), so the
; installer grants Users write access to the app dir.

#ifndef Version
  #define Version "1.0.0"
#endif

[Setup]
; ISCC resolves Source/SetupIconFile paths against the .iss dir — point
; them at the repo root so the script builds from a clean checkout.
SourceDir=..
AppId={{8B7A2E1F-4C6D-4E8A-9F3B-focusZ0001}
AppName=focusZ
AppVersion={#Version}
AppPublisher=focusZ
AppPublisherURL=https://example.invalid/focusZ
DefaultDirName={autopf}\focusZ
DefaultGroupName=focusZ
UninstallDisplayName=focusZ
UninstallDisplayIcon={app}\focusZ.exe
OutputDir=installer
OutputBaseFilename=focusZ-{#Version}-setup
SetupIconFile=src\assets\focusZ.ico
Compression=lzma2/max
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
WizardStyle=modern
; Per-user runtime files (focused.session/theme/lang) land in the app dir:
PrivilegesRequired=admin
ChangesAssociations=no

[Languages]
; Wizard in English only: ChineseSimplified.isl is an "unofficial" Inno
; translation that does not ship with the installer. To localize the wizard
; too, fetch it from the official repo into installer\ and add:
;   Name: "zh"; MessagesFile: "installer\ChineseSimplified.isl"
Name: "en"; MessagesFile: "compiler:Default.isl"

[Files]
Source: "zig-out\bin\focusZ.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "themes\*"; DestDir: "{app}\themes"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "README.md"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist

[Icons]
Name: "{group}\focusZ"; Filename: "{app}\focusZ.exe"
Name: "{group}\Uninstall focusZ"; Filename: "{uninstallexe}"
Name: "{autodesktop}\focusZ"; Filename: "{app}\focusZ.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Dirs]
; The editor writes focused.session / focused.theme / focused.lang next to
; the exe at runtime (exe/CWD-relative convention) — Users need write access.
Name: "{app}"; Permissions: users-modify

[Run]
Filename: "{app}\focusZ.exe"; Description: "{cm:LaunchProgram,focusZ}"; Flags: nowait postinstall skipifsilent
