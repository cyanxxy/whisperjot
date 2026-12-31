; Copyright 2026 Mansour Damanpak
;
; Licensed under the Apache License, Version 2.0 (the "License");
; you may not use this file except in compliance with the License.
; You may obtain a copy of the License at
;
;     https://www.apache.org/licenses/LICENSE-2.0
;
; Unless required by applicable law or agreed to in writing, software
; distributed under the License is distributed on an "AS IS" BASIS,
; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
; See the License for the specific language governing permissions and
; limitations under the License.

; Inno Setup 6 script for WhisperJot (unpackaged, self-contained Native AOT).
; Built by windows/scripts/release.ps1, which passes AppVersion, AppArch,
; SourceDir, OutputDir, and (when signing) EnableSignTool + /swhisperjot=...
;
; Directives checked against Inno Setup 6 documentation (jrsoftware.org, read
; 2026-12-01): x64compatible / arm64 architecture identifiers, MinVersion
; 10.0.17763 (Windows 10 1809), and per-user non-admin install mode.

#ifndef AppVersion
  #define AppVersion "0.4.0"
#endif
#ifndef AppArch
  #define AppArch "x64"
#endif
#ifndef SourceDir
  #define SourceDir "..\artifacts\publish-" + AppArch
#endif
#ifndef OutputDir
  #define OutputDir "..\artifacts\release"
#endif

#if AppArch == "arm64"
  #define ArchAllowed "arm64"
#else
  #define ArchAllowed "x64compatible"
#endif

[Setup]
; Identity values match shared/identity.json (AppIdentityTests keeps them equal).
AppId=io.github.cyanxxy.whisperjot
AppName=WhisperJot
AppVersion={#AppVersion}
AppVerName=WhisperJot {#AppVersion}
AppPublisher=Mansour Damanpak
AppPublisherURL=https://github.com/cyanxxy/whisperjot
AppSupportURL=https://github.com/cyanxxy/whisperjot/issues
AppUpdatesURL=https://github.com/cyanxxy/whisperjot/releases
; Per-user install in %LocalAppData%\Programs\WhisperJot: no UAC prompt, and
; matches the per-user Run key and ActivationRegistrationManager registration.
PrivilegesRequired=lowest
DefaultDirName={autopf}\WhisperJot
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
OutputDir={#OutputDir}
OutputBaseFilename=WhisperJot-{#AppVersion}-{#AppArch}-setup
SetupIconFile=..\src\WhisperJot.App\Assets\AppIcon.ico
UninstallDisplayIcon={app}\WhisperJot.exe
UninstallDisplayName=WhisperJot
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; Windows 10 version 1809 (build 17763) — matches WindowsMinVersion in Directory.Build.props.
MinVersion=10.0.17763
ArchitecturesAllowed={#ArchAllowed}
ArchitecturesInstallIn64BitMode={#ArchAllowed}
CloseApplications=yes
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=yes
#ifdef EnableSignTool
SignTool=whisperjot
SignedUninstaller=yes
#endif

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "*.pdb"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\WhisperJot"; Filename: "{app}\WhisperJot.exe"
Name: "{autodesktop}\WhisperJot"; Filename: "{app}\WhisperJot.exe"; Tasks: desktopicon

[Registry]
; Clean up the per-user auto-start entry if the user turned on Launch at Sign-in.
; Recordings, History and Dictionary in %LocalAppData%\WhisperJot are left intact.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueName: "WhisperJot"; Flags: dontcreatekey uninsdeletevalue

[Run]
; Register whisperjot:// right away so deep links work before first launch.
Filename: "{app}\WhisperJot.exe"; Parameters: "--register-protocol"; Flags: runhidden waituntilterminated
Filename: "{app}\WhisperJot.exe"; Description: "{cm:LaunchProgram,WhisperJot}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
; Unregister whisperjot:// via Windows App SDK's ActivationRegistrationManager.
Filename: "{app}\WhisperJot.exe"; Parameters: "--unregister-protocol"; RunOnceId: "UnregisterWhisperJotProtocol"; Flags: runhidden waituntilterminated
