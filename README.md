# 📦 Intune-WinGet

> Deploy WinGet apps to Microsoft Intune as Win32 apps - from one PowerShell script, on Windows, macOS and Linux.

---

## 💡 What It Does

Microsoft Intune does not integrate with WinGet out of the box. `Start-IntuneWinGet.ps1` connects them:

- 🔎 **Search** the WinGet catalog in a console menu and tick the apps you want.
- 🚀 **Deploy** them to Intune: app, detection script, icon, dependencies, assignment groups.
- 🔄 **Update** every app this toolkit uploaded, with one action, when the templates change.
- 🔧 **Prerequisite**: deploy the script that makes winget work for the SYSTEM account.

It needs neither `winget` nor `IntuneWinAppUtil.exe` on the machine you run it from. The catalog is read from Microsoft's CDN and the `.intunewin` package is written in PowerShell.

---

## ✅ Requirements

| | |
|---|---|
| PowerShell | Windows PowerShell 5.1 or PowerShell 7 (Windows, macOS, Linux) |
| Module | `Install-Module Microsoft.Graph.Authentication -Scope CurrentUser` |
| Graph permissions | `DeviceManagementApps.ReadWrite.All`, `DeviceManagementConfiguration.ReadWrite.All`, `Group.ReadWrite.All` (consented at first sign-in) |
| Devices | Windows 10 21H1 or later with winget (App Installer) |

---

## 🚀 Quick Start

```powershell
./Start-IntuneWinGet.ps1
```

1. **Search WinGet and select apps** - type the app name (words in any order; id and moniker match too), tick with Space, confirm with Enter.
2. **Review selection** - per app: context (`system` / `user`), override, custom arguments.
3. **Deploy selected apps to Intune** - sign in, tick which apps get assignment groups, done.

Keys: arrows move, Space ticks, Enter confirms, Backspace goes one step back, Esc cancels.

### Without the menu

```powershell
# Deploy apps by exact WinGet id
./Start-IntuneWinGet.ps1 -WingetId 7zip.7zip, Notepad++.Notepad++

# One app with installer arguments
./Start-IntuneWinGet.ps1 -WingetId TeamViewer.TeamViewer.Host -Override '/S /CUSTOMCONFIGID=abc123'

# User context, no assignment groups
./Start-IntuneWinGet.ps1 -WingetId Microsoft.VisualStudioCode -Context user -NoGroups

# Roll changed templates out to every app this toolkit uploaded
./Start-IntuneWinGet.ps1 -Update

# Prerequisite, assigned to All devices
./Start-IntuneWinGet.ps1 -DeployPrerequisite -AssignAllDevices
```

`-UseDeviceCode` signs in with a device code instead of the browser (SSH, no browser).

---

## 🏁 What You Get in Intune

For each app:

| | |
|---|---|
| Win32 app | Name, publisher, description and URLs from the WinGet manifest; version shown as `WinGet` |
| Install / uninstall | `install.ps1 -Base64 <settings>` / `uninstall.ps1 -Base64 <settings>` |
| Detection | `detection.ps1` with the same settings stamped in |
| Architectures | From the manifest's installers |
| Icon | `icons/<name or id>.png` if present, otherwise the PNG from the WinGet catalog when it has one |
| Dependencies | WinGet package dependencies (e.g. VCRedist) are deployed as their own apps and linked as auto-install |
| Groups | `Win - SW - RQ - <App>` (required) and `Win - SW - AV - <App>` (available), created when missing |

An app that is already in the tenant (same WinGet id, uploaded by this toolkit) is **updated in place**; its assignments are never touched.

---

## 🧩 One Package, Parameters Decide the App

`templates/install.ps1` and `templates/uninstall.ps1` are packaged unchanged - every app gets the same content. Which app to handle is a parameter:

```powershell
# manual
.\install.ps1 -WingetAppId 7zip.7zip -Context system -Override "/S"

# what the toolkit writes into Intune: all settings in one token
.\install.ps1 -Base64 eyJ3aW5nZXRBcHBJZCI6Ijd6aXAuN3ppcCIsImNvbnRleHQiOiJzeXN0ZW0iLC...
```

`-Base64` is UTF-8 JSON (`wingetAppId`, `context`, `override`, `custom`), so installer switches never have to survive command-line quoting. Details, exit codes and on-device behaviour: [templates/README.md](templates/README.md).

### Override and custom

| | winget switch | Use it for |
|---|---|---|
| Override | `--override` | Replacing the installer's arguments entirely (TeamViewer, Citrix, ...) |
| Custom | `--custom` | Adding arguments to the silent defaults winget already uses |

Intune limits a command line to 1024 characters; a longer one is refused before anything is uploaded.

---

## 🔄 Tagging and Updates

Every uploaded app carries a small JSON tag in its **Notes** field:

```json
{"tool":"Intune-WinGet","wingetId":"7zip.7zip","templates":"764da550","settings":"<base64>"}
```

- `templates` is a hash of the three template files. Change a template and every app in the tenant shows as *outdated*.
- **Update apps already in Intune** (menu) or `-Update` uploads the new package, detection script and command lines to those apps, in place. Settings are read back from the tag, so nothing is asked again.
- Do not edit the Notes field of these apps - without the tag the toolkit no longer recognises the app.

---

## 🔧 Prerequisite: Winget - System Context

Win32 apps in system context call winget as SYSTEM, which fails on many devices because SYSTEM cannot resolve winget's dependency DLLs. `prerequisites/Winget-SystemContext.ps1` repairs that (a restart is needed afterwards).

From the menu, or `-DeployPrerequisite`, the script is created or updated as an Intune **platform script**. Assigning it to **All devices** is a separate menu entry / `-AssignAllDevices`; without it, assignments are left as they are.

---

## ⚙️ config.json

| Setting | Default | Meaning |
|---|---|---|
| `tenantId` | `""` | Sign in to this tenant; empty = the account's home tenant |
| `createAssignmentGroups` | `true` | Pre-tick groups in the menu; create them with `-WingetId` |
| `groupNameFormat` | `Win - SW - {intent} - {app}` | `{intent}` becomes `RQ` / `AV`, `{app}` the app name |
| `groupBlacklist` | VCRedist, .NET, ... | Name patterns (wildcards) that never get groups |
| `deployDependencies` | `true` | Deploy and link WinGet package dependencies |
| `minimumWindowsRelease` | `21H1` | Minimum OS on the app's Requirements tab |

---

## 📋 Logs

| Where | What |
|---|---|
| `logs/yyyy-MM-dd.log` (this folder) | What the toolkit did |
| `%ProgramData%\IntuneLogs\Applications\<WingetAppId>\yyyyMMdd-install.log` | On the device, also `-uninstall.log` and `-detection.log`; the newest 7 files per kind are kept |
| `%ProgramData%\IntuneLogs\Scripts\Winget-SystemContext.log` | The prerequisite script |

---

## 🖼️ Icons

Put `<App name>.png` or `<WinGet id>.png` into `icons/`. A file name that an app's name starts with also matches (`Microsoft Visual C++.png` serves every VCRedist). A PNG in `icons/` always wins; nothing is downloaded then. Only without one the toolkit looks at the WinGet catalog and uses the package's icon when it contains a PNG. Many packages have no icon or a bitmap-only `.ico`, and those get none - so `icons/` is the reliable way.

---

## 📁 Folder Structure

```
Start-IntuneWinGet.ps1      menu and unattended entry point
config.json
pwsh/
  Logging.psm1              Write-Log / Complete-Script
  ConsoleUi.psm1            console menus
  WebRequest.psm1           downloads
  WingetCatalog.psm1        catalog index, search, manifests, icons
  IntuneWinPackage.psm1     .intunewin writer
  IntuneGraph.psm1          Graph sign-in and requests
  Win32Deploy.psm1          apps, tags, groups, dependencies, prerequisite
templates/                  install.ps1, uninstall.ps1, detection.ps1 - what runs on devices
prerequisites/              Winget-SystemContext.ps1
icons/                      optional PNG icons
tests/Test-Modules.ps1      offline self-test
build/, cache/, logs/       generated, not in git
```

---

## 🧪 Tests

```powershell
./tests/Test-Modules.ps1
```

Offline: package round-trip (decrypt and compare), SQLite reader, manifest parsing, settings token, template log rotation, BOM / ASCII check.

---

## 🐛 Troubleshooting

| Problem | Cause / fix |
|---|---|
| `PowerShell module 'Microsoft.Graph.Authentication' is missing` | `Install-Module Microsoft.Graph.Authentication -Scope CurrentUser` |
| `<id> is not in WinGet's catalog` | Ids are exact; search in the menu. The catalog index is cached for a day in `cache/` - delete the folder to refresh |
| App shows *Installed* but is not | By design `detection.ps1` reports "detected" while winget itself is broken, so Intune does not start an install that cannot work. Deploy the prerequisite and restart the device |
| A system install fails for a package with per-user installers only | The toolkit warns at deploy time; use `-Context user` |
| An app is not offered for update | Its Notes field was edited and the tag is gone |
