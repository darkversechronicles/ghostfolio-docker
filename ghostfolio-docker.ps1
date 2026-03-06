 # Ghostfolio on Docker (Windows) - NO COMPOSE - FULL RESET + DEPLOY
# Installs files to: C:\Docker\ghostfolio
# FIXES: P1000 auth loop by removing the existing Postgres volume (old creds)
# URL: http://localhost:3333

$ErrorActionPreference = "Stop"

$BaseDir    = "C:\Docker"
$InstallDir = Join-Path $BaseDir "ghostfolio"
$Port       = 3333

$NetName     = "ghostfolio-net"
$VolPostgres = "ghostfolio-postgres"

$CtnGhostfolio = "ghostfolio"
$CtnPostgres   = "gf-postgres"
$CtnRedis      = "gf-redis"

function New-RandomHex([int]$Bytes = 32) {
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $b = New-Object byte[] $Bytes
  $rng.GetBytes($b)
  ($b | ForEach-Object { $_.ToString("x2") }) -join ""
}
function Write-Section($t) { Write-Host ""; Write-Host "==== $t ====" -ForegroundColor Cyan }

Write-Section "Docker preflight"
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "Docker CLI not found." }
try { docker version | Out-Null } catch { throw "Docker engine not reachable. Start Docker Desktop." }
Write-Host "Docker engine reachable." -ForegroundColor Green

# Clear session env vars
$varsToClear = @(
  "DOCKER_HOST","DOCKER_CONTEXT","DOCKER_TLS_VERIFY","DOCKER_CERT_PATH",
  "HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","NO_PROXY",
  "http_proxy","https_proxy","all_proxy","no_proxy"
)
foreach ($v in $varsToClear) { if (Test-Path "Env:\$v") { Remove-Item "Env:\$v" -ErrorAction SilentlyContinue } }

Write-Section "Create folder C:\Docker\ghostfolio + generate secrets"
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Set-Location $InstallDir

# DB creds (will be applied to a CLEAN database volume)
$POSTGRES_DB       = "ghostfolio-db"
$POSTGRES_USER     = "user"
$POSTGRES_PASSWORD = New-RandomHex 24

$ACCESS_TOKEN_SALT = New-RandomHex 32
$JWT_SECRET_KEY    = New-RandomHex 32

# IMPORTANT: keep DATABASE_URL simple (no & params)
$DATABASE_URL = "postgresql://$POSTGRES_USER`:$POSTGRES_PASSWORD@postgres:5432/$POSTGRES_DB"

@"
POSTGRES_DB=$POSTGRES_DB
POSTGRES_USER=$POSTGRES_USER
POSTGRES_PASSWORD=$POSTGRES_PASSWORD
ACCESS_TOKEN_SALT=$ACCESS_TOKEN_SALT
JWT_SECRET_KEY=$JWT_SECRET_KEY
DATABASE_URL=$DATABASE_URL
"@ | Set-Content -Encoding UTF8 -Path ".\.env"

Write-Host "Install folder: $InstallDir" -ForegroundColor Green
Write-Host ".env written." -ForegroundColor Green

Write-Section "STOP + REMOVE containers (if exist)"
foreach ($name in @($CtnGhostfolio,$CtnPostgres,$CtnRedis)) {
  $exists = docker ps -a --format "{{.Names}}" | Where-Object { $_ -eq $name }
  if ($exists) {
    docker rm -f $name | Out-Null
    Write-Host "Removed container: $name" -ForegroundColor Yellow
  }
}

Write-Section "REMOVE Postgres volume to clear old credentials (IMPORTANT)"
# This is the key fix for your P1000 error.
$volExists = docker volume ls --format "{{.Name}}" | Where-Object { $_ -eq $VolPostgres }
if ($volExists) {
  docker volume rm $VolPostgres | Out-Null
  Write-Host "Removed volume: $VolPostgres (fresh DB will be created)" -ForegroundColor Yellow
} else {
  Write-Host "Volume not found (already clean): $VolPostgres" -ForegroundColor DarkGray
}

Write-Section "Create network + volume"
$netExists = docker network ls --format "{{.Name}}" | Where-Object { $_ -eq $NetName }
if (-not $netExists) { docker network create $NetName | Out-Null; Write-Host "Created network: $NetName" -ForegroundColor Green } else { Write-Host "Network exists: $NetName" -ForegroundColor DarkGray }

docker volume create $VolPostgres | Out-Null
Write-Host "Created volume: $VolPostgres" -ForegroundColor Green

Write-Section "Pull images"
docker pull postgres:15-alpine | Out-Null
docker pull redis:alpine | Out-Null
docker pull ghostfolio/ghostfolio:latest | Out-Null
Write-Host "Images ready." -ForegroundColor Green

Write-Section "Start Postgres (fresh volume => creds will apply)"
docker run -d `
  --name $CtnPostgres `
  --network $NetName `
  --network-alias postgres `
  -e POSTGRES_DB="$POSTGRES_DB" `
  -e POSTGRES_USER="$POSTGRES_USER" `
  -e POSTGRES_PASSWORD="$POSTGRES_PASSWORD" `
  -v "${VolPostgres}:/var/lib/postgresql/data" `
  --restart unless-stopped `
  postgres:15-alpine | Out-Null

Write-Host "Waiting for Postgres..." -ForegroundColor DarkGray
$pgReady = $false
for ($i=1; $i -le 60; $i++) {
  try {
    $out = docker exec $CtnPostgres pg_isready -U $POSTGRES_USER -d $POSTGRES_DB 2>&1
    if ($out -match "accepting connections") { $pgReady = $true; break }
  } catch {}
  Start-Sleep -Seconds 1
}
if (-not $pgReady) { docker logs --tail 200 $CtnPostgres; throw "Postgres did not become ready in time." }
Write-Host "Postgres ready." -ForegroundColor Green

Write-Section "Start Redis (no password)"
docker run -d `
  --name $CtnRedis `
  --network $NetName `
  --network-alias redis `
  --restart unless-stopped `
  redis:alpine redis-server | Out-Null

Start-Sleep -Seconds 2

Write-Section "Test Redis connectivity (PING)"
$pingOut = docker run --rm --network $NetName redis:alpine redis-cli -h redis -p 6379 ping 2>&1
if ($pingOut -notmatch "PONG") { docker logs --tail 200 $CtnRedis; throw "Redis did not respond to PING." }
Write-Host "Redis ready (PONG)." -ForegroundColor Green

Write-Section "Start Ghostfolio (should migrate successfully now)"
docker run -d `
  --name $CtnGhostfolio `
  --network $NetName `
  -p "${Port}:3333" `
  -e DATABASE_URL="$DATABASE_URL" `
  -e POSTGRES_HOST="postgres" `
  -e POSTGRES_PORT="5432" `
  -e POSTGRES_DB="$POSTGRES_DB" `
  -e POSTGRES_USER="$POSTGRES_USER" `
  -e POSTGRES_PASSWORD="$POSTGRES_PASSWORD" `
  -e REDIS_HOST="redis" `
  -e REDIS_PORT="6379" `
  -e ACCESS_TOKEN_SALT="$ACCESS_TOKEN_SALT" `
  -e JWT_SECRET_KEY="$JWT_SECRET_KEY" `
  --restart unless-stopped `
  ghostfolio/ghostfolio:latest | Out-Null

Start-Sleep -Seconds 2

Write-Section "Status"
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

Write-Host ""
Write-Host "✅ Done." -ForegroundColor Green
Write-Host "🌐 Ghostfolio: http://localhost:$Port" -ForegroundColor Green
Write-Host "📁 Install folder: $InstallDir" -ForegroundColor Green
Write-Host ""
Write-Host "If you want to verify migrations: docker logs --tail 200 ghostfolio" -ForegroundColor Yellow 
