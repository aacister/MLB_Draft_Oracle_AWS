# teardown-old.ps1 - permanently deletes the OLD MLB Draft Oracle environment in us-east-2.
# It does not touch the new stack (mlbo-* names, mlbdraftoracle-site-*, mlbo-memory-*).
#
#   .\teardown-old.ps1 -InventoryOnly     read-only: lists other things that might bill
#   .\teardown-old.ps1                    asks you to type DELETE, then deletes everything
#   .\teardown-old.ps1 -IncludeIam        also deletes the old IAM roles (IAM is free; optional)
#
# Run from PowerShell:  powershell -ExecutionPolicy Bypass -File .\teardown-old.ps1

param([switch]$InventoryOnly, [switch]$IncludeIam)

$r    = "us-east-2"
$vpc  = "vpc-09b885244b3a68892"
$zone = "Z06583462Z18FS8I6ZB3B"
$acct = aws sts get-caller-identity --query Account --output text

function Say($m) { Write-Host $m -ForegroundColor Cyan }

function Run($label, [scriptblock]$sb) {
  Say "-> $label"
  $out = & $sb 2>&1
  if ($out) { $out | ForEach-Object { Write-Host "   $_" } }
}

# Retries while AWS still reports dependencies (Lambda network interfaces linger for a while).
function Retry($label, [scriptblock]$sb, [int]$tries = 40) {
  for ($i = 1; $i -le $tries; $i++) {
    $out = & $sb 2>&1
    if ($LASTEXITCODE -eq 0) { Write-Host "   deleted: $label"; return }
    if ("$out" -notmatch "DependencyViolation|in use|has dependencies|InvalidNetworkInterface") {
      Write-Host "   $label : $out"; return
    }
    Write-Host "   $label still has dependencies, waiting ($i/$tries)"
    Start-Sleep -Seconds 60
  }
  Write-Host "   GAVE UP on $label - run the script again later" -ForegroundColor Yellow
}

# ---------------------------------------------------------------- inventory
if ($InventoryOnly) {
  Say "Account $acct, region $r (read-only inventory)"
  Run "App Runner services"   { aws apprunner list-services --region $r --no-cli-pager --query "ServiceSummaryList[].[ServiceName,Status]" }
  Run "ECS clusters"          { aws ecs list-clusters --region $r --no-cli-pager }
  Run "Load balancers"        { aws elbv2 describe-load-balancers --region $r --no-cli-pager --query "LoadBalancers[].LoadBalancerName" }
  Run "EC2 instances"         { aws ec2 describe-instances --region $r --no-cli-pager --query "Reservations[].Instances[].[InstanceId,State.Name]" }
  Run "Elastic IPs"           { aws ec2 describe-addresses --region $r --no-cli-pager --query "Addresses[].[PublicIp,AllocationId]" }
  Run "EBS volumes"           { aws ec2 describe-volumes --region $r --no-cli-pager --query "Volumes[].[VolumeId,Size,State]" }
  Run "RDS snapshots"         { aws rds describe-db-snapshots --region $r --no-cli-pager --query "DBSnapshots[].DBSnapshotIdentifier" }
  Run "RDS instances"         { aws rds describe-db-instances --region $r --no-cli-pager --query "DBInstances[].[DBInstanceIdentifier,DBInstanceStatus]" }
  Run "EventBridge rules"     { aws events list-rules --region $r --no-cli-pager --query "Rules[].Name" }
  Run "CloudWatch alarms"     { aws cloudwatch describe-alarms --region $r --no-cli-pager --query "MetricAlarms[].AlarmName" }
  Run "SQS queues"            { aws sqs list-queues --region $r --no-cli-pager }
  Run "OpenSearch Serverless" { aws opensearchserverless list-collections --region $r --no-cli-pager --query "collectionSummaries[].name" }
  Run "SageMaker endpoints"   { aws sagemaker list-endpoints --region $r --no-cli-pager --query "Endpoints[].EndpointName" }
  Run "Secrets"               { aws secretsmanager list-secrets --region $r --no-cli-pager --query "SecretList[].Name" }
  Run "S3 buckets"            { aws s3 ls }
  Run "Lambda functions"      { aws lambda list-functions --region $r --no-cli-pager --query "Functions[].FunctionName" }
  Run "Log groups"            { aws logs describe-log-groups --region $r --no-cli-pager --query "logGroups[].logGroupName" }
  Say "Anything above that is not in the old-stack list (or the new mlbo-* stack) needs a look before you delete."
  exit
}

# ---------------------------------------------------------------- confirmation
Write-Host ""
Write-Host "This PERMANENTLY deletes the old MLB Draft Oracle environment (account $acct, $r)." -ForegroundColor Red
Write-Host "The database is deleted with no snapshot. There is no undo."
$ans = Read-Host "Type DELETE to continue"
if ($ans -ne "DELETE") { Write-Host "Cancelled."; exit }

# ---------------------------------------------------------------- 1. schedules
$schedules = "StartMlbDraftOracle-Daily-2pm-EST", "StopMlbDraftOracle-Daily-4pm-EST"
$roleNames = @()
foreach ($s in $schedules) {
  $arn = aws scheduler get-schedule --name $s --region $r --query Target.RoleArn --output text 2>$null
  if ($arn -and $arn -ne "None") { $roleNames += ($arn -split "/")[-1] }
  Run "schedule $s" { aws scheduler delete-schedule --name $s --region $r }
}

# ---------------------------------------------------------------- 2. APIs and Lambdas
Run "HTTP API"  { aws apigatewayv2 delete-api --api-id 0ikbgoqbk7 --region $r }
Run "REST API"  { aws apigateway delete-rest-api --rest-api-id p15b8kyn61 --region $r }

$lambdas = "mlb-draft-oracle-worker", "mlb-draft-oracle-mcp-draft", "mlb-draft-oracle-mcp-brave-search",
           "mlb-draft-oracle-rag-indexer", "StartDraftMlbDraftOracle", "StopDraftMlbDraftOracle"
foreach ($f in $lambdas) {
  Run "lambda $f"     { aws lambda delete-function --function-name $f --region $r }
  Run "log group $f"  { aws logs delete-log-group --log-group-name "/aws/lambda/$f" --region $r }
}

# ---------------------------------------------------------------- 3. ECR
foreach ($repo in "mlb-draft-oracle-mcp", "mlbdraftoracle-researcher", "mlb-draft-oracle-worker",
                  "mlb-draft-oracle-rag", "mlb-draft-oracle-lambda") {
  Run "ECR $repo" { aws ecr delete-repository --repository-name $repo --force --region $r --no-cli-pager | Out-Null }
}

# ---------------------------------------------------------------- 4. SageMaker
Say "-> SageMaker endpoint, config and model"
$ep = "mlbdraftoracle-embedding-endpoint"
$e = aws sagemaker describe-endpoint --endpoint-name $ep --region $r --output json 2>$null | ConvertFrom-Json
if ($e) {
  $cfgName = $e.EndpointConfigName
  $cfg = aws sagemaker describe-endpoint-config --endpoint-config-name $cfgName --region $r --output json | ConvertFrom-Json
  aws sagemaker delete-endpoint --endpoint-name $ep --region $r
  aws sagemaker delete-endpoint-config --endpoint-config-name $cfgName --region $r
  foreach ($m in $cfg.ProductionVariants.ModelName) { aws sagemaker delete-model --model-name $m --region $r }
} else { Write-Host "   not found" }

# ---------------------------------------------------------------- 5. database and secret
$db = "mlb-draft-oracle-postgres"
Run "RDS: turn off deletion protection" { aws rds modify-db-instance --db-instance-identifier $db --no-deletion-protection --apply-immediately --region $r --no-cli-pager | Out-Null }
Run "RDS: delete (no final snapshot)"   { aws rds delete-db-instance --db-instance-identifier $db --skip-final-snapshot --delete-automated-backups --region $r --no-cli-pager | Out-Null }
Say "-> waiting for the database to be deleted (can take several minutes)"
aws rds wait db-instance-deleted --db-instance-identifier $db --region $r
Run "RDS subnet group" { aws rds delete-db-subnet-group --db-subnet-group-name mlb-oracle-db-subnet-group --region $r }
Run "DB secret"        { aws secretsmanager delete-secret --secret-id mlb-draft-oracle-db-credentials --force-delete-without-recovery --region $r --no-cli-pager | Out-Null }

# ---------------------------------------------------------------- 6. VPC endpoints
Say "-> VPC endpoints"
$ids = aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values=$vpc --region $r --query "VpcEndpoints[].VpcEndpointId" --output text
if ($ids) {
  aws ec2 delete-vpc-endpoints --vpc-endpoint-ids ($ids -split "\s+") --region $r --no-cli-pager | Out-Null
  for ($i = 0; $i -lt 20; $i++) {
    $left = aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values=$vpc --region $r --query "VpcEndpoints[?State!='deleted'].VpcEndpointId" --output text
    if (-not $left) { break }
    Start-Sleep -Seconds 30
  }
}

# ---------------------------------------------------------------- 7. NAT gateways and Elastic IPs
Say "-> NAT gateways and Elastic IPs"
$nats = (aws ec2 describe-nat-gateways --filter Name=vpc-id,Values=$vpc Name=state,Values=pending,available --region $r --output json | ConvertFrom-Json).NatGateways
$eips = @()
foreach ($n in $nats) {
  $eips += $n.NatGatewayAddresses.AllocationId
  aws ec2 delete-nat-gateway --nat-gateway-id $n.NatGatewayId --region $r --no-cli-pager | Out-Null
}
foreach ($n in $nats) {
  for ($i = 0; $i -lt 30; $i++) {
    $st = aws ec2 describe-nat-gateways --nat-gateway-ids $n.NatGatewayId --region $r --query "NatGateways[0].State" --output text
    if ($st -eq "deleted") { break }
    Start-Sleep -Seconds 15
  }
}
foreach ($a in $eips) { Run "release $a" { aws ec2 release-address --allocation-id $a --region $r } }

# ---------------------------------------------------------------- 7b. EC2 Instance Connect endpoints
Say "-> EC2 Instance Connect endpoints"
$eiceQuery = "InstanceConnectEndpoints[?State!='delete-complete'].InstanceConnectEndpointId"
$eices = aws ec2 describe-instance-connect-endpoints --filters Name=vpc-id,Values=$vpc --region $r --query $eiceQuery --output text
if ($eices) {
  foreach ($id in ($eices -split "\s+")) {
    if ($id) { aws ec2 delete-instance-connect-endpoint --instance-connect-endpoint-id $id --region $r --no-cli-pager | Out-Null }
  }
  for ($i = 0; $i -lt 20; $i++) {
    $left = aws ec2 describe-instance-connect-endpoints --filters Name=vpc-id,Values=$vpc --region $r --query $eiceQuery --output text
    if (-not $left) { break }
    Start-Sleep -Seconds 15
  }
} else { Write-Host "   none" }

# ---------------------------------------------------------------- 8. network
Say "-> security group rules (so groups that reference each other can be deleted)"
$groups = (aws ec2 describe-security-groups --filters Name=vpc-id,Values=$vpc --region $r --output json | ConvertFrom-Json).SecurityGroups
foreach ($g in $groups) {
  if ($g.IpPermissions.Count -gt 0) {
    $f = Join-Path $env:TEMP ("sg-" + $g.GroupId + ".json")
    ConvertTo-Json -InputObject @($g.IpPermissions) -Depth 10 | Set-Content $f -Encoding ascii
    aws ec2 revoke-security-group-ingress --group-id $g.GroupId --ip-permissions "file://$f" --region $r --no-cli-pager | Out-Null
    Remove-Item $f
  }
}
Say "-> security groups (waits while Lambda network interfaces drain, up to ~40 min)"
foreach ($g in $groups) {
  if ($g.GroupName -ne "default") { Retry $g.GroupId { aws ec2 delete-security-group --group-id $g.GroupId --region $r } }
}

Say "-> subnets"
$subnets = (aws ec2 describe-subnets --filters Name=vpc-id,Values=$vpc --region $r --output json | ConvertFrom-Json).Subnets
foreach ($s in $subnets) { Retry $s.SubnetId { aws ec2 delete-subnet --subnet-id $s.SubnetId --region $r } }

Say "-> route tables"
$rts = (aws ec2 describe-route-tables --filters Name=vpc-id,Values=$vpc --region $r --output json | ConvertFrom-Json).RouteTables
foreach ($t in $rts) {
  $isMain = $t.Associations | Where-Object { $_.Main }
  if (-not $isMain) { Run "route table $($t.RouteTableId)" { aws ec2 delete-route-table --route-table-id $t.RouteTableId --region $r } }
}

Say "-> internet gateway"
$igws = (aws ec2 describe-internet-gateways --filters Name=attachment.vpc-id,Values=$vpc --region $r --output json | ConvertFrom-Json).InternetGateways
foreach ($ig in $igws) {
  Run "detach $($ig.InternetGatewayId)" { aws ec2 detach-internet-gateway --internet-gateway-id $ig.InternetGatewayId --vpc-id $vpc --region $r }
  Run "delete $($ig.InternetGatewayId)" { aws ec2 delete-internet-gateway --internet-gateway-id $ig.InternetGatewayId --region $r }
}

Say "-> VPC"
Retry $vpc { aws ec2 delete-vpc --vpc-id $vpc --region $r }

# ---------------------------------------------------------------- 9. buckets
foreach ($b in "mlbdraftoracle.com", "mlbdraftoracle-memory-$acct", "elasticbeanstalk-$r-$acct") {
  Run "bucket $b" { aws s3 rb "s3://$b" --force }
}

# ---------------------------------------------------------------- 10. Route 53 zone
Say "-> Route 53 hosted zone"
$rr = (aws route53 list-resource-record-sets --hosted-zone-id $zone --output json | ConvertFrom-Json).ResourceRecordSets |
      Where-Object { $_.Type -notin "NS", "SOA" }
if ($rr) {
  $changes = @($rr | ForEach-Object { @{ Action = "DELETE"; ResourceRecordSet = $_ } })
  $batch = Join-Path $env:TEMP "r53-batch.json"
  @{ Changes = $changes } | ConvertTo-Json -Depth 20 | Set-Content $batch -Encoding ascii
  aws route53 change-resource-record-sets --hosted-zone-id $zone --change-batch "file://$batch" --no-cli-pager | Out-Null
  Remove-Item $batch
}
Run "delete hosted zone" { aws route53 delete-hosted-zone --id $zone --no-cli-pager | Out-Null }

# ---------------------------------------------------------------- 11. IAM (optional, free)
if ($IncludeIam) {
  $roleNames += "mlb-draft-oracle-lambda-role", "mlb-draft-oracle-mcp-lambda-role", "ScheduledStartStopRole"
  foreach ($role in ($roleNames | Select-Object -Unique)) {
    Say "-> IAM role $role"
    $att = (aws iam list-attached-role-policies --role-name $role --query "AttachedPolicies[].PolicyArn" --output text 2>$null) -split "\s+"
    foreach ($p in $att) { if ($p) { aws iam detach-role-policy --role-name $role --policy-arn $p } }
    $inl = (aws iam list-role-policies --role-name $role --query "PolicyNames[]" --output text 2>$null) -split "\s+"
    foreach ($p in $inl) { if ($p) { aws iam delete-role-policy --role-name $role --policy-name $p } }
    aws iam delete-role --role-name $role
  }
}

Say "Done. Run  .\teardown-old.ps1 -InventoryOnly  again to confirm nothing old is left."
