<#
.SYNOPSIS
  Deploys Aivorah's backend services to Google Cloud Run.

.DESCRIPTION
  For each service it clones the repo's default branch from GitHub (aivorah01),
  so local feature branches and unsaved edits are never deployed. It reads that
  service's environment variables from <EnvDir>\<service>.env and deploys with
  "gcloud run deploy --source". Then it checks <url>/health.
  Full walkthrough: ..\move-to-cloud-run.md

.EXAMPLE
  .\deploy-cloud-run.ps1 -ProjectId aivorah-prod -Setup
  First run only: switches on the Google APIs and gives the build account its role.

.EXAMPLE
  .\deploy-cloud-run.ps1 -ProjectId aivorah-prod
  Deploys all 20 services.

.EXAMPLE
  .\deploy-cloud-run.ps1 -ProjectId aivorah-prod -Services auth,profile
  Deploys only these two (short names, as in the table below).

.EXAMPLE
  .\deploy-cloud-run.ps1 -ProjectId aivorah-prod -Services assignments -Branch infra/cloud-run-migration
  Deploys one service from a branch that is not merged yet.

.EXAMPLE
  .\deploy-cloud-run.ps1 -ProjectId aivorah-prod -CheckOnly
  Deploys nothing; only checks every service's /health.
#>
param(
  [Parameter(Mandatory = $true)][string]$ProjectId,
  [string]$Region = 'asia-south1',
  [string[]]$Services,
  [string]$Branch,
  [string]$EnvDir = (Join-Path $HOME 'aivorah-cloud-run-env'),
  [string]$GitHubOwner = 'aivorah01',
  [switch]$Setup,
  [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'

# Every live service. Name = short name; the Cloud Run service is aivorah-<Name>-service.
# Defaults: 512Mi memory, 1 CPU, 300 s request timeout, 0-5 instances.
# - assignments: headless Chrome + OCR need memory; its Dockerfile installs Chrome.
# - assignments, learning-paths: a background job queue (setInterval in index.js)
#   drains queued uploads, so CPU must stay on between requests (NoThrottle).
# - messages: WebSocket connections are kept in memory, so one instance only,
#   with session affinity and a long timeout so sockets are not cut every 5 min.
# aivorah-current-affairs-service is not here: its API moved into world-and-you.
$AllServices = @(
  @{ Name = 'ai-coach' }
  @{ Name = 'assignments'; Memory = '2Gi'; Cpu = '2'; Timeout = 900; NoThrottle = $true; Concurrency = 20 }
  @{ Name = 'attendance' }
  @{ Name = 'auth' }
  @{ Name = 'bedtime-stories' }
  @{ Name = 'challenges' }
  @{ Name = 'daily-habits' }
  @{ Name = 'help-center' }
  @{ Name = 'leaderboard' }
  @{ Name = 'learning-paths'; Memory = '1Gi'; Timeout = 900; NoThrottle = $true }
  @{ Name = 'messages'; Repo = 'aivorah-messages-service_v1'; MaxInstances = 1; Timeout = 3600; SessionAffinity = $true }
  @{ Name = 'parental-controls' }
  @{ Name = 'platform-admin' }
  @{ Name = 'profile' }
  @{ Name = 'schedule' }
  @{ Name = 'school-admin' }
  @{ Name = 'students' }
  @{ Name = 'teacher-dashboard' }
  @{ Name = 'timetable-resources' }
  @{ Name = 'world-and-you' }
)

# Cloud Run sets these itself and refuses a deploy that sets them.
$ReservedEnv = @('PORT', 'K_SERVICE', 'K_REVISION', 'K_CONFIGURATION')

function Invoke-Gcloud {
  & gcloud @args
  if ($LASTEXITCODE -ne 0) { throw "gcloud $($args -join ' ') failed (exit $LASTEXITCODE)" }
}

function Get-ServiceUrl([string]$Name) {
  # Cloud Run's fixed address: https://<service>-<project number>.<region>.run.app
  "https://aivorah-$Name-service-$script:ProjectNumber.$Region.run.app"
}

function Read-DotEnv([string]$Path) {
  $vars = [ordered]@{}
  foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
    $t = $line.Trim()
    if ($t -eq '' -or $t.StartsWith('#')) { continue }
    if ($t.StartsWith('export ')) { $t = $t.Substring(7).TrimStart() }
    $eq = $t.IndexOf('=')
    if ($eq -lt 1) { Write-Warning "  skipped a line without KEY=VALUE in $Path"; continue }
    $key = $t.Substring(0, $eq).Trim()
    $value = $t.Substring($eq + 1).Trim()
    if ($value.Length -ge 2 -and $value[0] -eq '"' -and $value[-1] -eq '"') {
      $value = $value.Substring(1, $value.Length - 2) -replace '\\n', "`n"
    } elseif ($value.Length -ge 2 -and $value[0] -eq "'" -and $value[-1] -eq "'") {
      $value = $value.Substring(1, $value.Length - 2)
    }
    if ($value -eq '') { continue }  # blank template lines: let the code's own default apply
    $vars[$key] = $value
  }
  $vars
}

function Write-EnvYaml($Vars, [string]$Path) {
  # A JSON string is a valid YAML double-quoted value, so any character is safe.
  $lines = foreach ($k in $Vars.Keys) { "${k}: $(ConvertTo-Json ([string]$Vars[$k]) -Compress)" }
  [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object Text.UTF8Encoding $false))
}

function Test-Health([string]$Url) {
  try {
    $r = Invoke-WebRequest -Uri "$Url/health" -UseBasicParsing -TimeoutSec 90
    return "$($r.StatusCode)"
  } catch {
    if ($_.Exception.Response) { return "$([int]$_.Exception.Response.StatusCode)" }
    return 'no answer'
  }
}

if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
  throw 'gcloud is not installed. Install the Google Cloud CLI, run "gcloud auth login", then try again.'
}

$script:ProjectNumber = (& gcloud projects describe $ProjectId --format 'value(projectNumber)').Trim()
if ($LASTEXITCODE -ne 0 -or -not $script:ProjectNumber) {
  throw "Could not read project '$ProjectId'. Check the project ID and that you ran 'gcloud auth login'."
}
Write-Host "Project $ProjectId (number $script:ProjectNumber), region $Region"

if ($Setup) {
  Write-Host 'Switching on Cloud Run, Cloud Build and Artifact Registry...'
  Invoke-Gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com --project $ProjectId
  # Source deploys build with the Compute Engine default service account; it needs this role.
  Invoke-Gcloud projects add-iam-policy-binding $ProjectId `
    --member "serviceAccount:$script:ProjectNumber-compute@developer.gserviceaccount.com" `
    --role roles/run.builder --condition None --quiet | Out-Null
  Write-Host 'Setup done.'
  if (-not $Services -and -not $CheckOnly) { Write-Host 'Run again without -Setup to deploy.'; return }
}

$selected = $AllServices
if ($Services) {
  $wanted = $Services | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() -replace '^aivorah-', '' -replace '-service$', '' } | Where-Object { $_ }
  $unknown = $wanted | Where-Object { $_ -notin $AllServices.Name }
  if ($unknown) { throw "Unknown service(s): $($unknown -join ', '). Known: $($AllServices.Name -join ', ')" }
  $selected = @($AllServices | Where-Object { $_.Name -in $wanted })
}
if ($Branch -and $selected.Count -ne 1) { throw '-Branch only works together with exactly one -Services name.' }

# Addresses services use to call each other. Set on every service so no old
# Render default in the code is ever used.
$ServiceLinks = [ordered]@{
  AUTH_SERVICE_URL           = Get-ServiceUrl 'auth'
  AI_COACH_SERVICE_URL       = Get-ServiceUrl 'ai-coach'
  LEARNING_PATHS_SERVICE_URL = Get-ServiceUrl 'learning-paths'
  LEARNING_PATHS_SERVER_URL  = Get-ServiceUrl 'learning-paths'
  WORLD_AND_YOU_SERVICE_URL  = Get-ServiceUrl 'world-and-you'
}

$results = @()
$work = Join-Path ([IO.Path]::GetTempPath()) 'aivorah-cloud-run'
New-Item -ItemType Directory -Force -Path $work | Out-Null

foreach ($svc in $selected) {
  $name = "aivorah-$($svc.Name)-service"
  $url = Get-ServiceUrl $svc.Name
  if ($CheckOnly) {
    $results += [pscustomobject]@{ Service = $name; Deploy = '-'; Health = (Test-Health $url); Url = $url }
    continue
  }

  Write-Host ''
  Write-Host "=== $name"
  $deploy = 'failed'
  $yaml = Join-Path $work "$name.env.yaml"
  try {
    $envFile = Join-Path $EnvDir "$name.env"
    if (-not (Test-Path -LiteralPath $envFile)) {
      throw "No environment file at $envFile. Copy this service's variables from Render (service -> Environment) into it first."
    }

    $repo = if ($svc.Repo) { $svc.Repo } else { $name }
    $remote = "https://github.com/$GitHubOwner/$repo.git"
    $ref = $Branch
    if (-not $ref) {
      $head = (& git ls-remote --symref $remote HEAD) | Select-String '^ref: refs/heads/(\S+)\s+HEAD' | Select-Object -First 1
      if ($LASTEXITCODE -ne 0 -or -not $head) { throw "Could not reach $remote (check your GitHub sign-in)." }
      $ref = $head.Matches[0].Groups[1].Value
    }
    $src = Join-Path $work $name
    if (Test-Path -LiteralPath $src) { Remove-Item -LiteralPath $src -Recurse -Force }
    & git clone --quiet --depth 1 --branch $ref $remote $src
    if ($LASTEXITCODE -ne 0) { throw "git clone of $remote ($ref) failed." }
    $commit = (& git -C $src rev-parse --short HEAD).Trim()
    Write-Host "  source: $repo @ $ref ($commit)"

    $vars = Read-DotEnv $envFile
    foreach ($k in $ReservedEnv) { if ($vars.Contains($k)) { $vars.Remove($k) } }
    foreach ($k in $ServiceLinks.Keys) { $vars[$k] = $ServiceLinks[$k] }
    $example = Join-Path $src '.env.example'
    if (Test-Path -LiteralPath $example) {
      $expected = Get-Content -LiteralPath $example | Where-Object { $_ -match '^\s*([A-Z0-9_]+)\s*=' } | ForEach-Object { $Matches[1] }
      $missing = $expected | Where-Object { -not $vars.Contains($_) -and $_ -notin $ReservedEnv }
      if ($missing) { Write-Warning "  not in $name.env (fine if optional): $($missing -join ', ')" }
    }
    Write-EnvYaml $vars $yaml

    $flags = @(
      'run', 'deploy', $name, '--source', $src, '--project', $ProjectId, '--region', $Region,
      '--allow-unauthenticated', '--env-vars-file', $yaml,
      '--memory', $(if ($svc.Memory) { $svc.Memory } else { '512Mi' }),
      '--cpu', $(if ($svc.Cpu) { $svc.Cpu } else { '1' }),
      '--timeout', $(if ($svc.Timeout) { $svc.Timeout } else { 300 }),
      '--min-instances', '0',
      '--max-instances', $(if ($svc.MaxInstances) { $svc.MaxInstances } else { 5 }),
      '--labels', "app=aivorah,commit=$commit",
      '--quiet'
    )
    if ($svc.Concurrency) { $flags += @('--concurrency', $svc.Concurrency) }
    if ($svc.NoThrottle) { $flags += '--no-cpu-throttling' }
    if ($svc.SessionAffinity) { $flags += '--session-affinity' }
    Invoke-Gcloud @flags
    $deploy = "ok ($commit)"
  } catch {
    Write-Warning "  $($_.Exception.Message)"
  } finally {
    # The YAML holds secrets: never leave it behind.
    if (Test-Path -LiteralPath $yaml) { Remove-Item -LiteralPath $yaml -Force }
  }
  $health = if ($deploy -like 'ok*') { Test-Health $url } else { '-' }
  $results += [pscustomobject]@{ Service = $name; Deploy = $deploy; Health = $health; Url = $url }
}

Write-Host ''
$results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$bad = @($results | Where-Object { $_.Health -ne '200' })
if ($bad.Count -eq 0) {
  Write-Host 'All services answer /health.'
  Write-Host "Frontend: set EXPO_PUBLIC_GCP_PROJECT_NUMBER=$script:ProjectNumber in Vercel (Production), then redeploy."
  if ($Region -ne 'asia-south1') { Write-Host "Also set EXPO_PUBLIC_GCP_REGION=$Region." }
} else {
  Write-Warning "$($bad.Count) service(s) not healthy: $($bad.Service -join ', '). Logs: Cloud Run -> service -> Logs."
  exit 1
}
