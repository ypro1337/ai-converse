#Requires -Version 5.1
<#
.SYNOPSIS
  Installs ai-converse: the app to ~/.ai-converse/app and the /ai-converse skill to ~/.claude/skills/ai-converse.
  Your debates (~/.ai-converse/debates) are never touched.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
  .\install.ps1 -DryRun
  .\install.ps1 -Import C:\path\thread.json -ImportName my-old-debate
  .\install.ps1 -Uninstall          # removes app + skill, keeps debates
#>
param(
  [string]$AppHome = $(if ($env:AI_CONVERSE_HOME) { $env:AI_CONVERSE_HOME } else { Join-Path $HOME '.ai-converse' }),
  [string]$SkillsDir = (Join-Path $HOME '.claude/skills'),
  [string]$Import,
  [string]$ImportName,
  [switch]$Uninstall,
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$app = Join-Path $AppHome 'app'
$skill = Join-Path $SkillsDir 'ai-converse'

function Step([string]$what, [scriptblock]$do) { if ($DryRun) { Write-Host "[dry run] $what" } else { & $do; Write-Host $what } }

if ($Uninstall) {
  Step "Removed $app" { Remove-Item -LiteralPath $app -Recurse -Force -ErrorAction SilentlyContinue }
  Step "Removed $skill" { Remove-Item -LiteralPath $skill -Recurse -Force -ErrorAction SilentlyContinue }
  Write-Host "Your debates are still in $(Join-Path $AppHome 'debates')."
  return
}

foreach ($f in 'ai-converse.ps1', 'web/index.html', 'skill/SKILL.md') { if (-not (Test-Path -LiteralPath (Join-Path $src $f))) { throw "Missing $f. Run install.ps1 from the repo folder." } }

Step "App -> $app" {
  New-Item -ItemType Directory -Force -Path (Join-Path $app 'web') | Out-Null
  Copy-Item -LiteralPath (Join-Path $src 'ai-converse.ps1') -Destination $app -Force
  Copy-Item -LiteralPath (Join-Path $src 'web/index.html') -Destination (Join-Path $app 'web') -Force
  Set-Content -LiteralPath (Join-Path $app 'source.txt') -Value $src -Encoding UTF8   # used by "ai-converse.ps1 update"
}
Step "Skill -> $skill" {
  if (Test-Path -LiteralPath $skill) { Remove-Item -LiteralPath $skill -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $skill | Out-Null
  Copy-Item -Path (Join-Path $src 'skill/*') -Destination $skill -Recurse -Force
}
# Files from a browser-downloaded zip carry a "downloaded from the internet" mark; git clones don't. Clear it if present.
if (-not $DryRun -and (Get-Command Unblock-File -ErrorAction SilentlyContinue)) {
  Get-ChildItem -LiteralPath $app, $skill -Recurse -File | Unblock-File -ErrorAction SilentlyContinue
}
if ($Import) {
  $name = if ($ImportName) { $ImportName } else { 'imported' }
  $exe = (Get-Process -Id $PID).Path
  Step "Imported $Import as $name" { & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $app 'ai-converse.ps1') import $Import $name; if ($LASTEXITCODE) { throw 'Import failed.' } }
}

$claude = Get-Command claude -ErrorAction SilentlyContinue
Write-Host ''
Write-Host 'Done.' -ForegroundColor Green
if (-not $claude) { Write-Host 'Claude Code was not found on PATH. Install it, or set CLAUDE_BIN, before starting a debate.' -ForegroundColor Yellow }
Write-Host 'In Claude Code, type:  /ai-converse "your question"'
Write-Host "Or run:  powershell -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $app 'ai-converse.ps1')`" help"
