# Builds the Windows Electron client around the existing Flutter web UI.
# macOS and Linux targets are described in client\package.json and are not built here.
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
& (Join-Path $PSScriptRoot 'Build-Web.ps1')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$source = Join-Path $Root 'desktop\build\web'
$destination = Join-Path $Root 'client\web'
if (Test-Path -LiteralPath $destination) {
    Remove-Item -LiteralPath $destination -Recurse -Force
}
Copy-Item -LiteralPath $source -Destination $destination -Recurse

$bundle = Get-ChildItem -LiteralPath $destination -Recurse -File |
    Where-Object { $_.Extension -in '.js', '.html', '.json' }
foreach ($file in $bundle) {
    $text = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction SilentlyContinue
    if ($text -and (
            $text.Contains('postgres://') -or
            $text.Contains('DATABASE_PASSWORD') -or
            $text.Contains('SESSION_MAC_KEY') -or
            $text.Contains('127.0.0.1:8080')
        )) {
        throw "The packaged interface contains a server detail: $($file.Name)"
    }
}

Push-Location (Join-Path $Root 'client')
try {
    if (-not (Test-Path -LiteralPath 'node_modules')) {
        npm install
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }
    npm test
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    npm run pack:win
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}

$setup = Get-ChildItem -LiteralPath (Join-Path $Root 'client\dist') -Filter 'ZoomAccounting-Client-Setup-*.exe' |
    Sort-Object LastWriteTime -Descending |
    Select-Object -First 1
if (-not $setup) {
    throw 'The Windows installer was not produced.'
}
Write-Output "Windows installer: $($setup.FullName)"
Write-Output 'macOS and Linux packages were not built.'
