<#
.SYNOPSIS
    Windows side of the WSL2 + DDEV setup automation.

.DESCRIPTION
    Preflight, distro decision tree, .wslconfig, and the manual handoff
    guide. Debian >= 12 only; exactly one WSL distro. The Linux phase never
    executes across the boundary - switches are forwarded through the
    printed provisioner command only.

.PARAMETER NoUpgrade
    Forward --no-upgrade to provision-wsl.sh.

.PARAMETER SkipCaImport
    Forward --skip-ca-import to provision-wsl.sh.

.PARAMETER Log
    Forward --log <linux-path> to provision-wsl.sh.

.PARAMETER Pause
    Forward --pause <seconds> to provision-wsl.sh. Default: 5.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File wsl-setup.ps1
#>
[CmdletBinding()]
param(
    [switch]$NoUpgrade,
    [switch]$SkipCaImport,
    [string]$Log,
    [int]$Pause = 5
)

$ErrorActionPreference = 'Stop'

function Write-Info([string]$Msg)     { Write-Host "  $Msg" -ForegroundColor White }
function Write-WarnLine([string]$Msg) { Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }
function Write-FailLine([string]$Msg) { Write-Host "  [FAIL] $Msg" -ForegroundColor Red }
function Write-Stage([string]$Title)  { Write-Host "`n=== $Title ===" -ForegroundColor Cyan }

<#
.SYNOPSIS
    Run wsl.exe, merging stderr into the output stream.

.DESCRIPTION
    Deliberately a simple function (no [Parameter()] attributes) - advanced
    functions reject dash-tokens. Call sites pass a splatted array, e.g.
    Invoke-Wsl @('-d', 'Debian', '-e', 'id', '-un'): a bare single-dash token
    at a call site is swallowed, which leaves wsl.exe without arguments.
    Runs with $ErrorActionPreference = 'Continue' because PS 5.1 treats
    native stderr lines as terminating errors under 'Stop'.
#>
function Invoke-Wsl {
    param([string[]]$Arguments)
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & wsl.exe @Arguments 2>&1 | ForEach-Object { "$_" }
    } finally {
        $ErrorActionPreference = $eap
    }
}

function Format-WslOutput([string[]]$Lines) {
    # wsl.exe emits UTF-16LE, leaving NUL bytes in PS 5.1 captured strings.
    return @($Lines | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ -ne '' })
}

function Convert-To-LinuxPath([string]$WinPath) {
    $full = [IO.Path]::GetFullPath($WinPath)
    if ($full -notmatch '^([A-Za-z]):\\(.*)$') {
        throw "Path must reside on a local drive letter (got '$full')."
    }
    $drive = $Matches[1].ToLowerInvariant()
    $rest = $Matches[2] -replace '\\', '/'
    return "/mnt/$drive/$rest"
}

<#
.SYNOPSIS
    Escape single quotes for a POSIX single-quoted string ('\'' pattern).
.DESCRIPTION
    Uses String.Replace (literal) - a -replace substitution would double the
    backslash and silently corrupt paths.
#>
function Convert-PosixSingleQuote([string]$Value) {
    return $Value.Replace("'", "'\''")
}

function Get-DefaultDistro {
    $lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    if (-not (Test-Path $lxss)) { return $null }
    $root = Get-ItemProperty -Path $lxss -ErrorAction SilentlyContinue
    if (-not $root -or -not $root.DefaultDistribution) { return $null }
    $guid = '{' + ($root.DefaultDistribution -replace '[{}]', '') + '}'
    $sub = Get-ItemProperty -Path (Join-Path $lxss $guid) -ErrorAction SilentlyContinue
    if ($sub) { return $sub.DistributionName }
    return $null
}

<#
.SYNOPSIS
    Install Debian with one retry fallback.
.DESCRIPTION
    Attempts 'wsl --install -d Debian --no-launch', then retries with
    --web-download (bypasses the Store CDN).
.NOTES
    Fallback added for real-run WININET_E_CONNECTION_RESET;
    learn.microsoft.com/windows/wsl/install.
#>
function Install-DebianDistro {
    foreach ($extraArgs in @(@(), @('--web-download'))) {
        $cmdArgs = @('--install', '-d', 'Debian', '--no-launch') + $extraArgs
        Write-Info ("Attempt: wsl " + ($cmdArgs -join ' '))
        Invoke-Wsl @cmdArgs
        if ($LASTEXITCODE -eq 0) { return $true }
        Write-WarnLine "Attempt failed (exit $LASTEXITCODE)$(if (-not $extraArgs) { ' - next attempt: --web-download (bypasses Store CDN)' })."
        Start-Sleep -Seconds 5
    }
    return $false
}

# ---------------------------------------------------------------------------
# 1. Windows Preflight
# ---------------------------------------------------------------------------
Write-Stage "FR-01 Windows Preflight"

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-FailLine "Not elevated. Run as Administrator: powershell -ExecutionPolicy Bypass -File wsl-setup.ps1"
    exit 1
}
if (-not $PSScriptRoot) {
    Write-FailLine "Run with -File (a script path is required), not pasted into a console."
    exit 1
}

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$build = [int]$cv.CurrentBuild
Write-Info ("Windows build: {0} ({1})" -f $build, $cv.DisplayVersion)

$wslVersionLine = $null
$rawVer = Invoke-Wsl @('--version')
if ($LASTEXITCODE -eq 0) { $wslVersionLine = Format-WslOutput $rawVer | Select-Object -First 1 }
Write-Info ("WSL: {0}" -f $(if ($wslVersionLine) { $wslVersionLine } else { 'unavailable (inbox/not installed)' }))

$distroList = @()
$rawList = Invoke-Wsl @('--list', '--quiet')
if ($LASTEXITCODE -eq 0) { $distroList = Format-WslOutput $rawList }
Write-Info ("Distros: {0}" -f $(if ($distroList.Count -gt 0) { $distroList -join ', ' } else { 'none installed' }))

# capability warnings repeat in the handoff guide (no env bridge to Debian)
$capWarn = $false
if ($build -lt 22621) {
    Write-WarnLine "Windows build < 22621: networkingMode=Mirrored and nestedVirtualization are unsupported and will be ignored."
    $capWarn = $true
}
if ($wslVersionLine -and ($wslVersionLine -match '(\d+\.\d+(\.\d+)?)') -and ([version]$Matches[1] -lt [version]'2.0.0')) {
    Write-WarnLine ("WSL {0} < 2.0: systemd, autoProxy, and sparseVhd are unsupported." -f $Matches[1])
    $capWarn = $true
}

$ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
Write-Info ("Physical RAM: {0} GB" -f $ramGB)
if ($ramGB -lt 10) {
    Write-WarnLine "RAM < 10 GB: WSL may fail to boot with memory=10GB in .wslconfig."
}

$ddExe = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
$ddReg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
         Where-Object { $_.DisplayName -like '*Docker Desktop*' }
if ((Test-Path $ddExe) -or $ddReg) {
    Write-WarnLine "Docker Desktop detected: remove it before installing Docker CE inside WSL."
}

try {
    $featWsl = (Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux).State
    $featVmp = (Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform).State
} catch {
    $featWsl = 'Unknown'
    $featVmp = 'Unknown'
}
Write-Info ("WSL feature: {0} | VirtualMachinePlatform: {1}" -f $featWsl, $featVmp)
$featureEnabled = ($featWsl -eq 'Enabled') -and ($featVmp -eq 'Enabled')

# ---------------------------------------------------------------------------
# 2. Decision Tree
# ---------------------------------------------------------------------------
if ($distroList.Count -gt 0) {
    # Branch 1: distro installed -> configure + print the handoff guide
    if ($distroList.Count -gt 1) {
        Write-FailLine "Single-distro rule violated. Found: $($distroList -join ', ')"
        Write-Info "Unregister extra distros (deletes their filesystem): wsl --unregister <name>"
        exit 1
    }

    $distro = Get-DefaultDistro
    if (-not $distro -or ($distroList -notcontains $distro)) {
        Write-WarnLine "Default distribution '$distro' is unset/stale; setting default to '$($distroList[0])'."
        Invoke-Wsl @('--set-default', $distroList[0]) | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-WarnLine "wsl --set-default exited $LASTEXITCODE; verify with: wsl -l -v"
        }
        $distro = $distroList[0]
    }
    if ($distro -notmatch 'Debian') {
        Write-FailLine "Debian-only automation. Installed distro: '$distro'."
        Write-Info "Switch: wsl --unregister `"$distro`" && wsl --install -d Debian"
        exit 1
    }

    Write-Stage "FR-03 Configure .wslconfig ($distro)"
    # hostAddressLoopback is load-bearing for the Windows-side 127.0.0.1 checks
    $marker = '# managed by wsl-setup.ps1 (wsl-ddev-setup-prd.md)'
    $newContent = @"
$marker

[wsl2]
processors=6
memory=10GB
swap=1GB

nestedVirtualization=true
networkingMode=Mirrored
autoProxy=false

[experimental]
sparseVhd=true
hostAddressLoopback=true

"@
    $wslconfigPath = Join-Path $env:UserProfile '.wslconfig'
    $existing = if (Test-Path $wslconfigPath) { Get-Content $wslconfigPath -Raw } else { $null }
    if ($existing -eq $newContent) {
        Write-Info ".wslconfig unchanged - skipped"
    } else {
        if ($existing -and -not $existing.Contains('managed by wsl-setup.ps1')) {
            $bak = "$wslconfigPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
            Copy-Item $wslconfigPath $bak
            Write-Info "Backed up existing .wslconfig -> $bak"
        }
        Set-Content -Path $wslconfigPath -Value $newContent -Encoding ASCII -NoNewline
        Write-Info "Wrote $wslconfigPath"
    }

    Write-Stage "FR-03 Apply .wslconfig (wsl --shutdown)"
    Write-WarnLine "Shutting down all WSL sessions in 3s..."
    Start-Sleep -Seconds 3
    Invoke-Wsl @('--shutdown') | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-WarnLine "wsl --shutdown exited $LASTEXITCODE; shut down WSL manually if still running."
    }

    Write-Stage "Manual Handoff (Run Inside Debian)"
    $linuxScript = Convert-PosixSingleQuote (Convert-To-LinuxPath (Join-Path $PSScriptRoot 'provision-wsl.sh'))
    $flags = @()
    if ($NoUpgrade)    { $flags += '--no-upgrade' }
    if ($SkipCaImport) { $flags += '--skip-ca-import' }
    if ($Log)          { $flags += "--log '$(Convert-PosixSingleQuote (Convert-To-LinuxPath $Log))'" }
    $flags += "--pause $Pause"

    $userOut = Invoke-Wsl @('-d', $distro, '-e', 'id', '-un')
    $defaultUser = if ($LASTEXITCODE -eq 0) { Format-WslOutput $userOut | Select-Object -First 1 } else { $null }
    $needsFirstLaunch = (-not $defaultUser) -or ($defaultUser -eq 'root')

    $step = 1
    if ($needsFirstLaunch) {
        Write-Host "  $step. Initialize Debian and create your UNIX user (native setup):" -ForegroundColor White
        Write-Host "     wsl -d $distro" -ForegroundColor Green
        $step++
    }
    Write-Host "  $step. Copy the provisioner into the Linux filesystem:" -ForegroundColor White
    Write-Host "     cp '$linuxScript' ~/" -ForegroundColor Green
    $step++

    Write-Host "  $step. Run provisioning:" -ForegroundColor White
    Write-Host "     bash ~/provision-wsl.sh $($flags -join ' ')" -ForegroundColor Green
    $step++

    Write-Host "  $step. Optional cleanup after PASS:" -ForegroundColor White
    Write-Host "     rm ~/provision-wsl.sh" -ForegroundColor Green

    if ($capWarn) {
        Write-Host ""
        Write-WarnLine "Review the preflight capability warnings above before running provision-wsl.sh."
    }
    Write-Host ""
    Write-Info "Everything from here runs inside Debian - credentials typed natively, no cross-boundary execution."
    exit 0
}
else {
    # wsl --install enables the features AND unpacks Debian; the restart step below applies only when features were absent
    Write-Stage "FR-02 Install Debian Distro"
    if (-not (Install-DebianDistro)) {
        Write-FailLine "Debian install failed after retries. Check network/proxy, or run: wsl --install -d Debian --web-download"
        exit 1
    }

    Write-Host "`n[NEXT STEPS]" -ForegroundColor Yellow
    $step = 1
    if (-not $featureEnabled) {
        Write-Host "  $step. Restart Windows to complete WSL optional feature activation."
        $step++
    }
    Write-Host "  $step. Launch Debian once (wsl -d Debian) and create your UNIX username and password."
    $step++
    Write-Host "  $step. Rerun this script to write .wslconfig and get the provisioning command."
    exit 0
}
