# WinRoute Manager

A PowerShell-based Windows static route manager for configuring,
monitoring, recovering, auditing, and removing managed IPv4 routes
across multiple gateways.

Designed for Windows 11 and Windows PowerShell 5.1+. The manager
maintains an ownership record of managed routes, distinguishes temporary
and persistent route storage, and avoids deleting routes that are not
recorded as managed.

## Features

-   Manage IPv4 static routes across multiple gateways.
-   Load gateway definitions from `Config\gateway*.json`.
-   Load destination prefixes from gateway-specific CSV files in
    `Routes`.
-   Install routes in `ActiveStore`, and optionally `PersistentStore`.
-   Monitor interfaces and recover missing managed routes.
-   Remove only routes recorded as manager-owned.
-   Detect interface index changes and report route health.
-   Validate configuration and export route status reports to CSV.
-   Centralize logs and coordinate operations with named mutexes.

## Requirements

-   Windows 11 or compatible Windows version with the required NetTCPIP
    cmdlets.
-   Windows PowerShell 5.1 or later.
-   Administrator privileges for route-changing operations.
-   IPv4 interfaces and destination prefixes.

## Project structure

``` text
C:\WINROUTE-MANAGER
├── Backup
├── Config
│   ├── gateway1.json
│   └── gateway2.json
├── Logs
│   └── route-manager.log
├── Routes
│   ├── routes-gateway1.csv
│   └── routes-gateway2.csv
├── Scripts
│   ├── Get-RouteStatus.ps1
│   ├── Install-Routes.ps1
│   ├── Monitor-Routes.ps1
│   ├── Remove-Routes.ps1
│   ├── RouteManager.Common.ps1
│   ├── Summarize-Routes.ps1
│   └── Test-RouteConfig.ps1
└── State
    └── managed-routes.json
```

  Directory   Purpose
  ----------- ---------------------------------------------
  `Config`    Gateway JSON configuration
  `Routes`    Destination route CSV files
  `Scripts`   PowerShell scripts and common library
  `State`     Managed gateway and route ownership records
  `Logs`      Operational log
  `Backup`    State backups and generated reports

Keep this structure intact when moving the project. The scripts derive
the project root from their location.

## Core behavior

### Gateway availability

Each gateway uses a required `InterfaceAlias` and may specify an
optional `DetectSubnet`.

-   Missing interface, interface not `Up`, or no valid IPv4 address
    means `DOWN`.
-   If `DetectSubnet` is set, at least one interface IPv4 address must
    match it for the gateway to be `UP`.
-   If `DetectSubnet` is omitted, an `Up` interface with a valid IPv4
    address is considered `UP`.

This is local interface/subnet detection. It does not ping the next-hop
gateway and does not prove remote reachability.

### `Type` and `Persistent`

`Type` (for example, `DIRECT` or `OPENVPN`) is metadata only. It must
not control routing, monitoring, or policy-store selection.

`Persistent` controls the expected Windows policy stores:

  `Persistent`   Expected stores
  -------------- -------------------------------------
  `true`         `ActiveStore` and `PersistentStore`
  `false`        `ActiveStore` only

A route is considered healthy only when it exists in all stores expected
by its persistence setting and the interface check passes.

### `Enabled` and `Monitor.Enabled`

-   `Enabled = false` disables installation and monitoring for that
    gateway; routes previously managed for it are eligible for cleanup.
-   `Monitor.Enabled = false` disables monitoring/recovery for that
    gateway.
-   The manager uses state records to identify stale managed routes,
    including routes associated with disabled or removed gateway
    configurations.

### Monitor interval

The global monitor interval defaults to 5 seconds. The supported range
is 1--3600 seconds.

## Configuration

Gateway JSON files are discovered using the `gateway*.json` naming
convention. Each gateway definition specifies the gateway identity/name,
descriptive `Type`, next-hop address, `InterfaceAlias`, optional
`DetectSubnet`, enabled state, metric, persistence setting, monitor
setting, and associated route CSV file.

Use the exact property names and nesting in the supplied `gateway*.json`
files as the authoritative configuration schema. Keep each gateway's CSV
reference aligned with its file under `Routes`.

### Address examples

The project examples use private IPv4 addresses for local
gateway/interface settings and documentation-only TEST-NET ranges for
destination prefixes.

  TEST-NET range      Designation
  ------------------- -------------
  `192.0.2.0/24`      TEST-NET-1
  `198.51.100.0/24`   TEST-NET-2
  `203.0.113.0/24`    TEST-NET-3

These TEST-NET ranges are reserved for documentation and testing; they
are not real public destination networks.

## Route CSV files

Each gateway has a corresponding CSV file in `Routes`, containing the
IPv4 destination prefixes to manage. Use the column names and format in
the supplied CSV files as the authoritative format.

Example:

``` csv
Destination
192.0.2.10/32
198.51.100.0/24
203.0.113.0/24
```

Keep gateway and interface details in JSON, not in the route CSV. Ensure
each destination is a valid IPv4 prefix.

## Installation and operation

Open Windows PowerShell as Administrator:

``` powershell
Set-Location C:\WINROUTE-MANAGER
```

### 1. Validate configuration

``` powershell
& ".\Scripts\Test-RouteConfig.ps1"
```

Resolve configuration failures and review warnings before changing
routes.

### 2. Install or reconcile routes

``` powershell
& ".\Scripts\Install-Routes.ps1"
```

The installer reads gateway JSON and route CSV files, checks interface
state, and reconciles the Windows route tables with the desired
configuration and manager state. Review the summary and
`Logs\route-manager.log`.

### 3. Monitor routes

Default interval (5 seconds), console output disabled:

``` powershell
& ".\Scripts\Monitor-Routes.ps1"
```

Custom interval:

``` powershell
& ".\Scripts\Monitor-Routes.ps1" -MonitorIntervalSeconds 10
```

Show console output:

``` powershell
& ".\Scripts\Monitor-Routes.ps1" -ShowConsole
```

Combine options:

``` powershell
& ".\Scripts\Monitor-Routes.ps1" -MonitorIntervalSeconds 10 -ShowConsole
```

The monitor runs continuously until stopped with `Ctrl+C`. Routine
output is file-only by default. When a monitored gateway is up, the
monitor can detect and attempt to recover missing managed routes from
that gateway's CSV file.

### 4. Check route status

``` powershell
& ".\Scripts\Get-RouteStatus.ps1"
```

The script displays managed route health and exports a timestamped CSV
report under `Backup`, for example `route-status-yyyyMMdd-HHmmss.csv`.

### 5. Remove managed routes

``` powershell
& ".\Scripts\Remove-Routes.ps1"
```

The removal script uses `State\managed-routes.json` to identify routes
it owns, backs up state, and verifies removal from relevant policy
stores. Failed removals remain recorded for investigation or retry.

Do not delete the state file as a substitute for route removal.

## Route status meanings

  -----------------------------------------------------------------------
  Status                              Meaning
  ----------------------------------- -----------------------------------
  `HEALTHY`                           Present in all expected policy
                                      stores and interface index matches

  `PARTIAL`                           Present in only some expected
                                      policy stores

  `MISSING`                           Absent from the expected store or
                                      stores

  `INTERFACE CHANGED`                 Current interface index differs
                                      from stored index

  `GATEWAY DOWN`                      Gateway interface does not satisfy
                                      availability checks

  `CHECK ERROR`                       A status check encountered an error

  `INVALID STATE`                     A state entry is invalid or cannot
                                      be evaluated
  -----------------------------------------------------------------------

A `HEALTHY` status confirms local route-table/interface checks. It is
not an end-to-end connectivity test.

## Route summarization

`Summarize-Routes.ps1` provides IPv4 prefix summarization. Depending on
its options, it can eliminate contained prefixes, merge exact sibling
prefixes, apply prefix-length bounds, and export CSV output.

Review its supported parameters before use:

``` powershell
Get-Help ".\Scripts\Summarize-Routes.ps1" -Full
```

Always inspect summarized output before using it for installation
because summarization can change the destination coverage.

## State, ownership, logs, and concurrency

The state file is `State\managed-routes.json`. It records the schema
version, update time, gateway records, and managed route records. It is
an ownership ledger, not merely a cache.

-   Only routes recorded as managed are eligible for manager-driven
    removal.
-   Unmanaged routes must be left untouched.
-   Failed removals should remain recorded for retry or investigation.
-   Do not casually edit or delete state records.
-   Back up state before manual maintenance.

Logs are written to `Logs\route-manager.log`. `RouteManager.Common.ps1`
provides shared functions for logging, state handling, and
synchronization. Named mutexes reduce conflicts between install,
monitor, and remove operations; the monitor also prevents multiple
monitor instances.

## Troubleshooting

### Gateway reports `DOWN`

Check the interface and its IPv4 address:

``` powershell
Get-NetAdapter
Get-NetIPAddress -AddressFamily IPv4
```

If `DetectSubnet` is configured, verify that an interface IPv4 address
belongs to that subnet.

### Route reports `PARTIAL` or `MISSING`

Inspect the destination in the relevant stores:

``` powershell
Get-NetRoute -DestinationPrefix "192.0.2.10/32" -PolicyStore ActiveStore
Get-NetRoute -DestinationPrefix "192.0.2.10/32" -PolicyStore PersistentStore
```

Check `PersistentStore` only when `Persistent = true`. Review the state
file, latest status CSV, and log.

### Interface index changed

``` powershell
Get-NetAdapter |
    Format-Table Name, InterfaceDescription, ifIndex, Status
```

Confirm the intended interface alias, validate configuration, and run
the installer to reconcile the current interface information.

### Route returns after removal

Check whether the destination remains in an enabled gateway's route CSV
and whether the monitor is running. The monitor may recover missing
managed routes for enabled, monitored gateways.

### Unmanaged route exists

A route not recorded in `managed-routes.json` should not be removed by
the manager. Identify its owner and policy store before taking action.

## Safety and limitations

-   Run route-changing scripts elevated.
-   Validate configuration before installation.
-   Back up state before manual edits or recovery.
-   Never assume an unmanaged route belongs to this manager.
-   `Type` is metadata; `Persistent` determines expected policy stores.
-   Gateway detection is based on local interface state and optional
    subnet matching; it does not test next-hop or remote reachability.
-   The manager focuses on IPv4 static routes.
-   TEST-NET ranges are documentation-only.
-   Add the project's chosen license before publishing or distributing
    the repository.
