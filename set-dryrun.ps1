$p = 'C:\ProgramData\SystemGuard\config.json'
$c = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
$c.DryRun = $false
$c | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $p -Encoding UTF8
Write-Host 'DryRun set to false. New config:'
Get-Content -LiteralPath $p -Raw
