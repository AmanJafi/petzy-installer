# PETZY central staging. Run in an elevated console under the Windows account that owns WSL.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Get-PetzyUbuntu {
    $entries = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue
    foreach ($entry in $entries) {
        $item = Get-ItemProperty -LiteralPath $entry.PSPath
        if ($item.DistributionName -match '^Ubuntu([-.][A-Za-z0-9.-]+)?$') {
            $item
        }
    }
}

function Select-PetzyDistribution($Distributions, $SavedName) {
    if ($SavedName) {
        if ($SavedName -notin $Distributions.DistributionName) {
            throw "The saved PETZY distro $SavedName is missing. Check the Windows account and wsl.exe --list --verbose before restoring."
        }
        return $SavedName
    }
    if ($Distributions.Count -eq 1) { return $Distributions[0].DistributionName }
    $names = $Distributions.DistributionName -join ', '
    $choice = Read-Host "Choose the Ubuntu distro for PETZY ($names). For an existing server choose its original distro"
    if ($choice -notin $Distributions.DistributionName) { throw 'Enter one of the listed names.' }
    return $choice
}

function Initialize-PetzyAccount($WslPath, $DistroName) {
    # Query directly so a WSL launch failure cannot be mistaken for a root login.
    $uid = (& $WslPath -d $DistroName --exec /usr/bin/id -u | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $uid -notmatch '^[0-9]+$') {
        throw "Ubuntu could not report its user ID. Run wsl.exe -d $DistroName and check the startup message."
    }
    # Direct WSL launches can omit /usr/sbin. Give dpkg its full system PATH too.
    $tools = 'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; test -x /usr/sbin/useradd && test -x /usr/bin/passwd && test -x /usr/bin/sudo'
    & $WslPath -d $DistroName --user root --exec /bin/sh -c $tools
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Installing missing Ubuntu account tools and sudo.'
        $repair = 'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; apt-get update && apt-get install -y --reinstall passwd sudo'
        & $WslPath -d $DistroName --user root --exec /bin/sh -c $repair
        if ($LASTEXITCODE -ne 0) { throw 'Ubuntu package installation failed. Check the apt error above and retry.' }
        & $WslPath -d $DistroName --user root --exec /bin/sh -c $tools
        if ($LASTEXITCODE -ne 0) { throw 'Ubuntu account tools are still missing after installation.' }
    }
    if ($uid -ne '0') { return }

    $accounts = @(& $WslPath -d $DistroName --user root --exec /usr/bin/getent passwd)
    if ($LASTEXITCODE -ne 0) { throw 'Unable to list Ubuntu accounts.' }
    $users = @(
        foreach ($line in $accounts) {
            $fields = $line -split ':'
            if ($fields.Count -eq 7 -and [int]$fields[2] -ge 1000 -and [int]$fields[2] -lt 60000 -and $fields[5] -like '/home/*') {
                $fields[0]
            }
        }
    )
    if ($users.Count) {
        $name = if ($users.Count -eq 1) { $users[0] } else {
            Read-Host "Select the existing Ubuntu account for PETZY ($($users -join ', '))"
        }
        if ($name -notin $users -or $name -cnotmatch '^[a-z_][a-z0-9_-]*$') { throw 'Invalid Ubuntu account selection.' }
        $groups = (& $WslPath -d $DistroName --user root --exec /usr/bin/id -nG $name | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or 'sudo' -notin ($groups -split '\s+')) {
            throw "The existing Ubuntu user $name needs sudo access. Select a sudo-enabled account for setup."
        }
    } else {
        Write-Host 'Ubuntu needs a regular account. This account will have sudo access and run PETZY.'
        do {
            $name = Read-Host 'New Ubuntu username [petzy]'
            if (!$name) { $name = 'petzy' }
        } until ($name -cmatch '^[a-z][a-z0-9_-]{0,30}$')
        & $WslPath -d $DistroName --user root --exec /usr/sbin/useradd --create-home --shell /bin/bash --groups sudo $name
        if ($LASTEXITCODE -ne 0) { throw "Ubuntu could not create $name. Check the error above." }
    }

    # A cancelled password prompt leaves a locked account. Confirm before setting a password on an existing account.
    $status = (& $WslPath -d $DistroName --user root --exec /usr/bin/passwd -S $name | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Unable to verify the Ubuntu account.' }
    if (!$users.Count -or $status -match '^\S+\s+(L|NP)\s') {
        if ($users.Count) {
            $answer = Read-Host "The Ubuntu account $name is locked or lacks a password. Set a password for it now? [y/N]"
            if ($answer -notin 'y','yes') { throw 'Choose a usable Ubuntu account before retrying.' }
        }
        Write-Host "Choose a Linux password for $name. Type it twice. No characters will appear."
        & $WslPath -d $DistroName --user root --exec /usr/bin/passwd $name
        if ($LASTEXITCODE -ne 0) { throw 'Password setup was interrupted. Rerun this installer to resume.' }
    }
    Write-Host "Setting $name as the default user for $DistroName."
    & $WslPath --manage $DistroName --set-default-user $name
    if ($LASTEXITCODE -ne 0) {
        & $WslPath --update --web-download
        if ($LASTEXITCODE -ne 0) { throw 'WSL update failed. Review the error and retry.' }
        & $WslPath --manage $DistroName --set-default-user $name
        if ($LASTEXITCODE -ne 0) { throw "WSL could not set $name as the default account for $DistroName." }
    }
    $actual = (& $WslPath -d $DistroName --exec /usr/bin/id -un | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $actual -cne $name) {
        throw "Ubuntu still reports a different default user. Check the [user] setting in /etc/wsl.conf for $DistroName."
    }
}

function Get-PetzyDesktop {
    @(
        (Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Docker\Docker\Docker Desktop.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}

function Install-PetzyDesktop {
    $arch = switch ($env:PROCESSOR_ARCHITECTURE) {
        'AMD64' { 'amd64' }
        'ARM64' { 'arm64' }
        default { throw 'Run the 64-bit Windows console on x64 or ARM64 Windows.' }
    }
    $file = Join-Path $env:TEMP ("petzy-docker-" + [guid]::NewGuid() + '.exe')
    try {
        Write-Host 'Downloading Docker Desktop from Docker. Complete its setup and review the license when prompted.'
        Invoke-WebRequest -UseBasicParsing -Uri "https://desktop.docker.com/win/main/$arch/Docker%20Desktop%20Installer.exe" -OutFile $file
        $signature = Get-AuthenticodeSignature -FilePath $file
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '^CN="?Docker,? Inc\.?"?(,|$)') {
            throw 'Docker installer signature verification failed.'
        }
        $result = Start-Process -FilePath $file -ArgumentList 'install','--backend=wsl-2' -Wait -PassThru
        if ($result.ExitCode -eq 3010) { throw 'Restart Windows and run this same command again.' }
        if ($result.ExitCode -ne 0) { throw "Docker Desktop setup exited with $($result.ExitCode)." }
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-PetzyUbuntuScript($WslPath, $DistroName, $ScriptText) {
    # Keep terminal input available for prompts and preserve quotes in Windows PowerShell 5.1.
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($ScriptText.Replace("`r",'')))
    & $WslPath -d $DistroName --exec /bin/bash -c "bash <(echo $encoded | base64 -d)"
}

function Wait-PetzyDocker($WslPath, $DistroName) {
    $probe = @'
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
if ! command -v docker >/dev/null; then
    echo 'Docker CLI missing in Ubuntu. Enable WSL integration for this distro.'
    exit 10
fi
if ! test -S /var/run/docker.sock; then
    echo 'Docker socket missing. Select the WSL 2 engine and enable integration for this distro.'
    exit 11
fi
if ! test -w /var/run/docker.sock; then
    echo 'Ubuntu user cannot access the Docker socket. Reapply Docker Desktop WSL integration.'
    exit 12
fi
# Use the same local socket and clean environment as the deployed launcher.
docker_local() {
    timeout -k 2 12 env -i PATH="$PATH" HOME="$HOME" docker --host unix:///var/run/docker.sock "$@"
}
if ! engine=$(docker_local info --format '{{.OperatingSystem}}|{{.OSType}}|{{.ServerVersion}}' 2>&1); then
    echo "Engine unavailable or timed out. ${engine:0:240}"
    exit 13
fi
if [[ $engine != 'Docker Desktop|linux|'* ]]; then
    echo "Expected Docker Desktop with Linux containers. Received $engine"
    exit 14
fi
if ! compose=$(docker_local compose version --short 2>&1); then
    echo "Docker Compose unavailable. Update Docker Desktop. ${compose:0:240}"
    exit 15
fi
echo "Ready. $engine, Compose $compose"
'@
    Write-Host "Checking Docker inside $DistroName. In Docker Desktop select the WSL 2 engine, Linux containers and Settings > Resources > WSL Integration > $DistroName > Apply."
    $deadline = (Get-Date).AddMinutes(10)
    do {
        $report = (Invoke-PetzyUbuntuScript $WslPath $DistroName $probe | Out-String).Trim()
        $result = $LASTEXITCODE
        if ($result -eq 0 -and $report -match 'Ready\. Docker Desktop\|linux\|') {
            Write-Host $report
            return
        }
        if (!$report) { $report = "WSL check failed with exit code $result. Check the Ubuntu startup message." }
        $remaining = [Math]::Max(0, [int]($deadline - (Get-Date)).TotalSeconds)
        Write-Host "[$DistroName] $report"
        if ($remaining -le 0) { break }
        Write-Host "Retrying in 10 seconds ($remaining seconds left). Press Ctrl+C to stop."
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)
    throw "Docker check failed in $DistroName. $report"
}

function Install-PetzyWindows {
    $user = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Open Command Prompt as administrator under your own Windows account and run the same command.'
    }
    $base = Join-Path $env:LOCALAPPDATA 'PETZY-Staging'
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    $record = Join-Path $base 'distribution.txt'
    $saved = if (Test-Path -LiteralPath $record) { (Get-Content -Raw -LiteralPath $record).Trim() }
    $wsl = Join-Path $env:WINDIR 'System32\wsl.exe'
    if (-not (Test-Path -LiteralPath $wsl)) { throw 'Update Windows to a current Windows 11 build with wsl.exe.' }

    $vm = Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform
    if ($vm.State -ne 'Enabled') {
        if ($vm.State -ne 'EnablePending') {
            Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -All -NoRestart | Out-Null
            & $wsl --install --no-distribution
            if ($LASTEXITCODE -notin 0,3010) { throw 'WSL installation failed. Check Windows Update and hardware virtualization.' }
        }
        throw 'Windows needs a restart to enable virtualization. Reboot, sign in and run the same command.'
    }
    $versionText = ((& $wsl --version) -join ' ') -replace "`0",''
    if ($LASTEXITCODE -ne 0 -or $versionText -notmatch '(\d+\.\d+\.\d+)' -or [version]$Matches[1] -lt [version]'2.1.5') {
        & $wsl --update --web-download
        if ($LASTEXITCODE -ne 0) { throw 'WSL update failed. Check Windows Update and restart Windows.' }
    }
    $distros = @(Get-PetzyUbuntu)
    if (!$saved -and !$distros.Count) {
        Write-Host 'Installing Ubuntu 24.04. Create your Linux username and password when prompted.'
        & $wsl --install -d Ubuntu-24.04 --web-download --no-launch
        if ($LASTEXITCODE -eq 3010) { throw 'Reboot Windows and run this command again.' }
        if ($LASTEXITCODE -ne 0) { throw 'Ubuntu installation failed. Review the WSL error above.' }
        $distros = @(Get-PetzyUbuntu)
    }
    if (!$distros.Count) { throw 'Ubuntu registration is incomplete. Launch Ubuntu from Start, finish account creation and retry.' }
    $distro = Select-PetzyDistribution $distros $saved
    Write-Host "Using $distro. Complete Ubuntu account creation if prompted."
    $selected = $distros | Where-Object { $_.DistributionName -eq $distro }
    if ($selected.Version -eq 1) {
        throw "Back up the WSL1 distro before conversion. Run wsl.exe --set-version $distro 2 and retry."
    }
    Initialize-PetzyAccount $wsl $distro
    Set-Content -LiteralPath $record -Value $distro -Encoding ASCII

    $desktop = Get-PetzyDesktop
    if (!$desktop) {
        Install-PetzyDesktop
        $desktop = Get-PetzyDesktop
        if (!$desktop) { throw 'Docker Desktop setup did not complete. Finish installation and retry.' }
    }
    if (!(Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue)) {
        Start-Process -FilePath $desktop
    }
    Wait-PetzyDocker $wsl $distro

    Write-Host 'Use a hostname routed in Cloudflare Tunnel to http://edge:8080. Sign in with your read-only PETZY GitHub token when prompted.'
    if (!(Resolve-DnsName -Name api-staging.petzy.in -Type A -ErrorAction SilentlyContinue)) {
        Write-Warning 'api-staging.petzy.in has no DNS answer here. Enter an active tunnel hostname matching your app build or configure DNS first.'
    }
    $install = @'
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
cd ~
if ! command -v curl >/dev/null || ! test -s /etc/ssl/certs/ca-certificates.crt; then
    sudo apt-get update
    sudo apt-get install -y curl ca-certificates
fi
file=$(mktemp)
trap 'rm -f -- "$file"' EXIT
curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 90 -o "$file" https://raw.githubusercontent.com/AmanJafi/petzy-installer/239fbc525a6980c799f7207aab02228b501e4abe/install.sh
echo "9006358d6e1dd77426623b9d88beacd3ff880ebe21ca8cc2ad24bcf889aa59bf  $file" | sha256sum --check --status
bash "$file" --remote
cd ~/.local/share/petzy-staging
bin/petzyctl status
host=$(sed -n 's/^STAGING_API_HOST=//p' site.env)
for path in health/ready api/v1/admin api/v1/payments/webhooks/mock; do
    code=$(curl -q -sS --max-time 12 -o /dev/null -w '%{http_code}' "https://$host/$path")
    if [[ $code != 404 ]]; then
        echo "Unexpected public route response for $path ($code). Stopping ingress." >&2
        bin/petzyctl unpublish
        exit 1
    fi
done
'@
    Invoke-PetzyUbuntuScript $wsl $distro $install
    if ($LASTEXITCODE -ne 0) { throw 'Remote setup failed. Review the error above and rerun the same command after correcting it.' }

    $linuxHome = (& $wsl -d $distro --exec printenv HOME | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $linuxHome -notmatch '^/home/[a-z_][a-z0-9_-]*$') { throw 'Cannot locate the PETZY management command.' }
    $launcher = "$linuxHome/.local/share/petzy-staging/bin/petzyctl"
    $watchdog = Join-Path $base 'setup-staging-windows.ps1'
    $helper = & $wsl -d $distro --exec base64 -w0 "$linuxHome/.local/share/petzy-staging/current/scripts/setup-staging-windows.ps1"
    if ($LASTEXITCODE -ne 0) { throw 'Unable to read the installed startup helper.' }
    [IO.File]::WriteAllBytes($watchdog, [Convert]::FromBase64String($helper))
    if ((Get-FileHash -LiteralPath $watchdog -Algorithm SHA256).Hash -ne '6bbd315e9013300bbc3d3a6eba3452cbfc54eec8cf1a55f2c08341742afaf307') {
        throw 'The startup helper differs from the approved release.'
    }
    & $watchdog -Distribution $distro -Launcher $launcher
    $taskName = "PETZY Staging ($distro)"
    $task = Get-ScheduledTask -TaskName $taskName
    if ($task.Actions.Count -ne 1) { throw 'Unexpected watchdog configuration.' }
    # Use the same local-script policy after sign-in as during setup.
    $action = New-ScheduledTaskAction -Execute $task.Actions[0].Execute -Argument ("-ExecutionPolicy RemoteSigned " + $task.Actions[0].Arguments)
    Set-ScheduledTask -TaskName $taskName -Action $action | Out-Null
    if ((Get-ScheduledTask -TaskName $taskName).State -ne 'Running') {
        Start-ScheduledTask -TaskName $taskName
    }
    Write-Host "PETZY HTTPS checks passed. Status command: wsl.exe -d $distro --exec $launcher status"
}

Install-PetzyWindows
