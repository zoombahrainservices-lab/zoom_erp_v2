$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Get-ClientBuild.ps1')
$flutterBin = Join-Path $env:USERPROFILE 'Develop\flutter\bin'
if (Test-Path -LiteralPath (Join-Path $flutterBin 'flutter.bat')) {
    $env:Path = "$flutterBin;$env:Path"
}
$build = Get-ZoomClientBuild -Platform web
Set-Location (Join-Path $Root 'desktop')
# No BACKEND_BASE_URL define. The release build calls the API on its own page origin.
flutter build web --release "--dart-define=ZOOM_CLIENT_BUILD=$($build.Id)" "--dart-define=ZOOM_CLIENT_BUILT_AT=$($build.BuiltAt)"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$record = Join-Path $Root 'desktop\build\client-build.json'
@{ Id = $build.Id; BuiltAt = $build.BuiltAt } | ConvertTo-Json | Set-Content -LiteralPath $record -Encoding utf8
Copy-Item -LiteralPath (Join-Path $Root 'desktop\web\zoom_service_worker.js') `
    -Destination (Join-Path $Root 'desktop\build\web\flutter_service_worker.js') -Force
$manifestFiles = Get-ChildItem -LiteralPath (Join-Path $Root 'desktop\build\web') -Recurse -File |
    Where-Object { $_.Name -ne 'build-manifest.json' }
$hashes = foreach ($file in $manifestFiles) {
    $relative = $file.FullName.Substring((Join-Path $Root 'desktop\build\web').Length + 1).Replace('\', '/')
    [ordered]@{ path = $relative; sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash }
}
@{ client_build = $build.Id; built_at = $build.BuiltAt; files = @($hashes) } |
    ConvertTo-Json -Depth 4 |
    Set-Content -LiteralPath (Join-Path $Root 'desktop\build\web\build-manifest.json') -Encoding utf8
$main = Join-Path $Root 'desktop\build\web\main.dart.js'
if (Test-Path -LiteralPath $main) {
    $text = Get-Content -LiteralPath $main -Raw
    if ($text -match 'postgres://' -or $text -match 'DATABASE_PASSWORD' -or $text -match 'SESSION_MAC_KEY') {
        throw 'The web build contains a configuration secret and was not left in place.'
    }
}
Write-Output "Built desktop\build\web as $($build.Id). The release client uses the page origin for the API."
Write-Output 'A preview that is already running serves the new files on the next page load.'
exit 0
