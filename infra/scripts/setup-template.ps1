<#
 Gets the Microsoft template into this repo (infra\template), pinned to the version we tested,
 and applies our patch. Safe to re-run.

 Usage:   .\infra\scripts\setup-template.ps1
#>
param(
  [string]$Commit = 'dabecf2',
  [string]$Repo   = 'https://github.com/Azure/terraform-ai-gateway-landing-zone.git'
)
$ErrorActionPreference = 'Stop'
$infra    = Split-Path $PSScriptRoot -Parent
$template = Join-Path $infra 'template'
$patch    = Join-Path $infra 'template-patches\ai-gateway-landing-zone.patch'

if (-not (Test-Path (Join-Path $template '.git'))) {
  git clone $Repo $template
  if ($LASTEXITCODE) { throw 'clone failed' }
}
Push-Location $template
try {
  git fetch --quiet origin
  $dirty = git status --porcelain --untracked-files=no
  if ($dirty) {
    Write-Host 'Template already has changes (patch applied?). Skipping checkout and patch.'
  } else {
    git checkout --quiet $Commit
    if ($LASTEXITCODE) { throw "checkout $Commit failed" }
    git apply --ignore-whitespace $patch
    if ($LASTEXITCODE) { throw 'patch failed' }
    Write-Host "Template at $Commit with our patch applied."
  }
  git status --short --untracked-files=no
} finally { Pop-Location }
Write-Host "Template ready: $template"
