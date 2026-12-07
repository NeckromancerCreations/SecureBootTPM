#Requires -Version 5.1
<#
    Secure Boot and TPM Manager
    Reads Secure Boot, boot mode, system disk style, TPM and BitLocker state.
    Actions it can take:
      * Enable or disable the TPM through the firmware Physical Presence interface (needs a reboot and a key press at boot)
      * Restart straight into UEFI setup so you can flip Secure Boot (Windows is not allowed to toggle it directly)
      * Suspend BitLocker for two reboots so firmware changes do not trigger the recovery key screen
      * Validate and run MBR2GPT when the system disk is MBR (Secure Boot needs UEFI boot from GPT)
#>

#region Elevation
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $PSCommandPath
    try { Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -Verb RunAs } catch { }
    exit
}
#endregion

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not ('SbTpm.Native' -as [type])) {
    Add-Type -Namespace SbTpm -Name Native -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetFirmwareType(ref uint FirmwareType);
'@
}
[System.Windows.Forms.Application]::EnableVisualStyles()

$NL = [Environment]::NewLine
$script:State = $null

#region Colors and UI helpers
function C([string]$hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }
$Col = @{
    Bg     = C '#151B23'
    Card   = C '#1E2833'
    Panel  = C '#243241'
    Text   = C '#DCE3EA'
    Dim    = C '#8FA1B3'
    On     = C '#39FF14'
    Off    = C '#FF5A5A'
    Warn   = C '#FFB547'
    Btn    = C '#2B3B4E'
    Edge   = C '#39FF14'
    LogBg  = C '#0F141A'
}

function New-Lbl {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, [float]$Size = 9.5, [switch]$Bold, $Color = $Col.Text)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, $H)
    $l.AutoSize = $false
    $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    $l.Font = New-Object System.Drawing.Font('Segoe UI', $Size, $style)
    $l.ForeColor = $Color
    $l.BackColor = [System.Drawing.Color]::Transparent
    $l
}

function New-Btn {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 32)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = New-Object System.Drawing.Point($X, $Y)
    $b.Size = New-Object System.Drawing.Size($W, $H)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderColor = $Col.Edge
    $b.FlatAppearance.BorderSize = 1
    $b.BackColor = $Col.Btn
    $b.ForeColor = $Col.Text
    $b.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b
}

function New-Card {
    param([int]$X, [int]$Y, [int]$W, [int]$H, $Color = $Col.Card)
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point($X, $Y)
    $p.Size = New-Object System.Drawing.Size($W, $H)
    $p.BackColor = $Color
    $p
}

function Show-Msg {
    param([string]$Text, [string]$Buttons = 'OK', [string]$Icon = 'Information', [string]$Title = 'Secure Boot and TPM Manager')
    [System.Windows.Forms.MessageBox]::Show($script:Form, $Text, $Title,
        [System.Windows.Forms.MessageBoxButtons]$Buttons,
        [System.Windows.Forms.MessageBoxIcon]$Icon)
}

function Write-Log([string]$Message) {
    if ($script:LogBox) {
        $script:LogBox.AppendText(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message) + $NL)
    }
}
#endregion

#region State readers
function Get-FirmwareMode {
    $t = [uint32]0
    try {
        if ([SbTpm.Native]::GetFirmwareType([ref]$t)) {
            if ($t -eq 1) { return 'Legacy BIOS' }
            if ($t -eq 2) { return 'UEFI' }
        }
    } catch { }
    if ($env:firmware_type -eq 'UEFI')   { return 'UEFI' }
    if ($env:firmware_type -eq 'Legacy') { return 'Legacy BIOS' }
    'Unknown'
}

function Get-SecureBootInfo([string]$Firmware) {
    $o = [ordered]@{ State = 'Unknown'; SetupMode = $null; RegFlag = $null; Error = '' }
    if ($Firmware -eq 'Legacy BIOS') {
        $o.State = 'Unsupported'
    } else {
        try {
            $o.State = if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'On' } else { 'Off' }
        } catch {
            if ($_.Exception -is [System.PlatformNotSupportedException] -or $_.Exception.Message -match 'not supported') {
                $o.State = 'Unsupported'
            } else {
                $o.Error = $_.Exception.Message
            }
        }
        try {
            $sm = Get-SecureBootUEFI -Name SetupMode -ErrorAction Stop
            if ($sm.Bytes -and $sm.Bytes.Count -gt 0) { $o.SetupMode = ($sm.Bytes[0] -eq 1) }
        } catch { }
    }
    try {
        $o.RegFlag = Get-ItemPropertyValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name 'UEFISecureBootEnabled' -ErrorAction Stop
    } catch { }
    [pscustomobject]$o
}

function Get-SystemDiskInfo {
    try {
        $letter = $env:SystemDrive.TrimEnd(':')
        $part = Get-Partition -DriveLetter $letter -ErrorAction Stop
        $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
        [pscustomobject]@{ Number = $disk.Number; Style = [string]$disk.PartitionStyle; Name = [string]$disk.FriendlyName }
    } catch {
        [pscustomobject]@{ Number = $null; Style = 'Unknown'; Name = '' }
    }
}

function Get-PpiSupport($Wmi, [uint32]$Op) {
    try {
        $r = Invoke-CimMethod -InputObject $Wmi -MethodName GetPhysicalPresenceConfirmationStatus -Arguments @{ Operation = $Op } -ErrorAction Stop
        [int]$r.ConfirmationStatus
    } catch { -1 }
}

function Get-TpmInfo {
    $o = [ordered]@{
        Present = $false; Version = ''; Enabled = $false; Activated = $false; Ready = $false
        Maker = ''; PendingOp = 0; LastOp = 0; LastResult = $null
        EnableSupport = -1; DisableSupport = -1; Wmi = $null
    }
    $w = $null
    try {
        $w = Get-CimInstance -Namespace 'root/cimv2/Security/MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop | Select-Object -First 1
    } catch { }
    if ($w) {
        $o.Present   = $true
        $o.Wmi       = $w
        if ($w.SpecVersion) { $o.Version = ([string]$w.SpecVersion -split ',')[0].Trim() }
        $o.Enabled   = [bool]$w.IsEnabled_InitialValue
        $o.Activated = [bool]$w.IsActivated_InitialValue
        if ($w.ManufacturerIdTxt) { $o.Maker = ([string]$w.ManufacturerIdTxt).Trim() }
    }
    try {
        $t = Get-Tpm -ErrorAction Stop
        if ($t.TpmPresent) { $o.Present = $true }
        $o.Ready = [bool]$t.TpmReady
        if ($null -ne $t.TpmEnabled)   { $o.Enabled   = [bool]$t.TpmEnabled }
        if ($null -ne $t.TpmActivated) { $o.Activated = [bool]$t.TpmActivated }
        if ($t.ManufacturerIdTxt) { $o.Maker = ('{0} (firmware {1})' -f ([string]$t.ManufacturerIdTxt).Trim(), $t.ManufacturerVersion) }
    } catch { }
    if ($w) {
        try {
            $r = Invoke-CimMethod -InputObject $w -MethodName GetPhysicalPresenceRequest -ErrorAction Stop
            if ($null -ne $r.Request) { $o.PendingOp = [uint32]$r.Request }
        } catch { }
        try {
            $r = Invoke-CimMethod -InputObject $w -MethodName GetPhysicalPresenceResponse -ErrorAction Stop
            if ($null -ne $r.Request) { $o.LastOp = [uint32]$r.Request; $o.LastResult = [uint32]$r.Response }
        } catch { }
        $o.EnableSupport  = Get-PpiSupport $w 6
        $o.DisableSupport = Get-PpiSupport $w 7
    }
    [pscustomobject]$o
}

function Get-BitLockerInfo {
    $o = [ordered]@{ Status = 'Unknown'; Protected = $false; Encrypted = $false; Volume = $null }
    try {
        $v = Get-CimInstance -Namespace 'root/cimv2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume `
             -Filter ("DriveLetter='{0}'" -f $env:SystemDrive) -ErrorAction Stop | Select-Object -First 1
        if ($v) {
            $o.Volume = $v
            if ($null -ne $v.ConversionStatus -and [int]$v.ConversionStatus -ne 0) { $o.Encrypted = $true }
            if ([int]$v.ProtectionStatus -eq 1) {
                $o.Status = 'ON, protection active'; $o.Protected = $true; $o.Encrypted = $true
            } elseif ($o.Encrypted) {
                $o.Status = 'Encrypted, protection suspended'
            } else {
                $o.Status = 'Off'
            }
        } else { $o.Status = 'Off' }
    } catch { $o.Status = 'Not available on this edition' }
    [pscustomobject]$o
}

function Get-HardwareInfo {
    $cpu = 'Unknown'; $board = ''; $isAsus = $false
    try {
        $m = [string](Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Manufacturer
        if ($m -match 'AMD') { $cpu = 'AMD' } elseif ($m -match 'Intel') { $cpu = 'Intel' }
    } catch { }
    try {
        $b = Get-CimInstance Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1
        $board = ('{0} {1}' -f $b.Manufacturer, $b.Product).Trim()
        $isAsus = ([string]$b.Manufacturer -match 'ASUS')
    } catch { }
    [pscustomobject]@{ Cpu = $cpu; Board = $board; IsAsus = $isAsus }
}

function Get-AllState {
    $fw = Get-FirmwareMode
    [pscustomobject]@{
        Firmware   = $fw
        SecureBoot = Get-SecureBootInfo $fw
        Disk       = Get-SystemDiskInfo
        Tpm        = Get-TpmInfo
        BitLocker  = Get-BitLockerInfo
        Hw         = Get-HardwareInfo
    }
}
#endregion

#region Text helpers
function Format-PpiSupport([int]$Code) {
    switch ($Code) {
        0 { 'not supported by firmware' }
        1 { 'BIOS only' }
        2 { 'blocked by a BIOS setting' }
        3 { 'allowed, confirm with a key at boot' }
        4 { 'allowed, no boot prompt' }
        default { 'unknown' }
    }
}

function Format-PpiOp([uint32]$Op) {
    switch ($Op) {
        0  { 'None' }
        5  { 'Clear' }
        6  { 'Enable' }
        7  { 'Disable' }
        14 { 'Enable and clear' }
        default { "Operation $Op" }
    }
}

function Format-PpiResult($Code) {
    if ($null -eq $Code) { return 'unknown' }
    switch ([uint32]$Code) {
        0          { 'success' }
        4294967280 { 'cancelled at the boot prompt' }
        4294967281 { 'firmware reported a failure' }
        default    { '0x{0:X8}' -f [uint32]$Code }
    }
}

function Get-YesNo([bool]$v) { if ($v) { 'Yes' } else { 'No' } }
#endregion

#region Actions
function Restart-Pc([switch]$Firmware) {
    $a = if ($Firmware) { '/r /fw /t 3' } else { '/r /t 3' }
    Write-Log "Restarting ($a)"
    Start-Process -FilePath (Join-Path $env:windir 'System32\shutdown.exe') -ArgumentList $a -WindowStyle Hidden
}

function Suspend-SystemBitLocker {
    $v = $script:State.BitLocker.Volume
    if (-not $v) { Write-Log 'No BitLocker volume found for the system drive.'; return $false }
    try {
        $r = Invoke-CimMethod -InputObject $v -MethodName DisableKeyProtectors -Arguments @{ DisableCount = [uint32]2 } -ErrorAction Stop
        if ($r.ReturnValue -eq 0) {
            Write-Log 'BitLocker suspended for the next 2 restarts. It turns itself back on after that.'
            return $true
        }
        Write-Log ('BitLocker suspend returned 0x{0:X8}, trying the cmdlet instead.' -f [uint32]$r.ReturnValue)
    } catch {
        Write-Log "BitLocker WMI suspend failed: $($_.Exception.Message)"
    }
    try {
        Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 2 -ErrorAction Stop | Out-Null
        Write-Log 'BitLocker suspended for the next 2 restarts.'
        return $true
    } catch {
        Write-Log "BitLocker suspend failed: $($_.Exception.Message)"
        return $false
    }
}

function Confirm-BitLockerBeforeReboot {
    if (-not $script:State.BitLocker.Protected) { return $true }
    $a = Show-Msg ("BitLocker is protecting $($env:SystemDrive). Changing Secure Boot or TPM settings will usually make the next boot ask for your BitLocker recovery key." +
                   "$NL$NL" + 'Suspend BitLocker for the next 2 restarts first? (Recommended)') 'YesNoCancel' 'Warning'
    if ($a -eq 'Cancel') { return $false }
    if ($a -eq 'Yes') {
        if (-not (Suspend-SystemBitLocker)) {
            $b = Show-Msg 'BitLocker could not be suspended. Continue anyway? Make sure you have your recovery key handy.' 'YesNo' 'Warning'
            if ($b -ne 'Yes') { return $false }
        }
    }
    $true
}

function Invoke-FirmwareRestart {
    if ($script:State.Firmware -ne 'UEFI') {
        [void](Show-Msg ('This PC booted in Legacy BIOS mode, so Windows cannot reboot straight into setup.' + $NL + $NL +
                         'Restart normally and tap Del (or F2) at the motherboard logo instead.'))
        return
    }
    $a = Show-Msg 'Restart into UEFI firmware setup now? Save your work first.' 'YesNo' 'Question'
    if ($a -ne 'Yes') { return }
    if (-not (Confirm-BitLockerBeforeReboot)) { return }
    Restart-Pc -Firmware
}

function Get-SecureBootSteps([bool]$TurnOn) {
    $hw = $script:State.Hw
    if ($hw.IsAsus) {
        if ($TurnOn) {
            return @(
                'ASUS UEFI steps:'
                '1. Press F7 for Advanced Mode.'
                '2. Boot tab > CSM (Compatibility Support Module) > Launch CSM: Disabled.'
                '3. Boot tab > Secure Boot > OS Type: Windows UEFI mode.'
                '4. If Secure Boot State still says Disabled or Setup Mode, open Key Management and choose Install default Secure Boot keys.'
                '5. Press F10 to save and exit.'
            ) -join $NL
        }
        return @(
            'ASUS UEFI steps:'
            '1. Press F7 for Advanced Mode.'
            '2. Boot tab > Secure Boot > OS Type: Other OS.'
            '3. Press F10 to save and exit.'
        ) -join $NL
    }
    if ($TurnOn) {
        return @(
            'General UEFI steps:'
            '1. Find the Boot or Security tab.'
            '2. Turn off CSM or Legacy boot support so the board boots UEFI only.'
            '3. Set Secure Boot to Enabled.'
            '4. If it will not enable or shows Setup Mode, restore or install the default (factory) Secure Boot keys.'
            '5. Save and exit.'
        ) -join $NL
    }
    @(
        'General UEFI steps:'
        '1. Find the Boot or Security tab.'
        '2. Set Secure Boot to Disabled.'
        '3. Save and exit.'
    ) -join $NL
}

function Start-SecureBootChange([bool]$TurnOn) {
    $s = $script:State
    if ($TurnOn -and $s.Disk.Style -eq 'MBR') {
        [void](Show-Msg ('Your system disk is MBR, which means Windows is booting in Legacy (CSM) mode. Secure Boot only works with UEFI boot from a GPT disk.' + $NL + $NL +
                         'Use "Check GPT conversion" and then "Convert disk to GPT" first, then come back to this button.') 'OK' 'Warning')
        return
    }
    $intro = if ($TurnOn) {
        'Windows is not allowed to switch Secure Boot on by itself; it has to be done in the UEFI setup screen. Here is what to change:'
    } else {
        'Windows is not allowed to switch Secure Boot off by itself; it has to be done in the UEFI setup screen. Here is what to change:'
    }
    $extra = ''
    if ($TurnOn -and $s.SecureBoot.SetupMode -eq $true) {
        $extra = $NL + $NL + 'Note: your firmware is in Setup Mode (no Secure Boot keys loaded). Installing the default keys is required before Secure Boot can turn on.'
    }
    if ($TurnOn) {
        $extra += $NL + $NL + 'Heads up: with Secure Boot on, unsigned boot media (some Linux live USBs) will refuse to start until you turn it back off.'
    }
    $text = $intro + $NL + $NL + (Get-SecureBootSteps $TurnOn) + $extra + $NL + $NL + 'Restart into UEFI setup now?'
    if ($s.Firmware -ne 'UEFI') { $text = $text.Replace('Restart into UEFI setup now?', 'This PC booted in Legacy mode, so restart manually and tap Del or F2 at the logo.') }
    $a = Show-Msg $text $(if ($s.Firmware -eq 'UEFI') { 'YesNo' } else { 'OK' }) 'Information'
    if ($a -eq 'Yes') {
        if (-not (Confirm-BitLockerBeforeReboot)) { return }
        Restart-Pc -Firmware
    }
}

function Get-TpmBiosSteps {
    $hw = $script:State.Hw
    $lines = @()
    if ($hw.Cpu -eq 'AMD') {
        if ($hw.IsAsus) {
            $lines += 'ASUS with AMD CPU:'
            $lines += '1. Press F7 for Advanced Mode.'
            $lines += '2. Advanced tab > AMD fTPM configuration > TPM Device Selection: Firmware TPM (some versions call it Firmware TPM Switch: Enabled).'
            $lines += '3. Press F10 to save and exit.'
        } else {
            $lines += 'AMD CPU: look under Advanced or Security for AMD fTPM (Firmware TPM) and enable it, then save and exit.'
        }
    } elseif ($hw.Cpu -eq 'Intel') {
        if ($hw.IsAsus) {
            $lines += 'ASUS with Intel CPU:'
            $lines += '1. Press F7 for Advanced Mode.'
            $lines += '2. Advanced tab > PCH FW Configuration > PTT: Enable.'
            $lines += '3. If present, Advanced tab > Trusted Computing > Security Device Support: Enable.'
            $lines += '4. Press F10 to save and exit.'
        } else {
            $lines += 'Intel CPU: look under Advanced or Security for Intel PTT (Platform Trust Technology) and enable it, then save and exit.'
        }
    } else {
        $lines += 'Look under Advanced or Security for TPM, fTPM, PTT or Security Device Support and enable it, then save and exit.'
    }
    $lines -join $NL
}

function Show-TpmBiosHelp {
    $s = $script:State
    $text = 'To switch the TPM itself on or off in firmware:' + $NL + $NL + (Get-TpmBiosSteps)
    if ($s.Firmware -eq 'UEFI') {
        $a = Show-Msg ($text + $NL + $NL + 'Restart into UEFI setup now?') 'YesNo' 'Information'
        if ($a -eq 'Yes') {
            if (-not (Confirm-BitLockerBeforeReboot)) { return }
            Restart-Pc -Firmware
        }
    } else {
        [void](Show-Msg ($text + $NL + $NL + 'Restart and tap Del or F2 at the logo to get there.'))
    }
}

function Request-TpmChange([bool]$Enable) {
    $t = $script:State.Tpm
    if (-not $t.Present -or -not $t.Wmi) {
        if ($Enable) {
            [void](Show-Msg 'Windows cannot see a TPM at all, which almost always means fTPM or PTT is switched off in the BIOS. Windows cannot turn that on from here, so the next screen shows where to find it.' 'OK' 'Information')
            Show-TpmBiosHelp
        } else {
            [void](Show-Msg 'No TPM is visible to Windows, so it is already off.')
        }
        return
    }
    if ($Enable -and $t.Enabled -and $t.Activated) { [void](Show-Msg 'The TPM is already enabled and activated.'); return }
    if (-not $Enable -and -not $t.Enabled)        { [void](Show-Msg 'The TPM is already disabled.'); return }

    $op      = if ($Enable) { [uint32]6 } else { [uint32]7 }
    $support = if ($Enable) { $t.EnableSupport } else { $t.DisableSupport }
    if ($support -lt 3) {
        $a = Show-Msg ("Your firmware does not accept this request from Windows ($(Format-PpiSupport $support))." + $NL + $NL +
                       'It has to be changed in the BIOS instead. Show the BIOS steps?') 'YesNo' 'Warning'
        if ($a -eq 'Yes') { Show-TpmBiosHelp }
        return
    }

    $msg = if ($Enable) {
        'Windows will ask the firmware to enable the TPM on the next restart.' + $NL + $NL +
        'During boot the BIOS may show a prompt asking you to press a key (often F10 or F12) to approve it. If you ignore the prompt, nothing changes.' + $NL + $NL + 'Queue the request?'
    } else {
        'Windows will ask the firmware to disable the TPM on the next restart.' + $NL + $NL +
        'This breaks Windows Hello PIN sign in, BitLocker TPM unlock, and any game that requires TPM 2.0. Clearing is NOT part of this request, so your keys stay intact.' + $NL + $NL +
        'During boot the BIOS may ask you to press a key to approve it. Queue the request?'
    }
    $a = Show-Msg $msg 'YesNo' $(if ($Enable) { 'Question' } else { 'Warning' })
    if ($a -ne 'Yes') { return }
    if (-not (Confirm-BitLockerBeforeReboot)) { return }

    try {
        $r = Invoke-CimMethod -InputObject $t.Wmi -MethodName SetPhysicalPresenceRequest -Arguments @{ Request = $op } -ErrorAction Stop
    } catch {
        Write-Log "TPM request failed: $($_.Exception.Message)"
        [void](Show-Msg "The TPM request failed:$NL$($_.Exception.Message)" 'OK' 'Error')
        return
    }
    if ([uint32]$r.ReturnValue -ne 0) {
        Write-Log ('TPM request rejected, code 0x{0:X8}' -f [uint32]$r.ReturnValue)
        [void](Show-Msg ('The firmware rejected the request (code 0x{0:X8}). Use the BIOS steps instead.' -f [uint32]$r.ReturnValue) 'OK' 'Error')
        return
    }
    Write-Log ("Queued TPM request: $(Format-PpiOp $op). It runs on the next restart.")
    Update-View
    $b = Show-Msg 'Request queued. Restart now to apply it?' 'YesNo' 'Question'
    if ($b -eq 'Yes') { Restart-Pc }
}

function Clear-PendingTpmRequest {
    $t = $script:State.Tpm
    if (-not $t.Wmi -or $t.PendingOp -eq 0) { [void](Show-Msg 'There is no pending TPM request.'); return }
    try {
        $r = Invoke-CimMethod -InputObject $t.Wmi -MethodName SetPhysicalPresenceRequest -Arguments @{ Request = [uint32]0 } -ErrorAction Stop
        if ([uint32]$r.ReturnValue -eq 0) { Write-Log 'Pending TPM request cancelled.' }
        else { Write-Log ('Cancel returned 0x{0:X8}' -f [uint32]$r.ReturnValue) }
    } catch { Write-Log "Cancel failed: $($_.Exception.Message)" }
    Update-View
}

function Invoke-Mbr2Gpt([string]$Mode) {
    $s = $script:State
    if ($null -eq $s.Disk.Number) { Write-Log 'Could not identify the system disk.'; return $null }
    $exe = Join-Path $env:windir 'System32\mbr2gpt.exe'
    if (-not (Test-Path $exe)) { $exe = Join-Path $env:windir 'Sysnative\mbr2gpt.exe' }
    if (-not (Test-Path $exe)) { Write-Log 'mbr2gpt.exe was not found on this system.'; return $null }
    Write-Log "Running mbr2gpt /$Mode on disk $($s.Disk.Number) ..."
    $script:Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    [System.Windows.Forms.Application]::DoEvents()
    $code = $null
    try {
        $out  = & $exe "/$Mode" "/disk:$($s.Disk.Number)" '/allowFullOS' 2>&1 | Out-String
        $code = $LASTEXITCODE
        foreach ($line in ($out -split "`r?`n")) { if ($line.Trim()) { Write-Log $line.Trim() } }
    } catch {
        Write-Log "mbr2gpt failed to run: $($_.Exception.Message)"
    } finally {
        $script:Form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
    Write-Log "mbr2gpt /$Mode exit code: $code"
    $code
}

function Start-GptValidate {
    $code = Invoke-Mbr2Gpt 'validate'
    if ($code -eq 0) {
        [void](Show-Msg 'Validation passed. This disk can be converted to GPT.' 'OK' 'Information')
    } elseif ($null -ne $code) {
        [void](Show-Msg 'Validation failed. Check the log at the bottom of the window for the reason (common causes: more than 3 primary partitions, no room for the EFI partition).' 'OK' 'Warning')
    }
}

function Start-GptConvert {
    $s = $script:State
    if ($s.Disk.Style -ne 'MBR') { [void](Show-Msg 'The system disk is already GPT.'); return }
    $a = Show-Msg ("This converts Disk $($s.Disk.Number) ($($s.Disk.Name)) from MBR to GPT in place, without wiping data." + $NL + $NL +
                   'Before you continue:' + $NL +
                   '* Have a current backup. This is low risk but not zero risk.' + $NL +
                   '* After conversion, Windows will NOT boot until you switch the firmware to UEFI mode (CSM off).' + $NL + $NL +
                   'Validate and convert now?') 'YesNo' 'Warning'
    if ($a -ne 'Yes') { return }
    if ($s.BitLocker.Protected) {
        Write-Log 'mbr2gpt needs BitLocker suspended, suspending now.'
        if (-not (Suspend-SystemBitLocker)) { [void](Show-Msg 'Could not suspend BitLocker, conversion cancelled.' 'OK' 'Error'); return }
    }
    $v = Invoke-Mbr2Gpt 'validate'
    if ($v -ne 0) { [void](Show-Msg 'Validation failed, nothing was changed. See the log for details.' 'OK' 'Warning'); return }
    $c = Invoke-Mbr2Gpt 'convert'
    Update-View
    if ($c -eq 0) {
        [void](Show-Msg ('Conversion finished.' + $NL + $NL +
                         'IMPORTANT: restart now, tap Del (or F2) at the logo, and set the board to UEFI boot with CSM disabled. Then you can turn on Secure Boot in the same visit:' + $NL + $NL +
                         (Get-SecureBootSteps $true)) 'OK' 'Warning')
    } elseif ($null -ne $c) {
        [void](Show-Msg 'Conversion failed. See the log for details. The disk should be unchanged.' 'OK' 'Error')
    }
}
#endregion

#region Form
$form = New-Object System.Windows.Forms.Form
$script:Form = $form
$form.Text = 'Secure Boot and TPM Manager v1.0.0'
$form.ClientSize = New-Object System.Drawing.Size(840, 724)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.BackColor = $Col.Bg
$form.ForeColor = $Col.Text
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$lblTitle = New-Lbl 'Secure Boot and TPM Manager' 16 12 600 30 16 -Bold
$lblSub   = New-Lbl '' 18 44 806 20 9 -Color $Col.Dim
$form.Controls.AddRange(@($lblTitle, $lblSub))

$banner = New-Card 16 72 808 46 $Col.Panel
$lblBanner = New-Lbl '' 14 12 780 24 10.5 -Bold
$banner.Controls.Add($lblBanner)
$form.Controls.Add($banner)

# Secure Boot card
$cardSb = New-Card 16 130 400 362
$sbHead   = New-Lbl 'SECURE BOOT' 16 12 360 24 11 -Bold -Color $Col.Dim
$sbStatus = New-Lbl '...' 16 38 368 42 20 -Bold
$sbDetail = New-Lbl '' 16 86 370 178 9.5
$btnSbOn  = New-Btn 'Turn On...'  16 272 178
$btnSbOff = New-Btn 'Turn Off...' 206 272 178
$btnGptVal = New-Btn 'Check GPT conversion' 16 314 178
$btnGptCnv = New-Btn 'Convert disk to GPT'  206 314 178
$cardSb.Controls.AddRange(@($sbHead, $sbStatus, $sbDetail, $btnSbOn, $btnSbOff, $btnGptVal, $btnGptCnv))
$form.Controls.Add($cardSb)

# TPM card
$cardTpm = New-Card 424 130 400 362
$tpmHead   = New-Lbl 'TPM' 16 12 360 24 11 -Bold -Color $Col.Dim
$tpmStatus = New-Lbl '...' 16 38 368 42 20 -Bold
$tpmDetail = New-Lbl '' 16 86 370 178 9.5
$btnTpmOn  = New-Btn 'Enable TPM'  16 272 178
$btnTpmOff = New-Btn 'Disable TPM' 206 272 178
$btnTpmBios = New-Btn 'TPM BIOS steps...' 16 314 178
$btnTpmCancel = New-Btn 'Cancel pending request' 206 314 178
$cardTpm.Controls.AddRange(@($tpmHead, $tpmStatus, $tpmDetail, $btnTpmOn, $btnTpmOff, $btnTpmBios, $btnTpmCancel))
$form.Controls.Add($cardTpm)

# BitLocker strip
$blPanel = New-Card 16 504 808 46 $Col.Panel
$lblBl = New-Lbl '' 14 13 560 22 10
$btnBl = New-Btn 'Suspend for 2 restarts' 610 7 184
$blPanel.Controls.AddRange(@($lblBl, $btnBl))
$form.Controls.Add($blPanel)

# Log
$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true
$script:LogBox.ReadOnly = $true
$script:LogBox.ScrollBars = 'Vertical'
$script:LogBox.Location = New-Object System.Drawing.Point(16, 560)
$script:LogBox.Size = New-Object System.Drawing.Size(808, 112)
$script:LogBox.BackColor = $Col.LogBg
$script:LogBox.ForeColor = $Col.Dim
$script:LogBox.BorderStyle = 'FixedSingle'
$script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($script:LogBox)

# Bottom row
$btnRefresh = New-Btn 'Refresh' 16 682 120
$btnFw      = New-Btn 'Restart to UEFI setup' 148 682 190
$btnClose   = New-Btn 'Close' 704 682 120
$form.Controls.AddRange(@($btnRefresh, $btnFw, $btnClose))
#endregion

#region View update
function Set-Status($Label, [string]$Text, $Color) { $Label.Text = $Text; $Label.ForeColor = $Color }

function Update-View {
    $script:Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    [System.Windows.Forms.Application]::DoEvents()
    try {
        $s = Get-AllState
        $script:State = $s
    } finally {
        $script:Form.Cursor = [System.Windows.Forms.Cursors]::Default
    }

    $lblSub.Text = ('{0}   |   CPU: {1}   |   Firmware boot: {2}' -f $(if ($s.Hw.Board) { $s.Hw.Board } else { 'Unknown board' }), $s.Hw.Cpu, $s.Firmware)

    # Secure Boot
    $sb = $s.SecureBoot
    switch ($sb.State) {
        'On'          { Set-Status $sbStatus 'ON' $Col.On }
        'Off'         { Set-Status $sbStatus 'OFF' $Col.Off }
        'Unsupported' { Set-Status $sbStatus 'OFF  (Legacy boot)' $Col.Off }
        default       { Set-Status $sbStatus 'UNKNOWN' $Col.Warn }
    }
    $d = @()
    $d += "Boot mode:  $($s.Firmware)"
    $diskText = $s.Disk.Style
    if ($null -ne $s.Disk.Number) { $diskText += "  (Disk $($s.Disk.Number), $($s.Disk.Name))" }
    $d += "System disk:  $diskText"
    if ($null -ne $sb.SetupMode) {
        $d += 'Key state:  ' + $(if ($sb.SetupMode) { 'Setup Mode (no keys loaded)' } else { 'User Mode (keys installed)' })
    }
    if ($null -ne $sb.RegFlag) { $d += "Windows flag:  UEFISecureBootEnabled = $($sb.RegFlag)" }
    $d += ''
    if ($sb.State -eq 'On') {
        $d += 'Good to go. Turning it off is done in the UEFI setup screen.'
    } elseif ($s.Disk.Style -eq 'MBR') {
        $d += 'Blocked: the system disk is MBR. Convert it to GPT, then switch the board to UEFI mode (CSM off) and enable Secure Boot.'
    } elseif ($sb.SetupMode -eq $true) {
        $d += 'No Secure Boot keys are loaded. Install the default keys in the UEFI setup, then enable Secure Boot.'
    } elseif ($sb.State -eq 'Unsupported') {
        $d += 'Windows booted in Legacy mode. Switch the board to UEFI mode (CSM off), then enable Secure Boot.'
    } else {
        $d += 'Secure Boot can be enabled in the UEFI setup screen. Use Turn On for the exact steps.'
    }
    if ($sb.Error) { $d += "Read error: $($sb.Error)" }
    $sbDetail.Text = $d -join $NL
    $btnSbOn.Enabled   = ($sb.State -ne 'On')
    $btnSbOff.Enabled  = ($sb.State -eq 'On')
    $btnGptVal.Enabled = ($s.Disk.Style -eq 'MBR')
    $btnGptCnv.Enabled = ($s.Disk.Style -eq 'MBR')

    # TPM
    $t = $s.Tpm
    $tpmOk = $t.Present -and ($t.Version -like '2*') -and $t.Enabled -and $t.Activated
    if (-not $t.Present) {
        Set-Status $tpmStatus 'NOT FOUND' $Col.Off
    } elseif ($tpmOk) {
        Set-Status $tpmStatus 'ON  (TPM 2.0)' $Col.On
    } elseif ($t.Enabled -and $t.Activated) {
        Set-Status $tpmStatus "ON  (TPM $($t.Version) only)" $Col.Warn
    } else {
        Set-Status $tpmStatus 'OFF' $Col.Off
    }
    $d = @()
    if ($t.Present) {
        $d += "Version:  $(if ($t.Version) { $t.Version } else { 'unknown' })"
        $d += "Enabled:  $(Get-YesNo $t.Enabled)     Activated:  $(Get-YesNo $t.Activated)     Ready:  $(Get-YesNo $t.Ready)"
        if ($t.Maker) { $d += "Chip:  $($t.Maker)" }
        $d += "Pending request:  $(Format-PpiOp $t.PendingOp)$(if ($t.PendingOp -ne 0) { ' (runs on next restart)' })"
        if ($t.LastOp -ne 0) { $d += "Last request:  $(Format-PpiOp $t.LastOp), $(Format-PpiResult $t.LastResult)" }
        $d += "Windows can enable:  $(Format-PpiSupport $t.EnableSupport)"
        $d += "Windows can disable:  $(Format-PpiSupport $t.DisableSupport)"
        if ($t.Version -and $t.Version -notlike '2*') { $d += ''; $d += 'This TPM is not 2.0. Games that require TPM 2.0 will still fail.' }
    } else {
        $d += 'Windows does not see a TPM. On a modern board this means'
        $d += $(if ($s.Hw.Cpu -eq 'AMD') { 'AMD fTPM' } elseif ($s.Hw.Cpu -eq 'Intel') { 'Intel PTT' } else { 'the firmware TPM' }) + ' is switched off in the BIOS.'
        $d += ''
        $d += 'Windows cannot switch it on from here. Use TPM BIOS steps for where to find it.'
    }
    $tpmDetail.Text = $d -join $NL
    $btnTpmOn.Enabled     = (-not $tpmOk) -or (-not $t.Present)
    $btnTpmOff.Enabled    = $t.Present -and $t.Enabled
    $btnTpmCancel.Enabled = ($t.PendingOp -ne 0)

    # BitLocker
    $lblBl.Text = "BitLocker on $($env:SystemDrive):  $($s.BitLocker.Status)"
    $lblBl.ForeColor = if ($s.BitLocker.Protected) { $Col.Warn } else { $Col.Text }
    $btnBl.Enabled = $s.BitLocker.Protected

    # Firmware restart
    $btnFw.Enabled = ($s.Firmware -eq 'UEFI')

    # Banner
    $sbOk = ($sb.State -eq 'On')
    if ($sbOk -and $tpmOk) {
        $lblBanner.Text = 'Both are ON. Steam''s Secure Boot and TPM 2.0 check should pass (restart Steam if the warning sticks).'
        $lblBanner.ForeColor = $Col.On
    } else {
        $missing = @()
        if (-not $sbOk)  { $missing += 'Secure Boot' }
        if (-not $tpmOk) { $missing += 'TPM 2.0' }
        $lblBanner.Text = "Steam check will fail. Not ready:  $($missing -join ' and ')"
        $lblBanner.ForeColor = $Col.Off
    }

    Write-Log ("Status: Secure Boot {0}, TPM {1}, boot {2}, disk {3}, BitLocker {4}" -f $sb.State, $tpmStatus.Text, $s.Firmware, $s.Disk.Style, $s.BitLocker.Status)
}
#endregion

#region Events
$btnRefresh.Add_Click({ Update-View })
$btnClose.Add_Click({ $script:Form.Close() })
$btnFw.Add_Click({ Invoke-FirmwareRestart })
$btnSbOn.Add_Click({ Start-SecureBootChange $true })
$btnSbOff.Add_Click({ Start-SecureBootChange $false })
$btnGptVal.Add_Click({ Start-GptValidate })
$btnGptCnv.Add_Click({ Start-GptConvert })
$btnTpmOn.Add_Click({ Request-TpmChange $true })
$btnTpmOff.Add_Click({ Request-TpmChange $false })
$btnTpmBios.Add_Click({ Show-TpmBiosHelp })
$btnTpmCancel.Add_Click({ Clear-PendingTpmRequest })
$btnBl.Add_Click({
    $a = Show-Msg 'Suspend BitLocker on the system drive for the next 2 restarts? Encryption stays in place; it just skips the TPM check so firmware changes do not trigger recovery mode.' 'YesNo' 'Question'
    if ($a -eq 'Yes') { [void](Suspend-SystemBitLocker); Update-View }
})
$form.Add_Shown({
    Write-Log "Running as administrator on $env:COMPUTERNAME"
    Update-View
    $script:Form.Activate()
})
#endregion

[void]$form.ShowDialog()
