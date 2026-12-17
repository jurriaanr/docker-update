#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Build and push Jurriaan's custom PHP / Apache docker images.

.DESCRIPTION
    Scans ~/sites/docker-<tool>/ for folders matching <tool><version-digits>
    (e.g. php85, apache24), builds each as jurriaanr/<tool>:<dotted-version>-fpm,
    and pushes to Docker Hub. The highest version per tool also gets tagged `latest`.

.PARAMETER Tool
    Which tool to update: 'php', 'apache', 'caddy', 'nginx', 'frankenphp', or 'frankenphp-worker'. Prompts if omitted. Ignored in -Auto mode.

.PARAMETER NoPush
    Build and tag only; skip `docker push`.

.PARAMETER Auto
    Fully automatic: both tools, all versions, push, no prompts. Output goes to a log file.

.PARAMETER LogFile
    Path to the log file (only used with -Auto). Defaults to ./logs/docker-update-<timestamp>.log.

.EXAMPLE
    ./Update-DockerImages.ps1
    ./Update-DockerImages.ps1 -Tool php
    ./Update-DockerImages.ps1 -Tool php -NoPush
    ./Update-DockerImages.ps1 -Auto
    ./Update-DockerImages.ps1 -Auto -LogFile ~/logs/docker.log
#>

[CmdletBinding()]
param(
    [ValidateSet('php', 'apache', 'caddy', 'nginx', 'frankenphp', 'frankenphp-worker')]
    [string]$Tool,

    [switch]$NoPush,

    [switch]$Auto,

    [string]$LogFile
)

$ErrorActionPreference = 'Stop'

# ---------- helpers ----------

function Write-Info    { param($m) Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Ok      { param($m) Write-Host "  ✓ $m" -ForegroundColor Green }
function Write-WarnMsg { param($m) Write-Host "  ! $m" -ForegroundColor Yellow }
function Write-ErrMsg  { param($m) Write-Host "  ✗ $m" -ForegroundColor Red }

function Test-DockerLogin {
    try {
        $info = docker info 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        $line = $info | Select-String -Pattern '^\s*Username:\s*(.+)$'
        if ($line) { return $line.Matches[0].Groups[1].Value.Trim() }
        return $null
    } catch {
        return $null
    }
}

function ConvertTo-DottedVersion {
    # "85" -> "8.5", "24" -> "2.4", "810" -> "8.10", "2" -> "2"
    param([string]$Digits)
    if ($Digits.Length -lt 2) { return $Digits }
    return "$($Digits[0]).$($Digits.Substring(1))"
}

function ConvertTo-SortableVersion {
    # [version] needs at least major.minor, so pad single-digit versions with .0
    param([string]$DottedVersion)
    if ($DottedVersion -notmatch '\.') { return [version]"$DottedVersion.0" }
    return [version]$DottedVersion
}

function Invoke-Step {
    param(
        [string]$Label,
        [scriptblock]$Action
    )
    Write-Host "  → $Label" -ForegroundColor DarkGray
    # Pipe to Out-Host so docker's stdout is still displayed/logged
    # but does NOT pollute the caller's pipeline (which collects results).
    & $Action | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "Step failed ($Label) with exit code $LASTEXITCODE"
    }
}

function Get-ToolFolders {
    param([string]$ToolName)

    $baseDir = Join-Path $HOME "sites/docker-$ToolName"
    if (-not (Test-Path $baseDir)) {
        # Not an error — this tool simply isn't set up on this machine
        return @()
    }

    $pattern = "^$ToolName(\d+)$"
    return Get-ChildItem -Path $baseDir -Directory |
        Where-Object { $_.Name -match $pattern } |
        ForEach-Object {
            $digits = $_.Name -replace "^$ToolName", ''
            [pscustomobject]@{
                Name    = $_.Name
                Path    = $_.FullName
                Digits  = $digits
                Version = ConvertTo-DottedVersion $digits
                SortKey = ConvertTo-SortableVersion (ConvertTo-DottedVersion $digits)
            }
        } |
        Sort-Object SortKey
}

$StaleBaseDays = 90

function Get-StaleBaseImages {
    <#
    Reads every FROM line in a Dockerfile and asks Docker Hub when that tag was
    last updated. Returns a warning string for each tag older than $StaleBaseDays
    (usually a pinned upstream branch that went end-of-life and stopped receiving
    security fixes). Lookup failures are reported, never fatal.
    #>
    param([string]$DockerfilePath)

    $warnings = @()
    $stages   = @()
    foreach ($line in Get-Content $DockerfilePath) {
        if ($line -notmatch '^\s*FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+(\S+))?') { continue }
        $image = $Matches[1]
        if ($Matches[2]) { $stages += $Matches[2].ToLower() }
        if ($image -eq 'scratch' -or $stages -contains $image.ToLower() -or $image -match '\$') { continue }

        $name = $image -replace '@.*$', ''
        $tag  = 'latest'
        if ($name -match '^(.+):([^/:]+)$') { $name = $Matches[1]; $tag = $Matches[2] }
        if ($name -match '^[^/]+\.[^/]+/') { continue }   # not Docker Hub (ghcr.io, etc.)
        if ($name -notmatch '/') { $name = "library/$name" }

        try {
            $info = Invoke-RestMethod -TimeoutSec 15 -Uri "https://hub.docker.com/v2/repositories/$name/tags/$tag"
            $updated = [datetime]$info.last_updated
            $age = [int]((Get-Date) - $updated).TotalDays
            if ($age -gt $StaleBaseDays) {
                $warnings += "base image ${image} not updated upstream for $age days (since $($updated.ToString('yyyy-MM-dd'))) — tag likely end-of-life, bump it"
            }
        } catch {
            $warnings += "could not check freshness of base image ${image}: $($_.Exception.Message)"
        }
    }
    return $warnings
}

function Get-SoftwareVersion {
    param(
        [string]$ToolName,
        [string]$LocalTag
    )

    $null = docker image inspect $LocalTag 2>&1
    if ($LASTEXITCODE -ne 0) { return $null }

    try {
        if ($ToolName -in @('php', 'frankenphp', 'frankenphp-worker')) {
            $raw = docker run --rm --entrypoint php $LocalTag -r 'echo PHP_VERSION;' 2>&1
            if ($LASTEXITCODE -ne 0) { return $null }
            return ($raw -join '').Trim()
        }
        elseif ($ToolName -eq 'apache') {
            $raw = docker run --rm --entrypoint httpd $LocalTag -v 2>&1
            if ($LASTEXITCODE -ne 0) { return $null }
            $text = ($raw -join ' ')
            if ($text -match 'Apache/(\S+)') { return $Matches[1] }
        }
        elseif ($ToolName -eq 'caddy') {
            $raw = docker run --rm --entrypoint caddy $LocalTag version 2>&1
            if ($LASTEXITCODE -ne 0) { return $null }
            $text = ($raw -join ' ').Trim()
            if ($text -match 'v?(\d+\.\d+\.\d+)') { return $Matches[1] }
        }
        elseif ($ToolName -eq 'nginx') {
            $raw = docker run --rm --entrypoint nginx $LocalTag -v 2>&1
            if ($LASTEXITCODE -ne 0) { return $null }
            $text = ($raw -join ' ')
            if ($text -match 'nginx/(\S+)') { return $Matches[1] }
        }
    } catch {
        return $null
    }
    return $null
}

function Invoke-ToolBuild {
    <#
    Build+push all (or selected) versions of one tool.
    Returns result objects: @{ Tool; Name; Status; Error }.
    In interactive mode, prompts for version selection when multiple folders exist.
    In auto mode (-InteractiveSelection:$false), builds all folders.
    #>
    param(
        [string]$ToolName,
        [bool]$InteractiveSelection,
        [bool]$DoPush
    )

    Write-Host ""
    Write-Info "Tool: $ToolName"

    $folders = Get-ToolFolders -ToolName $ToolName
    if (-not $folders -or $folders.Count -eq 0) {
        Write-WarnMsg "No version folders found for '$ToolName'; skipping."
        return @([pscustomobject]@{ Tool = $ToolName; Name = '(none)'; Status = 'skipped'; Error = 'no folders' })
    }

    Write-Info "Found $($folders.Count) version folder(s) for ${ToolName}:"
    for ($i = 0; $i -lt $folders.Count; $i++) {
        $f = $folders[$i]
        $marker = ''
        if ($i -eq $folders.Count - 1) { $marker = '  (latest)' }
        Write-Host ("    [{0}] {1}  →  {2}{3}" -f ($i + 1), $f.Name, $f.Version, $marker)
    }

    # --- selection ---
    $selected = @()
    if (-not $InteractiveSelection -or $folders.Count -eq 1) {
        $selected = $folders
    } else {
        Write-Host ""
        $selection = (Read-Host "Which to build? (comma-separated indices, or 'all')").Trim().ToLower()

        if ($selection -eq '' -or $selection -eq 'all') {
            $selected = $folders
        } else {
            $indices = $selection -split ',' | ForEach-Object { $_.Trim() }
            foreach ($idx in $indices) {
                if ($idx -notmatch '^\d+$') { Write-ErrMsg "Invalid index: '$idx'"; return @() }
                $n = [int]$idx
                if ($n -lt 1 -or $n -gt $folders.Count) { Write-ErrMsg "Index out of range: $n"; return @() }
                $selected += $folders[$n - 1]
            }
        }
    }

    if (-not $selected -or $selected.Count -eq 0) {
        Write-WarnMsg "Nothing selected for $ToolName."
        return @()
    }

    # highest version in the FULL list gets `latest`
    $latestFolder = $folders[-1]

    # --- build loop ---
    $results = @()
    foreach ($f in $selected) {
        # Tag suffix:
        #   php/apache         → "-fpm" (historical convention)
        #   caddy/nginx        → bare version (user preference)
        #   frankenphp variants → bare version (PHP is baked in, not consuming FPM)
        $tagBase  = if ($ToolName -in @('php', 'apache')) { "$($f.Version)-fpm" } else { $f.Version }
        $remote   = "jurriaanr/${ToolName}:$tagBase"
        $isLatest = ($f.Name -eq $latestFolder.Name)

        $versionBefore = Get-SoftwareVersion -ToolName $ToolName -LocalTag $tagBase

        Write-Host ""
        Write-Info "Building $($f.Name) → $remote"

        $baseWarnings = @(Get-StaleBaseImages -DockerfilePath (Join-Path $f.Path 'Dockerfile'))
        foreach ($w in $baseWarnings) { Write-WarnMsg $w }

        $pushTargets = @($remote)
        if ($isLatest) { $pushTargets += "jurriaanr/${ToolName}:latest" }

        # Build + tag. A failure here skips this image (nothing gets pushed)
        # but the remaining versions are still built.
        try {
            Push-Location $f.Path

            Invoke-Step "docker image build --pull --network=host -t $tagBase ." {
                docker image build --pull --network=host -t $tagBase .
            }
            foreach ($target in $pushTargets) {
                Invoke-Step "docker image tag $tagBase $target" {
                    docker image tag $tagBase $target
                }
            }
        }
        catch {
            Write-ErrMsg "$($f.Name) BUILD FAILED: $_ (not pushed; continuing with the next build)"
            $results += [pscustomobject]@{ Tool = $ToolName; Name = $f.Name; Status = 'failed'; Error = "$_"; VersionBefore = $versionBefore; VersionAfter = $null; BaseWarnings = $baseWarnings; FailedPushes = @(); PushRetried = $false }
            continue
        }
        finally {
            if ((Get-Location).Path -eq $f.Path) { Pop-Location }
        }

        $versionAfter = Get-SoftwareVersion -ToolName $ToolName -LocalTag $tagBase

        # Push. Failed pushes are collected and retried once at the end of the run.
        $failedPushes = @()
        if ($DoPush) {
            foreach ($target in $pushTargets) {
                try {
                    Invoke-Step "docker push $target" {
                        docker push $target
                    }
                }
                catch {
                    Write-ErrMsg "push of $target failed: $_ (will retry at end of run)"
                    $failedPushes += $target
                }
            }
        }

        if ($failedPushes.Count -gt 0) {
            $results += [pscustomobject]@{ Tool = $ToolName; Name = $f.Name; Status = 'push-failed'; Error = "push failed: $($failedPushes -join ', ')"; VersionBefore = $versionBefore; VersionAfter = $versionAfter; BaseWarnings = $baseWarnings; FailedPushes = $failedPushes; PushRetried = $false }
        } else {
            Write-Ok "$($f.Name) done"
            $results += [pscustomobject]@{ Tool = $ToolName; Name = $f.Name; Status = 'ok'; Error = $null; VersionBefore = $versionBefore; VersionAfter = $versionAfter; BaseWarnings = $baseWarnings; FailedPushes = @(); PushRetried = $false }
        }
    }

    return $results
}

# ---------- entry point ----------

# Parameter sanity: -Tool / -LogFile only make sense in their respective modes.
if ($Auto -and $Tool) {
    Write-WarnMsg "-Tool is ignored in -Auto mode (all tools are processed)."
}
if ($LogFile -and -not $Auto) {
    Write-WarnMsg "-LogFile is only used with -Auto; ignoring."
    $LogFile = $null
}

# Set up transcript logging for auto mode
$transcriptStarted = $false
if ($Auto) {
    if (-not $LogFile) {
        $stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
        $LogFile = Join-Path (Join-Path (Get-Location) 'logs') "docker-update-$stamp.log"
    }
    # Ensure parent dir exists
    $logDir = Split-Path -Parent $LogFile
    if ($logDir -and -not (Test-Path $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }

    Write-Host "Auto mode: logging to $LogFile"
    try {
        Start-Transcript -Path $LogFile -Force | Out-Null
        $transcriptStarted = $true
    } catch {
        Write-ErrMsg "Could not start transcript at '$LogFile': $_"
        exit 1
    }
}

$exitCode = 0
$allResults = @()

try {
    # --- pick tool (interactive mode only) ---
    if (-not $Auto -and -not $Tool) {
        Write-Host ""
        Write-Host "What do you want to update?"
        Write-Host "  1) php"
        Write-Host "  2) apache"
        Write-Host "  3) caddy"
        Write-Host "  4) nginx"
        Write-Host "  5) frankenphp"
        Write-Host "  6) frankenphp-worker"
        $choice = (Read-Host "Choice [1-6]").Trim()
        switch ($choice) {
            '1'                  { $Tool = 'php' }
            'php'                { $Tool = 'php' }
            '2'                  { $Tool = 'apache' }
            'apache'             { $Tool = 'apache' }
            '3'                  { $Tool = 'caddy' }
            'caddy'              { $Tool = 'caddy' }
            '4'                  { $Tool = 'nginx' }
            'nginx'              { $Tool = 'nginx' }
            '5'                  { $Tool = 'frankenphp' }
            'frankenphp'         { $Tool = 'frankenphp' }
            '6'                  { $Tool = 'frankenphp-worker' }
            'frankenphp-worker'  { $Tool = 'frankenphp-worker' }
            default  { Write-ErrMsg "Invalid choice: '$choice'"; exit 1 }
        }
    }

    # --- docker login check ---
    $loggedInAs = Test-DockerLogin
    if (-not $loggedInAs) {
        Write-WarnMsg "You do not appear to be logged in to Docker Hub."
        Write-Host "    Run: docker login -u jurriaanr" -ForegroundColor Yellow
        if (-not $NoPush) {
            Write-ErrMsg "Aborting (push would fail). Re-run with -NoPush to build without pushing."
            exit 1
        }
    } else {
        Write-Ok "Logged in to Docker as '$loggedInAs'"
    }

    # --- run ---
    $doPush = -not $NoPush

    if ($Auto) {
        Write-Info "Auto mode: building all tools, all versions, pushing."
        foreach ($t in @('php', 'apache', 'caddy', 'nginx', 'frankenphp', 'frankenphp-worker')) {
            $allResults += Invoke-ToolBuild -ToolName $t -InteractiveSelection:$false -DoPush:$doPush
        }
    } else {
        $allResults += Invoke-ToolBuild -ToolName $Tool -InteractiveSelection:$true -DoPush:$doPush
    }

    # --- retry failed pushes (some time has passed since the first attempt) ---
    $pushRetries = @($allResults | Where-Object { $_.Status -eq 'push-failed' })
    if ($pushRetries.Count -gt 0) {
        Write-Host ""
        Write-Info "Retrying $($pushRetries.Count) failed push(es)"
        foreach ($r in $pushRetries) {
            $stillFailed = @()
            foreach ($target in $r.FailedPushes) {
                try {
                    Invoke-Step "docker push $target" {
                        docker push $target
                    }
                    Write-Ok "$target pushed on retry"
                }
                catch {
                    Write-ErrMsg "push of $target failed again: $_"
                    $stillFailed += $target
                }
            }
            $r.PushRetried  = $true
            $r.FailedPushes = $stillFailed
            if ($stillFailed.Count -eq 0) {
                $r.Status = 'ok'
                $r.Error  = $null
            } else {
                $r.Status = 'failed'
                $r.Error  = "push failed after retry: $($stillFailed -join ', ') (image is built locally; run docker push to publish)"
            }
        }
    }

    # --- summary ---
    Write-Host ""
    Write-Info "Summary"
    if (-not $allResults -or $allResults.Count -eq 0) {
        Write-WarnMsg "No builds ran."
    } else {
        foreach ($r in $allResults) {
            $label = "$($r.Tool)/$($r.Name)"
            switch ($r.Status) {
                'ok'      { if ($r.PushRetried) { Write-Ok "$label (pushed on retry)" } else { Write-Ok $label } }
                'skipped' { Write-WarnMsg "$label — $($r.Error)" }
                default   { Write-ErrMsg "$label — $($r.Error)" }
            }
        }
    }

    # --- version report ---
    $versionResults = @($allResults | Where-Object { $_.Status -eq 'ok' })
    if ($versionResults.Count -gt 0) {
        Write-Host ""
        Write-Info "Version Report"
        foreach ($r in $versionResults) {
            $label = "$($r.Tool)/$($r.Name)"
            if (-not $r.VersionBefore -and $r.VersionAfter) {
                Write-Host ("  {0,-35} (new) → {1}" -f $label, $r.VersionAfter) -ForegroundColor Cyan
            } elseif ($r.VersionBefore -and -not $r.VersionAfter) {
                Write-Host ("  {0,-35} {1} → (unknown)" -f $label, $r.VersionBefore) -ForegroundColor Yellow
            } elseif (-not $r.VersionBefore -and -not $r.VersionAfter) {
                Write-Host ("  {0,-35} (version unavailable)" -f $label) -ForegroundColor DarkGray
            } elseif ($r.VersionBefore -eq $r.VersionAfter) {
                Write-Host ("  {0,-35} {1} (no change)" -f $label, $r.VersionAfter) -ForegroundColor DarkGray
            } else {
                Write-Host ("  {0,-35} {1} → {2}" -f $label, $r.VersionBefore, $r.VersionAfter) -ForegroundColor Green
            }
        }
    }

    # --- stale base images ---
    $staleResults = @($allResults | Where-Object { $_.BaseWarnings })
    if ($staleResults.Count -gt 0) {
        Write-Host ""
        Write-Info "Stale base images"
        foreach ($r in $staleResults) {
            foreach ($w in $r.BaseWarnings) { Write-WarnMsg "$($r.Tool)/$($r.Name): $w" }
        }
    }

    if ($NoPush) {
        Write-Host ""
        Write-WarnMsg "Push was skipped (-NoPush)."
    }

    if ($allResults | Where-Object { $_.Status -eq 'failed' }) { $exitCode = 1 }
}
finally {
    if ($transcriptStarted) {
        Stop-Transcript | Out-Null
        # Short summary outside the transcript so unattended callers see pass/fail
        $failed  = @($allResults | Where-Object { $_.Status -eq 'failed'  }).Count
        $ok      = @($allResults | Where-Object { $_.Status -eq 'ok'      }).Count
        $skipped = @($allResults | Where-Object { $_.Status -eq 'skipped' }).Count
        Write-Host "Auto run complete: $ok ok, $failed failed, $skipped skipped. Log: $LogFile"
    }
}

exit $exitCode