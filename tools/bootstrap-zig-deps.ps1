<#
.SYNOPSIS
Seeds local Zig 0.17 dependencies when Zig's network fetch fails.
.EXAMPLE
.\tools\bootstrap-zig-deps.ps1 -Zig C:\zig\zig.exe
.EXAMPLE
.\tools\bootstrap-zig-deps.ps1 -PackageDirectory .\zig-pkg
.DESCRIPTION
Requires curl.exe and tar.exe. Run zig build normally after this script.
PackageDirectory is resolved relative to the repository and must stay inside it.
Only the pinned Codeberg translate_c and aro packages are supported.
#>
[CmdletBinding()]
param(
    [string]$Zig = 'zig',
    [string]$PackageDirectory = 'zig-pkg'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Repo = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$RepoPrefix = $Repo.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar

function Assert-LocalPath([string]$Path) {
    if (-not $Path.StartsWith($RepoPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path must remain inside the repository: $Path"
    }
    # Reject junctions/symlinks below the root, including existing package entries.
    $current = $Path
    while ($current -and $current -ne $Repo) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Repository cache paths must not contain reparse points: $current"
            }
        }
        $current = Split-Path -Parent $current
    }
}

if (-not [IO.Path]::IsPathRooted($PackageDirectory)) {
    $PackageDirectory = Join-Path $Repo $PackageDirectory
}
$PackageDirectory = [IO.Path]::GetFullPath($PackageDirectory)
Assert-LocalPath $PackageDirectory
$cache = Join-Path $Repo '.zig-cache'
Assert-LocalPath $cache
$null = New-Item -ItemType Directory -Path $cache -Force
$work = Join-Path $cache ('bootstrap-zig-deps-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work

function Invoke-Zig([string[]]$Arguments) {
    $stderr = Join-Path $work 'zig-stderr.txt'
    # Windows PowerShell 5.1 turns redirected native stderr into ErrorRecords.
    # Do not let a harmless warning terminate a successful native invocation.
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $Zig @Arguments 2> $stderr)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $savedPreference
    }
    if (Test-Path -LiteralPath $stderr) {
        $diagnostics = Get-Content -LiteralPath $stderr -Raw
        if ($diagnostics) { Write-Warning $diagnostics.Trim() }
    }
    if ($exitCode -ne 0) {
        throw "Zig $($Arguments -join ' ') failed (exit $exitCode)."
    }
    return ($output -join "`n").Trim()
}

function Read-Pin([string]$Manifest, [string]$Name, [string]$Repository) {
    $text = Get-Content -LiteralPath $Manifest -Raw
    # Deliberately accept only simple literal dependency blocks, not arbitrary ZON.
    $blocks = [regex]::Matches($text, '\.' + [regex]::Escape($Name) + '\s*=\s*\.\{([^{}]*)\}')
    if ($blocks.Count -ne 1) { throw "Expected one literal .$Name dependency in $Manifest." }
    $urls = [regex]::Matches($blocks[0].Groups[1].Value, '\.url\s*=\s*"([^"]+)"')
    $hashes = [regex]::Matches($blocks[0].Groups[1].Value, '\.hash\s*=\s*"([^"]+)"')
    if ($urls.Count -ne 1 -or $hashes.Count -ne 1) {
        throw "Expected one literal URL and hash for $Name in $Manifest."
    }
    $url = $urls[0].Groups[1].Value
    $hash = $hashes[0].Groups[1].Value
    $pattern = '^git\+https://codeberg\.org/ziglang/' + [regex]::Escape($Repository) + '#([0-9a-f]{40})$'
    $match = [regex]::Match($url, $pattern)
    if (-not $match.Success) { throw "Unsupported $Name URL (requires exact pinned Codeberg git URL): $url" }
    if ($hash -notmatch ('^' + [regex]::Escape($Name) + '-[A-Za-z0-9_.-]+$')) {
        throw "Unsupported $Name package hash: $hash"
    }
    return @{
        Name = $Name
        Hash = $hash
        ArchiveUrl = "https://codeberg.org/ziglang/$Repository/archive/$($match.Groups[1].Value).tar.gz"
    }
}

function Assert-PackageHash([string]$Path, [string]$Expected) {
    $actual = Invoke-Zig -Arguments @('fetch', $Path)
    if ($actual -cne $Expected) {
        throw "Package hash mismatch for ${Path}: expected $Expected; got '$actual'."
    }
}

function Seed-Package($Pin) {
    $destination = Join-Path $PackageDirectory $Pin.Hash
    Assert-LocalPath $destination
    if (Test-Path -LiteralPath $destination) {
        try {
            if (-not (Test-Path -LiteralPath $destination -PathType Container)) {
                throw 'Package entry is not a directory.'
            }
            Assert-PackageHash $destination $Pin.Hash
        } catch {
            throw "Existing invalid package cache at $destination. Remove or move it manually before retrying. $($_.Exception.Message)"
        }
        Write-Host "Verified existing $($Pin.Name): $destination"
        return $destination
    }

    $archive = Join-Path $work ($Pin.Name + '.tar.gz')
    & curl.exe --fail --location --retry 3 --retry-max-time 180 --connect-timeout 20 --max-time 120 --output $archive $Pin.ArchiveUrl
    if ($LASTEXITCODE -ne 0) { throw "curl download failed for $($Pin.Name) (exit $LASTEXITCODE)." }
    Assert-PackageHash $archive $Pin.Hash

    $staging = Join-Path $work $Pin.Name
    $null = New-Item -ItemType Directory -Path $staging
    & tar.exe -xzf $archive --strip-components=1 -C $staging
    if ($LASTEXITCODE -ne 0) { throw "tar extraction failed for $($Pin.Name) (exit $LASTEXITCODE)." }
    Assert-PackageHash $staging $Pin.Hash
    $null = New-Item -ItemType Directory -Path $PackageDirectory -Force
    # Directory.Move fails if the destination appeared meanwhile; never merge/overwrite.
    [IO.Directory]::Move($staging, $destination)
    Write-Host "Installed $($Pin.Name): $destination"
    return $destination
}

try {
    $Zig = (Get-Command -Name $Zig -CommandType Application -ErrorAction Stop).Source
    $version = Invoke-Zig -Arguments @('version')
    if ($version -cne '0.17.0') { throw "Requires Zig 0.17.0; found '$version'." }
    $translate = Read-Pin (Join-Path $Repo 'build.zig.zon') 'translate_c' 'translate-c'
    $translateDirectory = Seed-Package $translate
    $aro = Read-Pin (Join-Path $translateDirectory 'build.zig.zon') 'aro' 'arocc'
    $null = Seed-Package $aro
    Write-Host "Dependencies ready in $PackageDirectory. Run zig build with the same package directory."
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
