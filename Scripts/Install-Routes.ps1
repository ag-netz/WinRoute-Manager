
# ============================================================
# Install-Routes.ps1
# Windows Static Route Manager
# SchemaVersion: 2
# Compatible: Windows 11 / Windows PowerShell 5.1+
# ============================================================

#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\RouteManager.Common.ps1"

# ------------------------------------------------------------
# Initialize
# ------------------------------------------------------------

Write-SRLog "========== INSTALL START =========="

Write-Host ""
Write-Host "STATIC ROUTE MANAGER - INSTALL"
Write-Host ""

$totalProcessed = 0
$totalAdded = 0
$totalAlreadyInstalled = 0
$totalSkipped = 0
$totalFailed = 0
$totalGateways = 0
$totalGatewaysProcessed = 0
$totalRemoved = 0

$mutex = $null
$lockTaken = $false

try {
    # --------------------------------------------------------
    # Acquire global manager lock
    # --------------------------------------------------------

    $mutex = New-Object System.Threading.Mutex(
        $false,
        "Global\StaticRouteManager"
    )

    try {
        $lockTaken = $mutex.WaitOne(
            [TimeSpan]::FromSeconds(30)
        )

        if (-not $lockTaken) {
            throw "Timed out waiting for route manager mutex after 30 seconds."
        }
    }
    catch [System.Threading.AbandonedMutexException] {
        # Previous process terminated while holding the mutex.
        # The current process now owns the mutex.
        $lockTaken = $true

        Write-SRLog "Previous manager process abandoned the mutex. Continuing." "WARN"
    }

    if (-not $lockTaken) {
        throw "Unable to acquire route manager mutex."
    }

    Write-SRLog "Manager lock acquired."

    # --------------------------------------------------------
    # Load state and all gateway configurations
    # --------------------------------------------------------

    $state = Get-SRState

    $gateways = @(Get-SRGateways)

    $totalGateways = $gateways.Count

    $configuredGatewayIds = @(
        $gateways | ForEach-Object { $_.GatewayId }
    )

    Write-SRLog (
        "Gateway configurations loaded: {0}" -f $gateways.Count
    )

    
    # --------------------------------------------------------
    # Cleanup gateways that no longer exist in configuration
    # --------------------------------------------------------

    $knownGatewayIds = @(
        @($state.Gateways | ForEach-Object { $_.GatewayId }) +
        @($state.Routes | ForEach-Object { $_.GatewayId }) |
        Sort-Object -Unique
    )

    foreach ($gatewayId in $knownGatewayIds) {

        if ($gatewayId -in $configuredGatewayIds) {
            continue
        }

        Write-Host ""
        Write-Host "--------------------------------------------"
        Write-Host "Removed configuration: $gatewayId"
        Write-Host "Cleaning previously managed routes..."
        Write-Host "--------------------------------------------"

        Write-SRLog (
            "Configuration no longer exists. Cleaning gateway: {0}" -f
            $gatewayId
        ) "WARN"

        try {
            # Count managed routes before cleanup.
            $managedBefore = @(
                $state.Routes |
                Where-Object {
                    $_.GatewayId -eq $gatewayId
                }
            )

            $state = Remove-SRGatewayRoutes `
                -GatewayId $gatewayId `
                -State $state

            $remaining = @(
                $state.Routes |
                Where-Object {
                    $_.GatewayId -eq $gatewayId
                }
            )

            # Count entries successfully removed from managed state.
            $removedThisGateway = $managedBefore.Count - $remaining.Count

            if ($removedThisGateway -gt 0) {
                $totalRemoved += $removedThisGateway
            }

            if ($remaining.Count -eq 0) {

                $state.Gateways = @(
                    $state.Gateways |
                    Where-Object {
                        $_.GatewayId -ne $gatewayId
                    }
                )

                Save-SRState -State $state

                Write-SRLog (
                    "Removed obsolete gateway state: {0}. RoutesRemoved={1}" -f
                    $gatewayId,
                    $removedThisGateway
                )
            }
            else {
                Write-SRLog (
                    "Obsolete gateway still has managed routes requiring cleanup: {0}" -f
                    $gatewayId
                ) "ERROR"

                $totalFailed++
            }
        }
        catch {
            Write-SRLog (
                "Obsolete gateway cleanup failed: {0}: {1}" -f
                $gatewayId,
                $_.Exception.Message
            ) "ERROR"

            $totalFailed++
        }
    }


    # --------------------------------------------------------
    # Process configured gateways
    # --------------------------------------------------------

    foreach ($gateway in $gateways) {

        $totalGatewaysProcessed++

        Write-Host ""
        Write-Host "--------------------------------------------"
        Write-Host "Gateway : $($gateway.Name)"
        Write-Host "Type    : $($gateway.Type)"
        Write-Host "Enabled : $($gateway.Enabled)"
        Write-Host "--------------------------------------------"

        Write-SRLog (
            "Processing gateway: {0} ({1})" -f
            $gateway.Name,
            $gateway.GatewayId
        )

        
        # ----------------------------------------------------
        # Disabled gateway
        # ----------------------------------------------------

        if (-not $gateway.Enabled) {

            Write-SRLog (
                "Gateway disabled. Cleaning managed routes: {0}" -f
                $gateway.Name
            ) "WARN"

            try {
                $state = Update-SRGatewayState `
                    -State $state `
                    -Gateway $gateway `
                    -Interface $null `
                    -Status "DOWN"

                # Count managed entries before cleanup.
                $managedBefore = @(
                    $state.Routes |
                    Where-Object {
                        $_.GatewayId -eq $gateway.GatewayId
                    }
                )

                $state = Remove-SRGatewayRoutes `
                    -GatewayId $gateway.GatewayId `
                    -State $state

                $remaining = @(
                    $state.Routes |
                    Where-Object {
                        $_.GatewayId -eq $gateway.GatewayId
                    }
                )

                # Count entries successfully removed from managed state.
                $removedThisGateway = $managedBefore.Count - $remaining.Count

                if ($removedThisGateway -gt 0) {
                    $totalRemoved += $removedThisGateway
                }

                if ($remaining.Count -gt 0) {
                    $totalFailed++

                    Write-SRLog (
                        "Disabled gateway still has managed routes: {0}" -f
                        $gateway.Name
                    ) "ERROR"
                }
                else {
                    Write-SRLog (
                        "Disabled gateway cleanup completed: {0}. Removed={1}" -f
                        $gateway.Name,
                        $removedThisGateway
                    )
                }

                Save-SRState -State $state
            }
            catch {
                $totalFailed++

                Write-SRLog (
                    "Disabled gateway cleanup failed: {0}: {1}" -f
                    $gateway.Name,
                    $_.Exception.Message
                ) "ERROR"
            }

            continue
        }


        # ----------------------------------------------------
        # Detect interface
        # ----------------------------------------------------

        try {
            $interface = Get-SRInterface -Gateway $gateway
        }
        catch {
            $interface = $null

            Write-SRLog (
                "Interface detection error for {0}: {1}" -f
                $gateway.Name,
                $_.Exception.Message
            ) "ERROR"
        }

        if (-not $interface) {

            Write-SRLog (
                "Interface unavailable: {0}" -f
                $gateway.InterfaceAlias
            ) "WARN"

            try {
                $state = Update-SRGatewayState `
                    -State $state `
                    -Gateway $gateway `
                    -Interface $null `
                    -Status "DOWN"

                $state = Remove-SRGatewayRoutes `
                    -GatewayId $gateway.GatewayId `
                    -State $state

                $remaining = @(
                    $state.Routes |
                    Where-Object {
                        $_.GatewayId -eq $gateway.GatewayId
                    }
                )

                if ($remaining.Count -gt 0) {
                    $totalFailed++

                    Write-SRLog (
                        "Gateway is DOWN but some managed routes remain: {0}" -f
                        $gateway.Name
                    ) "ERROR"
                }
                else {
                    Write-SRLog (
                        "Gateway DOWN cleanup completed: {0}" -f
                        $gateway.Name
                    )
                }

                Save-SRState -State $state
            }
            catch {
                $totalFailed++

                Write-SRLog (
                    "Gateway DOWN cleanup failed: {0}: {1}" -f
                    $gateway.Name,
                    $_.Exception.Message
                ) "ERROR"
            }

            $totalSkipped++
            continue
        }

        # ----------------------------------------------------
        # Update gateway state
        # ----------------------------------------------------

        Write-SRLog (
            "Interface detected: {0}, ifIndex={1}, IPv4={2}" -f
            $interface.InterfaceAlias,
            $interface.InterfaceIndex,
            $interface.IPv4Address
        )

        $state = Update-SRGatewayState `
            -State $state `
            -Gateway $gateway `
            -Interface $interface `
            -Status "UP"

        Save-SRState -State $state

        # ----------------------------------------------------
        # Load route definitions
        # ----------------------------------------------------

        try {
            $routes = @(Get-SRRouteDefinitions -Gateway $gateway)

            Write-SRLog (
                "Routes loaded for {0}: {1}" -f
                $gateway.Name,
                $routes.Count
            )
        }
        catch {
            $totalFailed++

            Write-SRLog (
                "Unable to load routes for {0}: {1}" -f
                $gateway.Name,
                $_.Exception.Message
            ) "ERROR"

            Save-SRState -State $state
            continue
        }


        # ----------------------------------------------------
        # Install / reconcile routes
        # ----------------------------------------------------

        foreach ($route in $routes) {

            $totalProcessed++

            $managedId = Get-SRManagedId `
                -GatewayId $gateway.GatewayId `
                -DestinationPrefix $route.DestinationPrefix `
                -NextHop $gateway.Gateway `
                -InterfaceIndex ([int]$interface.InterfaceIndex)


            # Find the existing route using the current ManagedId.
            # Routes from previous interfaces are handled by Add-SRRoute.
            $previousEntry = @(
                $state.Routes |
                Where-Object {
                    $_.ManagedId -eq $managedId
                }
            ) | Select-Object -First 1

            # Verify whether the current route was actually installed
            # before reconciliation.
            $wasActuallyInstalled = $false

            if (
                $null -ne $previousEntry -and
                $previousEntry.Status -eq "Installed"
            ) {
                $previousStores = @($previousEntry.PolicyStores)

                if ($previousStores.Count -gt 0) {
                    $wasActuallyInstalled = $true

                    foreach ($store in $previousStores) {
                        if (
                            @(Get-SRRouteMatches `
                                -Entry $previousEntry `
                                -PolicyStore $store).Count -eq 0
                        ) {
                            $wasActuallyInstalled = $false
                            break
                        }
                    }
                }
            }


            try {
                $state = Add-SRRoute `
                    -Gateway $gateway `
                    -Route $route `
                    -Interface $interface `
                    -State $state

                # Detect previous interface routes that could not be removed.
                $cleanupFailures = @(
                    $state.Routes |
                    Where-Object {
                        $_.GatewayId -eq $gateway.GatewayId -and
                        $_.DestinationPrefix -eq $route.DestinationPrefix -and
                        $_.ManagedId -ne $managedId -and
                        $_.Status -eq "Removing"
                    }
                )

                if ($cleanupFailures.Count -gt 0) {

                    $totalFailed++

                    Write-SRLog (
                        "Previous route cleanup incomplete: {0}. Remaining entries={1}" -f
                        $route.DestinationPrefix,
                        $cleanupFailures.Count
                    ) "ERROR"
                }

                $currentEntry = @(
                    $state.Routes |
                    Where-Object { $_.ManagedId -eq $managedId }
                ) | Select-Object -First 1

                if ($null -ne $currentEntry) {

                    if ($currentEntry.Status -eq "Installed") {

                        if ($wasActuallyInstalled) {
                            $totalAlreadyInstalled++

                            Write-SRLog (
                                "Route already installed and verified: {0}" -f
                                $route.DestinationPrefix
                            )
                        }
                        else {
                            $totalAdded++

                            Write-SRLog (
                                "Route installed and verified: {0}" -f
                                $route.DestinationPrefix
                            )
                        }
                    }
                    else {
                        $totalFailed++

                        Write-SRLog (
                            "Route installation incomplete: {0}, Status={1}" -f
                            $route.DestinationPrefix,
                            $currentEntry.Status
                        ) "ERROR"
                    }
                }
                else {

                    # No managed state entry.
                    # Determine whether an unmanaged route exists.
                    $candidate = [PSCustomObject]@{
                        DestinationPrefix = $route.DestinationPrefix
                        NextHop            = [string]$gateway.Gateway
                        InterfaceIndex     = [int]$interface.InterfaceIndex
                    }

                    $unmanagedExists = $false
                    $expectedStores = @(Get-SRRoutePolicyStores -Gateway $gateway)

                    foreach ($store in $expectedStores) {
                        if (
                            @(Get-SRRouteMatches `
                                -Entry $candidate `
                                -PolicyStore $store `
                                -IgnoreMetric).Count -gt 0
                        ) {
                            $unmanagedExists = $true
                            break
                        }
                    }

                    if ($unmanagedExists) {
                        $totalSkipped++

                        Write-SRLog (
                            "Route skipped because an unmanaged route already exists: {0}" -f
                            $route.DestinationPrefix
                        ) "WARN"
                    }
                    else {
                        $totalFailed++

                        Write-SRLog (
                            "Route failed without a remaining managed or unmanaged route: {0}" -f
                            $route.DestinationPrefix
                        ) "ERROR"
                    }
                }
            }
            catch {
                $totalFailed++

                Write-SRLog (
                    "Route processing error: {0}: {1}" -f
                    $route.DestinationPrefix,
                    $_.Exception.Message
                ) "ERROR"
            }

            # Save after every route.
            try {
                Save-SRState -State $state
            }
            catch {
                Write-SRLog (
                    "State save failed after route {0}: {1}" -f
                    $route.DestinationPrefix,
                    $_.Exception.Message
                ) "ERROR"

                throw
            }
        }


        # ----------------------------------------------------
        # Cleanup stale managed routes
        # ----------------------------------------------------

        $configuredPrefixes = @(
            $routes |
            ForEach-Object {
                $_.DestinationPrefix
            }
        )

        $staleEntries = @(
            $state.Routes |
            Where-Object {
                $_.GatewayId -eq $gateway.GatewayId -and
                $_.DestinationPrefix -notin $configuredPrefixes
            }
        )

        foreach ($staleEntry in $staleEntries) {

            Write-SRLog (
                "Stale managed route detected: {0}, Gateway={1}" -f
                $staleEntry.DestinationPrefix,
                $gateway.GatewayId
            ) "WARN"

            try {
                $removed = Remove-SRRouteEntry -Entry $staleEntry

                if ($removed) {

                    $state.Routes = @(
                        $state.Routes |
                        Where-Object {
                            $_.ManagedId -ne $staleEntry.ManagedId
                        }
                    )

                    $totalRemoved++

                    Write-SRLog (
                        "Stale route removed successfully: {0}, Gateway={1}" -f
                        $staleEntry.DestinationPrefix,
                        $gateway.GatewayId
                    )
                }
                else {

                    $staleEntry.Status = "Removing"
                    $staleEntry.UpdatedAt = (Get-Date).ToString("o")

                    $totalFailed++

                    Write-SRLog (
                        "Unable to remove stale route: {0}, Gateway={1}. Ownership record retained." -f
                        $staleEntry.DestinationPrefix,
                        $gateway.GatewayId
                    ) "ERROR"
                }
            }
            catch {

                $staleEntry.Status = "Removing"
                $staleEntry.UpdatedAt = (Get-Date).ToString("o")

                $totalFailed++

                Write-SRLog (
                    "Stale route cleanup error: {0}, Gateway={1}: {2}" -f
                    $staleEntry.DestinationPrefix,
                    $gateway.GatewayId,
                    $_.Exception.Message
                ) "ERROR"
            }

            Save-SRState -State $state
        }


        # ----------------------------------------------------
        # Save after gateway
        # ----------------------------------------------------

        Save-SRState -State $state

        Write-SRLog (
            "Gateway completed: {0}" -f $gateway.Name
        )
    }

    # --------------------------------------------------------
    # Final state save
    # --------------------------------------------------------

    Save-SRState -State $state

    Write-SRLog "========== INSTALL COMPLETE =========="
}
catch {
    $totalFailed++

    Write-SRLog (
        "INSTALL ABORTED: {0}" -f
        $_.Exception.Message
    ) "ERROR"
}
finally {
    # --------------------------------------------------------
    # Release manager lock
    # --------------------------------------------------------

    if ($lockTaken -and $null -ne $mutex) {
        try {
            $mutex.ReleaseMutex()
            Write-SRLog "Manager lock released."
        }
        catch {
            Write-SRLog (
                "Unable to release manager mutex: {0}" -f
                $_.Exception.Message
            ) "ERROR"
        }
    }

    if ($null -ne $mutex) {
        $mutex.Dispose()
    }
}



# ------------------------------------------------------------
# Final summary
# ------------------------------------------------------------

$finalState = $null

try {
    $finalState = Get-SRState
}
catch {
    $totalFailed++

    Write-SRLog (
        "Unable to read final state: {0}" -f
        $_.Exception.Message
    ) "ERROR"
}

Write-Host ""
Write-Host "================================================"
Write-Host "                 INSTALL SUMMARY"
Write-Host "================================================"

Write-Host "Gateways Configured : $totalGateways"
Write-Host "Gateways Processed  : $totalGatewaysProcessed"
Write-Host "Routes Processed    : $totalProcessed"
Write-Host "Routes Added        : $totalAdded" -ForegroundColor Green
Write-Host "Already Installed   : $totalAlreadyInstalled" -ForegroundColor Cyan
Write-Host "Routes Skipped      : $totalSkipped" -ForegroundColor Yellow
Write-Host "Routes Removed      : $totalRemoved" -ForegroundColor Green
Write-Host "Routes Failed       : $totalFailed" -ForegroundColor Red

if ($null -ne $finalState) {
    Write-Host "Managed Routes      : $(@($finalState.Routes).Count)"
    Write-Host "Gateway Records     : $(@($finalState.Gateways).Count)"
}
else {
    Write-Host "Managed State       : Unable to read" -ForegroundColor Red
}

Write-Host "================================================"

if ($totalFailed -gt 0) {
    Write-Host ""
    Write-Host "INSTALL COMPLETED WITH ERRORS." -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "INSTALL COMPLETED SUCCESSFULLY." -ForegroundColor Green
exit 0

