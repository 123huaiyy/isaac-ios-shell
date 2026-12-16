# package_local_ipa.ps1 -- One-command local assembly of the final unsigned iOS IPA
# (keeps all copyrighted game assets & lifted ARM64 dylib 100% local on Windows).
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Py = "$Root\.venv\Scripts\python.exe"

Write-Host "=== [1/2] Cross-compiling ARM64 iOS libisaac_lifted.dylib ==="
& $Py "$Root\tools\build_ios_lifted_dylib.py"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "=== [2/2] Packaging Final Unsigned IPA ==="
& $Py "$Root\tools\package_local_ipa.py" @args
exit $LASTEXITCODE
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
