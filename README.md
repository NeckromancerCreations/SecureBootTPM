<p align="center">
  <img src="launcher/icon.png" width="128" alt="Secure Boot and TPM Manager icon">
</p>

<h1 align="center">Secure Boot and TPM Manager</h1>

<p align="center">
  A small Windows app that tells you, at a glance, whether <b>Secure Boot</b> and <b>TPM 2.0</b> are on,
  why they might be off, and helps you turn them on or off.
</p>

---

## Why

Steam and a growing list of games (anything using anti cheat that checks for it) now show
**"Secure Boot & TPM 2.0 Not Detected"** and refuse to run. Windows buries the real reason across
msinfo32, tpm.msc, Disk Management and your BIOS. This app puts it all on one screen and walks you
through the fix for your exact board.

## Features

* **Live status** for Secure Boot and TPM, plus a banner that says whether the Steam check will pass
* **Explains the blockers:** boot mode (UEFI or Legacy), system disk style (GPT or MBR), Secure Boot key state (Setup Mode or User Mode), TPM version, enabled, activated and ready flags
* **Enable or disable the TPM** from Windows using the TPM Physical Presence interface (your BIOS asks you to press a key on the next boot to approve). The app checks first whether your firmware accepts these requests
* **Cancel a pending TPM request** before you reboot
* **Secure Boot guidance** with board specific steps (ASUS menus detected automatically, generic steps for everything else), then one click to **restart straight into UEFI setup**
* **MBR to GPT conversion** using Microsoft's built in `mbr2gpt`, with a validate step first, for systems stuck in Legacy mode
* **BitLocker safety:** before any firmware change it offers to suspend BitLocker for 2 restarts so you don't end up on the recovery key screen
* Detects AMD fTPM vs Intel PTT and shows the right BIOS path
* Single portable exe, no installer, nothing left running in the background

## What it can and can't change

| Setting | Can Windows change it? | What the app does |
|---|---|---|
| TPM on or off (when the TPM is visible to Windows) | Yes, with a key press at boot | Queues the request, offers a restart |
| fTPM / PTT switched off in BIOS | No | Shows the exact BIOS menu path and reboots into setup |
| Secure Boot | No (by design, that's the point of it) | Shows the steps and reboots into UEFI setup |
| MBR system disk | Yes | Validates and converts to GPT with `mbr2gpt` |
| BitLocker | Yes | Suspends protection for 2 restarts |

## Download

Grab **SecureBootTPM.exe** from the [Releases](../../releases) page and run it. It asks for administrator
rights once (needed to read Secure Boot and TPM state).

Requirements: Windows 10 or 11 (64 bit), Windows PowerShell 5.1 and .NET Framework 4.x, all of which ship with Windows.

> **Heads up:** with Secure Boot on, unsigned boot media (some Linux live USBs, old tools) will refuse to boot.
> On ASUS boards set **Boot > Secure Boot > OS Type** back to **Other OS** when you need them.

## How it works

The app itself is a PowerShell WinForms script (`src/SecureBootTPM.ps1`). The exe is a tiny C# launcher
(`launcher/Launcher.cs`) that carries the script as an embedded resource, elevates itself, writes the script to
`%LOCALAPPDATA%\SecureBootTPM\` and runs it in a hidden Windows PowerShell host. Everything is readable
source; nothing is obfuscated.

You can also skip the exe and run the script directly with `src/Launch SecureBootTPM.bat`.

## Build it yourself

No Visual Studio needed. On any Windows 10 or 11 PC:

```powershell
powershell -ExecutionPolicy Bypass -File build\build.ps1
```

The exe lands in `dist\` along with a `SHA256.txt`. Pushing a tag like `v1.0.0` runs the same build on
GitHub Actions and attaches the exe to a release automatically.

## Project layout

```
src/SecureBootTPM.ps1          the app
src/Launch SecureBootTPM.bat   run the script without the exe
launcher/Launcher.cs           exe launcher stub
launcher/app.manifest          requests admin rights
launcher/app.ico               app icon
build/build.ps1                Windows build script
.github/workflows/release.yml  automatic release builds
```

## Disclaimer

Changing firmware settings and converting partition tables are low risk but not zero risk.
Back up anything important first. Provided as is, with no warranty.

## License

[MIT](LICENSE)
