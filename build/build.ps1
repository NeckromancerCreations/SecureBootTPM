#Requires -Version 5.1
<#
    Builds dist\SecureBootTPM.exe on Windows using the C# compiler that ships with .NET Framework 4.x.
    No Visual Studio or SDK install needed.

    Usage:  powershell -ExecutionPolicy Bypass -File build\build.ps1
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null

$csc = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:windir 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw 'csc.exe from .NET Framework 4.x was not found.' }

$script   = Join-Path $root 'src\SecureBootTPM.ps1'
$source   = Join-Path $root 'launcher\Launcher.cs'
$icon     = Join-Path $root 'launcher\app.ico'
$manifest = Join-Path $root 'launcher\app.manifest'
$out      = Join-Path $dist 'SecureBootTPM.exe'

# Quick syntax check of the embedded script before packing it
$tokens = $null; $errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errors)
if ($errors.Count) { $errors | ForEach-Object { Write-Host $_ -ForegroundColor Red }; throw 'Script has parse errors.' }

& $csc /nologo /target:winexe /platform:anycpu /optimize+ `
    "/out:$out" "/win32icon:$icon" "/win32manifest:$manifest" `
    "/resource:$script,SecureBootTPM.ps1" `
    /reference:System.Windows.Forms.dll `
    $source
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }

$hash = (Get-FileHash $out -Algorithm SHA256).Hash
"$hash  SecureBootTPM.exe" | Set-Content -Path (Join-Path $dist 'SHA256.txt') -Encoding ASCII
Write-Host "Built $out" -ForegroundColor Green
Write-Host "SHA256 $hash"
