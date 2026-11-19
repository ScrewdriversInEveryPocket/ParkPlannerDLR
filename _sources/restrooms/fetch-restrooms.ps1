# Saves Disney's restroom feed (one request): the JSON the restroom map page loads itself (since Nov 2026 the page HTML no longer holds the points).
# Every restroom's map point is in its guestServicesData block. Then run parse-restrooms.ps1. Disney's site can't be reached from a cloud sandbox, so run this on a PC.
param([string]$Out = $PSScriptRoot)
$raw = Join-Path $Out 'raw'; New-Item -ItemType Directory -Force $raw | Out-Null
$date = (Get-Date).ToString('yyyy-MM-dd'); $file = Join-Path $raw "restrooms-api-$date.json"
try {
  Invoke-WebRequest -UseBasicParsing -OutFile $file -Headers @{ Accept = 'application/json' } "https://disneyland.disney.go.com/finder/api/v1/explorer-service/details-entity-simple/dlr/restrooms/$date/"
  "Saved $file ($((Get-Item $file).Length) bytes)"
} catch { "FAILED: $($_.Exception.Message)" }
