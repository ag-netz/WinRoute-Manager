# ============================================================
# RouteManager.Common.ps1
# Windows Static Route Manager - Common Library (SchemaVersion 2)
# Compatible: Windows 11 / Windows PowerShell 5.1+
# ============================================================

$script:SRRoot       = Split-Path -Parent $PSScriptRoot
$script:ConfigPath   = Join-Path $script:SRRoot "Config"
$script:RoutesPath   = Join-Path $script:SRRoot "Routes"
$script:StatePath    = Join-Path $script:SRRoot "State"
$script:LogPath      = Join-Path $script:SRRoot "Logs"
$script:BackupPath   = Join-Path $script:SRRoot "Backup"
$script:StateFile    = Join-Path $script:StatePath "managed-routes.json"
$script:LogFile      = Join-Path $script:LogPath "route-manager.log"
$script:SRSchemaVersion = 2

foreach ($dir in @($script:ConfigPath, $script:RoutesPath, $script:StatePath,
                   $script:LogPath, $script:BackupPath)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
}

# ------------------------------------------------------------
# Logging
# ------------------------------------------------------------

function Write-SRLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO",

        [switch]$NoConsole
    )

    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message

    Add-Content -Path $script:LogFile -Value $line -ErrorAction Stop

    if (-not $NoConsole) {
        Write-Host $line
    }
}

# ------------------------------------------------------------
# IPv4 helpers
# ------------------------------------------------------------

function ConvertTo-SRNumber {
    param([Parameter(Mandatory = $true)][string]$IP)

    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($IP, [ref]$parsed) -or
        $parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "Invalid IPv4 address: $IP"
    }

    [uint64]$number = 0
    foreach ($byte in $parsed.GetAddressBytes()) {
        $number = ($number * 256) + [uint64]$byte
    }
    return $number
}

function Get-SRPrefix {
    param([Parameter(Mandatory = $true)][string]$Mask)

    [uint64]$number = ConvertTo-SRNumber -IP $Mask
    $prefix = 0
    $zeroFound = $false

    for ($i = 31; $i -ge 0; $i--) {
        $bit = ($number -shr $i) -band 1
        if ($bit -eq 1) {
            if ($zeroFound) { throw "Invalid subnet mask: $Mask" }
            $prefix++
        }
        else {
            $zeroFound = $true
        }
    }
    return $prefix
}

function Test-SRSubnet {
    param(
        [Parameter(Mandatory = $true)][string]$IP,
        [Parameter(Mandatory = $true)][string]$Subnet
    )

    $parts = $Subnet.Split('/')
    if ($parts.Count -ne 2) { throw "Invalid CIDR subnet: $Subnet" }

    $prefix = 0
    if (-not [int]::TryParse($parts[1], [ref]$prefix) -or $prefix -lt 0 -or $prefix -gt 32) {
        throw "Invalid CIDR prefix: $Subnet"
    }

    [uint64]$ipNumber = ConvertTo-SRNumber -IP $IP
    [uint64]$netNumber = ConvertTo-SRNumber -IP $parts[0]
    [uint64]$mask = 0

    if ($prefix -gt 0) {
        $mask = ([uint64]4294967295) -shl (32 - $prefix)
        $mask = $mask -band [uint64]4294967295
    }

    return (($ipNumber -band $mask) -eq ($netNumber -band $mask))
}

function ConvertTo-SRNetworkAddress {
    param(
        [Parameter(Mandatory = $true)][string]$IP,
        [Parameter(Mandatory = $true)][int]$Prefix
    )

    if ($Prefix -lt 0 -or $Prefix -gt 32) { throw "Invalid prefix: $Prefix" }
    [uint64]$number = ConvertTo-SRNumber -IP $IP
    [uint64]$mask = 0
    if ($Prefix -gt 0) {
        $mask = (([uint64]4294967295) -shl (32 - $Prefix)) -band [uint64]4294967295
    }
    $network = $number -band $mask
    $bytes = [byte[]]@(
        [int](($network -shr 24) -band 255),
        [int](($network -shr 16) -band 255),
        [int](($network -shr 8) -band 255),
        [int]($network -band 255)
    )
    return ([System.Net.IPAddress]::new($bytes)).ToString()
}

# ------------------------------------------------------------
# State schema v2
# ------------------------------------------------------------

function New-SRState {
    return [PSCustomObject]@{
        SchemaVersion = $script:SRSchemaVersion
        LastUpdated   = (Get-Date).ToString("o")
        Gateways      = @()
        Routes        = @()
    }
}



function Get-SRState {
    if (-not (Test-Path $script:StateFile)) {
        return (New-SRState)
    }

    try {
        $content = Get-Content `
            -Path $script:StateFile `
            -Raw `
            -ErrorAction Stop

        if ([string]::IsNullOrWhiteSpace($content)) {
            throw "State file exists but is empty. Refusing to initialize a new state automatically."
        }

        $state = ConvertFrom-Json `
            -InputObject $content `
            -ErrorAction Stop

        if ($null -eq $state) {
            throw "State file did not contain a valid state object."
        }

        if ([int]$state.SchemaVersion -ne $script:SRSchemaVersion) {
            throw "Unsupported state SchemaVersion '$($state.SchemaVersion)'. Expected $($script:SRSchemaVersion)."
        }

        # Ensure collection properties exist.
        if ($null -eq $state.Gateways) {
            $state | Add-Member `
                -MemberType NoteProperty `
                -Name "Gateways" `
                -Value @() `
                -Force
        }

        if ($null -eq $state.Routes) {
            $state | Add-Member `
                -MemberType NoteProperty `
                -Name "Routes" `
                -Value @() `
                -Force
        }

        return $state
    }
    catch {
        throw "Unable to read managed route state: $($_.Exception.Message)"
    }
}


function Save-SRState {
    param(
        [Parameter(Mandatory = $true)]
        $State
    )

    if ($null -eq $State) {
        throw "Cannot save an empty state object."
    }

    if ([int]$State.SchemaVersion -ne $script:SRSchemaVersion) {
        throw "Refusing to save state with an unsupported schema version."
    }

    $timestamp = (Get-Date).ToString("o")

    # Update or create LastUpdated safely.
    $lastUpdatedProperty = $State.PSObject.Properties |
        Where-Object { $_.Name -eq "LastUpdated" } |
        Select-Object -First 1

    if ($null -ne $lastUpdatedProperty) {
        $lastUpdatedProperty.Value = $timestamp
    }
    else {
        Add-Member `
            -InputObject $State `
            -MemberType NoteProperty `
            -Name "LastUpdated" `
            -Value $timestamp `
            -Force
    }

    $tempFile = "$($script:StateFile).tmp"

    try {
        $json = ConvertTo-Json -InputObject $State -Depth 12

        Set-Content `
            -Path $tempFile `
            -Value $json `
            -Encoding UTF8 `
            -ErrorAction Stop

        Move-Item `
            -Path $tempFile `
            -Destination $script:StateFile `
            -Force `
            -ErrorAction Stop
    }
    catch {
        if (Test-Path $tempFile) {
            Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
        }

        throw "Unable to save managed route state: $($_.Exception.Message)"
    }
}


function Get-SRRoutePolicyStores {
    param([Parameter(Mandatory = $true)]$Gateway)

    if ([bool]$Gateway.Persistent) {
        return @("ActiveStore", "PersistentStore")
    }
    return @("ActiveStore")
}

function Get-SRManagedId {
    param(
        [string]$GatewayId,
        [string]$DestinationPrefix,
        [string]$NextHop,
        [int]$InterfaceIndex
    )
    return "{0}|{1}|{2}|{3}" -f $GatewayId, $DestinationPrefix, $NextHop, $InterfaceIndex
}

# ------------------------------------------------------------
# Gateway configuration
# ------------------------------------------------------------

function Get-SRGateways {
    $files = @(Get-ChildItem -Path $script:ConfigPath -Filter "gateway*.json" -File -ErrorAction Stop)

    foreach ($file in $files) {
        try {
            $config = Get-Content -Path $file.FullName -Raw -ErrorAction Stop |
                ConvertFrom-Json -ErrorAction Stop

            foreach ($required in @("Name", "Type", "Gateway", "InterfaceAlias", "Enabled", "Metric", "Persistent")) {
                if (-not ($config.PSObject.Properties.Name -contains $required)) {
                    throw "Required property '$required' is missing."
                }
            }

            if ([string]::IsNullOrWhiteSpace([string]$config.Name)) { throw "Name cannot be empty." }
            if ([string]::IsNullOrWhiteSpace([string]$config.Type)) { throw "Type cannot be empty." }
            if ([string]::IsNullOrWhiteSpace([string]$config.InterfaceAlias)) { throw "InterfaceAlias cannot be empty." }

            [void](ConvertTo-SRNumber -IP ([string]$config.Gateway))
            $metric = 0
            if (-not [int]::TryParse([string]$config.Metric, [ref]$metric) -or $metric -lt 1) {
                throw "Metric must be a positive integer."
            }

            if ($config.Enabled -isnot [bool]) {
                throw "Enabled must be a JSON boolean (true or false)."
            }
            if ($config.Persistent -isnot [bool]) {
                throw "Persistent must be a JSON boolean (true or false)."
            }
            if ($null -eq $config.Monitor -or
                -not ($config.Monitor.PSObject.Properties.Name -contains "Enabled")) {
                throw "Monitor.Enabled is required."
            }
            if ($config.Monitor.Enabled -isnot [bool]) {
                throw "Monitor.Enabled must be a JSON boolean (true or false)."
            }

            if (-not [string]::IsNullOrWhiteSpace([string]$config.DetectSubnet)) {
                $cidr = ([string]$config.DetectSubnet).Split('/')
                if ($cidr.Count -ne 2) { throw "DetectSubnet must use CIDR notation." }
                [void](ConvertTo-SRNumber -IP $cidr[0])
                $prefix = 0
                if (-not [int]::TryParse($cidr[1], [ref]$prefix) -or $prefix -lt 0 -or $prefix -gt 32) {
                    throw "DetectSubnet has an invalid prefix."
                }
            }

            $config | Add-Member -NotePropertyName ConfigFile -NotePropertyValue $file.Name -Force
            $config | Add-Member -NotePropertyName GatewayId -NotePropertyValue $file.BaseName -Force
            Write-Output $config
        }
        catch {
            Write-SRLog "Invalid gateway config $($file.Name): $($_.Exception.Message)" "ERROR"
            throw
        }
    }
}

# ------------------------------------------------------------
# Route CSV
# ------------------------------------------------------------

function Get-SRRouteDefinitions {
    param([Parameter(Mandatory = $true)]$Gateway)

    $csvFile = Join-Path $script:RoutesPath ("routes-{0}.csv" -f $Gateway.GatewayId)
    if (-not (Test-Path $csvFile)) { throw "Route CSV not found: $csvFile" }

    $rows = @(Import-Csv -Path $csvFile -ErrorAction Stop)
    foreach ($row in $rows) {
        if ([string]::IsNullOrWhiteSpace([string]$row.Destination) -or
            [string]::IsNullOrWhiteSpace([string]$row.Mask)) {
            throw "CSV $csvFile contains an empty Destination or Mask."
        }

        $prefix = Get-SRPrefix -Mask ([string]$row.Mask)
        $networkIP = ConvertTo-SRNetworkAddress -IP ([string]$row.Destination) -Prefix $prefix

        [PSCustomObject]@{
            Destination        = $networkIP
            Prefix             = $prefix
            DestinationPrefix  = "$networkIP/$prefix"
        }
    }
}

# ------------------------------------------------------------
# Generic interface detection
# ------------------------------------------------------------

function Get-SRInterface {
    param([Parameter(Mandatory = $true)]$Gateway)

    $adapter = Get-NetAdapter -Name $Gateway.InterfaceAlias -ErrorAction SilentlyContinue
    if (-not $adapter -or $adapter.Status -ne "Up") { return $null }

    $addresses = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    $validAddresses = @($addresses | Where-Object {
        $_.IPAddress -and
        $_.IPAddress -notlike "169.254.*" -and
        $_.IPAddress -ne "0.0.0.0"
    })

    if ($validAddresses.Count -eq 0) { return $null }

    $selectedAddress = $null
    if (-not [string]::IsNullOrWhiteSpace([string]$Gateway.DetectSubnet)) {
        foreach ($address in $validAddresses) {
            if (Test-SRSubnet -IP $address.IPAddress -Subnet $Gateway.DetectSubnet) {
                $selectedAddress = $address
                break
            }
        }
        if ($null -eq $selectedAddress) { return $null }

        if (-not (Test-SRSubnet -IP $Gateway.Gateway -Subnet $Gateway.DetectSubnet)) {
            throw "Gateway $($Gateway.Gateway) is outside DetectSubnet $($Gateway.DetectSubnet)."
        }
    }
    else {
        $selectedAddress = $validAddresses[0]
    }

    return [PSCustomObject]@{
        InterfaceIndex = [int]$adapter.ifIndex
        InterfaceAlias = [string]$adapter.Name
        IPv4Address    = [string]$selectedAddress.IPAddress
        Gateway        = [string]$Gateway.Gateway
    }
}

function Update-SRGatewayState {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)]$Gateway,
        $Interface,
        [ValidateSet("UP", "DOWN", "UNKNOWN")][string]$Status
    )

    $existing = @($State.Gateways | Where-Object { $_.GatewayId -eq $Gateway.GatewayId })
    $record = [PSCustomObject]@{
        GatewayId      = $Gateway.GatewayId
        GatewayName    = $Gateway.Name
        Type           = $Gateway.Type
        Status         = $Status
        LastChecked    = (Get-Date).ToString("o")
        InterfaceAlias = [string]$Gateway.InterfaceAlias
        InterfaceIndex = if ($Interface) { [int]$Interface.InterfaceIndex } else { $null }
        IPv4Address    = if ($Interface) { [string]$Interface.IPv4Address } else { $null }
    }

    if ($existing.Count -gt 0) {
        $State.Gateways = @($State.Gateways | Where-Object { $_.GatewayId -ne $Gateway.GatewayId }) + @($record)
    }
    else {
        $State.Gateways = @($State.Gateways) + @($record)
    }
    return $State
}

# ------------------------------------------------------------
# Route lookup and ownership-safe removal
# ------------------------------------------------------------

function Get-SRRouteMatches {
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [Parameter(Mandatory = $true)]
        [ValidateSet("ActiveStore", "PersistentStore")][string]$PolicyStore,
        [switch]$IgnoreMetric
    )

    try {
        $found = @(Get-NetRoute -DestinationPrefix $Entry.DestinationPrefix `
            -InterfaceIndex ([int]$Entry.InterfaceIndex) -NextHop $Entry.NextHop `
            -PolicyStore $PolicyStore -ErrorAction Stop)

        if ($IgnoreMetric) { return $found }
        return @($found | Where-Object { [int]$_.RouteMetric -eq [int]$Entry.Metric })
    }
    catch {
        if ($_.Exception.Message -match 'No matching MSFT_NetRoute objects found by CIM query') {
            return @()
        }
        throw
    }
}

function Remove-SRRouteEntry {
    param([Parameter(Mandatory = $true)]$Entry)

    foreach ($property in @("DestinationPrefix", "NextHop", "InterfaceIndex", "Metric", "PolicyStores")) {
        if (-not ($Entry.PSObject.Properties.Name -contains $property)) {
            throw "Managed route entry is missing '$property'; refusing removal."
        }
    }

    $stores = @($Entry.PolicyStores)
    if ($stores.Count -eq 0) { throw "Managed route has no recorded PolicyStores; refusing removal." }

    foreach ($store in $stores) {
        if ($store -notin @("ActiveStore", "PersistentStore")) {
            throw "Invalid PolicyStore '$store' in managed state."
        }

        # First identify the route tuple without filtering by metric. If the
        # tuple still exists with a different metric, retain state and report
        # a conflict instead of incorrectly treating it as already removed.
        $tupleMatches = @(Get-SRRouteMatches -Entry $Entry -PolicyStore $store -IgnoreMetric)
        $exactMatches = @($tupleMatches | Where-Object {
            [int]$_.RouteMetric -eq [int]$Entry.Metric
        })

        if ($tupleMatches.Count -gt 0 -and $exactMatches.Count -eq 0) {
            throw "Managed route tuple exists with a different metric; refusing ambiguous removal: $($Entry.DestinationPrefix), Store=$store."
        }

        foreach ($route in $exactMatches) {
            Remove-NetRoute -InputObject $route -Confirm:$false -ErrorAction Stop
            Write-SRLog "Removed $($Entry.DestinationPrefix) from $store (IF=$($Entry.InterfaceIndex))."
        }

        $remaining = @(Get-SRRouteMatches -Entry $Entry -PolicyStore $store -IgnoreMetric)
        if ($remaining.Count -gt 0) {
            throw "Route remains after removal: $($Entry.DestinationPrefix), Store=$store."
        }
    }

    return $true
}


function Remove-SRGatewayRoutes {
    param(
        [Parameter(Mandatory = $true)]
        [string]$GatewayId,

        [Parameter(Mandatory = $true)]
        $State
    )

    $remaining = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in @($State.Routes)) {

        if ($entry.GatewayId -ne $GatewayId) {
            $remaining.Add($entry)
            continue
        }

        try {
            $entry.Status = "Removing"

            $removed = Remove-SRRouteEntry -Entry $entry

            if (-not $removed) {
                throw "Route removal function reported failure."
            }

            Write-SRLog (
                "Gateway route removed: {0}, Gateway={1}." -f
                $entry.DestinationPrefix,
                $GatewayId
            )
        }
        catch {
            $entry.Status = "Removing"
            $entry.UpdatedAt = (Get-Date).ToString("o")

            $remaining.Add($entry)

            Write-SRLog (
                "Gateway cleanup failed for {0}: {1}" -f
                $entry.DestinationPrefix,
                $_.Exception.Message
            ) "ERROR"
        }
    }

    $State.Routes = @($remaining.ToArray())

    Save-SRState -State $State

    return $State
}



# ------------------------------------------------------------
# Add / reconcile one route
# Make Before Break
# ------------------------------------------------------------

function Add-SRRoute {
    param(
        [Parameter(Mandatory = $true)]$Gateway,
        [Parameter(Mandatory = $true)]$Route,
        [Parameter(Mandatory = $true)]$Interface,
        [Parameter(Mandatory = $true)]$State
    )

    $stores = @(Get-SRRoutePolicyStores -Gateway $Gateway)

    $managedId = Get-SRManagedId `
        -GatewayId $Gateway.GatewayId `
        -DestinationPrefix $Route.DestinationPrefix `
        -NextHop $Gateway.Gateway `
        -InterfaceIndex ([int]$Interface.InterfaceIndex)

    $candidate = [PSCustomObject]@{
        DestinationPrefix = $Route.DestinationPrefix
        NextHop           = [string]$Gateway.Gateway
        InterfaceIndex    = [int]$Interface.InterfaceIndex
        Metric            = [int]$Gateway.Metric
    }

    # Find all previous entries for this logical route.
    $sameLogicalRoutes = @(
        $State.Routes | Where-Object {
            $_.GatewayId -eq $Gateway.GatewayId -and
            $_.DestinationPrefix -eq $Route.DestinationPrefix
        }
    )

    # Find an entry for the current interface identity.
    $currentEntry = @(
        $sameLogicalRoutes | Where-Object {
            $_.ManagedId -eq $managedId
        }
    ) | Select-Object -First 1

    # --------------------------------------------------------
    # Verify current route, if an entry already exists.
    # --------------------------------------------------------

    if ($null -ne $currentEntry) {

        $valid = $true

        $samePolicy = (
            @($currentEntry.PolicyStores) -join ","
        ) -eq (
            $stores -join ","
        )

        $sameMetric = (
            [int]$currentEntry.Metric -eq [int]$Gateway.Metric
        )

        if (-not $samePolicy -or -not $sameMetric) {
            $valid = $false
        }

        if ($valid) {
            foreach ($store in $stores) {

                if (
                    @(Get-SRRouteMatches `
                        -Entry $currentEntry `
                        -PolicyStore $store).Count -eq 0
                ) {
                    $valid = $false
                    break
                }
            }
        }

        # Current route is already installed and verified.
        if ($valid) {

            $currentEntry.Status = "Installed"
            $currentEntry.UpdatedAt = (Get-Date).ToString("o")

            # Remove obsolete entries only after confirming
            # that the current route is valid.
            foreach ($oldEntry in $sameLogicalRoutes) {

                if ($oldEntry.ManagedId -eq $managedId) {
                    continue
                }

                try {
                    $removed = Remove-SRRouteEntry -Entry $oldEntry

                    if (-not $removed) {
                        throw "Route removal function reported failure."
                    }

                    $State.Routes = @(
                        $State.Routes | Where-Object {
                            $_.ManagedId -ne $oldEntry.ManagedId
                        }
                    )

                    Write-SRLog (
                        "Previous interface route removed: {0}, OldIF={1}, CurrentIF={2}" -f
                        $oldEntry.DestinationPrefix,
                        $oldEntry.InterfaceIndex,
                        $Interface.InterfaceIndex
                    )
                }
                catch {
                    $oldEntry.Status = "Removing"
                    $oldEntry.UpdatedAt = (Get-Date).ToString("o")

                    Write-SRLog (
                        "Unable to remove previous interface route {0}, IF={1}: {2}" -f
                        $oldEntry.DestinationPrefix,
                        $oldEntry.InterfaceIndex,
                        $_.Exception.Message
                    ) "ERROR"
                }
            }

            return $State
        }

        # Same interface identity, but its recorded route is invalid.
        # Remove this exact managed entry before recreating it.
        try {
            $removed = Remove-SRRouteEntry -Entry $currentEntry

            if (-not $removed) {
                throw "Route removal function reported failure."
            }

            $State.Routes = @(
                $State.Routes | Where-Object {
                    $_.ManagedId -ne $currentEntry.ManagedId
                }
            )
            $sameLogicalRoutes = @(
                $sameLogicalRoutes |
                Where-Object {
                    $_.ManagedId -ne $currentEntry.ManagedId
                }
            )            
        }
        catch {
            $currentEntry.Status = "Removing"
            $currentEntry.UpdatedAt = (Get-Date).ToString("o")

            Write-SRLog (
                "Cannot reconcile current managed route {0}: {1}" -f
                $currentEntry.DestinationPrefix,
                $_.Exception.Message
            ) "ERROR"

            return $State
        }
    }

    # --------------------------------------------------------
    # Do not take ownership of an unmanaged route.
    # --------------------------------------------------------

    foreach ($store in $stores) {

        $unmanaged = @(
            Get-SRRouteMatches `
                -Entry $candidate `
                -PolicyStore $store `
                -IgnoreMetric
        )

        if ($unmanaged.Count -gt 0) {

            Write-SRLog (
                "Existing route not owned by WinRoute Manager; skipped: {0}, Store={1}." -f
                $Route.DestinationPrefix,
                $store
            ) "WARN"

            return $State
        }
    }

    # --------------------------------------------------------
    # Create new managed entry.
    # --------------------------------------------------------

    $entry = [PSCustomObject]@{
        ManagedId         = $managedId
        GatewayId         = $Gateway.GatewayId
        GatewayName       = $Gateway.Name
        Type              = $Gateway.Type
        DestinationPrefix = $Route.DestinationPrefix
        NextHop           = [string]$Gateway.Gateway
        InterfaceAlias    = $Interface.InterfaceAlias
        InterfaceIndex    = [int]$Interface.InterfaceIndex
        Metric            = [int]$Gateway.Metric
        Persistent        = [bool]$Gateway.Persistent
        PolicyStores      = @($stores)
        Status            = "Pending"
        CreatedAt         = (Get-Date).ToString("o")
        UpdatedAt         = (Get-Date).ToString("o")
    }

    $State.Routes = @($State.Routes) + @($entry)

    $creationAttempted = $false

    # --------------------------------------------------------
    # Install and verify the new route FIRST.
    # --------------------------------------------------------

    try {
        $creationAttempted = $true

        if ([bool]$Gateway.Persistent) {

            New-NetRoute `
                -DestinationPrefix $entry.DestinationPrefix `
                -InterfaceIndex $entry.InterfaceIndex `
                -NextHop $entry.NextHop `
                -RouteMetric $entry.Metric `
                -ErrorAction Stop | Out-Null
        }
        else {

            New-NetRoute `
                -DestinationPrefix $entry.DestinationPrefix `
                -InterfaceIndex $entry.InterfaceIndex `
                -NextHop $entry.NextHop `
                -RouteMetric $entry.Metric `
                -PolicyStore ActiveStore `
                -ErrorAction Stop | Out-Null
        }

        # Verify every expected PolicyStore.
        foreach ($store in $stores) {

            $verified = @(
                Get-SRRouteMatches `
                    -Entry $entry `
                    -PolicyStore $store
            )

            if ($verified.Count -eq 0) {
                throw "Route verification failed for $($entry.DestinationPrefix) in $store."
            }
        }

        $entry.Status = "Installed"
        $entry.UpdatedAt = (Get-Date).ToString("o")

        Write-SRLog (
            "Installed and verified {0} via {1}; IF={2}; Stores={3}." -f
            $entry.DestinationPrefix,
            $entry.NextHop,
            $entry.InterfaceIndex,
            ($stores -join ',')
        )
    }
    catch {

        $entry.Status = "Pending"
        $entry.UpdatedAt = (Get-Date).ToString("o")

        Write-SRLog (
            "Route install incomplete for {0}: {1}" -f
            $entry.DestinationPrefix,
            $_.Exception.Message
        ) "ERROR"

        # Roll back only the new route created by this invocation.
        if ($creationAttempted) {

            foreach ($store in $stores) {

                try {
                    foreach (
                        $routeObject in @(
                            Get-SRRouteMatches `
                                -Entry $entry `
                                -PolicyStore $store
                        )
                    ) {
                        Remove-NetRoute `
                            -InputObject $routeObject `
                            -Confirm:$false `
                            -ErrorAction Stop
                    }
                }
                catch {

                    $entry.Status = "Partial"

                    Write-SRLog (
                        "Rollback failed for {0} in {1}: {2}" -f
                        $entry.DestinationPrefix,
                        $store,
                        $_.Exception.Message
                    ) "ERROR"
                }
            }
        }

        # Check whether any part of the new route remains.
        $remainingOwned = @()

        foreach ($store in $stores) {

            if (
                @(Get-SRRouteMatches `
                    -Entry $entry `
                    -PolicyStore $store).Count -gt 0
            ) {
                $remainingOwned += $store
            }
        }

        if ($remainingOwned.Count -eq 0) {

            $State.Routes = @(
                $State.Routes | Where-Object {
                    $_.ManagedId -ne $entry.ManagedId
                }
            )
        }
        else {

            $entry.PolicyStores = @($remainingOwned)
            $entry.Status = "Partial"
        }

        # IMPORTANT:
        # Previous interface entries are intentionally retained.
        # The replacement route was not successfully verified.

        return $State
    }

    # --------------------------------------------------------
    # New route is installed and verified.
    # Now remove previous interface entries.
    # --------------------------------------------------------

    foreach ($oldEntry in $sameLogicalRoutes) {

        if ($oldEntry.ManagedId -eq $managedId) {
            continue
        }

        try {
            $removed = Remove-SRRouteEntry -Entry $oldEntry

            if (-not $removed) {
                throw "Route removal function reported failure."
            }

            $State.Routes = @(
                $State.Routes | Where-Object {
                    $_.ManagedId -ne $oldEntry.ManagedId
                }
            )

            Write-SRLog (
                "Previous interface route removed: {0}, OldIF={1}, NewIF={2}" -f
                $oldEntry.DestinationPrefix,
                $oldEntry.InterfaceIndex,
                $entry.InterfaceIndex
            )
        }
        catch {

            $oldEntry.Status = "Removing"
            $oldEntry.UpdatedAt = (Get-Date).ToString("o")

            Write-SRLog (
                "New route is installed, but previous route cleanup failed: {0}, OldIF={1}: {2}" -f
                $oldEntry.DestinationPrefix,
                $oldEntry.InterfaceIndex,
                $_.Exception.Message
            ) "ERROR"
        }
    }

    return $State
}

