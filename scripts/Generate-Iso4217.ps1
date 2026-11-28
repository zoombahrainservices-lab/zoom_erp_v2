$ErrorActionPreference = 'Stop'
function Load-Xml([string]$Path) {
    $document = New-Object System.Xml.XmlDocument
    $document.PreserveWhitespace = $false
    $document.Load($Path)
    return $document
}
function NodeText($node) {
    if ($null -eq $node) { return '' }
    if ($node -is [System.Xml.XmlElement]) { return $node.InnerText.Trim() }
    return ([string]$node).Trim()
}
$one = Load-Xml (Join-Path $env:TEMP 'iso4217\list-one.xml')
$three = Load-Xml (Join-Path $env:TEMP 'iso4217\list-three.xml')
$publishedOne = $one.DocumentElement.GetAttribute('Pblshd')
$publishedThree = $three.DocumentElement.GetAttribute('Pblshd')
$current = @{}
foreach ($entry in $one.SelectNodes('/ISO_4217/CcyTbl/CcyNtry')) {
    $code = NodeText $entry.SelectSingleNode('Ccy')
    if ([string]::IsNullOrWhiteSpace($code)) { continue }
    $nameNode = $entry.SelectSingleNode('CcyNm')
    $isFund = $nameNode -is [System.Xml.XmlElement] -and $nameNode.GetAttribute('IsFund') -eq 'true'
    if (-not $current.ContainsKey($code)) {
        $current[$code] = @{
            code = $code
            numeric = NodeText $entry.SelectSingleNode('CcyNbr')
            name = NodeText $nameNode
            minor = NodeText $entry.SelectSingleNode('CcyMnrUnts')
            fund = $isFund
            entities = New-Object System.Collections.Generic.List[string]
        }
    }
    if ($isFund) { $current[$code].fund = $true }
    $country = NodeText $entry.SelectSingleNode('CtryNm')
    if ($country -and -not $current[$code].entities.Contains($country)) {
        $current[$code].entities.Add($country)
    }
}
$historical = @{}
foreach ($entry in $three.SelectNodes('/ISO_4217/HstrcCcyTbl/HstrcCcyNtry')) {
    $code = NodeText $entry.SelectSingleNode('Ccy')
    if ([string]::IsNullOrWhiteSpace($code)) { continue }
    if ($current.ContainsKey($code)) { continue }
    $withdrawn = NodeText $entry.SelectSingleNode('WthdrwlDt')
    $name = NodeText $entry.SelectSingleNode('CcyNm')
    if (-not $historical.ContainsKey($code) -or $withdrawn -gt $historical[$code].withdrawn) {
        $historical[$code] = @{
            code = $code
            numeric = NodeText $entry.SelectSingleNode('CcyNbr')
            name = $name
            withdrawn = $withdrawn
        }
    }
}
function Esc([string]$value) {
    return ($value -replace '\\', '\\' -replace '"', '\"')
}
function KindOf($row) {
    switch ($row.code) {
        'XAU' { return 'PreciousMetal' }
        'XAG' { return 'PreciousMetal' }
        'XPT' { return 'PreciousMetal' }
        'XPD' { return 'PreciousMetal' }
        'XTS' { return 'Testing' }
        'XXX' { return 'NoCurrency' }
    }
    if ($row.fund -or $row.minor -eq 'N.A.') { return 'Fund' }
    return 'Ordinary'
}
$quote = '"'
$life = "'static"
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('//! ISO 4217 codes from the SIX Group lists, the maintenance agency for the standard.')
$lines.Add("//! List One published $publishedOne. List Three published $publishedThree.")
$lines.Add('//! A historical code stays readable. It is not offered on a new document.')
$lines.Add('')
$lines.Add('#[derive(Clone, Copy, Debug, PartialEq, Eq)]')
$lines.Add('pub enum Kind {')
$lines.Add('    Ordinary,')
$lines.Add('    PreciousMetal,')
$lines.Add('    Fund,')
$lines.Add('    Testing,')
$lines.Add('    NoCurrency,')
$lines.Add('    Historical,')
$lines.Add('}')
$lines.Add('')
$lines.Add('#[derive(Clone, Copy, Debug)]')
$lines.Add('pub struct Entry {')
$lines.Add("    pub code: &$life str,")
$lines.Add("    pub numeric: &$life str,")
$lines.Add("    pub name: &$life str,")
$lines.Add('    pub minor_units: Option<u8>,')
$lines.Add('    pub kind: Kind,')
$lines.Add("    pub detail: &$life str,")
$lines.Add('}')
$lines.Add('')
$lines.Add("pub const LIST_ONE_PUBLISHED: &str = ${quote}$publishedOne${quote};")
$lines.Add("pub const LIST_THREE_PUBLISHED: &str = ${quote}$publishedThree${quote};")
$lines.Add('')
$lines.Add('pub static ENTRIES: &[Entry] = &[')
foreach ($code in ($current.Keys | Sort-Object)) {
    $row = $current[$code]
    $kind = KindOf $row
    $minor = if ($row.minor -eq 'N.A.' -or $row.minor -eq '') { 'None' } else { "Some($($row.minor))" }
    $detail = ($row.entities -join ', ')
    if ($detail.Length -gt 180) { $detail = $detail.Substring(0, 177) + '...' }
    $lines.Add("    Entry { code: $quote$(Esc $row.code)$quote, numeric: $quote$(Esc $row.numeric)$quote, name: $quote$(Esc $row.name)$quote, minor_units: $minor, kind: Kind::$kind, detail: $quote$(Esc $detail)$quote },")
}
foreach ($code in ($historical.Keys | Sort-Object)) {
    $row = $historical[$code]
    $detail = "Withdrawn $($row.withdrawn)"
    $lines.Add("    Entry { code: $quote$(Esc $row.code)$quote, numeric: $quote$(Esc $row.numeric)$quote, name: $quote$(Esc $row.name)$quote, minor_units: None, kind: Kind::Historical, detail: $quote$(Esc $detail)$quote },")
}
$lines.Add('];')
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $root 'backend\src\iso4217.rs'
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllLines($out, $lines, $utf8)
Write-Output "current $($current.Count) historical $($historical.Count)"
