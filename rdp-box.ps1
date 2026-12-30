# rdp.ps1 - temporary Windows RDP box on a GitHub Actions runner.
# Runs on windows-latest. Creates a local admin user, enables RDP on 3389,
# then exposes 3389 through a free tunnel that needs no account or token.
# Everything is wiped when the job ends.
#
# Env: DURATION = minutes to stay alive (5..355, default 60)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# ---------------------------------------------------------------- duration
$minutes = 60
if ($env:DURATION) {
  $digits = ($env:DURATION -replace '[^0-9]', '')
  $tmp = 0
  if ($digits -and [int]::TryParse($digits, [ref]$tmp) -and $tmp -gt 0) { $minutes = $tmp }
}
if ($minutes -lt 5)   { $minutes = 5 }
if ($minutes -gt 355) { $minutes = 355 }

function Log([string]$m) {
  Write-Host ("[{0:HH:mm:ss}Z] {1}" -f (Get-Date).ToUniversalTime(), $m)
}

Log "=================================================="
Log "RDP-BOX starting (duration ${minutes}m)"
Log "computer: $env:COMPUTERNAME"
Log "=================================================="

# ---------------------------------------------------------------- rdp user
$user = 'rdpuser'
$pw = $env:RDP_PASSWORD
if (-not $pw) {
  Log "ERROR: RDP_PASSWORD is not set."
  Log "Add it once: repo Settings > Secrets and variables > Actions > New repository secret"
  Log "  Name: RDP_PASSWORD   Value: the password you want to log in with (8+ chars, upper + lower + digit)"
  exit 1
}
Log "password: taken from the RDP_PASSWORD secret (never printed)"

Log "--- creating local user ---"
try {
  $sec = ConvertTo-SecureString $pw -AsPlainText -Force
  if (Get-LocalUser -Name $user -ErrorAction SilentlyContinue) {
    Remove-LocalUser -Name $user -ErrorAction SilentlyContinue
  }
  New-LocalUser -Name $user -Password $sec -PasswordNeverExpires -AccountNeverExpires -Description 'temporary rdp' | Out-Null
  Add-LocalGroupMember -Group 'Administrators' -Member $user -ErrorAction SilentlyContinue
  Add-LocalGroupMember -Group 'Remote Desktop Users' -Member $user -ErrorAction SilentlyContinue
  $u = Get-LocalUser -Name $user -ErrorAction SilentlyContinue
  if ($u) { Log "USER-OK: $user (enabled=$($u.Enabled))" } else { Log "USER-FAILED" }
} catch {
  Log "USER-ERROR: $($_.Exception.Message)"
  Log "hint: Windows needs 8+ characters with upper case, lower case and a digit. Change the RDP_PASSWORD secret."
}

# ---------------------------------------------------------------- enable rdp
Log "--- enabling RDP ---"
try {
  Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -Value 0
  Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'UserAuthentication' -Value 0
  Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'SecurityLayer' -Value 0
  Log "registry: ok"
} catch {
  Log "registry ERROR: $($_.Exception.Message)"
}

try {
  Set-Service -Name TermService -StartupType Automatic -ErrorAction Stop
  Restart-Service -Name TermService -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
  $svc = Get-Service -Name TermService
  Log "TermService: $($svc.Status)"
} catch {
  Log "TermService ERROR: $($_.Exception.Message)"
}

try {
  Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
  if (-not (Get-NetFirewallRule -DisplayName 'RDP-3389-In' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName 'RDP-3389-In' -Direction Inbound -Protocol TCP -LocalPort 3389 -Action Allow -Profile Any | Out-Null
  }
  Log "firewall: ok"
} catch {
  Log "firewall ERROR: $($_.Exception.Message)"
}

Start-Sleep -Seconds 2
$listen = (netstat -an | Select-String ':3389\s' | Select-Object -First 1)
if ($listen) { Log "RDP-LISTENING: yes" } else { Log "RDP-LISTENING: no" }

Log "=================================================="
Log "RDP-USER: $user"
Log "RDP-PASS: (the value you saved in the RDP_PASSWORD secret)"
Log "=================================================="

# ---------------------------------------------------------------- tunnels
$base = $env:RUNNER_TEMP
if (-not $base) { $base = $env:TEMP }
if (-not $base) { $base = 'C:\rdpbox' }
$work = Join-Path $base 'rdpbox'
try { New-Item -ItemType Directory -Force -Path $work | Out-Null } catch {}

function Get-BoreExe {
  $exe = Join-Path $work 'bore.exe'
  if (Test-Path $exe) { return $exe }
  $zip = Join-Path $work 'bore.zip'
  try {
    Invoke-WebRequest -Uri 'https://github.com/ekzhang/bore/releases/download/v0.6.0/bore-v0.6.0-x86_64-pc-windows-msvc.zip' -OutFile $zip -UseBasicParsing -TimeoutSec 120
    Expand-Archive -Path $zip -DestinationPath $work -Force
  } catch {
    Log "bore download ERROR: $($_.Exception.Message)"
    return $null
  }
  if (Test-Path $exe) { return $exe }
  $found = Get-ChildItem -Path $work -Filter 'bore*.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($found) { return $found.FullName }
  return $null
}

function Find-Endpoint([string]$outF, [string]$errF) {
  $lines = @()
  foreach ($f in @($outF, $errF)) {
    if (Test-Path $f) {
      $lines += (Get-Content $f -ErrorAction SilentlyContinue | Where-Object { $_ -and $_ -notmatch 'Error|Caused by|refused|Warning' })
    }
  }
  $txt = ($lines -join "`n")
  if (-not $txt) { return $null }
  $m = [regex]::Match($txt, 'listening at ([A-Za-z0-9\.\-]+):(\d+)')
  if ($m.Success) { return [pscustomobject]@{ Host = $m.Groups[1].Value; Port = [int]$m.Groups[2].Value } }
  $m = [regex]::Match($txt, 'Forwarding TCP connections from ([A-Za-z0-9\.\-]+):(\d+)')
  if ($m.Success) { return [pscustomobject]@{ Host = $m.Groups[1].Value; Port = [int]$m.Groups[2].Value } }
  $m = [regex]::Match($txt, 'tcp://([A-Za-z0-9\.\-]+):(\d+)')
  if ($m.Success) { return [pscustomobject]@{ Host = $m.Groups[1].Value; Port = [int]$m.Groups[2].Value } }
  $m = [regex]::Match($txt, '([A-Za-z0-9\-]+\.lhr\.life):(\d+)')
  if ($m.Success) { return [pscustomobject]@{ Host = $m.Groups[1].Value; Port = [int]$m.Groups[2].Value } }
  return $null
}

function Start-Provider([string]$name) {
  $outF = Join-Path $work "$name.out"
  $errF = Join-Path $work "$name.err"
  Remove-Item $outF, $errF -ErrorAction SilentlyContinue
  $p = $null
  try {
    switch ($name) {
      'bore' {
        $exe = Get-BoreExe
        if (-not $exe) { Log "provider bore: binary unavailable"; return $null }
        $p = Start-Process -FilePath $exe -ArgumentList 'local', '3389', '--to', 'bore.pub' -RedirectStandardOutput $outF -RedirectStandardError $errF -PassThru -NoNewWindow
      }
      'localhost.run' {
        $ssh = 'ssh'
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
          $cand = 'C:\Windows\System32\OpenSSH\ssh.exe'
          if (Test-Path $cand) { $ssh = $cand }
        }
        $p = Start-Process -FilePath $ssh -ArgumentList '-o', 'StrictHostKeyChecking=accept-new', '-o', 'BatchMode=yes', '-o', 'ServerAliveInterval=20', '-o', 'ServerAliveCountMax=3', '-o', 'ExitOnForwardFailure=yes', '-R', '0:localhost:3389', 'nokey@localhost.run' -RedirectStandardOutput $outF -RedirectStandardError $errF -PassThru -NoNewWindow
      }
      'pinggy' {
        $ssh = 'ssh'
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
          $cand = 'C:\Windows\System32\OpenSSH\ssh.exe'
          if (Test-Path $cand) { $ssh = $cand }
        }
        $key = Join-Path $work 'pinggy_key'
        if (-not (Test-Path $key)) {
          try { & ssh-keygen -t ed25519 -f $key -N '""' -q | Out-Null } catch { Log "ssh-keygen ERROR: $($_.Exception.Message)" }
        }
        $p = Start-Process -FilePath $ssh -ArgumentList '-p', '443', '-i', $key, '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=accept-new', '-o', 'BatchMode=yes', '-o', 'ServerAliveInterval=20', '-o', 'ExitOnForwardFailure=yes', '-R', '0:localhost:3389', 'tcp@a.pinggy.io' -RedirectStandardOutput $outF -RedirectStandardError $errF -PassThru -NoNewWindow
      }
      'serveo' {
        $ssh = 'ssh'
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
          $cand = 'C:\Windows\System32\OpenSSH\ssh.exe'
          if (Test-Path $cand) { $ssh = $cand }
        }
        $p = Start-Process -FilePath $ssh -ArgumentList '-o', 'StrictHostKeyChecking=accept-new', '-o', 'BatchMode=yes', '-o', 'ServerAliveInterval=20', '-o', 'ServerAliveCountMax=3', '-o', 'ExitOnForwardFailure=yes', '-R', '0:localhost:3389', 'serveo.net' -RedirectStandardOutput $outF -RedirectStandardError $errF -PassThru -NoNewWindow
      }
      default { return $null }
    }
  } catch {
    Log "provider $name start ERROR: $($_.Exception.Message)"
    return $null
  }
  if (-not $p) { return $null }

  $endpoint = $null
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Seconds 2
    $endpoint = Find-Endpoint $outF $errF
    if ($endpoint) { break }
    if ($p.HasExited) { break }
  }

  Log "--- $name raw output ---"
  foreach ($f in @($outF, $errF)) {
    if (Test-Path $f) {
      Get-Content $f -ErrorAction SilentlyContinue | ForEach-Object {
        if ("$_".Trim()) { Log "  [$name] $_" }
      }
    }
  }

  if (-not $endpoint) {
    if (-not $p.HasExited) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {} }
    Log "provider ${name}: no public endpoint"
    return $null
  }
  return [pscustomobject]@{ Name = $name; Proc = $p; Host = $endpoint.Host; Port = $endpoint.Port; OutFile = $outF; ErrFile = $errF }
}

$providers = @('bore', 'pinggy', 'localhost.run', 'serveo')

function Connect-Tunnel {
  foreach ($prov in $providers) {
    Log "trying tunnel provider: $prov"
    $s = Start-Provider $prov
    if (-not $s) { continue }
    if (Test-Tunnel $s) {
      Log "TUNNEL-CHECK: ok ($prov)"
      return $s
    }
    Log "TUNNEL-CHECK: failed for $prov, stopping it"
    try { Stop-Process -Id $s.Proc.Id -Force -ErrorAction SilentlyContinue } catch {}
  }
  return $null
}

function Test-Tunnel($s) {
  for ($i = 0; $i -lt 4; $i++) {
    try {
      if (Test-NetConnection -ComputerName $s.Host -Port $s.Port -InformationLevel Quiet -WarningAction SilentlyContinue) { return $true }
    } catch {}
    Start-Sleep -Seconds 3
  }
  return $false
}

$session = Connect-Tunnel
if (-not $session) {
  Log "TUNNEL-FAILED: no free tunnel provider worked"
  exit 1
}

Log "=================================================="
Log "RDP-READY"
Log "RDP-HOST: $($session.Host)"
Log "RDP-PORT: $($session.Port)"
Log "RDP-USER: $user"
Log "RDP-PASS: (the value you saved in the RDP_PASSWORD secret)"
Log "tunnel: $($session.Name)"
Log "keep-alive: ${minutes} minutes from start"
Log "=================================================="

# ---------------------------------------------------------------- keepalive
$deadline = (Get-Date).AddMinutes($minutes)
$nextBeat = (Get-Date).AddMinutes(1)
$reconnects = 0

while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 15

  $dead = (-not $session) -or $session.Proc.HasExited
  if ($dead) {
    $reconnects++
    Log "tunnel dropped (reconnect #$reconnects)"
    $session = Connect-Tunnel
    if ($session) {
      Log "=================================================="
      Log "RDP-ADDRESS-CHANGED"
      Log "RDP-HOST: $($session.Host)"
      Log "RDP-PORT: $($session.Port)"
      Log "RDP-USER: $user"
      Log "RDP-PASS: (the value you saved in the RDP_PASSWORD secret)"
      Log "=================================================="
    } else {
      Log "reconnect failed; will retry"
    }
  }

  if ((Get-Date) -ge $nextBeat) {
    $left = [int]($deadline - (Get-Date)).TotalMinutes
    if ($session) {
      Log "RDP-ALIVE: remaining=${left}m tunnel=$($session.Name) address=$($session.Host):$($session.Port)"
    } else {
      Log "RDP-DOWN: remaining=${left}m no tunnel"
    }
    $nextBeat = (Get-Date).AddMinutes(2)
  }
}

Log "SESSION-ENDED after ${minutes} minutes - the machine is about to be destroyed"
if ($session) { try { Stop-Process -Id $session.Proc.Id -Force -ErrorAction SilentlyContinue } catch {} }
exit 0
