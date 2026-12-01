# ============================================================
# Test-RouteConfig.ps1
# Windows Static Route Manager - Configuration Validator
# SchemaVersion: 2
# Compatible: Windows 11 / Windows PowerShell 5.1+
# ============================================================

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

# ------------------------------------------------------------
# Load Common Library
# ------------------------------------------------------------

$CommonPath = Join-Path $PSScriptRoot "RouteManager.Common.ps1"

if (-not (Test-Path $CommonPath)) {
    throw "Common library not found: $CommonPath"
}

. $CommonPath

# ------------------------------------------------------------
# Validation paths
# ------------------------------------------------------------

$ConfigPath = Join-Path $script:SRRoot "Config"
$RoutesPath = Join-Path $script:SRRoot "Routes"
$BackupPath = Join-Path $script:SRRoot "Backup"

if (-not (Test-Path $ConfigPath)) {
    throw "Config directory not found: $ConfigPath"
}

if (-not (Test-Path $RoutesPath)) {
    throw "Routes directory not found: $RoutesPath"
}

if (-not (Test-Path $BackupPath)) {
    New-Item -ItemType Directory -Path $BackupPath -Force |
        Out-Null
}

$ReportFile = Join-Path $BackupPath (
    "route-config-validation-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss")
)

# ------------------------------------------------------------
# Validation result collection
# ------------------------------------------------------------

$script:ValidationResults = New-Object System.Collections.ArrayList
$script:RouteOwners = @{}

function Add-SRValidationResult {
    param(
        [string]$Status,
        [string]$Gateway,
        [string]$Category,
        [string]$Message
    )

    [void]$script:ValidationResults.Add(
        [PSCustomObject]@{
            Status   = $Status
            Gateway  = $Gateway
            Category = $Category
            Message  = $Message
        }
    )

    $color = switch ($Status) {
        "FAIL" { "Red" }
        "WARN" { "Yellow" }
        default { "Green" }
    }

    Write-Host (
        "[{0}] [{1}] {2}" -f $Status, $Gateway, $Message
    ) -ForegroundColor $color
}

# ------------------------------------------------------------
# IPv4 validation
# ------------------------------------------------------------

function Test-SRIPv4 {
    param(
        [string]$Address
    )

    try {
        [void](ConvertTo-SRNumber -IP $Address)
        return $true
    }
    catch {
        return $false
    }
}

# ------------------------------------------------------------
# DetectSubnet validation
# ------------------------------------------------------------

function Test-SRDetectSubnet {
    param(
        [string]$Subnet,
        [string]$Gateway
    )

    if ([string]::IsNullOrWhiteSpace($Subnet)) {
        return $true
    }

    $parts = $Subnet.Split('/')

    if ($parts.Count -ne 2) {
        throw "DetectSubnet must use CIDR notation."
    }

    if (-not (Test-SRIPv4 -Address $parts[0])) {
        throw "DetectSubnet contains an invalid IPv4 address."
    }

    $prefix = 0

    if (-not [int]::TryParse($parts[1], [ref]$prefix)) {
        throw "DetectSubnet prefix is invalid."
    }

    if ($prefix -lt 0 -or $prefix -gt 32) {
        throw "DetectSubnet prefix must be between 0 and 32."
    }

    $networkAddress = ConvertTo-SRNetworkAddress `
        -IP $parts[0] `
        -Prefix $prefix

    if ($networkAddress -ne $parts[0]) {
        throw "DetectSubnet must use a network address. Expected: $networkAddress/$prefix"
    }

    if (-not (Test-SRSubnet -IP $Gateway -Subnet $Subnet)) {
        throw "Gateway $Gateway is outside DetectSubnet $Subnet."
    }

    return $true
}

# ------------------------------------------------------------
# Validate interface availability
# ------------------------------------------------------------

function Test-SRGatewayInterface {
    param(
        $GatewayConfig,
        [string]$GatewayId
    )

    $alias = [string]$GatewayConfig.InterfaceAlias

    try {
        $adapter = Get-NetAdapter `
            -Name $alias `
            -ErrorAction Stop |
            Select-Object -First 1

        if ($null -eq $adapter) {
            Add-SRValidationResult "WARN" $GatewayId "INTERFACE" `
                "Interface '$alias' was not found."

            return
        }

        if ($adapter.Status -ne "Up") {
            Add-SRValidationResult "WARN" $GatewayId "INTERFACE" `
                "Interface '$alias' is not Up. Current status: $($adapter.Status)."

            return
        }

        $addresses = @(
            Get-NetIPAddress `
                -InterfaceIndex $adapter.ifIndex `
                -AddressFamily IPv4 `
                -ErrorAction SilentlyContinue |
            Where-Object {
                $_.IPAddress -and
                $_.IPAddress -notlike "169.254.*" -and
                $_.IPAddress -ne "0.0.0.0"
            }
        )

        if ($addresses.Count -eq 0) {
            Add-SRValidationResult "WARN" $GatewayId "INTERFACE" `
                "Interface '$alias' has no valid IPv4 address."

            return
        }

        if (-not [string]::IsNullOrWhiteSpace(
            [string]$GatewayConfig.DetectSubnet
        )) {
            $matched = $false

            foreach ($address in $addresses) {
                if (
                    Test-SRSubnet `
                        -IP $address.IPAddress `
                        -Subnet ([string]$GatewayConfig.DetectSubnet)
                ) {
                    $matched = $true
                    break
                }
            }

            if (-not $matched) {
                Add-SRValidationResult "WARN" $GatewayId "INTERFACE" `
                    "No IPv4 address on '$alias' matches DetectSubnet $($GatewayConfig.DetectSubnet)."
            }
            else {
                Add-SRValidationResult "PASS" $GatewayId "INTERFACE" `
                    "Interface '$alias' is Up and has an IPv4 address matching DetectSubnet."
            }
        }
        else {
            Add-SRValidationResult "PASS" $GatewayId "INTERFACE" `
                "Interface '$alias' is Up and has a valid IPv4 address."
        }
    }
    catch {
        Add-SRValidationResult "WARN" $GatewayId "INTERFACE" `
            "Unable to inspect interface '$alias': $($_.Exception.Message)"
    }
}

# ------------------------------------------------------------
# Validate gateway configuration
# ------------------------------------------------------------

function Test-SRGatewayConfigFile {
    param(
        [System.IO.FileInfo]$File
    )

    $gatewayId = $File.BaseName
    $config = $null
    $configValid = $true

    try {
        $json = Get-Content -Path $File.FullName -Raw -ErrorAction Stop

        if ([string]::IsNullOrWhiteSpace($json)) {
            throw "Configuration file is empty."
        }

        $config = ConvertFrom-Json -InputObject $json -ErrorAction Stop

        if ($null -eq $config -or $config -isnot [PSCustomObject]) {
            throw "Configuration root must be a JSON object."
        }

        Add-SRValidationResult "PASS" $gatewayId "JSON" `
            "JSON configuration is valid."
    }
    catch {
        Add-SRValidationResult "FAIL" $gatewayId "JSON" `
            "Unable to read configuration: $($_.Exception.Message)"

        return
    }

    # Required properties

    $requiredProperties = @(
        "Name",
        "Type",
        "Gateway",
        "InterfaceAlias",
        "Enabled",
        "Metric",
        "Persistent",
        "Monitor"
    )

    foreach ($property in $requiredProperties) {
        if (-not ($config.PSObject.Properties.Name -contains $property)) {
            Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
                "Required property '$property' is missing."

            $configValid = $false
        }
    }

    if (-not $configValid) {
        return
    }

    # Name

    if ([string]::IsNullOrWhiteSpace([string]$config.Name)) {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "Name cannot be empty."

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "CONFIG" `
            "Name is valid."
    }

    # Type: free-form metadata only

    if ([string]::IsNullOrWhiteSpace([string]$config.Type)) {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "Type cannot be empty."

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "CONFIG" `
            "Type is valid. Value: $($config.Type)"
    }

    # Gateway IPv4

    if (-not (Test-SRIPv4 -Address ([string]$config.Gateway))) {
        Add-SRValidationResult "FAIL" $gatewayId "GATEWAY" `
            "Gateway is not a valid IPv4 address: $($config.Gateway)"

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "GATEWAY" `
            "Gateway IPv4 address is valid."
    }

    # InterfaceAlias

    if ([string]::IsNullOrWhiteSpace([string]$config.InterfaceAlias)) {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "InterfaceAlias cannot be empty."

        $configValid = $false
    }

    # Enabled

    if ($config.Enabled -isnot [bool]) {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "Enabled must be a JSON boolean."

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "CONFIG" `
            "Enabled = $($config.Enabled)"
    }

    # Persistent

    if ($config.Persistent -isnot [bool]) {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "Persistent must be a JSON boolean."

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "CONFIG" `
            "Persistent = $($config.Persistent)"
    }

    # Metric

    $metric = 0

    if (
        -not [int]::TryParse([string]$config.Metric, [ref]$metric) -or
        $metric -lt 1
    ) {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "Metric must be a positive integer."

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "CONFIG" `
            "Metric = $metric"
    }

    # Monitor.Enabled

    if (
        $null -eq $config.Monitor -or
        $config.Monitor -isnot [PSCustomObject] -or
        -not ($config.Monitor.PSObject.Properties.Name -contains "Enabled")
    ) {
        Add-SRValidationResult "FAIL" $gatewayId "MONITOR" `
            "Monitor.Enabled is required."

        $configValid = $false
    }
    elseif ($config.Monitor.Enabled -isnot [bool]) {
        Add-SRValidationResult "FAIL" $gatewayId "MONITOR" `
            "Monitor.Enabled must be a JSON boolean."

        $configValid = $false
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "MONITOR" `
            "Monitor.Enabled = $($config.Monitor.Enabled)"
    }

    # Optional DetectSubnet

    if (-not [string]::IsNullOrWhiteSpace([string]$config.DetectSubnet)) {
        try {
            if (-not (Test-SRIPv4 -Address ([string]$config.Gateway))) {
                throw "Gateway must be a valid IPv4 address before DetectSubnet can be checked."
            }

            [void](Test-SRDetectSubnet `
                -Subnet ([string]$config.DetectSubnet) `
                -Gateway ([string]$config.Gateway))

            Add-SRValidationResult "PASS" $gatewayId "SUBNET" `
                "DetectSubnet is valid: $($config.DetectSubnet)"
        }
        catch {
            Add-SRValidationResult "FAIL" $gatewayId "SUBNET" `
                $_.Exception.Message

            $configValid = $false
        }
    }
    else {
        Add-SRValidationResult "PASS" $gatewayId "SUBNET" `
            "DetectSubnet is omitted. Interface detection will use Up + valid IPv4."
    }

    # Interface diagnostics are independent of config validity.
    if (-not [string]::IsNullOrWhiteSpace([string]$config.InterfaceAlias)) {
        Test-SRGatewayInterface `
            -GatewayConfig $config `
            -GatewayId $gatewayId
    }

    if ($configValid) {
        Add-SRValidationResult "PASS" $gatewayId "CONFIG" `
            "Gateway configuration passed structural validation."
    }
    else {
        Add-SRValidationResult "FAIL" $gatewayId "CONFIG" `
            "Gateway configuration contains one or more errors."
    }
}

# ------------------------------------------------------------
# Validate route CSV
# ------------------------------------------------------------

function Test-SRRouteCsv {
    param(
        [string]$GatewayId
    )

    $csvFile = Join-Path $RoutesPath "routes-$GatewayId.csv"

    if (-not (Test-Path $csvFile)) {
        Add-SRValidationResult "FAIL" $GatewayId "ROUTES" `
            "Route CSV not found: routes-$GatewayId.csv"

        return
    }

    try {
        $firstLine = Get-Content -Path $csvFile -TotalCount 1 -ErrorAction Stop

        if ([string]::IsNullOrWhiteSpace($firstLine)) {
            throw "CSV file is empty."
        }

        $headers = @(
            $firstLine.Split(",") |
            ForEach-Object { $_.Trim().Trim('"') }
        )

        if (
            $headers.Count -ne 2 -or
            $headers[0] -ne "Destination" -or
            $headers[1] -ne "Mask"
        ) {
            throw "CSV header must be exactly: Destination,Mask"
        }

        $rows = @(Import-Csv -Path $csvFile -ErrorAction Stop)

        Add-SRValidationResult "PASS" $GatewayId "ROUTES" `
            "Route CSV found. Rows: $($rows.Count)"

        if ($rows.Count -eq 0) {
            Add-SRValidationResult "WARN" $GatewayId "ROUTES" `
                "Route CSV contains no route entries."

            return
        }

        $localRoutes = @{}

        $rowNumber = 1

        foreach ($row in $rows) {
            $rowNumber++

            if (
                [string]::IsNullOrWhiteSpace([string]$row.Destination) -or
                [string]::IsNullOrWhiteSpace([string]$row.Mask)
            ) {
                Add-SRValidationResult "FAIL" $GatewayId "ROUTES" `
                    "Row $rowNumber has an empty Destination or Mask."

                continue
            }

            try {
                if (-not (Test-SRIPv4 -Address ([string]$row.Destination))) {
                    throw "Invalid Destination IPv4 address."
                }

                $prefix = Get-SRPrefix -Mask ([string]$row.Mask)

                $network = ConvertTo-SRNetworkAddress `
                    -IP ([string]$row.Destination) `
                    -Prefix $prefix

                $destinationPrefix = "$network/$prefix"

                if ($localRoutes.ContainsKey($destinationPrefix)) {
                    Add-SRValidationResult "FAIL" $GatewayId "ROUTES" `
                        "Duplicate route $destinationPrefix in this gateway."

                    continue
                }

                $localRoutes[$destinationPrefix] = $true

                Add-SRValidationResult "PASS" $GatewayId "ROUTES" `
                    "Valid route: $destinationPrefix"

                # Track route ownership candidates across gateway configs.
                if (-not $script:RouteOwners.ContainsKey($destinationPrefix)) {
                    $script:RouteOwners[$destinationPrefix] =
                        New-Object System.Collections.ArrayList
                }

                [void]$script:RouteOwners[$destinationPrefix].Add($GatewayId)
            }
            catch {
                Add-SRValidationResult "FAIL" $GatewayId "ROUTES" `
                    "Row $rowNumber is invalid: $($_.Exception.Message)"
            }
        }
    }
    catch {
        Add-SRValidationResult "FAIL" $GatewayId "ROUTES" `
            "Unable to validate route CSV: $($_.Exception.Message)"
    }
}

# ------------------------------------------------------------
# Main
# ------------------------------------------------------------

Write-Host ""
Write-Host "============================================================"
Write-Host " Windows Static Route Manager - Configuration Validation"
Write-Host " SchemaVersion: 2"
Write-Host "============================================================"
Write-Host ""

$gatewayFiles = @(
    Get-ChildItem `
        -Path $ConfigPath `
        -Filter "gateway*.json" `
        -File |
    Sort-Object Name
)

if ($gatewayFiles.Count -eq 0) {
    Add-SRValidationResult "FAIL" "-" "CONFIG" `
        "No gateway*.json files found in Config directory."
}
else {
    foreach ($file in $gatewayFiles) {
        Write-Host ""
        Write-Host "Validating $($file.Name)..." -ForegroundColor Cyan

        Test-SRGatewayConfigFile -File $file

        # Route CSV is checked even when the gateway config has errors.
        Test-SRRouteCsv -GatewayId $file.BaseName
    }
}

# ------------------------------------------------------------
# Cross-gateway duplicate route warnings
# ------------------------------------------------------------

foreach ($destinationPrefix in $script:RouteOwners.Keys) {
    $owners = @($script:RouteOwners[$destinationPrefix])

    if ($owners.Count -gt 1) {
        $ownerList = $owners -join ", "

        Add-SRValidationResult "WARN" ($ownerList) "ROUTES" `
            "Route $destinationPrefix is configured in multiple gateways."
    }
}

# ------------------------------------------------------------
# Export validation report
# ------------------------------------------------------------

try {
    $script:ValidationResults |
        Export-Csv `
            -Path $ReportFile `
            -NoTypeInformation `
            -Encoding UTF8 `
            -ErrorAction Stop

    Write-Host ""
    Write-Host "Validation report: $ReportFile" -ForegroundColor Cyan
}
catch {
    Write-Host ""
    Write-Host "Unable to export validation report: $($_.Exception.Message)" `
        -ForegroundColor Red
}

# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------

$passCount = @(
    $script:ValidationResults |
    Where-Object { $_.Status -eq "PASS" }
).Count

$warnCount = @(
    $script:ValidationResults |
    Where-Object { $_.Status -eq "WARN" }
).Count

$failCount = @(
    $script:ValidationResults |
    Where-Object { $_.Status -eq "FAIL" }
).Count

Write-Host ""
Write-Host "============================================================"
Write-Host " Validation Summary"
Write-Host "============================================================"
Write-Host "PASS : $passCount" -ForegroundColor Green
Write-Host "WARN : $warnCount" -ForegroundColor Yellow
Write-Host "FAIL : $failCount" -ForegroundColor Red
Write-Host "============================================================"
Write-Host ""

if ($failCount -gt 0) {
    Write-Host "Configuration validation FAILED." -ForegroundColor Red
    exit 1
}

if ($warnCount -gt 0) {
    Write-Host "Configuration validation PASSED with warnings." `
        -ForegroundColor Yellow

    exit 0
}

Write-Host "Configuration validation PASSED." -ForegroundColor Green
exit 0