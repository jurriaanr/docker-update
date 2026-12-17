#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Reports the PHP version inside each published jurriaanr PHP image
    (php, frankenphp, frankenphp-worker) and compares it against the latest
    upstream PHP release for that minor version.

.DESCRIPTION
    For each image this script:
      1. Reads the image's metadata straight from Docker Hub
         (docker buildx imagetools inspect), no pull, no container
      2. Takes PHP_VERSION from the image environment
      3. Compares it with the newest release tag for that minor version in
         the php-src repository (git ls-remote, one call for all versions)
      4. Prints a comparison table and (optionally) writes Markdown

    Release tags are used instead of php.net's releases feed because the feed
    can lag hours behind a release, which is exactly the moment this check
    matters (on 2026-12-17 it still listed the previous patch for three
    versions after the fixed releases were tagged and in the official images).

    By default the image list is derived from the same version folders that
    Update-DockerImages.ps1 builds (~/sites/docker-<tool>/<tool><digits>),
    plus each tool's :latest tag, so the two scripts never drift apart.

    Runs on Windows PowerShell 5.1 and PowerShell 7+ (Linux/macOS/Windows).
    Needs docker (with buildx) and git on PATH.

.PARAMETER Tools
    Tools whose images to check. Default: php, frankenphp, frankenphp-worker

.PARAMETER Images
    Explicit image references to check instead of the folder-derived list,
    e.g. 'jurriaanr/php:8.4-fpm','jurriaanr/frankenphp:latest'.

.PARAMETER OutputMarkdown
    Optional path to also write the report as a Markdown file.

.EXAMPLE
    ./Test-PhpImages.ps1
    ./Test-PhpImages.ps1 -Tools php
    ./Test-PhpImages.ps1 -Images 'jurriaanr/php:8.4-fpm' -OutputMarkdown report.md
#>

[CmdletBinding()]
param(
    [ValidateSet('php', 'frankenphp', 'frankenphp-worker')]
    [string[]] $Tools = @('php', 'frankenphp', 'frankenphp-worker'),
    [string[]] $Images,
    [string]   $OutputMarkdown
)

$Registry = 'jurriaanr'

# ---------- helpers -----------------------------------------------------------

function Get-DefaultImages {
    # Mirrors the folder and tag conventions of Update-DockerImages.ps1.
    param([string[]] $ToolNames)

    $refs = New-Object System.Collections.Generic.List[string]
    foreach ($tool in $ToolNames) {
        $baseDir = Join-Path $HOME "sites/docker-$tool"
        if (-not (Test-Path $baseDir)) {
            Write-Warning "No folder $baseDir; skipping $tool."
            continue
        }
        $found = $false
        $folders = Get-ChildItem -Path $baseDir -Directory | Where-Object { $_.Name -match "^$tool(\d+)$" }
        foreach ($folder in $folders) {
            $digits  = $folder.Name.Substring($tool.Length)
            $version = if ($digits.Length -lt 2) { $digits } else { "$($digits[0]).$($digits.Substring(1))" }
            $tag     = if ($tool -eq 'php') { "$version-fpm" } else { $version }
            $refs.Add("${Registry}/${tool}:$tag")
            $found = $true
        }
        if ($found) { $refs.Add("${Registry}/${tool}:latest") }
    }
    return $refs
}

function Get-LatestPhpReleases {
    # Returns a hashtable minor -> newest stable release, e.g. '8.4' -> '8.4.29'.
    $output = & git ls-remote --tags https://github.com/php/php-src.git 'refs/tags/php-*' 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "git ls-remote on php-src failed: $($output -join ' ')"
        return @{}
    }

    $latest = @{}
    foreach ($line in $output) {
        # Stable releases only: php-8.4.29, not php-8.4.0RC1 / alpha / beta.
        if ([string]$line -notmatch 'refs/tags/php-(\d+)\.(\d+)\.(\d+)$') { continue }
        $minor   = "$($Matches[1]).$($Matches[2])"
        $version = [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])"
        if (-not $latest.ContainsKey($minor) -or $version -gt $latest[$minor]) {
            $latest[$minor] = $version
        }
    }

    $result = @{}
    foreach ($k in $latest.Keys) { $result[$k] = $latest[$k].ToString() }
    return $result
}

function Get-ImagePhpVersion {
    # Reads PHP_VERSION from the image config on the registry, without pulling.
    param([Parameter(Mandatory)] [string] $Ref)

    $output = & docker buildx imagetools inspect $Ref --format '{{json .Image}}' 2>&1
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Version = $null; Error = "inspect failed: $($output -join ' ')" }
    }

    try {
        $image = ($output -join "`n") | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{ Version = $null; Error = "could not parse image metadata" }
    }

    # Single-platform images give the config directly; multi-platform ones
    # give a map of platform -> config, where linux/amd64 is the reference.
    if (-not $image.config) {
        $amd64 = $image.PSObject.Properties | Where-Object { $_.Name -eq 'linux/amd64' } | Select-Object -First 1
        if (-not $amd64) {
            $amd64 = $image.PSObject.Properties | Select-Object -First 1
        }
        if ($amd64) { $image = $amd64.Value }
    }

    foreach ($env in @($image.config.Env)) {
        if ([string]$env -match '^PHP_VERSION=(\d+\.\d+\.\d+)') {
            return [pscustomobject]@{ Version = $Matches[1]; Error = $null }
        }
    }
    return [pscustomobject]@{ Version = $null; Error = 'no PHP_VERSION in image environment' }
}

function Compare-Versions {
    param([string] $Image, [string] $Latest)
    if (-not $Latest) { return 'Unknown (no upstream release found)' }
    if ($Image -eq $Latest) { return 'Up to date' }
    $a = [version]$Image
    $b = [version]$Latest
    if ($a -lt $b) { return "Outdated ($Image < $Latest)" }
    return "Ahead of upstream ($Image > $Latest)"
}

# ---------- preflight ---------------------------------------------------------

foreach ($cmd in @('docker', 'git')) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
        Write-Error "$cmd not found on PATH."
        exit 1
    }
}

if (-not $Images -or $Images.Count -eq 0) {
    $Images = @(Get-DefaultImages -ToolNames $Tools)
}
if ($Images.Count -eq 0) {
    Write-Error 'No images to check.'
    exit 1
}

Write-Host 'Fetching PHP release tags from php-src...' -ForegroundColor DarkGray
$releases = Get-LatestPhpReleases
if ($releases.Count -eq 0) {
    Write-Error 'Could not determine upstream PHP releases.'
    exit 1
}

# ---------- main loop ---------------------------------------------------------

$results = New-Object System.Collections.Generic.List[object]

foreach ($ref in $Images) {
    Write-Host "→ $ref" -ForegroundColor Cyan

    $img    = Get-ImagePhpVersion -Ref $ref
    $latest = $null
    if ($img.Version -match '^(\d+\.\d+)') { $latest = $releases[$Matches[1]] }

    $status = if ($img.Error) { "Error: $($img.Error)" }
              else            { Compare-Versions -Image $img.Version -Latest $latest }

    $results.Add([pscustomobject]@{
        Image         = $ref
        ImageVersion  = $img.Version
        LatestVersion = $latest
        Status        = $status
    })
}

# ---------- report ------------------------------------------------------------

Write-Host ''
Write-Host 'PHP Image Report' -ForegroundColor Green
Write-Host ('=' * 60)
$results | Format-Table -AutoSize

# Anything that isn't exactly up to date (outdated, ahead, unknown, error)
# needs a look, so it all counts against the exit code.
$upToDate  = @($results | Where-Object { $_.Status -eq 'Up to date' }).Count
$outdated  = @($results | Where-Object { $_.Status -like 'Outdated*' }).Count
$attention = $results.Count - $upToDate - $outdated

Write-Host ("Summary: {0} up to date, {1} outdated, {2} need attention, {3} total" -f `
    $upToDate, $outdated, $attention, $results.Count) -ForegroundColor Yellow

if ($OutputMarkdown) {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# PHP Docker Image Report')
    $lines.Add('')
    $lines.Add("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $lines.Add('')
    $lines.Add('| Image | Image PHP | Latest PHP | Status |')
    $lines.Add('|-------|-----------|------------|--------|')
    foreach ($r in $results) {
        $lines.Add(('| `{0}` | {1} | {2} | {3} |' -f `
            $r.Image,
            ($(if ($r.ImageVersion)  { $r.ImageVersion }  else { '—' })),
            ($(if ($r.LatestVersion) { $r.LatestVersion } else { '—' })),
            $r.Status))
    }
    $lines.Add('')
    $lines.Add("**Summary:** $upToDate up to date, $outdated outdated, $attention need attention, $($results.Count) total")

    ($lines -join "`n") | Out-File -FilePath $OutputMarkdown -Encoding utf8
    Write-Host ''
    Write-Host "Markdown report written to: $OutputMarkdown" -ForegroundColor DarkGray
}

# Non-zero exit if anything is not up to date – handy for CI.
if ($upToDate -ne $results.Count) { exit 2 } else { exit 0 }
