# Behaviour tests for the PowerShell half of isle-map.bat.
# Run: pwsh -NoProfile -File tests/test_isle_map.ps1   (or powershell.exe on Windows)
$ErrorActionPreference = 'Stop'
$env:ISLE_MAP_NO_RUN = '1'
Invoke-Expression ([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' | Join-Path -ChildPath 'isle-map.bat')))

$script:failures = 0
function Assert-Equal($Actual, $Expected, [string]$What) {
    if ("$Actual" -ceq "$Expected") { return }
    $script:failures++
    Write-Host "FAIL: $What -> expected [$Expected], got [$Actual]"
}

$coord = ConvertTo-Coordinate '-12,345.6, 78,901.25,  3,456.7'
Assert-Equal $coord.lat (-12345.6 / 1000) 'lat with altitude'
Assert-Equal $coord.lng (78901.25 / 1000) 'lng with altitude'
Assert-Equal $coord.alt (3456.7 / 1000) 'altitude'

$flat = ConvertTo-Coordinate '1,234.5, -678.25'
Assert-Equal $flat.lat (1234.5 / 1000) 'lat without altitude'
Assert-Equal $flat.Contains('alt') $false 'altitude is optional'

$big = ConvertTo-Coordinate '-1,234,567.0, 250, 0.5'
Assert-Equal $big.lat (-1234567.0 / 1000) 'large grouped number'
Assert-Equal $big.lng (250 / 1000) 'ungrouped number'

foreach ($text in '', 'hello, world', 'https://www.islemaps.com/?room=ABC123', '12345', '1, 2, 3, 4',
    'call me at 555, 1234 please') {
    Assert-Equal ($null -eq (ConvertTo-Coordinate $text)) $true "ignored clipboard text '$text'"
}

$exact = ConvertTo-Coordinate '-12,345.5, 1,000.0'
$json = [ordered]@{ type = 'coordinate'; lat = $exact.lat } | ConvertTo-Json -Compress
Assert-Equal $json '{"type":"coordinate","lat":-12.3455}' 'JSON numbers use a dot'

foreach ($text in 'ABC123', ' abc123 ', 'https://www.islemaps.com/?room=ABC123') {
    Assert-Equal (ConvertTo-RoomCode $text) 'ABC123' "room from '$text'"
}
foreach ($text in '', 'abc', 'not a room!', 'https://www.islemaps.com/') {
    Assert-Equal ($null -eq (ConvertTo-RoomCode $text)) $true "rejected room '$text'"
}

Assert-Equal (ConvertTo-CleanName "  Rex$([char]7)`n ") 'Rex' 'name is trimmed and stripped'
Assert-Equal (ConvertTo-CleanName ('x' * 100)).Length 24 'name length limit'
$hostile = "$([char]27)]0;owned$([char]7)Rex$([char]27)[2J$([char]0x9b)31m"
Assert-Equal (ConvertTo-CleanName $hostile) ']0;ownedRex[2J31m' 'terminal escape codes are stripped'
Assert-Equal ($null -eq (ConvertTo-CleanName " `t`n")) $true 'blank name'

if ($script:failures) { Write-Host "$($script:failures) failed"; exit 1 }
Write-Host 'All PowerShell tests passed.'
