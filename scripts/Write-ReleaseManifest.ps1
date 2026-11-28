# Stamp the installer with the client build that was packed into it.
# Run this in the same snapshot as Build-ElectronClient.ps1, after that script
# has copied desktop\build\web into client\web and produced the setup file.
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$webManifestPath = Join-Path $Root 'desktop\build\web\build-manifest.json'
$packedManifestPath = Join-Path $Root 'client\web\build-manifest.json'
$dist = Join-Path $Root 'client\dist'
if (-not (Test-Path -LiteralPath $webManifestPath)) {
    throw 'Missing desktop\build\web\build-manifest.json. Build the web client first.'
}
if (-not (Test-Path -LiteralPath $packedManifestPath)) {
    throw 'Missing client\web\build-manifest.json. The installer was not packed from the web build.'
}
$served = Get-Content -LiteralPath $webManifestPath -Raw | ConvertFrom-Json
$packed = Get-Content -LiteralPath $packedManifestPath -Raw | ConvertFrom-Json
if ([string]$served.client_build -ne [string]$packed.client_build -or [string]::IsNullOrWhiteSpace([string]$served.client_build)) {
    throw 'The packaged web assets are not the client build in desktop\build\web.'
}
$setup = @(Get-ChildItem -LiteralPath $dist -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'ZoomAccounting-Client-Setup-*.exe' -or $_.Name -like 'ZoomAccounting-Client-*.dmg' -or $_.Name -like 'ZoomAccounting-Client-*.AppImage' -or $_.Name -like 'ZoomAccounting-Client-*.deb' -or $_.Name -like 'ZoomAccounting-*.apk' })
if ($setup.Count -lt 1) {
    throw 'No installer was found in client\dist.'
}
$files = @(foreach ($file in $setup) {
    [ordered]@{
        file = $file.Name
        client_build = [string]$served.client_build
    }
})
$release = [ordered]@{
    client_build = [string]$served.client_build
    built_at = [string]$served.built_at
    files = $files
}
$target = Join-Path $dist 'release-manifest.json'
$release | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $target -Encoding utf8
Write-Output "release_manifest=$target"
Write-Output "client_build=$($served.client_build)"
Write-Output "installers=$($setup.Count)"
