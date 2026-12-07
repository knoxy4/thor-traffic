# lint.ps1 - PSScriptAnalyzer on every tracked .ps1 (PSScriptAnalyzerSettings.psd1) and ruff on the Python. Exits 1 on any finding.
# Needs the PSScriptAnalyzer module (Install-Module PSScriptAnalyzer -Scope CurrentUser) and ruff (pip install ruff).
# Usage: pwsh tests\lint.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $bad = 0
    $files = @(git ls-files '*.ps1' '*.psd1')
    $found = @(foreach ($f in $files) { Invoke-ScriptAnalyzer -Path $f -Settings (Join-Path $root 'PSScriptAnalyzerSettings.psd1') })
    foreach ($r in $found) { Write-Host ("{0}:{1}: {2} [{3}] {4}" -f $r.ScriptName, $r.Line, $r.Severity, $r.RuleName, $r.Message) -ForegroundColor Yellow }
    Write-Host "PSScriptAnalyzer: $($files.Count) files, $($found.Count) findings" -ForegroundColor $(if ($found.Count) { 'Red' } else { 'Green' })
    $bad += $found.Count
    $py = @(git ls-files '*.py')
    & ruff check @py
    if ($LASTEXITCODE) { $bad++ }
    & ruff format --check @py
    if ($LASTEXITCODE) { $bad++ }
    exit $(if ($bad) { 1 } else { 0 })
} finally { Pop-Location }
