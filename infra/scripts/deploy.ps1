<#
 Runs one Terraform stack of the AI Gateway Landing Zone template with LOCAL state.
 Use this when the state storage account is not reachable from where you run (e.g. Azure Policy
 closes public access on storage). From a runner inside the VNet you can use the template's own
 remote-state pipeline instead.

 Usage:
   .\infra\scripts\deploy.ps1 -Env eu -Stack network
   .\infra\scripts\deploy.ps1 -Env eu -Stack access-contracts -Name contract-example
   .\infra\scripts\deploy.ps1 -Env eu -Stack platform -PlanOnly

 Expects:  <TemplateRoot>\environments\<Env>\{common,<stack>}.tfvars   (copy from infra\env-example)
#>
param(
  [Parameter(Mandatory)][string]$Env,
  [Parameter(Mandatory)][ValidateSet('bootstrap','identity','network','platform','gateway-config','llm-backend-onboarding','access-contracts')][string]$Stack,
  [string]$TemplateRoot = (Join-Path (Split-Path $PSScriptRoot -Parent | Split-Path -Parent | Split-Path -Parent) 'terraform-ai-gateway-landing-zone'),
  [string]$Name = '',      # tfvars base name when it differs from the stack (access-contracts: one file per contract)
  [switch]$PlanOnly
)
$ErrorActionPreference = 'Stop'
$envDir = Join-Path $TemplateRoot "environments\$Env"
$dir    = Join-Path $TemplateRoot "stacks\$Stack"
if (-not $Name) { $Name = $Stack }
$subId = (az account show --query id -o tsv)
if (-not $subId) { throw 'Run az login first' }

$env:TF_IN_AUTOMATION   = 'true'
$env:TF_DATA_DIR        = Join-Path $envDir ".tfdata\$Name"
$env:ARM_SUBSCRIPTION_ID = $subId
$planFile = Join-Path $envDir ".tfdata\$Name.tfplan"
New-Item -ItemType Directory (Join-Path $envDir '.tfdata') -Force | Out-Null

Set-Location $dir
Set-Content backend_override.tf "terraform {`n  backend `"local`" {}`n}`n"
terraform init -reconfigure -input=false "-backend-config=path=$envDir\$Name.tfstate"
if ($LASTEXITCODE) { throw 'init failed' }
terraform plan -input=false "-out=$planFile" "-var-file=$envDir\common.tfvars" "-var-file=$envDir\$Name.tfvars"
if ($LASTEXITCODE) { throw 'plan failed' }
if (-not $PlanOnly) {
  terraform apply -input=false $planFile
  if ($LASTEXITCODE) { throw 'apply failed' }
}
Write-Host "DONE $Env/$Stack"
