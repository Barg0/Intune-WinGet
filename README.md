# 📦 Intune-WinGet

> Deploy WinGet apps to Microsoft Intune as Win32 apps - from one PowerShell script, on Windows, macOS and Linux.

---

## 💡 What It Does

Microsoft Intune does not integrate with WinGet out of the box. `Start-IntuneWinGet.ps1` connects them:

- 🔎 **Search** the WinGet catalog in a console menu and tick the apps you want.
- 🚀 **Deploy** them to Intune: app, detection script, icon, dependencies, assignment groups.
- 🔄 **Update** every app this toolkit uploaded, with one action, when the templates change.
- 🔧 **Prerequisite**: deploy the script that makes winget work for the SYSTEM account.
- 🔄 **Updates**: deploy the remediation that upgrades installed apps with winget on a schedule.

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

# Remediation that keeps installed apps up to date, assigned to All devices
./Start-IntuneWinGet.ps1 -DeployRemediation -AssignAllDevices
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
- **Assignments are never changed by an update.** They are read before and compared after; should one be gone, it is put back.
- **Icon on update**: a PNG in `icons/` wins; otherwise the icon the app already has in Intune stays. The catalog icon is only used for an app without one.
- **Apps of the older toolkit** (`package.ps1` / `deploy.ps1`): an app without tag whose app version is `winget`, `Winget` or `WinGet` (any casing, nothing else) is recognised by the WinGet id in its detection script, listed as *older toolkit version* and offered for update. The update tags it. Its context is kept; an installer override is not, because it only existed inside the old package - redeploy that app with `-Override` if it had one.

---

## 🔑 Sign-in

The toolkit signs in on first need. Under **Tenant** at the bottom of the menu: **Sign in** (once signed in it becomes **Sign out**; sign out and in again to switch account or tenant) and **Check sign-in**, which shows account and tenant, checks that every Graph permission was granted and that Graph answers.

---

## 📜 Scripts in Intune

The menu lists two scripts under **Scripts**, each with its state in the tenant (`up to date` / `outdated` / `not in the tenant`, and whether it is assigned to All devices). **Check scripts in Intune** reads the state of both without changing anything. Enter on a row reads the state and offers **Deploy** (create or update, assignments untouched) and **Deploy and assign to All devices** (replaces the assignments the script has).

| Menu name | In Intune | Kind | From | Unattended |
|---|---|---|---|---|
| Enable - WinGet for SYSTEM | `🧩 Enable - WinGet for SYSTEM` | platform script | `prerequisites/Enable-WingetSystemContext.ps1` | `-DeployPrerequisite` |
| Update - WinGet Apps | `🔄 Update - WinGet Apps` | remediation | `remediations/detection.ps1`, `remediation.ps1` | `-DeployRemediation` |

Add `-AssignAllDevices` to assign. A script is `outdated` when the local file differs from what was uploaded (hash in the description), so editing a file and deploying again updates it in place.

**Enable - WinGet for SYSTEM**: Win32 apps in system context call winget as SYSTEM, which fails on many devices because SYSTEM cannot resolve winget's dependency DLLs. The script repairs that (a restart is needed afterwards). A script still named `Winget - System Context` or `⚙️ Set - WinGet System Context` from an earlier version is adopted and renamed.

---

## ♻️ Keeping Apps Up To Date: Remediation Pair

`remediations/detection.ps1` and `remediations/remediation.ps1` are an Intune **Remediation** (Devices > Scripts and remediations) that upgrades installed apps with WinGet on a schedule. Each file is standalone and can be uploaded by hand; the toolkit deploys the pair as `🔄 Update - WinGet Apps` (see above), assigned daily at 12:00 device time.

1. Edit the config block at the top. `$listMode`, `$blacklistApps` and `$whitelistApps` must be **the same in both files** (`tests/Test-Modules.ps1` checks this).
2. Deploy from the menu or with `-DeployRemediation`. By hand: create the script package with both files, run as SYSTEM (logged-on credentials: No), 64-bit PowerShell: Yes, signature check: No, then assign and schedule.
3. Needs WinGet working as SYSTEM, see the prerequisite above.

| | Detection | Remediation |
|---|---|---|
| Exit 0 | nothing pending, or WinGet unavailable | no failure (apps may be deferred) |
| Exit 1 | updates pending, remediation runs | at least one app failed |
| Last output line (shown in the portal) | `Available: 7zip.7zip 24.08 -> 24.09; ...` | `Updated: ... \| Failed: ... \| Deferred: ...` |

Per app the remediation tries, each step only while the one before left the update open:

1. `winget upgrade` per scope of `$wingetScopeLadderOrder` (default `machine`, then no scope). The next scope is tried on "no package found" / "no applicable installer".
2. The same once more with `--locale` (`$wingetLocaleWorkaround`) after "no package found".
3. `winget install --version` for ids in `$wingetInstallFallbackAllowlist`.
4. `winget upgrade --uninstall-previous` for ids in `$wingetUninstallPreviousAllowlist` (off by default, risky).

An exit code alone does not count: after every reported success the upgrade list is read again, and an app whose old version is still listed is treated as not updated (next step, else `Failed` with "WinGet reported success, but <version> is still installed"). Apps are processed in random order so one slow app cannot starve the same ones every run.

A hash mismatch or download error is retried once; a corrupt source resets the `winget` source once per run; "another installation in progress" is waited for (`$wingetInProgressMaxRetries` x `$wingetInProgressWaitSeconds`). Transient errors defer the app to the next run. After `$runTimeLimitMinutes` the remaining apps are deferred so the run ends with its summary line.

Logs: `%ProgramData%\IntuneLogs\Scripts\WinGet-Update\<yyyyMMdd>-detection.log` / `-remediation.log`, newest 7 kept. Set `$logDebug = $true` for the winget command lines and output.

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
| `%ProgramData%\IntuneLogs\Scripts\Enable-WingetSystemContext.log` | The prerequisite script |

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
prerequisites/              Enable-WingetSystemContext.ps1
remediations/               detection.ps1, remediation.ps1 - scheduled WinGet upgrades
icons/                      optional PNG icons
tests/Test-Modules.ps1      offline self-test
build/, cache/, logs/       generated, not in git
```

---

## 🧪 Tests

```powershell
./tests/Test-Modules.ps1
```

Offline: package round-trip (decrypt and compare), SQLite reader, manifest parsing, settings token, template log rotation, BOM / ASCII check, the remediation pair (shared code identical, upgrade table parser, upgrade steps against a fake winget).

---

## 🐛 Troubleshooting

| Problem | Cause / fix |
|---|---|
| `PowerShell module 'Microsoft.Graph.Authentication' is missing` | `Install-Module Microsoft.Graph.Authentication -Scope CurrentUser` |
| `<id> is not in WinGet's catalog` | Ids are exact; search in the menu. The catalog index is cached for a day in `cache/` - delete the folder to refresh |
| App shows *Installed* but is not | By design `detection.ps1` reports "detected" while winget itself is broken, so Intune does not start an install that cannot work. Deploy the prerequisite and restart the device |
| A system install fails for a package with per-user installers only | The toolkit warns at deploy time; use `-Context user` |
| An app is not offered for update | Its Notes field was edited and the tag is gone |
