$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
$flutterBin = Join-Path $env:USERPROFILE 'Develop\flutter\bin'
if (Test-Path -LiteralPath (Join-Path $flutterBin 'flutter.bat')) {
    $env:Path = "$flutterBin;$env:Path"
}
Set-Location (Join-Path $Root 'desktop')
# No BACKEND_BASE_URL define. The release build calls the API on its own page origin.
flutter build web --release
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$main = Join-Path $Root 'desktop\build\web\main.dart.js'
if (Test-Path -LiteralPath $main) {
    $text = Get-Content -LiteralPath $main -Raw
    if ($text -match 'postgres://' -or $text -match 'DATABASE_PASSWORD' -or $text -match 'SESSION_MAC_KEY') {
        throw 'The web build contains a configuration secret and was not left in place.'
    }
}
Write-Output 'Built desktop\build\web. The release client uses the page origin for the API.'
exit 0
