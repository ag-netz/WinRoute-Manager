
# ============================================================
# Remove-Routes.ps1
# Windows Static Route Manager
# Windows 11 / PowerShell 5.1+
# ============================================================

#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\RouteManager.Common.ps1"

# ------------------------------------------------------------
# Prevent concurrent execution
# ------------------------------------------------------------

$mutex = $null
$lockTaken = $false

try {

    $mutex = [System.Threading.Mutex]::new(
        $false,
        "Global\StaticRouteManager"
    )

    try {
        $lockTaken = $mutex.WaitOne(0)
    }
    catch [System.Threading.AbandonedMutexException] {
        $lockTaken = $true
        Write-SRLog "Recovered abandoned manager lock." "WARN"
    }

    if (-not $lockTaken) {
        throw "Another Route Manager process is running."
    }

    Write-SRLog "========== REMOVE START =========="

    # --------------------------------------------------------
    # Read managed state
    # --------------------------------------------------------

    $state = Get-SRState

    if ($null -eq $state) {
        throw "Unable to load managed state."
    }

    $entries = @($state.Routes)

    if ($entries.Count -eq 0) {

        Write-SRLog "No managed routes found."

        Write-Host ""
        Write-Host "No managed routes found." -ForegroundColor Yellow

        return
    }

    # --------------------------------------------------------
    # Backup state before removal
    # --------------------------------------------------------

    $backupFile = Join-Path $script:BackupPath (
        "managed-routes-before-remove-{0}.json" -f
        (Get-Date -Format "yyyyMMdd-HHmmss")
    )

    Copy-Item `
        -Path $script:StateFile `
        -Destination $backupFile `
        -Force `
        -ErrorAction Stop

    Write-SRLog "State backup: $backupFile"

    # --------------------------------------------------------
    # Removal counters
    # --------------------------------------------------------

    $cleared = 0
    $failed = 0

    $remaining = [System.Collections.Generic.List[object]]::new()

    # --------------------------------------------------------
    # Remove managed routes
    # --------------------------------------------------------

    foreach ($entry in $entries) {

        Write-SRLog (
            "Removing: {0} Gateway={1} IF={2}" -f
            $entry.DestinationPrefix,
            $entry.GatewayId,
            $entry.InterfaceIndex
        )

        try {

            # Validate ownership metadata
            if ([string]::IsNullOrWhiteSpace([string]$entry.ManagedId)) {
                throw "ManagedId is missing."
            }

            if (@($entry.PolicyStores).Count -eq 0) {
                throw "PolicyStores metadata is missing."
            }

            # Remove only routes recorded in managed state.
            $removed = Remove-SRRouteEntry -Entry $entry

            if (-not $removed) {
                throw "Route removal function reported failure."
            }

            # Verify all recorded PolicyStores are empty.
            $stillExists = $false

            foreach ($store in @($entry.PolicyStores)) {

                $matches = @(
                    Get-SRRouteMatches `
                        -Entry $entry `
                        -PolicyStore $store
                )

                if ($matches.Count -gt 0) {

                    $stillExists = $true

                    Write-SRLog (
                        "Route still exists: {0} Store={1}" -f
                        $entry.DestinationPrefix,
                        $store
                    ) "ERROR"
                }
            }

            if ($stillExists) {
                throw "Route removal verification failed."
            }

            $cleared++

            Write-SRLog (
                "Successfully cleared: {0}" -f
                $entry.DestinationPrefix
            )

        }
        catch {

            $failed++

            # Preserve failed ownership record.
            $entry.Status = "Removing"
            $entry.UpdatedAt = (Get-Date).ToString("o")

            $remaining.Add($entry)

            Write-SRLog (
                "Failed to remove {0}: {1}" -f
                $entry.DestinationPrefix,
                $_.Exception.Message
            ) "ERROR"
        }
    }

    # --------------------------------------------------------
    # Update and save state
    # --------------------------------------------------------

    $state.Routes = @($remaining.ToArray())

    Save-SRState -State $state

    # --------------------------------------------------------
    # Summary
    # --------------------------------------------------------

    Write-SRLog "Entries cleared: $cleared"
    Write-SRLog "Failed entries: $failed"
    Write-SRLog "Remaining managed entries: $($remaining.Count)"

    Write-SRLog "========== REMOVE COMPLETE =========="

    Write-Host ""
    Write-Host "================================================"
    Write-Host "                  REMOVE SUMMARY"
    Write-Host "================================================"

    Write-Host "Initial entries     : $($entries.Count)"
    Write-Host "Successfully cleared: $cleared" -ForegroundColor Green
    Write-Host "Failed              : $failed" -ForegroundColor Yellow
    Write-Host "Remaining           : $($remaining.Count)"
    Write-Host "Backup              : $backupFile"

    Write-Host "================================================"

    if ($failed -gt 0) {
        Write-Host ""
        Write-Host "REMOVE COMPLETED WITH ERRORS." -ForegroundColor Red
        exit 1
    }

    Write-Host ""
    Write-Host "REMOVE COMPLETED SUCCESSFULLY." -ForegroundColor Green
    exit 0

}
catch {

    Write-SRLog (
        "REMOVE PROCESS ERROR: {0}" -f
        $_.Exception.Message
    ) "ERROR"

    Write-Host ""
    Write-Host "REMOVE PROCESS FAILED" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red

    throw
}
finally {

    if ($lockTaken -and $null -ne $mutex) {
        $mutex.ReleaseMutex()
    }

    if ($null -ne $mutex) {
        $mutex.Dispose()
    }
}
