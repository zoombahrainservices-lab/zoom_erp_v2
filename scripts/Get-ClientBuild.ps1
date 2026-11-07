# Dot-source this file. Get-ZoomClientBuild names the client source a build is made from:
# pubspec version, git commit (with -modified for uncommitted changes) and a fingerprint of the
# files that go into the build. The values are compiled in with --dart-define and shown in About.

function Get-ZoomClientBuild {
    param(
        [Parameter(Mandatory)][ValidateSet('web', 'windows')][string]$Platform
    )
    $desktop = Join-Path (Split-Path -Parent $PSScriptRoot) 'desktop'
    # Shared interface only. Windows and web binaries differ, but this id does not.
    $unused = $Platform
    $files = foreach ($part in @('lib', 'assets', 'pubspec.yaml', 'pubspec.lock', 'web\index.html', 'web\manifest.json', 'web\zoom_service_worker.js')) {
        $path = Join-Path $desktop $part
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Get-Item -LiteralPath $path
        } elseif (Test-Path -LiteralPath $path) {
            Get-ChildItem -LiteralPath $path -Recurse -File |
                Where-Object { $_.FullName -notmatch '\\(ephemeral|build)\\' }
        }
    }
    $entries = [string[]]@(foreach ($file in $files) {
        $relative = $file.FullName.Substring($desktop.Length + 1).Replace('\', '/')
        "$relative $((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)"
    })
    [Array]::Sort($entries, [StringComparer]::Ordinal)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($entries -join "`n"))
    } finally {
        $sha.Dispose()
    }
    $source = -join ($digest[0..5] | ForEach-Object { $_.ToString('x2') })

    $version = (Select-String -LiteralPath (Join-Path $desktop 'pubspec.yaml') -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value
    $commit = $null
    $modified = $false
    if (Get-Command git -ErrorAction SilentlyContinue) {
        $commit = (& git -C $desktop rev-parse --short=10 HEAD 2>$null)
        if ($LASTEXITCODE -ne 0) {
            $commit = $null
        } else {
            $modified = [bool](& git -C $desktop status --porcelain -- . 2>$null)
        }
    }
    $id = if (-not $commit) {
        "$version-nogit-$source"
    } elseif ($modified) {
        "$version-$commit-modified-$source"
    } else {
        "$version-$commit-$source"
    }
    [pscustomobject]@{
        Id = $id
        BuiltAt = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
}
