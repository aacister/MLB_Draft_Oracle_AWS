# destroy.ps1 - removes the whole new MLB Draft Oracle stack, then audits for leftovers.
#
# Run from the folder that holds the .tf files:
#   powershell -ExecutionPolicy Bypass -File .\destroy.ps1
#
# Options:
#   -AuditOnly   skip the destroy and only run the leftover check
#   -Yes         do not ask for the DESTROY confirmation

param([switch]$AuditOnly, [switch]$Yes)

$r = "us-east-2"
Set-Location $PSScriptRoot

function Say($m) { Write-Host ""; Write-Host $m -ForegroundColor Cyan }
function Fail($m) { Write-Host "STOP: $m" -ForegroundColor Red; exit 1 }

foreach ($t in "terraform", "aws") {
  if (-not (Get-Command $t -ErrorAction SilentlyContinue)) { Fail "$t is not installed or not on PATH" }
}
$acct = aws sts get-caller-identity --query Account --output text
if ($LASTEXITCODE -ne 0) { Fail "AWS credentials are not working" }

# destroy needs values for the required variables; they are not used to delete anything
if (-not $env:TF_VAR_alert_email)    { $env:TF_VAR_alert_email = "unused@example.com" }
if (-not $env:TF_VAR_openai_api_key) { $env:TF_VAR_openai_api_key = "unused" }
if (-not $env:TF_VAR_brave_api_key)  { $env:TF_VAR_brave_api_key = "unused" }

# ---------------------------------------------------------------- destroy
if (-not $AuditOnly) {
  if (-not (Test-Path "terraform.tfstate")) {
    Fail "No terraform.tfstate in this folder. Run this from the folder you ran construct.ps1 in."
  }
  $managed = terraform state list
  if (-not $managed) { Write-Host "Terraform state is empty; nothing to destroy. Running the audit only." }
  else {
    Write-Host ""
    Write-Host "This deletes the NEW stack in account $acct ($r):" -ForegroundColor Red
    Write-Host "database (no snapshot), Lambdas, API, NAT, VPC, buckets and their contents, ECR images, secret."
    if (-not $Yes) {
      $ans = Read-Host "Type DESTROY to continue"
      if ($ans -ne "DESTROY") { Write-Host "Cancelled."; exit 0 }
    }

    terraform init -input=false
    # Lambda network interfaces can linger after the functions are deleted, which makes the
    # subnet/security-group deletes fail. Retry the destroy a few times.
    $ok = $false
    for ($i = 1; $i -le 4; $i++) {
      Say "terraform destroy (attempt $i of 4)"
      terraform destroy -input=false -auto-approve
      if ($LASTEXITCODE -eq 0) { $ok = $true; break }
      if ($i -lt 4) { Write-Host "Destroy did not finish. Waiting 5 minutes for network interfaces to drain..."; Start-Sleep -Seconds 300 }
    }
    if (-not $ok) { Write-Host "Destroy did not complete. Run this script again later." -ForegroundColor Yellow }
  }
}

# ---------------------------------------------------------------- audit
Say "Audit: anything of the new stack still in AWS?"
$left = 0
function Audit($label, $result) {
  $text = ("$result").Trim()
  if ($text -and $text -ne "None") {
    Write-Host ("  LEFTOVER  {0}: {1}" -f $label, $text) -ForegroundColor Yellow
    $script:left++
  } else {
    Write-Host ("  clean     {0}" -f $label)
  }
}

Audit "Terraform state"          ((terraform state list) -join " ")
Audit "RDS instances"            (aws rds describe-db-instances --region $r --query "DBInstances[?starts_with(DBInstanceIdentifier,'mlbo-')].DBInstanceIdentifier" --output text)
Audit "RDS snapshots"            (aws rds describe-db-snapshots --region $r --query "DBSnapshots[?starts_with(DBInstanceIdentifier,'mlbo-')].DBSnapshotIdentifier" --output text)
Audit "Lambda functions"         (aws lambda list-functions --region $r --query "Functions[?starts_with(FunctionName,'mlbo-')].FunctionName" --output text)
Audit "Lambda log groups"        (aws logs describe-log-groups --log-group-name-prefix "/aws/lambda/mlbo-" --region $r --query "logGroups[].logGroupName" --output text)
Audit "HTTP APIs"                (aws apigatewayv2 get-apis --region $r --query "Items[?starts_with(Name,'mlbo-')].ApiId" --output text)
Audit "Schedules"                (aws scheduler list-schedules --name-prefix "mlbo-" --region $r --query "Schedules[].Name" --output text)
Audit "NAT gateways"             (aws ec2 describe-nat-gateways --region $r --filter "Name=tag:Name,Values=mlbo-*" "Name=state,Values=pending,available,deleting" --query "NatGateways[].NatGatewayId" --output text)
Audit "Elastic IPs"              (aws ec2 describe-addresses --region $r --filters "Name=tag:Name,Values=mlbo-*" --query "Addresses[].PublicIp" --output text)
Audit "VPCs"                     (aws ec2 describe-vpcs --region $r --filters "Name=tag:Name,Values=mlbo-vpc" --query "Vpcs[].VpcId" --output text)
Audit "VPC endpoints"            (aws ec2 describe-vpc-endpoints --region $r --filters "Name=tag:Project,Values=mlb-draft-oracle" --query "VpcEndpoints[?State!='deleted'].VpcEndpointId" --output text)
Audit "ECR repositories"         (aws ecr describe-repositories --region $r --query "repositories[?starts_with(repositoryName,'mlbo-')].repositoryName" --output text)
Audit "S3 buckets"               (aws s3api list-buckets --query "Buckets[?starts_with(Name,'mlbdraftoracle-site-')||starts_with(Name,'mlbo-')].Name" --output text)
Audit "Secrets"                  (aws secretsmanager list-secrets --region $r --query "SecretList[?starts_with(Name,'mlbo-')].Name" --output text)
Audit "IAM roles (free)"         (aws iam list-roles --query "Roles[?starts_with(RoleName,'mlbo-')].RoleName" --output text)
Audit "Budgets"                  (aws budgets describe-budgets --account-id $acct --query "Budgets[?starts_with(BudgetName,'mlbo-')].BudgetName" --output text)

Write-Host ""
if ($left -eq 0) {
  Write-Host "AUDIT CLEAN: nothing from the new stack is left." -ForegroundColor Green
} else {
  Write-Host "$left item(s) left over. Run destroy.ps1 again, or delete them by hand." -ForegroundColor Yellow
}
Write-Host ""
Write-Host "This checks the new stack only. Run  .\teardown-old.ps1 -InventoryOnly  to check the old environment."
Write-Host "Billing and Cost Explorer lag by about a day; look again tomorrow for a final confirmation of `$0."
