# construct.ps1 - builds the whole new MLB Draft Oracle stack in us-east-2.
#
# Run from the folder that holds the .tf files:
#   powershell -ExecutionPolicy Bypass -File .\construct.ps1
#
# Options:
#   -RepoRoot <path>     the mlb_draft_oracle repo folder (default: the parent of this folder)
#   -AlertEmail <addr>   email for the $1 budget alarm (asked if omitted)
#   -Yes                 do not stop to ask before applying the plan
#   -NoCache             rebuild the Docker images from scratch
#   -NoProvenanceFlag    omit --provenance=false (only if Docker says it is an unknown flag)
#   -SkipImages          skip the Docker build/push (images already in ECR)
#   -SkipFrontend        skip the frontend build/upload

param(
  [string]$RepoRoot = (Resolve-Path "..").Path,
  [string]$AlertEmail = "",
  [switch]$Yes,
  [switch]$NoCache,
  [switch]$NoProvenanceFlag,
  [switch]$SkipImages,
  [switch]$SkipFrontend
)

$r    = "us-east-2"
$name = "mlbo"   # must match var.name in main.tf
Set-Location $PSScriptRoot

function Say($m) { Write-Host ""; Write-Host $m -ForegroundColor Cyan }
function Fail($m) { Write-Host "STOP: $m" -ForegroundColor Red; exit 1 }
function Check($what) { if ($LASTEXITCODE -ne 0) { Fail "$what failed (exit code $LASTEXITCODE)" } }
function Plain($s) {
  $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
  try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}

# ---------------------------------------------------------------- 0. preflight
Say "Checking tools and account"
foreach ($t in "terraform", "aws", "docker", "npm") {
  if (-not (Get-Command $t -ErrorAction SilentlyContinue)) { Fail "$t is not installed or not on PATH" }
}
$acct = aws sts get-caller-identity --query Account --output text
Check "aws sts get-caller-identity"
Write-Host "AWS account: $acct   region: $r"

if (-not $SkipImages) {
  docker info *> $null
  if ($LASTEXITCODE -ne 0) { Fail "Docker is not running. Start Docker Desktop and try again." }
}
if (-not (Test-Path "$RepoRoot\Dockerfile.worker_lambda")) { Fail "Dockerfile.worker_lambda not found in $RepoRoot (use -RepoRoot)" }
if (-not (Test-Path "$RepoRoot\Dockerfile.mcp"))           { Fail "Dockerfile.mcp not found in $RepoRoot (use -RepoRoot)" }

if (-not $SkipFrontend) {
  $constants = "$RepoRoot\frontend\src\constants\draftConstants.js"
  if (-not (Select-String -Path $constants -Pattern "VITE_API_URL" -Quiet)) {
    Fail "frontend\src\constants\draftConstants.js still hardcodes the old API address. Change getApiBaseUrl to:  const getApiBaseUrl = () => import.meta.env.VITE_API_URL || '';"
  }
}

# Keep state, keys and build output out of git.
if (-not (Test-Path ".gitignore")) {
  Set-Content ".gitignore" -Encoding ascii -Value @("*.tfstate", "*.tfstate.*", ".terraform/", "tfplan", "*.zip", ".env*")
}

# ---------------------------------------------------------------- 1. inputs (kept in this process only)
if (-not $AlertEmail) { $AlertEmail = Read-Host 'Email for the $1 budget alarm' }
$env:TF_VAR_alert_email = $AlertEmail
if (-not $env:TF_VAR_openai_api_key) { $env:TF_VAR_openai_api_key = Plain (Read-Host "OpenAI API key" -AsSecureString) }
if (-not $env:TF_VAR_brave_api_key)  { $env:TF_VAR_brave_api_key  = Plain (Read-Host "Brave Search API key" -AsSecureString) }

# ---------------------------------------------------------------- 2. phase 1: ECR repos
Say "Terraform init"
terraform init -input=false
Check "terraform init"

Say "Phase 1: creating the ECR repositories"
terraform apply -input=false -auto-approve "-target=aws_ecr_repository.repo"
Check "ECR apply"

# ---------------------------------------------------------------- 3. build and push images
if (-not $SkipImages) {
  $registry  = "$acct.dkr.ecr.$r.amazonaws.com"
  $workerUrl = "$registry/$name-worker"
  $mcpUrl    = "$registry/$name-mcp"

  Say "Logging in to ECR"
  aws ecr get-login-password --region $r | docker login --username AWS --password-stdin $registry
  Check "docker login"

  $extra = @("--platform", "linux/amd64")
  if (-not $NoProvenanceFlag) { $extra += "--provenance=false" }
  if ($NoCache) { $extra += "--no-cache" }

  Push-Location $RepoRoot
  try {
    Say "Building and pushing the worker image"
    docker build @extra -f Dockerfile.worker_lambda -t "${workerUrl}:latest" .
    Check "worker build"
    docker push "${workerUrl}:latest"
    Check "worker push"

    Say "Building and pushing the MCP image (two tags, one image)"
    docker build @extra -f Dockerfile.mcp -t "${mcpUrl}:draft-latest" .
    Check "mcp build"
    docker tag "${mcpUrl}:draft-latest" "${mcpUrl}:brave-search-latest"
    docker push "${mcpUrl}:draft-latest"
    Check "mcp push (draft-latest)"
    docker push "${mcpUrl}:brave-search-latest"
    Check "mcp push (brave-search-latest)"
  } finally { Pop-Location }
}

# ---------------------------------------------------------------- 4. phase 2: everything else
Say "Phase 2: planning the full stack (database, NAT, Lambdas, API, schedules)"
terraform plan -input=false -out=tfplan
Check "terraform plan"

if (-not $Yes) {
  $a = Read-Host "Apply this plan? (y/N)"
  if ($a -notmatch "^[yY]") { Write-Host "Stopped before applying. Images are pushed; run again with -SkipImages."; exit 0 }
}
Say "Applying (the database and NAT take several minutes)"
terraform apply -input=false tfplan
Check "terraform apply"

$api  = terraform output -raw api_url
$site = terraform output -raw site_url
$bucket = "mlbdraftoracle-site-$acct"

# ---------------------------------------------------------------- 5. frontend
if (-not $SkipFrontend) {
  Say "Building the frontend against $api"
  Set-Content -Path "$RepoRoot\frontend\.env.production" -Value "VITE_API_URL=$api" -Encoding ascii
  Push-Location "$RepoRoot\frontend"
  try {
    npm install
    Check "npm install"
    npm run build
    Check "npm run build"
  } finally { Pop-Location }

  Say "Uploading the site to s3://$bucket"
  aws s3 sync "$RepoRoot\frontend\dist" "s3://$bucket" --delete --region $r
  Check "s3 sync"
}

# ---------------------------------------------------------------- 6. smoke test
Say "Smoke test (the first calls can be slow: Lambda in a VPC cold start)"
function Get-Url($url) {
  try { (Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 60).Content } catch { "ERROR: " + $_.Exception.Message }
}
$health = ""
for ($i = 1; $i -le 12; $i++) {
  $health = Get-Url "$api/health"
  if ($health -match "healthy") { break }
  Write-Host "   waiting for /health ($i/12): $health"
  Start-Sleep -Seconds 10
}
Write-Host "/health            -> $health"
Write-Host "/v1/player-pool/check -> $(Get-Url "$api/v1/player-pool/check")"

Say "Done"
Write-Host "Site:  $site"
Write-Host "API:   $api"
Write-Host ""
Write-Host "Schedules are ENABLED: the Start function runs at 2 PM Eastern (database on, site open)"
Write-Host "and the Stop function at 4 PM (database off, site closed)."
Write-Host "Terraform state in this folder holds your keys and the database password. Keep it private."
Write-Host "To remove everything:  powershell -ExecutionPolicy Bypass -File .\destroy.ps1"
