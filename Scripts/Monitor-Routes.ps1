
# ============================================================
# Monitor-Routes.ps1
# Windows Static Route Manager
# SchemaVersion: 2
# Compatible: Windows 11 / PowerShell 5.1+
# ============================================================

#Requires -RunAsAdministrator

param(
    [ValidateRange(1, 3600)]
    [int]$MonitorIntervalSeconds = 5,

    [switch]$ShowConsole
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\RouteManager.Common.ps1"

# ------------------------------------------------------------
# Initialize console mode
# ------------------------------------------------------------

$script:MonitorNoConsole = -not $ShowConsole

# ------------------------------------------------------------
# Monitor-specific logging wrapper
# ------------------------------------------------------------

function Write-MonitorLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO"
    )

    Write-SRLog `
        -Message $Message `
        -Level $Level `
        -NoConsole:$script:MonitorNoConsole
}

# ------------------------------------------------------------
# Initialize mutexes
# ------------------------------------------------------------

$monitorMutex = $null
$monitorLockTaken = $false

Write-Host ""
Write-Host "STATIC ROUTE MONITOR"
Write-Host "Interval: $MonitorIntervalSeconds seconds"

if ($ShowConsole) {
    Write-Host "Console Output: Enabled"
}
else {
    Write-Host "Console Output: Disabled (use -ShowConsole to enable)"
}

Write-Host ""
Write-Host "Usage:"
Write-Host "  Default interval : 5 seconds"
Write-Host "  Custom interval  : -MonitorIntervalSeconds <seconds>"
Write-Host "  Show console     : -ShowConsole"
Write-Host "  Combine options  : -MonitorIntervalSeconds 10 -ShowConsole"
Write-Host ""
Write-Host "Press CTRL+C to stop."
Write-Host ""

try {

    # --------------------------------------------------------
    # Prevent multiple Monitor processes
    # --------------------------------------------------------

    $monitorMutex = New-Object System.Threading.Mutex(
        $false,
        "Global\StaticRouteMonitor"
    )

    try {
        $monitorLockTaken = $monitorMutex.WaitOne(0)
    }
    catch [System.Threading.AbandonedMutexException] {
        $monitorLockTaken = $true

        Write-MonitorLog `
            "Recovered abandoned monitor lock." `
            "WARN"
    }

    if (-not $monitorLockTaken) {
        throw "Another Monitor-Routes process is already running."
    }

    Write-MonitorLog "========== MONITOR START =========="

    # --------------------------------------------------------
    # Main monitoring loop
    # --------------------------------------------------------

    while ($true) {

        $managerMutex = $null
        $managerLockTaken = $false

        try {

            # ------------------------------------------------
            # Acquire shared manager mutex for this cycle only
            # ------------------------------------------------

            $managerMutex = New-Object System.Threading.Mutex(
                $false,
                "Global\StaticRouteManager"
            )

            try {
                $managerLockTaken = $managerMutex.WaitOne(0)
            }
            catch [System.Threading.AbandonedMutexException] {
                $managerLockTaken = $true

                Write-MonitorLog `
                    "Recovered abandoned manager lock." `
                    "WARN"
            }

            if (-not $managerLockTaken) {

                Write-MonitorLog `
                    "Manager is busy. Monitoring cycle skipped." `
                    "WARN"

            }
            else {

                # --------------------------------------------
                # Load latest state and gateway configurations
                # --------------------------------------------

                $state = Get-SRState
                $gateways = @(Get-SRGateways)

                Write-MonitorLog (
                    "Monitoring cycle started. Gateways={0}" -f
                    $gateways.Count
                )

                foreach ($gateway in $gateways) {

                    try {

                        Write-MonitorLog (
                            "Checking gateway: {0} ({1})" -f
                            $gateway.Name,
                            $gateway.GatewayId
                        )

                        # ------------------------------------
                        # Disabled gateway
                        # ------------------------------------

                        if (-not $gateway.Enabled) {

                            Write-MonitorLog (
                                "Gateway disabled. Cleaning managed routes: {0}" -f
                                $gateway.Name
                            ) "WARN"

                            $state = Update-SRGatewayState `
                                -State $state `
                                -Gateway $gateway `
                                -Interface $null `
                                -Status "DOWN"

                            $state = Remove-SRGatewayRoutes `
                                -GatewayId $gateway.GatewayId `
                                -State $state

                            Save-SRState -State $state

                            continue
                        }

                        # ------------------------------------
                        # Monitoring disabled for this gateway
                        # ------------------------------------

                        if (-not $gateway.Monitor.Enabled) {
                            continue
                        }

                        # ------------------------------------
                        # Detect interface
                        # ------------------------------------

                        $interface = Get-SRInterface -Gateway $gateway

                        # ------------------------------------
                        # Gateway DOWN
                        # ------------------------------------

                        if ($null -eq $interface) {

                            Write-MonitorLog (
                                "Gateway DOWN: {0}" -f
                                $gateway.Name
                            ) "WARN"

                            $state = Update-SRGatewayState `
                                -State $state `
                                -Gateway $gateway `
                                -Interface $null `
                                -Status "DOWN"

                            $state = Remove-SRGatewayRoutes `
                                -GatewayId $gateway.GatewayId `
                                -State $state

                            Save-SRState -State $state

                            continue
                        }

                        # ------------------------------------
                        # Gateway UP
                        # ------------------------------------

                        Write-MonitorLog (
                            "Gateway UP: {0}, IF={1}, IPv4={2}" -f
                            $gateway.Name,
                            $interface.InterfaceIndex,
                            $interface.IPv4Address
                        )

                        $state = Update-SRGatewayState `
                            -State $state `
                            -Gateway $gateway `
                            -Interface $interface `
                            -Status "UP"

                        Save-SRState -State $state

                        # ------------------------------------
                        # Load route definitions
                        # ------------------------------------

                        # Do not perform stale-route cleanup if
                        # the route configuration cannot be read.

                        $routes = @(
                            Get-SRRouteDefinitions -Gateway $gateway
                        )

                        Write-MonitorLog (
                            "Routes loaded: {0}, Gateway={1}" -f
                            $routes.Count,
                            $gateway.Name
                        )

                        # ------------------------------------
                        # Install / reconcile desired routes
                        # ------------------------------------

                        foreach ($route in $routes) {

                            try {

                                $managedId = Get-SRManagedId `
                                    -GatewayId $gateway.GatewayId `
                                    -DestinationPrefix $route.DestinationPrefix `
                                    -NextHop $gateway.Gateway `
                                    -InterfaceIndex ([int]$interface.InterfaceIndex)

                                $state = Add-SRRoute `
                                    -Gateway $gateway `
                                    -Route $route `
                                    -Interface $interface `
                                    -State $state

                                # Detect previous interface routes
                                # that could not be removed.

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

                                    Write-MonitorLog (
                                        "Monitor: Previous route cleanup incomplete: {0}. Remaining entries={1}" -f
                                        $route.DestinationPrefix,
                                        $cleanupFailures.Count
                                    ) "ERROR"
                                }

                                # Detect incomplete current route.

                                $currentEntry = @(
                                    $state.Routes |
                                    Where-Object {
                                        $_.ManagedId -eq $managedId
                                    }
                                ) | Select-Object -First 1

                                if (
                                    $null -eq $currentEntry -or
                                    $currentEntry.Status -ne "Installed"
                                ) {
                                    $currentStatus = if ($null -eq $currentEntry) {
                                        "Missing"
                                    }
                                    else {
                                        $currentEntry.Status
                                    }

                                    Write-MonitorLog (
                                        "Monitor: Route reconciliation incomplete: {0}, Status={1}" -f
                                        $route.DestinationPrefix,
                                        $currentStatus
                                    ) "ERROR"
                                }

                                Save-SRState -State $state

                            }
                            catch {

                                Write-MonitorLog (
                                    "Route monitor failed: {0}: {1}" -f
                                    $route.DestinationPrefix,
                                    $_.Exception.Message
                                ) "ERROR"
                            }
                        }

                        # ------------------------------------
                        # Remove routes no longer in CSV
                        # ------------------------------------

                        $desiredPrefixes = @(
                            $routes |
                            ForEach-Object {
                                $_.DestinationPrefix
                            }
                        )

                        $staleEntries = @(
                            $state.Routes |
                            Where-Object {
                                $_.GatewayId -eq $gateway.GatewayId -and
                                $_.DestinationPrefix -notin $desiredPrefixes
                            }
                        )

                        foreach ($staleEntry in $staleEntries) {

                            try {

                                Write-MonitorLog (
                                    "Removing obsolete managed route: {0}" -f
                                    $staleEntry.DestinationPrefix
                                ) "WARN"

                                $removed = Remove-SRRouteEntry `
                                    -Entry $staleEntry

                                if (-not $removed) {

                                    $staleEntry.Status = "Removing"
                                    $staleEntry.UpdatedAt = (Get-Date).ToString("o")

                                    Save-SRState -State $state

                                    Write-MonitorLog (
                                        "Unable to remove obsolete route: {0}. Ownership record retained." -f
                                        $staleEntry.DestinationPrefix
                                    ) "ERROR"

                                    continue
                                }

                                $state.Routes = @(
                                    $state.Routes |
                                    Where-Object {
                                        $_.ManagedId -ne $staleEntry.ManagedId
                                    }
                                )

                                Save-SRState -State $state

                                Write-MonitorLog (
                                    "Obsolete route removed: {0}" -f
                                    $staleEntry.DestinationPrefix
                                )
                            }
                            catch {

                                $staleEntry.Status = "Removing"
                                $staleEntry.UpdatedAt = (Get-Date).ToString("o")

                                Write-MonitorLog (
                                    "Unable to remove obsolete route {0}: {1}" -f
                                    $staleEntry.DestinationPrefix,
                                    $_.Exception.Message
                                ) "ERROR"

                                Save-SRState -State $state
                            }
                        }

                        # ------------------------------------
                        # Final gateway save
                        # ------------------------------------

                        Save-SRState -State $state

                        Write-MonitorLog (
                            "Gateway monitoring completed: {0}" -f
                            $gateway.Name
                        )

                    }
                    catch {

                        Write-MonitorLog (
                            "Gateway monitor error: {0}: {1}" -f
                            $gateway.Name,
                            $_.Exception.Message
                        ) "ERROR"
                    }
                }

                # --------------------------------------------
                # End monitoring cycle
                # --------------------------------------------

                Save-SRState -State $state

                Write-MonitorLog "Monitoring cycle completed."
            }
        }
        catch {

            Write-MonitorLog (
                "Monitor cycle error: {0}" -f
                $_.Exception.Message
            ) "ERROR"
        }
        finally {

            # --------------------------------------------
            # Release shared manager mutex
            # --------------------------------------------

            if ($managerLockTaken -and $null -ne $managerMutex) {

                try {
                    $managerMutex.ReleaseMutex()
                }
                catch {
                    Write-MonitorLog (
                        "Unable to release manager mutex: {0}" -f
                        $_.Exception.Message
                    ) "ERROR"
                }
            }

            if ($null -ne $managerMutex) {
                $managerMutex.Dispose()
            }
        }

        # ----------------------------------------------------
        # Wait before next cycle
        # ----------------------------------------------------

        Start-Sleep -Seconds $MonitorIntervalSeconds
    }
}
catch {

    Write-MonitorLog (
        "MONITOR PROCESS ERROR: {0}" -f
        $_.Exception.Message
    ) "ERROR"

    if ($ShowConsole) {
        Write-Host ""
        Write-Host "MONITOR PROCESS FAILED" -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
    }

    throw
}
finally {

    # --------------------------------------------------------
    # Release monitor mutex
    # --------------------------------------------------------

    if ($monitorLockTaken -and $null -ne $monitorMutex) {

        try {
            $monitorMutex.ReleaseMutex()
        }
        catch {
            Write-MonitorLog (
                "Unable to release monitor mutex: {0}" -f
                $_.Exception.Message
            ) "ERROR"
        }
    }

    if ($null -ne $monitorMutex) {
        $monitorMutex.Dispose()
    }

    Write-MonitorLog "========== MONITOR STOP =========="
}
