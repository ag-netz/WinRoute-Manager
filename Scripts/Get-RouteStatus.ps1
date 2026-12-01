
# ============================================================
# Get-RouteStatus.ps1
# Windows Static Route Manager
# Windows 11 / PowerShell 5.1+
# ============================================================

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\RouteManager.Common.ps1"

Write-Host ""
Write-Host "======================================================"
Write-Host "          WINDOWS STATIC ROUTE MANAGER"
Write-Host "                    ROUTE STATUS"
Write-Host "======================================================"
Write-Host ""

# Read managed state
$state = Get-SRState
$entries = @($state.Routes)

if ($entries.Count -eq 0) {
    Write-Host "No managed routes found." -ForegroundColor Yellow
    return
}

# Read current gateway/interface configuration
$gateways = @(Get-SRGateways)

$results = foreach ($entry in $entries) {

    $gateway = @(
        $gateways | Where-Object {
            $_.GatewayId -eq $entry.GatewayId
        }
    ) | Select-Object -First 1

    $activeFound = $false
    $persistentFound = $false
    $currentIfIndex = $null
    $interfaceAvailable = $false
    $storeCheckFailed = $false
    $stateValid = $true

    # PolicyStores recorded in managed state are authoritative.
    # Type is metadata only and must not determine routing behavior.
    $stores = @()

    if (
        $null -eq $entry.PSObject.Properties["PolicyStores"] -or
        $null -eq $entry.PolicyStores
    ) {
        $stateValid = $false
    }
    else {
        $stores = @($entry.PolicyStores)

        if (
            $stores.Count -eq 0 -or
            @($stores | Where-Object {
                $_ -notin @("ActiveStore", "PersistentStore")
            }).Count -gt 0 -or
            @($stores | Select-Object -Unique).Count -ne $stores.Count
        ) {
            $stateValid = $false
        }
    }

    if (-not $stateValid) {
        Write-SRLog (
            "Invalid PolicyStores in managed state: {0}" -f
            $entry.DestinationPrefix
        ) "ERROR"
    }

    # Check current interface
    if ($null -ne $gateway) {

        try {
            $interface = Get-SRInterface -Gateway $gateway

            if ($null -ne $interface) {
                $interfaceAvailable = $true
                $currentIfIndex = [int]$interface.InterfaceIndex
            }
        }
        catch {
            Write-SRLog (
                "Interface check failed: {0}: {1}" -f
                $entry.GatewayId,
                $_.Exception.Message
            ) "ERROR"
        }
    }

    # Check routes only when the recorded store configuration is valid.
    if ($stateValid) {

        foreach ($store in $stores) {

            try {
                $matches = @(
                    Get-SRRouteMatches `
                        -Entry $entry `
                        -PolicyStore $store
                )

                if ($matches.Count -gt 0) {

                    if ($store -eq "ActiveStore") {
                        $activeFound = $true
                    }

                    if ($store -eq "PersistentStore") {
                        $persistentFound = $true
                    }
                }
            }
            catch {
                $storeCheckFailed = $true

                Write-SRLog (
                    "Route check failed: {0} Store={1}: {2}" -f
                    $entry.DestinationPrefix,
                    $store,
                    $_.Exception.Message
                ) "ERROR"
            }
        }
    }

    # Determine status
    if (-not $stateValid) {

        $status = "INVALID_STATE"

    }
    elseif (-not $interfaceAvailable) {

        $status = "GATEWAY_DOWN"

    }
    elseif ($currentIfIndex -ne [int]$entry.InterfaceIndex) {

        $status = "INTERFACE_CHANGED"

    }
    elseif ($storeCheckFailed) {

        $status = "CHECK_ERROR"

    }
    else {

        $foundCount = 0

        if ($stores -contains "ActiveStore" -and $activeFound) {
            $foundCount++
        }

        if ($stores -contains "PersistentStore" -and $persistentFound) {
            $foundCount++
        }

        if ($foundCount -eq $stores.Count) {
            $status = "HEALTHY"
        }
        elseif ($foundCount -gt 0) {
            $status = "PARTIAL"
        }
        else {
            $status = "MISSING"
        }
    }

    [PSCustomObject]@{
        Gateway         = $entry.GatewayName
        Type            = $entry.Type
        Destination     = $entry.DestinationPrefix
        NextHop         = $entry.NextHop
        Interface       = $entry.InterfaceAlias
        StoredIfIndex   = $entry.InterfaceIndex
        CurrentIfIndex  = $currentIfIndex
        ExpectedStores  = ($stores -join ", ")
        ActiveStore     = $activeFound
        PersistentStore = $persistentFound
        Metric          = $entry.Metric
        Status          = $status
    }
}

# Display route results
Write-Host "MANAGED ROUTES"
Write-Host "------------------------------------------------------"

$results |
    Sort-Object Gateway, Destination |
    Format-Table -AutoSize

# Summary counts
$total = @($results).Count

$healthy = @(
    $results | Where-Object Status -eq "HEALTHY"
).Count

$partial = @(
    $results | Where-Object Status -eq "PARTIAL"
).Count

$missing = @(
    $results | Where-Object Status -eq "MISSING"
).Count

$interfaceChanged = @(
    $results | Where-Object Status -eq "INTERFACE_CHANGED"
).Count

$gatewayDown = @(
    $results | Where-Object Status -eq "GATEWAY_DOWN"
).Count

$checkError = @(
    $results | Where-Object Status -eq "CHECK_ERROR"
).Count

$invalidState = @(
    $results | Where-Object Status -eq "INVALID_STATE"
).Count

Write-Host ""
Write-Host "======================================================"
Write-Host "                    SUMMARY"
Write-Host "======================================================"

Write-Host "Total Managed Routes : $total"
Write-Host "HEALTHY              : $healthy" -ForegroundColor Green
Write-Host "PARTIAL              : $partial" -ForegroundColor Yellow
Write-Host "MISSING              : $missing" -ForegroundColor Yellow
Write-Host "INTERFACE CHANGED    : $interfaceChanged" -ForegroundColor Yellow
Write-Host "GATEWAY DOWN         : $gatewayDown" -ForegroundColor Red
Write-Host "CHECK ERROR          : $checkError" -ForegroundColor Red
Write-Host "INVALID STATE        : $invalidState" -ForegroundColor Red

# Type is informational metadata, not routing logic.
Write-Host ""
Write-Host "GATEWAY TYPE BREAKDOWN (METADATA)"

$results |
    Group-Object Type |
    Sort-Object Name |
    ForEach-Object {
        Write-Host ("{0,-20}: {1}" -f $_.Name, $_.Count)
    }

Write-Host "======================================================"

# Export status report
$reportFile = Join-Path $script:BackupPath (
    "route-status-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss")
)

$results |
    Export-Csv $reportFile -NoTypeInformation -Encoding UTF8

Write-Host ""
Write-Host "Status report: $reportFile"
