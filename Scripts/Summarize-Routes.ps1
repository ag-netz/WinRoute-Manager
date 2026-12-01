
param(
    [Parameter(Mandatory=$true)]
    [string]$InputFile,

    [Parameter(Mandatory=$true)]
    [string]$OutputFile,

    [int]$MinimumPrefixLength = 16,
    [int]$MaximumPrefixLength = 32,

    # Enable / Disable Containment Elimination
    [bool]$EnableContainmentElimination = $true
)

$ErrorActionPreference = "Stop"

# ============================================================
# FUNCTION: Convert IP Address to Numeric
# ============================================================

function ConvertTo-IPNumber {
    param([string]$IP)

    $parsed = [System.Net.IPAddress]::Parse($IP)

    if ($parsed.AddressFamily -ne
        [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "IPv4 only: $IP"
    }

    [uint64]$number = 0

    foreach ($b in $parsed.GetAddressBytes()) {
        $number = ($number * 256) + $b
    }

    return $number
}

# ============================================================
# FUNCTION: Convert Numeric to IP Address
# ============================================================

function ConvertTo-IPString {
    param([uint64]$Number)

    $bytes = [byte[]]@(
        [int](($Number -shr 24) -band 255),
        [int](($Number -shr 16) -band 255),
        [int](($Number -shr 8) -band 255),
        [int]($Number -band 255)
    )

    return ([System.Net.IPAddress]::new($bytes)).ToString()
}

# ============================================================
# FUNCTION: Convert Subnet Mask to Prefix
# ============================================================

function Get-Prefix {
    param([string]$Mask)

    [uint64]$m = ConvertTo-IPNumber $Mask

    $prefix = 0
    $zeroFound = $false

    for ($i = 31; $i -ge 0; $i--) {

        $bit = (($m -shr $i) -band 1)

        if ($bit -eq 1) {

            if ($zeroFound) {
                throw "Invalid subnet mask: $Mask"
            }

            $prefix++
        }
        else {
            $zeroFound = $true
        }
    }

    return $prefix
}

# ============================================================
# FUNCTION: Remove Contained Routes
# ============================================================

function Remove-ContainedRoutes {

    param(
        [System.Collections.Generic.HashSet[string]]$RouteSet
    )

    $entries = @(
        foreach ($entry in $RouteSet) {

            $parts = $entry.Split('/')

            [PSCustomObject]@{
                Key     = $entry
                Network = [uint64]$parts[0]
                Prefix  = [int]$parts[1]
            }
        }
    )

    # Check most specific routes first
    $sorted = $entries | Sort-Object Prefix -Descending

    foreach ($route in $sorted) {

        foreach ($parent in $entries) {

            if ($parent.Prefix -ge $route.Prefix) {
                continue
            }

            [uint64]$mask = 0

            if ($parent.Prefix -gt 0) {

                $mask = ([uint64]4294967295) -shl (32 - $parent.Prefix)

                $mask = $mask -band [uint64]4294967295
            }

            if (($route.Network -band $mask) -eq $parent.Network) {

                $RouteSet.Remove($route.Key) | Out-Null

                Write-Host "Removed contained route: $($route.Key) covered by $($parent.Key)"

                break
            }
        }
    }
}

# ============================================================
# VALIDATION
# ============================================================

if ($MinimumPrefixLength -lt 0 -or
    $MinimumPrefixLength -gt 32) {
    throw "MinimumPrefixLength must be between 0 and 32."
}

if ($MaximumPrefixLength -lt 0 -or
    $MaximumPrefixLength -gt 32) {
    throw "MaximumPrefixLength must be between 0 and 32."
}

if ($MinimumPrefixLength -gt $MaximumPrefixLength) {
    throw "MinimumPrefixLength cannot exceed MaximumPrefixLength."
}

# ============================================================
# READ AND NORMALIZE SOURCE ROUTES
# ============================================================

$routes = @(Import-Csv $InputFile)

$set = [System.Collections.Generic.HashSet[string]]::new()

foreach ($r in $routes) {

    $prefix = Get-Prefix $r.Mask

    $ip = ConvertTo-IPNumber $r.Destination

    [uint64]$mask = 0

    if ($prefix -gt 0) {

        $mask = ([uint64]4294967295) -shl (32 - $prefix)

        $mask = $mask -band [uint64]4294967295
    }

    $network = $ip -band $mask

    $key = "$network/$prefix"

    if (-not $set.Add($key)) {

        Write-Warning "Duplicate route: $key"
    }
}

# ============================================================
# CONTAINMENT ELIMINATION
# ============================================================

if ($EnableContainmentElimination) {

    Write-Host ""
    Write-Host "Containment Elimination: ENABLED" -ForegroundColor Green

    Remove-ContainedRoutes -RouteSet $set

}
else {

    Write-Host ""
    Write-Host "Containment Elimination: DISABLED" -ForegroundColor Yellow
}

# ============================================================
# MERGE EXACT SIBLING NETWORKS
# ============================================================

Write-Host ""
Write-Host "Starting Exact Sibling Merge..."

for ($p = $MaximumPrefixLength;
     $p -gt $MinimumPrefixLength;
     $p--) {

    $blockSize = [uint64]1 -shl (32 - $p)

    $current = @(
        $set | Where-Object {
            $_.EndsWith("/$p")
        }
    )

    foreach ($entry in $current) {

        if (-not $set.Contains($entry)) {
            continue
        }

        $network = [uint64]($entry.Split('/')[0])

        $sibling = $network -bxor $blockSize

        $siblingKey = "$sibling/$p"

        if ($set.Contains($siblingKey)) {

            [uint64]$parentSize = $blockSize * 2

            $parent = [uint64](
                [math]::Floor($network / $parentSize) * $parentSize
            )

            $set.Remove($entry) | Out-Null

            $set.Remove($siblingKey) | Out-Null

            $set.Add("$parent/$($p - 1)") | Out-Null

            Write-Host "Merged: $entry + $siblingKey => $parent/$($p - 1)"
        }
    }
}

# ============================================================
# FINAL CONTAINMENT CLEANUP
# ============================================================

# Remove routes newly covered by merged parent routes
if ($EnableContainmentElimination) {

    Write-Host ""
    Write-Host "Running Final Containment Cleanup..."

    Remove-ContainedRoutes -RouteSet $set
}

# ============================================================
# EXPORT SUMMARIZED ROUTES
# ============================================================

$result = foreach ($entry in $set) {

    $parts = $entry.Split('/')

    $network = [uint64]$parts[0]

    $prefix = [int]$parts[1]

    [uint64]$mask = 0

    if ($prefix -gt 0) {

        $mask = ([uint64]4294967295) -shl (32 - $prefix)

        $mask = $mask -band [uint64]4294967295
    }

    [PSCustomObject]@{
        Destination = ConvertTo-IPString $network
        Mask        = ConvertTo-IPString $mask
    }
}

$result |
    Sort-Object Destination |
    Export-Csv $OutputFile -NoTypeInformation

# ============================================================
# SUMMARY
# ============================================================

Write-Host ""
Write-Host "===================================="
Write-Host "         SUMMARY REPORT"
Write-Host "===================================="

Write-Host "Original routes       : $($routes.Count)"
Write-Host "Summarized routes     : $($result.Count)"
Write-Host "Containment Elimination: $EnableContainmentElimination"
Write-Host "Minimum Prefix Length : $MinimumPrefixLength"
Write-Host "Maximum Prefix Length : $MaximumPrefixLength"

Write-Host "Output File           : $OutputFile"

Write-Host "===================================="
