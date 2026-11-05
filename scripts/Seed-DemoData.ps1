$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env.demo'
. (Join-Path $PSScriptRoot 'Demo-Guard.ps1')
Assert-ZoomDemoConfiguration $EnvFile | Out-Null

$Base = 'http://127.0.0.1:8082'
$health = Invoke-RestMethod -Uri "$Base/health" -TimeoutSec 10
if ($health.environment -ne 'demonstration') {
    throw 'Refusing to seed. http://127.0.0.1:8082 is not the demonstration API.'
}

$users = @('demo.admin', 'demo.books', 'demo.accountant', 'demo.viewer', 'demo.limited')
$passwordDirectory = Join-Path $env:LOCALAPPDATA 'ZoomAccounting'
$passwordFile = Join-Path $passwordDirectory 'demo-passwords.txt'

function New-HexSecret {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
}

if (-not (Test-Path -LiteralPath $passwordFile)) {
    New-Item -ItemType Directory -Force -Path $passwordDirectory | Out-Null
    $lines = foreach ($user in $users) { "$user=$(New-HexSecret)" }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllLines($passwordFile, $lines, $utf8)
    Write-Output "Created local demonstration passwords at $passwordFile. The passwords were not printed."
}

$passwords = @{}
foreach ($line in Get-Content -LiteralPath $passwordFile) {
    $separator = $line.IndexOf('=')
    if ($separator -gt 0) {
        $passwords[$line.Substring(0, $separator)] = $line.Substring($separator + 1)
    }
}
foreach ($user in $users) {
    if (-not $passwords[$user] -or $passwords[$user].Length -lt 12) {
        throw "The local password file is missing a usable password for $user."
    }
}

Add-Type -AssemblyName System.Net.Http
$http = New-Object System.Net.Http.HttpClient
$http.Timeout = [TimeSpan]::FromSeconds(30)

function Invoke-DemoApi {
    param([string]$Method, [string]$Path, [string]$Token, $Body)
    $request = New-Object System.Net.Http.HttpRequestMessage
    $request.Method = New-Object System.Net.Http.HttpMethod($Method)
    $request.RequestUri = [Uri]($script:Base + $Path)
    if ($Token) {
        [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $Token")
    }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Compress -Depth 8
        $request.Content = New-Object System.Net.Http.StringContent($json, [Text.Encoding]::UTF8, 'application/json')
    }
    $response = $http.SendAsync($request).GetAwaiter().GetResult()
    $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $parsed = $null
    $errorCode = $null
    if ($text) {
        try { $parsed = $text | ConvertFrom-Json } catch { $parsed = $null }
    }
    if ($parsed -and $parsed.PSObject.Properties.Name -contains 'error') {
        $errorCode = [string]$parsed.error
    }
    [pscustomobject]@{
        Status = [int]$response.StatusCode
        Json = $parsed
        Error = $errorCode
    }
}

function Get-DemoToken([string]$Username) {
    $result = Invoke-DemoApi 'POST' '/login' '' @{
        username = $Username
        password = $script:passwords[$Username]
    }
    if ($result.Status -ne 200 -or -not $result.Json.token) {
        throw "Sign-in failed for $Username ($($result.Status) $($result.Error))."
    }
    [string]$result.Json.token
}

$setup = Invoke-DemoApi 'GET' '/setup' '' $null
if ($setup.Json.needed -eq $true) {
    $created = Invoke-DemoApi 'POST' '/setup' '' @{
        username = 'demo.admin'
        password = $passwords['demo.admin']
    }
    if ($created.Status -notin 201, 409) {
        throw "The demonstration administrator was not created ($($created.Status) $($created.Error))."
    }
}

$admin = Get-DemoToken 'demo.admin'
foreach ($user in @('demo.books', 'demo.accountant', 'demo.viewer', 'demo.limited')) {
    $result = Invoke-DemoApi 'POST' '/admin/users' $admin @{
        username = $user
        password = $passwords[$user]
    }
    if ($result.Status -in 200, 201) {
        Write-Output "Created $user."
    } elseif ($result.Status -eq 409) {
        Write-Output "$user already exists."
    } else {
        throw "Could not create $user ($($result.Status) $($result.Error))."
    }
}

$context = Invoke-DemoApi 'GET' '/admin/context' $admin $null
if ($context.Status -ne 200) {
    throw "Could not read administration context ($($context.Status) $($context.Error))."
}
$group = @($context.Json.groups) | Where-Object { $_.name -eq 'Harbour Demonstration Group' } | Select-Object -First 1
if (-not $group) {
    $createdGroup = Invoke-DemoApi 'POST' '/admin/groups' $admin @{ name = 'Harbour Demonstration Group' }
    if ($createdGroup.Status -notin 200, 201) {
        throw "Could not create the demonstration group ($($createdGroup.Status) $($createdGroup.Error))."
    }
    $groupId = [string]$createdGroup.Json.id
    Write-Output 'Created Harbour Demonstration Group.'
} else {
    $groupId = [string]$group.id
}

$company = @($context.Json.companies) | Where-Object { $_.name -eq 'Harbour Demo Trading W.L.L.' } | Select-Object -First 1
if (-not $company) {
    $createdCompany = Invoke-DemoApi 'POST' '/admin/companies' $admin @{
        name = 'Harbour Demo Trading W.L.L.'
        business_group_id = $groupId
    }
    if ($createdCompany.Status -notin 200, 201) {
        throw "Could not create the demonstration company ($($createdCompany.Status) $($createdCompany.Error))."
    }
    $companyId = [string]$createdCompany.Json.id
    Write-Output 'Created Harbour Demo Trading W.L.L.'
} else {
    $companyId = [string]$company.id
}

$verticals = Invoke-DemoApi 'GET' "/admin/companies/$companyId/verticals" $admin $null
if ($verticals.Status -ne 200) {
    throw "Could not read demonstration verticals ($($verticals.Status) $($verticals.Error))."
}
function Add-Vertical([string]$Code, [string]$Name) {
    $existing = @($script:verticals.Json.verticals) | Where-Object { $_.code -eq $Code } | Select-Object -First 1
    if ($existing) { return [string]$existing.id }
    $created = Invoke-DemoApi 'POST' "/admin/companies/$script:companyId/verticals" $script:admin @{
        code = $Code
        name = $Name
    }
    if ($created.Status -notin 200, 201, 409) {
        throw "Could not create vertical $Code ($($created.Status) $($created.Error))."
    }
    if ($created.Json.id) { return [string]$created.Json.id }
    $again = Invoke-DemoApi 'GET' "/admin/companies/$script:companyId/verticals" $script:admin $null
    $found = @($again.Json.verticals) | Where-Object { $_.code -eq $Code } | Select-Object -First 1
    if (-not $found) { throw "Vertical $Code was not saved." }
    [string]$found.id
}
$tradingId = Add-Vertical 'ECM' 'Demonstration trading'
$logisticsId = Add-Vertical 'LOG' 'Demonstration logistics'

$script:pendingBindings = @(
    , @('ECM', $tradingId)
    , @('LOG', $logisticsId)
)

function Set-Member([string]$Username, [string]$Role, [bool]$All, [string[]]$VerticalIds) {
    $body = @{
        username = $Username
        role = $Role
        all_verticals = $All
        vertical_ids = @($VerticalIds)
    }
    $result = Invoke-DemoApi 'PUT' "/admin/companies/$script:companyId/members" $script:admin $body
    if ($result.Status -notin 200, 204) {
        throw "Could not grant $Username ($($result.Status) $($result.Error))."
    }
    Write-Output "Granted $Role to $Username."
}
Set-Member 'demo.books' 'company_administrator' $true @()
Set-Member 'demo.accountant' 'accountant' $true @()
Set-Member 'demo.viewer' 'viewer' $true @()
Set-Member 'demo.limited' 'viewer' $false @($tradingId)

$books = Get-DemoToken 'demo.books'
$registry = Invoke-DemoApi 'GET' "/companies/$companyId/reference-registry" $books $null
if ($registry.Status -ne 200) {
    throw "Could not read reference bindings ($($registry.Status) $($registry.Error))."
}
foreach ($pair in $script:pendingBindings) {
    $bound = @($registry.Json.bindings) | Where-Object {
        [string]$_.vertical_id -eq [string]$pair[1] -and [string]$_.official_code -eq [string]$pair[0]
    } | Select-Object -First 1
    if ($bound) {
        Write-Output "$($pair[0]) is already bound by the numbering catalog."
        continue
    }
    $result = Invoke-DemoApi 'POST' "/companies/$companyId/reference-bindings" $books @{
        vertical_id = $pair[1]
        official_code = $pair[0]
    }
    if ($result.Status -notin 200, 204, 409) {
        throw "Could not bind $($pair[0]) ($($result.Status) $($result.Error))."
    }
}
$types = @('QTN', 'INV', 'BIL', 'RCT', 'PAY', 'EXP', 'CRN', 'SCN', 'DBN', 'CRF', 'SRF', 'JNL', 'ROP', 'POP')
foreach ($verticalId in @($tradingId, $logisticsId)) {
    foreach ($type in $types) {
        $result = Invoke-DemoApi 'POST' "/companies/$companyId/reference-series" $books @{
            vertical_id = $verticalId
            group_context = $false
            document_type = $type
            next_number = 1
            reason = 'Demonstration numbering'
        }
        if ($result.Status -notin 200, 204, 409) {
            throw "Could not initialize $type ($($result.Status) $($result.Error))."
        }
    }
}

$settings = Invoke-DemoApi 'GET' "/companies/$companyId/accounting-settings" $books $null
if ($settings.Json.configured -ne $true) {
    $configured = Invoke-DemoApi 'POST' "/companies/$companyId/accounting-settings" $books $null
    if ($configured.Status -notin 200, 201) {
        throw "Could not configure BHD ($($configured.Status) $($configured.Error))."
    }
}
$periods = Invoke-DemoApi 'GET' "/companies/$companyId/fiscal-periods" $books $null
$year = @($periods.Json.periods) | Where-Object { $_.name -eq '2026' } | Select-Object -First 1
if (-not $year) {
    $period = Invoke-DemoApi 'POST' "/companies/$companyId/fiscal-periods" $books @{
        name = '2026'
        starts_on = '2026-01-01'
        ends_on = '2026-12-31'
    }
    if ($period.Status -notin 200, 201, 409) {
        throw "Could not open the 2026 period ($($period.Status) $($period.Error))."
    }
}

$accounts = Invoke-DemoApi 'GET' "/companies/$companyId/accounts" $books $null
if (@($accounts.Json.accounts).Count -eq 0) {
    $starter = Invoke-DemoApi 'POST' "/companies/$companyId/accounts/starter" $books $null
    if ($starter.Status -notin 200, 201) {
        throw "Could not add the starter chart ($($starter.Status) $($starter.Error))."
    }
}
function Add-Account([string]$Code, [string]$Name, [string]$Type, [string]$Category) {
    $current = Invoke-DemoApi 'GET' "/companies/$script:companyId/accounts" $script:books $null
    $found = @($current.Json.accounts) | Where-Object { $_.code -eq $Code } | Select-Object -First 1
    if ($found) { return [string]$found.id }
    $created = Invoke-DemoApi 'POST' "/companies/$script:companyId/accounts" $script:books @{
        code = $Code
        name = $Name
        account_type = $Type
        reporting_category = $Category
    }
    if ($created.Status -notin 200, 201) {
        throw "Could not create account $Code ($($created.Status) $($created.Error))."
    }
    [string]$created.Json.id
}
$cash = Add-Account '1000' 'Cash' 'asset' 'asset'
$receivable = Add-Account '1200' 'Accounts receivable' 'asset' 'asset'
$inputVat = Add-Account '1300' 'Input VAT' 'asset' 'asset'
$payable = Add-Account '2000' 'Accounts Payable' 'liability' 'liability'
$outputVat = Add-Account '2200' 'Output VAT' 'liability' 'liability'
$capital = Add-Account '3000' 'Owner Capital' 'equity' 'equity'
$sales = Add-Account '4000' 'Sales Revenue' 'income' 'revenue'
$null = $cash, $receivable, $inputVat, $payable, $outputVat, $capital, $sales

function Set-Control([string]$Role, [string]$AccountId) {
    $result = Invoke-DemoApi 'PUT' "/companies/$script:companyId/control-accounts" $script:books @{
        role = $Role
        account_id = $AccountId
    }
    if ($result.Status -notin 200, 204, 409) {
        throw "Could not map $Role ($($result.Status) $($result.Error))."
    }
}
Set-Control 'accounts_receivable' $receivable
Set-Control 'accounts_payable' $payable
Set-Control 'opening_balance_equity' $capital
Set-Control 'sales_revenue' $sales
Set-Control 'vat_output' $outputVat
Set-Control 'vat_input' $inputVat
Set-Control 'default_cash' $cash

$profile = Invoke-DemoApi 'PUT' "/companies/$companyId/accounting-profile" $books @{
    legal_name = 'Harbour Demo Trading W.L.L.'
    address = 'Demonstration address, Manama'
    tax_identifier = ''
    phone = ''
    email = ''
}
if ($profile.Status -notin 200, 204, 409) {
    throw "Could not save the demonstration profile ($($profile.Status) $($profile.Error))."
}

$tax = Invoke-DemoApi 'POST' "/companies/$companyId/tax-codes" $books @{
    code = 'NOTAX'
    name = 'Out of scope demonstration'
    treatment = 'out_of_scope'
    rate = '0.000'
}
if ($tax.Status -notin 200, 201, 409) {
    throw "Could not save the demonstration tax code ($($tax.Status) $($tax.Error))."
}

function Add-Party([string]$Name, [bool]$Customer, [bool]$Supplier) {
    $result = Invoke-DemoApi 'POST' "/companies/$script:companyId/organizations" $script:books @{
        name = $Name
        is_customer = $Customer
        is_supplier = $Supplier
        billing_address = 'Demonstration address, Manama'
        tax_identifier = ''
        phone = ''
        email = ''
        vertical_id = $script:tradingId
        group_context = $false
        vertical_code = 'ECM'
    }
    if ($result.Status -notin 200, 201, 409) {
        throw "Could not save $Name ($($result.Status) $($result.Error))."
    }
}
Add-Party 'Sample Harbour Customer' $true $false
Add-Party 'Sample Harbour Supplier' $false $true

Write-Output 'Demonstration records are ready in zoom_accounting_demo.'
Write-Output 'No business database was read or copied. No journal was posted by this command.'
Write-Output "Passwords remain in $passwordFile and were not printed."
