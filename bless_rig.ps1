<#
.SYNOPSIS
    Bless several FSO or TIM devices concurrently, one process per ST-LINK probe.

.DESCRIPTION
    Thin fan-out wrapper around flash_device.ps1. Each selected station gets its own
    powershell.exe process bound to one probe via -SerialNumber, its own log file, its
    own status file, and its own exit code.

    Running N processes is deliberately the whole mechanism - flash_device.ps1 is
    already stateless and uses GUID temp filenames, so nothing is shared between
    concurrent runs except the firmware image, which is read-only. One station cannot
    stall, fail or crash another, and each process holds its probe for its whole run so
    two processes never fight over one ST-LINK.

    Two ways to consume the result:

      default   - block, print every station's step transitions live as they happen,
                  then a summary table. The terminal is the whole output: the run's
                  working files go to a throwaway %TEMP% folder that is deleted on the
                  way out, so a rig run leaves nothing behind. -KeepLogs retains them.
      -NoWait   - launch and return immediately, leaving the processes running. For the
                  blessing service behind the UI: it polls -StatusDir and pushes each
                  station's state to the front-end independently. Implies -KeepLogs,
                  since the status files ARE the feed.

    Each station writes $StatusDir\station<N>.json, rewritten on every transition:

        { "station": 1, "opCode": "0x11", "serialNumber": "0019...3533",
          "devEui": "0080E1150636DF36", "region": "EU868",
          "step": "WAIT_VERDICT",        // LAUNCH START DEVEUI ERASE KEYS FLASH
                                         // WAIT_VERDICT DONE
          "state": "running",            // running | passed | failed | error
          "message": "DUT running; last read 0x00000000",
          "exitCode": null, "pid": 12345,
          "startedUtc": "...", "updatedUtc": "...", "elapsedSec": 47 }

    'state' is what the UI colours the station dot with; 'devEui' is available from the
    DEVEUI step onward, before anything is erased, for LNS registration.

.PARAMETER DeviceList
    CSV describing the rig. Required columns: SerialNumber, OpCode.
    Optional per-device columns: AppKey, JoinEui, Region.
    See rig_devices.example.csv.

.PARAMETER DryRun
    Validate the list and print exactly what would be launched, touching no hardware.
    Worth doing before a 6-device run - every launch mass-erases a device.

.PARAMETER Secure
    Production only. After the verdicts are in, clear the key/region page at 0x0803F800
    and set RDP=0xBB on every station that cleanly PASSed. Stations that did not pass are
    never touched.

    The pass test is strict: exit code 0 AND a PASS verdict word for this run's -Product:
    the 0xD5 signature, the right product in byte 2, and every fault bit clear. On FSO
    that is exactly 0xD5000000; a TIM pass is 0xD5400000 or 0xD5420000. A device that
    was merely flashed cannot qualify.

    OFF BY DEFAULT AND IT MUST STAY THAT WAY. A bring-up or debug blessing must never lock
    its board. RDP1 is undoable - "-ob RDP=0xAA" in STM32CubeProgrammer - but only by a
    mass erase that hands the device back blank, so an engineer re-flashing the same unit
    all morning would lose their work on the first run.

    Requires -ReadVerdict, since the pass test IS the verdict word. Refuses -NoWait, which
    returns before any verdict exists.

.EXAMPLE
    # Dry run, then bless every station in the list from the command line
    .\bless_rig.ps1 -DeviceList .\rig_devices.csv -DryRun
    .\bless_rig.ps1 -DeviceList .\rig_devices.csv -ReadVerdict

    # Same, but keep each station's raw output to investigate a failure
    .\bless_rig.ps1 -DeviceList .\rig_devices.csv -ReadVerdict -KeepLogs

    # Operator selected stations 1 and 3 in the UI and pressed Start Blessing, with keys
    # minted per blessing and already registered against each station's DevEUI
    .\bless_rig.ps1 -DeviceList .\rig_devices.csv -Stations 1,3 -Region EU868 `
                    -Keys "1=$key1:$eui1,3=$key3:$eui3" `
                    -ReadVerdict -NoWait -StatusDir C:\blessing\status

    # Production: bless, then clear keys and lock every device that cleanly PASSed.
    # One JSON document carries the verdicts AND the securing result.
    .\bless_rig.ps1 -DeviceList .\rig_devices.csv -ReadVerdict -Secure -Json

    # Station 3 passed its hardware and failed only its join. Reboot it and read the
    # verdict again, writing NOTHING, then secure it if it passes this time. Pass the
    # same -Product as the first run: a retry does not reflash, so a TIM board retried
    # without -Product TIM fails as wrong firmware.
    .\bless_rig.ps1 -DeviceList .\rig_devices.csv -Stations 3 -Product TIM -RetryAsStation1 -Secure

.NOTES
    Exit codes: 0 = every device PASSed (or, with -NoWait, all processes launched)
                1 = setup/validation error - reason on stderr, stdout empty under -Json
                2 = at least one device did not PASS
                3 = every device PASSed but securing failed on at least one (-Secure only)

    Under -Secure, exit 2 still means a blessing failure and takes precedence: a device
    that did not pass was never a candidate for securing. Exit 3 is specifically "the
    blessing was clean, the lock was not". Read each station's rdp1 field either way.

    -RetryAsStation1 reuses all of the above unchanged. The only difference is what the
    child does: it reads the factory page, rewrites it with op-code 0x11, hard resets,
    and polls the verdict, instead of mass erasing and flashing. Securing, the summary
    table, -Json and the exit codes are the same code, so a board that passes on a retry
    is cleared and locked by exactly the same rules as one that passed first time.

    A station reports exit 3 if that page rewrite fails, and its board then has NO keys
    and needs a full blessing. That is the one failure mode a normal run does not have.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$DeviceList,

    # Which stations to run. Omit for every row in the device list; pass a subset to
    # flash only those, e.g. -Stations 1,3 for the UI's "station 1 and 3" case. Rows
    # for unselected stations are left completely alone.
    #
    # COMMA-SEPARATED: -Stations 1,3  or  -Stations "1, 3"  or  -Stations 2.
    # Do NOT space-separate ("-Stations 1 3"): under -File the 3 binds positionally to
    # the NEXT parameter and you get a confusing complaint about -Region.
    #
    # Typed [string[]], NOT [int[]], on purpose: under "powershell.exe -File" every
    # argument arrives as a string, and "1,3" coerced to [int] silently becomes 13 (the
    # comma is read as a group separator) - so asking for stations 1 and 3 would fail
    # with "no row for station 13". Parsed by hand below instead.
    [string[]]$Stations,

    # Region for every device in this run, overriding any Region column in the CSV.
    # The blessing UI carries one region per run, so this is its injection point.
    [ValidateSet('AS923','AU915','CN470','CN779','EU433','EU868','KR920','IN865','US915','RU864')]
    [string]$Region,

    # FSO or TIM, for the whole run. Passed to every station, retries included: it picks
    # flash_device.ps1's default image and the verdict rules, because a TIM board writes
    # its MLX status in byte 2 of the verdict. ONE is the blessing server's name for the
    # FSO family, so it is accepted and treated as FSO.
    [ValidateSet('FSO','ONE','TIM')]
    [string]$Product = 'FSO',

    # Per-station key material, freshly minted for this blessing. One entry per selected
    # station, as station=<appKey>:<joinEui>, comma-separated:
    #
    #   -Keys "2=<32 hex>:<16 hex>,3=<32 hex>:<16 hex>"
    #
    # AppKey is 32 hex chars (16 bytes, AES-128); JoinEUI is 16 hex chars (8 bytes,
    # EUI-64). Both are written byte-REVERSED by flash_device.ps1 - pass them in the
    # natural order the LNS shows, exactly as you registered them.
    #
    # Stations may share an AppKey or a JoinEUI: nothing checks that the keys differ.
    #
    # Wins over any AppKey/JoinEui column in the device list. Anything omitted falls back
    # to flash_device.ps1's shared bring-up defaults, which this script warns about,
    # because shipping production devices on a shared root key is a silent defect.
    #
    # [string[]] and hand-parsed for the same reason as -Stations: under
    # "powershell.exe -File" every argument arrives as a string.
    [string[]]$Keys,

    # Off by default: the blessing service polls 0x20003400 itself. Turn this on for a
    # command-line run where you want pass/fail in the summary table.
    [switch]$ReadVerdict,

    # Retry the join on ONE station that is already blessed, as station 1.
    #
    # For the board that passed its hardware and failed only its join. It holds a correct
    # image and correct keys, so there is no mass erase and no firmware write. The factory
    # page is read back, rewritten with op-code 0x11, and the board is reset.
    #
    # 0x11 is US915 channel 0 (EU868 LC1) with a zero join stagger. The op-code's HIGH
    # nibble picks the join CHANNEL, not just a stagger slot - see RegionUS915.c - so a
    # board blessed with 0x33 (slot 3) only ever joins on channel 2. This moves it to
    # channel 0 and drops the wait, the best odds the op-code map offers.
    #
    # The AppKey, JoinEUI and region are written back byte for byte, so the LNS still
    # matches the device. Page 127 only, so the LoRaWAN NVM on page 126 survives and
    # DevNonce stays monotonic - a full re-bless would reset it.
    #
    # The station checks the op-code on its board before erasing anything, so a blank
    # board, an already-secured board or a page no blessing wrote is refused rather than
    # rewritten. Any of the six rig op-codes is accepted: the code follows the station's
    # rank in the run that blessed it, so a board from another slot is NOT detected.
    # A board left at 0x11 by an earlier failed retry is reset without a rewrite, so a
    # second retry costs no flash cycle.
    #
    # ONE STATION PER RUN, enforced below: two boards forced to 0x11 would join on the
    # same channel with no stagger, which is the collision the stagger exists to prevent.
    #
    # Implies -ReadVerdict. Refuses -Keys, -Region and -FirmwarePath: the keys already on
    # the board are preserved, so accepting them would misrepresent what reached it.
    #
    # Combine with -Secure. A board that passes on a retry goes through exactly the same
    # gate as one that passed first time: page 127 cleared, RDP1 set, in this same run.
    #
    # OPERATOR MUST BE AT THE BENCH. The reboot re-runs the whole DUT, and the PIR check
    # waits up to 7.5 s for motion. An unattended retry reports a PIR fault on a good board.
    [switch]$RetryAsStation1,

    # Production only: clear the key page and set RDP=0xBB on every cleanly PASSed
    # station, once the verdicts are in. See the .PARAMETER block above - this is off by
    # default and must stay that way.
    [switch]$Secure,

    [string]$FirmwarePath,

    # Per-station stdout/stderr. Defaults to a throwaway folder under %TEMP% that is
    # DELETED when the run ends - see -KeepLogs. Passing an explicit path implies
    # -KeepLogs, because asking for a specific location means you want to read it.
    [string]$LogDir,

    # Keep the run directory (child stdout/stderr + status files) instead of deleting it.
    #
    # These files are not optional machinery: Start-Process can only redirect a child's
    # output to a real file, and the live monitor works by reading the status files. So a
    # run always writes them - this switch only decides whether they still exist
    # afterwards. Off by default so a rig run leaves nothing behind; turn it on when you
    # need to see what a child actually printed, which is the only place the
    # STM32_Programmer_CLI error text survives.
    [switch]$KeepLogs,

    # Where the per-station status files land: one station<N>.json per selected station,
    # each owned by exactly one process and rewritten on every step transition. This is
    # the blessing UI's feed - it watches this directory and maps station<N>.json onto
    # the Station N column. Defaults to a 'status' folder inside -LogDir.
    [string]$StatusDir,

    # Launch the station processes and return immediately, instead of waiting for them.
    # For the blessing service behind the UI: "Start Blessing" fans out and comes straight
    # back, then the service polls -StatusDir and pushes each station's state to the
    # front-end on its own timeline. Without this, the script blocks and prints the
    # transitions itself, which is what you want from the command line.
    [switch]$NoWait,

    # 24000 to match flash_device.ps1's default. Drop to 8000 or 4000 if connects or
    # verifies start failing - it is the first thing to try when a probe is marginal.
    [int]$Freq = 24000,
    [int]$VerdictTimeoutSec = 180,

    # How often the monitor re-reads the station status files and checks whether the
    # children have exited. This loop does no SWD work at all - it reads a small JSON
    # file per station - so the old 2000 ms only ever delayed the summary, and with it
    # the -Json document, by up to 2 s after every device had already finished.
    [int]$MonitorPollMs = 200,

    # Passed to each child as -VerdictPollMs. See flash_device.ps1: the gap between
    # verdict reads once the device is running its DUT.
    [int]$VerdictPollMs = 400,
    [int]$OverallTimeoutSec = 600,

    # The summary table prints Station and Verdict only. Turn this on for the full
    # row - serial, op-code, DevEUI, decoded faults, exit code and result text - which
    # is what you want when a station fails and you need to know why.
    [switch]$FullSummary,

    # Print ONE JSON document and nothing else. For the Node service calling this
    # blocking: stdout is JSON.parse-able as-is, with no banner, no live transitions
    # and no table to scrape. Every human-facing line is suppressed, so a parse error
    # means a real failure rather than decoration leaking in.
    #
    # For live progress use -NoWait -StatusDir instead and poll station<N>.json; this
    # switch is for the "run it and give me the result" call.
    #
    # Check the exit code BEFORE parsing. A setup or validation error (exit 1) fails
    # before any station runs, so there is no result to report and stdout is empty.
    # Exit 0 and exit 2 both emit the document.
    #
    # On exit 1, read STDERR for the reason: the refusal is written there as plain
    # lines, one per problem, e.g. "station 2 has keys given more than once". Capture it -
    # discarding stderr turns every validation failure into a bare exit 1.
    [switch]$Json,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# One spelling from here on. ValidateSet is case-insensitive, so 'tim' arrives as typed.
$Product = $Product.ToUpper()
if ($Product -eq 'ONE') { $Product = 'FSO' }

if ($Json) {
    # Silence every human-facing line from one place. A script-scope function shadows
    # the Write-Host cmdlet, so every call site goes quiet without touching any of
    # them. Refusals are exempt - they go through Write-Diag below, to stderr, because a
    # run that cannot start must still say why.
    #
    # Declared with no param block on purpose: a simple function swallows any
    # arguments, including -ForegroundColor, where an advanced one would reject them.
    # The Format-Table calls write to the success stream instead and are gated
    # separately, at each call site.
    function Write-Host { }
}

# Setup/validation diagnostics, for the lines that decide the run cannot start.
#
# These must survive -Json. Write-Host is a no-op there, so routing a refusal through
# it left the caller with exit 1, an empty stdout and no idea what was wrong - a
# malformed -Keys entry and an unreadable device list looked identical. stderr is the right
# channel: stdout stays a single parse-able document, and the reason travels with it.
#
# [Console]::Error rather than Write-Error on purpose - Write-Error decorates the text
# with the exception, the call site and a stack position, which the caller would have
# to strip to recover one sentence.
function Write-Diag {
    param(
        [string[]]$Lines,
        [ValidateSet('Red', 'Yellow')]
        [string]$Colour = 'Red'
    )
    foreach ($line in $Lines) {
        if ($Json) { [Console]::Error.WriteLine($line) }
        else { Write-Host $line -ForegroundColor $Colour }
    }
}

# Op-code table and the rule that picks a station's op-code, shared with
# flash_device.ps1. Defines $OPCODE_BY_STATION, $VALID_OPCODES, $VALID_STATIONS,
# Get-RunOpCodes and the other helpers.
. (Join-Path $PSScriptRoot 'rig_layout.ps1')
$OPCODE_BY_POSITION = $OPCODE_BY_STATION

$deviceScript = Join-Path $PSScriptRoot 'flash_device.ps1'
if (-not (Test-Path $deviceScript)) { throw "flash_device.ps1 not found next to this script: $deviceScript" }
if (-not (Test-Path $DeviceList)) { throw "Device list not found: $DeviceList" }

# --- -Secure constants and preconditions ---------------------------------
# The page holding the factory data. device_dut.h calls the address
# FACTORY_PROD_ADDRESS; flash_device.ps1 writes the 56-byte page there. STM32WL55 pages
# are 2 KB, so 0x0803F800 is page 127, the last page of the 256 KB flash.
# enable_security.bat erased the same page number.
$FACTORY_PAGE_NUM = 127

# RDP level 1. NOT a parameter, because 0xCC is RDP level 2 and that one is final: it
# erases nothing but permanently disables debug access with no regression path at all.
# 0xBB by contrast is undoable with "-ob RDP=0xAA", which mass erases the device and
# hands it back blank - a locked board is a reflash, not a write-off. One mistyped
# character is the difference, so the value cannot be passed in.
$RDP_LEVEL_1 = '0xBB'

# Fourth copy of this path: flash_device.ps1, scan_rig.ps1 and enable_security.bat's
# setenv.bat hold the others. Only used under -Secure. If a fifth ever appears, move it
# into rig_layout.ps1 instead.
$CUBE_CLI = "C:\Program Files\STMicroelectronics\STM32Cube\STM32CubeProgrammer\bin\STM32_Programmer_CLI.exe"

# Refuse, rather than silently do nothing. Both of the first two would otherwise make
# -Secure an expensive no-op that looks like it worked: without -ReadVerdict there is no
# verdict word for any station to match, and under -NoWait this script returns before a
# single verdict exists.
# --- -RetryAsStation1 preconditions --------------------------------------
# The parameters that describe what to WRITE are refused rather than ignored. A retry
# writes nothing, so accepting -Keys would let an operator believe fresh key material
# reached the board when it did not - and that is a device the LNS no longer matches.
if ($RetryAsStation1) {
    $retryProblems = @()
    foreach ($opt in @('Keys', 'Region', 'FirmwarePath')) {
        if ($PSBoundParameters.ContainsKey($opt)) {
            $retryProblems += "-$opt cannot be combined with -RetryAsStation1: a retry preserves the keys already on the board. Drop it, or run a full blessing."
        }
    }
    if ($retryProblems.Count -gt 0) {
        Write-Diag "Cannot run with -RetryAsStation1:"
        Write-Diag @($retryProblems | ForEach-Object { "  - $_" })
        exit 1
    }
    # Reading the new verdict IS the retry. Turned on rather than demanded: -Secure
    # below already requires it, and making the operator type both every time is noise
    # rather than safety.
    if (-not $ReadVerdict) {
        $ReadVerdict = $true
        Write-Host "-RetryAsStation1 implies -ReadVerdict." -ForegroundColor DarkGray
    }
}

if ($Secure) {
    $secureProblems = @()
    if ($NoWait) {
        $secureProblems += "-Secure cannot be combined with -NoWait: this script returns before any verdict exists. Bless with -NoWait, then secure in a separate blocking call."
    }
    if (-not $ReadVerdict) {
        $secureProblems += "-Secure requires -ReadVerdict: the pass test is the DUT verdict word, so without it no station could ever qualify."
    }
    if (-not (Test-Path $CUBE_CLI)) {
        $secureProblems += "STM32_Programmer_CLI not found, and -Secure needs it: $CUBE_CLI"
    }
    if ($secureProblems.Count -gt 0) {
        Write-Diag "Cannot run with -Secure:"
        Write-Diag @($secureProblems | ForEach-Object { "  - $_" })
        exit 1
    }
}

function Invoke-CliParallel {
    <#
      Run one STM32_Programmer_CLI call per item, concurrently, and return each one's
      exit code. Used only by -Secure.

      Real CLI processes rather than child powershell.exe: scan_rig.ps1 measured a
      powershell spawn at 1120 ms per station for work that was one CLI call underneath,
      so there is no reason to pay it here either.

      $Items each carry .Key (the station) and .CliArgs (string[]). Results keep .Key so
      a caller can match a result back to its station.
    #>
    param([Parameter(Mandatory = $true)][object[]]$Items)

    $results = New-Object System.Collections.Generic.List[object]
    if ($Items.Count -eq 0) { return $results.ToArray() }

    $running = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $CUBE_CLI
        $psi.Arguments              = ($item.CliArgs -join ' ')
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true

        $p = [System.Diagnostics.Process]::Start($psi)

        # Touching .Handle NOW is what makes .ExitCode readable later - the same trap
        # this script already documents at its Start-Process call below.
        $null = $p.Handle

        # Read both pipes asynchronously BEFORE waiting. A synchronous ReadToEnd after
        # WaitForExit deadlocks once the CLI writes more than the pipe buffer holds.
        $running.Add([pscustomobject]@{
            Key = $item.Key; Proc = $p
            OutTsk = $p.StandardOutput.ReadToEndAsync()
            ErrTsk = $p.StandardError.ReadToEndAsync()
        })
    }

    foreach ($r in $running) {
        $r.Proc.WaitForExit()
        $results.Add([pscustomobject]@{
            Key = $r.Key; ExitCode = $r.Proc.ExitCode
            StdOut = $r.OutTsk.Result; StdErr = $r.ErrTsk.Result
        })
        $r.Proc.Dispose()
    }
    return $results.ToArray()
}

function Get-CliFailureLine {
    <# Last useful line of a failed CLI call, for the message column. #>
    param([string]$StdOut, [string]$StdErr, [int]$ExitCode)
    foreach ($src in @($StdErr, $StdOut)) {
        if (-not $src) { continue }
        $err = @($src -split "`r?`n" | Where-Object { $_ -match '(?i)error|fail|cannot|unable' })
        if ($err.Count -gt 0) { return ([string]$err[-1]).Trim() }
    }
    return "CLI exit $ExitCode"
}

if (-not $LogDir) {
    $LogDir = Join-Path $env:TEMP ('fso_rig\{0:yyyyMMdd_HHmmss}' -f (Get-Date))
}
if (-not $StatusDir) { $StatusDir = Join-Path $LogDir 'status' }

# Delete the run directory afterwards unless something needs it to survive:
#   -KeepLogs                    asked for explicitly
#   -LogDir / -StatusDir         a named location means the caller intends to read it
#   -NoWait                      the children outlive this script and the service polls
#                                the status files; deleting them would break the UI feed
$keepRunDir = $KeepLogs -or $NoWait -or
              $PSBoundParameters.ContainsKey('LogDir') -or
              $PSBoundParameters.ContainsKey('StatusDir')

# --- Load and validate the rig layout ------------------------------------
$rows = @(Import-Csv -Path $DeviceList)
if ($rows.Count -eq 0) { throw "Device list is empty: $DeviceList" }

$cols = $rows[0].PSObject.Properties.Name
$problems = @()
if ($cols -notcontains 'SerialNumber') {
    $problems += "missing required column 'SerialNumber' (found: $($cols -join ', '))"
}
# Prefer Position: it is the rig's own identifier for the physical station. An OpCode
# column is still accepted and must match the station's fixed code, but it only names
# the station (its low nibble). The code written to a board follows the station's rank
# in the run - see "Op-codes for this run" below.
if (($cols -notcontains 'Position') -and ($cols -notcontains 'OpCode')) {
    $problems += "need a 'Position' column (1-6, preferred) or an explicit 'OpCode' column (found: $($cols -join ', '))"
}
if ($problems.Count -gt 0) {
    Write-Diag "Device list is not usable:"
    Write-Diag @($problems | ForEach-Object { "  - $_" })
    exit 1
}

# Resolve Position -> OpCode, and cross-check any explicitly supplied OpCode.
foreach ($r in $rows) {
    $hasPos = ($cols -contains 'Position') -and $r.Position
    if ($hasPos) {
        $pos = 0
        if (-not [int]::TryParse([string]$r.Position, [ref]$pos) -or -not $OPCODE_BY_POSITION.ContainsKey($pos)) {
            $problems += "Position '$($r.Position)' (SN $($r.SerialNumber)) must be 1-6"
            continue
        }
        $expected = $OPCODE_BY_POSITION[$pos]
        if (($cols -contains 'OpCode') -and $r.OpCode) {
            if ($r.OpCode -ne $expected) {
                $problems += "Position $pos must use OpCode $expected, not $($r.OpCode) (SN $($r.SerialNumber)) - the low nibble is the rig position"
            }
        }
        else {
            $r | Add-Member -NotePropertyName OpCode -NotePropertyValue $expected -Force
        }
    }
}
if (-not ($cols -contains 'OpCode')) { $cols = @($cols) + 'OpCode' }

# Guarantee the property exists on every row before it is read. Under StrictMode,
# touching a property a row never had is a terminating error, so a row with a blank
# Position and no OpCode column would blow up with a stack trace instead of being
# reported as the list problem it actually is.
foreach ($r in $rows) {
    if (-not $r.PSObject.Properties['OpCode']) {
        $r | Add-Member -NotePropertyName OpCode -NotePropertyValue $null -Force
    }
}

foreach ($r in $rows) {
    if (-not $r.SerialNumber) { $problems += "a row has an empty SerialNumber" }
    if (-not $r.OpCode) {
        $problems += "row for SN $($r.SerialNumber) has neither a Position (1-6) nor an OpCode"
    }
    elseif ($VALID_OPCODES -notcontains $r.OpCode) {
        $problems += "OpCode '$($r.OpCode)' (SN $($r.SerialNumber)) is not one of: $($VALID_OPCODES -join ', ')"
    }
}

# Duplicate probes would fight over one device. A duplicate fixed op-code means two
# rows for the same physical station, so the station would be selected twice and its
# status file written by two processes.
foreach ($dup in ($rows | Group-Object SerialNumber | Where-Object { $_.Count -gt 1 })) {
    $problems += "SerialNumber $($dup.Name) appears $($dup.Count) times"
}
foreach ($dup in ($rows | Group-Object OpCode | Where-Object { $_.Count -gt 1 })) {
    $problems += "OpCode $($dup.Name) appears $($dup.Count) times - those rows name the same station"
}

if ($problems.Count -gt 0) {
    Write-Diag "Device list is not usable:"
    Write-Diag @($problems | ForEach-Object { "  - $_" })
    exit 1
}

# --- Select stations -----------------------------------------------------
# Validation above ran against the WHOLE list on purpose: a duplicate serial or a bad
# op-code anywhere is a config error worth catching even if this run skips that row.
if ($PSBoundParameters.ContainsKey('Stations') -and $Stations) {
    # Flatten "1,3" / "1 3" / "1, 3" into distinct integers.
    $wanted = New-Object System.Collections.Generic.List[int]
    $bad = @()
    foreach ($tok in ($Stations -split '[,\s]+')) {
        if (-not $tok) { continue }
        $n = 0
        if ([int]::TryParse($tok, [ref]$n) -and $VALID_STATIONS -contains $n) {
            if (-not $wanted.Contains($n)) { $wanted.Add($n) }
        }
        else { $bad += $tok }
    }
    if ($bad.Count -gt 0) {
        Write-Diag ("Bad -Stations value(s): {0}. Valid stations are {1}." -f `
            ($bad -join ', '), ($VALID_STATIONS -join ', '))
        exit 1
    }

    $available = @($rows | ForEach-Object { [Convert]::ToInt32($_.OpCode, 16) -band 0x0F })
    $missing = @($wanted | Where-Object { $available -notcontains $_ })
    if ($missing.Count -gt 0) {
        Write-Diag ("Device list has no row for station(s): {0}. It defines stations: {1}." -f `
            ($missing -join ', '), (($available | Sort-Object) -join ', '))
        exit 1
    }

    $rows = @($rows | Where-Object { $wanted -contains ([Convert]::ToInt32($_.OpCode, 16) -band 0x0F) })
    Write-Host ("Selected station(s): {0}" -f (($wanted | Sort-Object) -join ', ')) -ForegroundColor Cyan
}

# One board at a time under -RetryAsStation1. Every board it touches is forced to op-code
# 0x11, so two of them would transmit their joins on the same channel at the same instant.
# That is precisely the collision the per-station stagger exists to prevent, and it would
# make the retry less likely to succeed than the failure it is meant to fix.
if ($RetryAsStation1 -and @($rows).Count -gt 1) {
    Write-Diag ("-RetryAsStation1 runs ONE station at a time, because it forces op-code 0x11 on every board it touches. Two boards would then join on the same channel with no stagger. Selected: {0}." -f `
        ((@($rows | ForEach-Object { [Convert]::ToInt32($_.OpCode, 16) -band 0x0F }) | Sort-Object) -join ', '))
    exit 1
}

# --- Op-codes for this run ----------------------------------------------
# The op-code follows each station's RANK in this run, not its physical number. The
# selected stations are sorted low to high, and the Nth one gets slot N's code: 0x11,
# 0x22, 0x33, 0x14, 0x25, 0x36. So -Stations 1,4 gives station 1 0x11 and station 4
# 0x22, and a full six-station run gives exactly the fixed table. Each slot is used once
# per run, so every board still gets its own join stagger.
#
# Each child receives the same list as -RunStations and works out its own code with the
# same helper, Get-RunOpCodes. This map feeds the launch table, the status seed and the
# log names, so all three show the code the child actually writes.
#
# $r.OpCode keeps the device list's FIXED code from here on. It only names the physical
# station, through its low nibble, and is never written to a board.
#
# Under -RetryAsStation1 the run is one station, so its slot is 1 and its code 0x11,
# which is the code the retry writes.
$runStations = @($rows | ForEach-Object { [Convert]::ToInt32($_.OpCode, 16) -band 0x0F } | Sort-Object)
$runOpCodes  = Get-RunOpCodes -Stations $runStations

# --- Parse -Keys --------------------------------------------------------
# station -> @{ AppKey; JoinEui }. Validated here rather than in the child so a bad
# allocation is refused BEFORE any device is erased - a station that fails validation
# mid-run would already have lost its keys and NVM.
$stationKeys = @{}
if ($Keys) {
    $selected = @($rows | ForEach-Object { [Convert]::ToInt32($_.OpCode, 16) -band 0x0F })
    $problems = @()
    foreach ($tok in ($Keys -split ',')) {
        $tok = $tok.Trim()
        if (-not $tok) { continue }
        if ($tok -notmatch '^\s*(\d+)\s*=\s*([0-9A-Fa-f]{32})\s*:\s*([0-9A-Fa-f]{16})\s*$') {
            $problems += "'$tok' is not station=<32 hex appKey>:<16 hex joinEui>"
            continue
        }
        $st = [int]$Matches[1]; $ak = $Matches[2].ToUpper(); $je = $Matches[3].ToUpper()
        if ($VALID_STATIONS -notcontains $st) {
            $problems += "station $st is not one of $($VALID_STATIONS -join ', ')"
        }
        elseif ($stationKeys.ContainsKey($st)) {
            $problems += "station $st has keys given more than once"
        }
        elseif ($selected -notcontains $st) {
            # Not a warning: keys allocated for a station that is not being blessed means
            # the caller's station list and its key allocation disagree, and the likeliest
            # explanation is that some OTHER station is about to get the wrong keys.
            $problems += "keys given for station $st, which is not in this run (running: $(($selected | Sort-Object) -join ', '))"
        }
        else {
            $stationKeys[$st] = @{ AppKey = $ak; JoinEui = $je }
        }
    }

    # No check that keys differ between stations. The caller owns key allocation, so two
    # stations may share an AppKey or a JoinEUI; each is written exactly as given.

    if ($problems.Count -gt 0) {
        Write-Diag "Key allocation is not usable:"
        Write-Diag @($problems | ForEach-Object { "  - $_" })
        exit 1
    }

    $noKeys = @($selected | Where-Object { -not $stationKeys.ContainsKey($_) } | Sort-Object)
    if ($noKeys.Count -gt 0) {
        Write-Diag -Colour Yellow ("WARNING: no keys given for station(s) $($noKeys -join ', ') - they will be blessed with the SHARED bring-up AppKey")
    }
}

# --- Build the launch plan ----------------------------------------------
$plan = @()
foreach ($r in $rows) {
    # Pass the station and the run's station list, not the op-code: flash_device.ps1
    # works out its own code with Get-RunOpCodes, the helper that built $runOpCodes
    # above, so there is one place that decides the op-code. -Station stays the PHYSICAL
    # station, because the child names itself with it in station<N>.json, which the front
    # end reads. The probe serial is passed explicitly so the child never has to re-read
    # the device list.
    #
    # The list is sent as one token, "1,4", with no spaces: Start-Process joins the
    # arguments with spaces, so "1, 4" would split into two arguments.
    $station = ($r.OpCode | ForEach-Object { [Convert]::ToInt32($_, 16) -band 0x0F })
    $opCode  = $runOpCodes[$station]
    $statusFile = Join-Path $StatusDir ("station{0}.json" -f $station)
    $a = @('-Station', $station, '-RunStations', ($runStations -join ','),
           '-SerialNumber', $r.SerialNumber, '-Product', $Product,
           '-Freq', $Freq, '-VerdictTimeoutSec', $VerdictTimeoutSec,
           '-VerdictPollMs', $VerdictPollMs,
           '-StatusFile', $statusFile)

    # Only wait for the DUT result if explicitly asked. By default the blessing service
    # polls 0x20003400 itself, so the child just flashes and exits.
    if ($ReadVerdict) { $a += '-ReadVerdict' }
    if ($RetryAsStation1) { $a += '-RetryAsStation1' }

    # Resolve overrides into one value per option BEFORE emitting them. Appending as we
    # go would emit "-Region X -Region Y" when the CSV has a Region column and -Region is
    # also passed, and PowerShell rejects a parameter specified twice - so the whole
    # station would fail to launch with a binding error rather than honouring the override.
    #
    # Precedence, lowest to highest:
    #   flash_device.ps1's own bring-up defaults  (anything left unset here)
    #   device list column                        (per-station, static)
    #   -Region                                   (whole run)
    #   -Keys                                     (per-station, minted for this blessing)
    # Skipped entirely under -RetryAsStation1. -Keys/-Region/-FirmwarePath are already
    # refused above, and this also drops any AppKey/JoinEui/Region columns the device list
    # happens to carry, so a retry can never hand the child key material it will not use.
    if (-not $RetryAsStation1) {
        $override = @{}
        foreach ($opt in @('AppKey', 'JoinEui', 'Region')) {
            if (($cols -contains $opt) -and $r.$opt) { $override[$opt] = $r.$opt }
        }
        if ($Region) { $override['Region'] = $Region }
        if ($stationKeys.ContainsKey($station)) {
            $override['AppKey']  = $stationKeys[$station].AppKey
            $override['JoinEui'] = $stationKeys[$station].JoinEui
        }
        foreach ($opt in $override.Keys) { $a += @("-$opt", $override[$opt]) }
        if ($FirmwarePath) { $a += @('-FirmwarePath', $FirmwarePath) }
    }

    $opCodeValue = [Convert]::ToInt32($opCode, 16)
    $plan += [pscustomobject]@{
        Station      = $station
        SerialNumber = $r.SerialNumber
        OpCode       = $opCode
        FreqPlan     = ($opCodeValue -shr 4) -band 0x0F
        Slot         = $opCodeValue -band 0x0F
        StaggerMs    = ((($opCodeValue -band 0x0F) - 1) * 2000)
        # Shown in the launch table so an operator can see at a glance which stations got
        # keys from -Keys, rather than finding out from the LNS later.
        Keys         = $(if ($RetryAsStation1) { 'on device' }
                         elseif ($stationKeys.ContainsKey($station)) { 'given' }
                         else { 'default' })
        Args         = $a
        Log          = Join-Path $LogDir ("{0}_{1}.log" -f $r.SerialNumber, $opCode)
        ErrLog       = Join-Path $LogDir ("{0}_{1}.err.log" -f $r.SerialNumber, $opCode)
        StatusFile   = $statusFile
        Process      = $null
        ExitCode     = $null
        Killed       = $false
        LastStep     = ''       # monitor bookkeeping: only print on change
    }
}

$runKind = $(if ($RetryAsStation1) { 'join retry (as station 1)' } else { 'blessing' })
Write-Host "$Product rig $runKind - $($plan.Count) device(s)" -ForegroundColor White
Write-Host "  device list : $DeviceList"
if ($keepRunDir) {
    Write-Host "  logs        : $LogDir"
    Write-Host "  status      : $StatusDir"
}
else {
    Write-Host "  logs        : none kept (temporary; pass -KeepLogs to retain)"
}
if (-not $Json) {
    $plan | Format-Table Station, SerialNumber, OpCode, FreqPlan, Slot, StaggerMs, Keys -AutoSize
}

$plansOnSameFreq = $plan | Group-Object FreqPlan | Where-Object { $_.Count -gt 1 }
foreach ($g in $plansOnSameFreq) {
    Write-Host ("note: {0} devices share frequency plan {1} - their join stagger ({2} ms) is what keeps them from colliding." -f `
        $g.Count, $g.Name, (($g.Group | ForEach-Object { $_.StaggerMs }) -join '/')) -ForegroundColor DarkGray
}

if ($DryRun) {
    if ($Json) {
        # Emit parseable stdout here too, so a caller can JSON.parse unconditionally
        # on exit 0 instead of special-casing the dry run.
        ConvertTo-Json -Depth 3 -InputObject ([pscustomobject]@{
            dryRun   = $true
            stations = @($plan | ForEach-Object { $_.Station })
            total    = @($plan).Count
        })
    }
    Write-Host ""
    Write-Host "DRY RUN - nothing launched, no device touched." -ForegroundColor Yellow
    foreach ($p in $plan) {
        # Mask the AppKey. A dry run exists to check the launch plan, not the key bytes,
        # and its whole point is being safe to paste into a ticket or a chat.
        $shown = @()
        for ($i = 0; $i -lt $p.Args.Count; $i++) {
            if ($i -gt 0 -and $p.Args[$i - 1] -eq '-AppKey') { $shown += '<32 hex, masked>' }
            else { $shown += $p.Args[$i] }
        }
        Write-Host "  powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$deviceScript`" $($shown -join ' ')"
    }
    exit 0
}

Write-Host ""
if ($RetryAsStation1) {
    Write-Host "Join retry as station 1: ERASES AND REWRITES page 127 (op-code -> 0x11)." -ForegroundColor Yellow
    Write-Host "  No mass erase, no firmware write. AppKey, JoinEUI and region are preserved." -ForegroundColor DarkGray
    Write-Host "  Page 126 (LoRaWAN NVM, DevNonce) is not touched." -ForegroundColor DarkGray
    Write-Host "  If the write fails after the erase, the board has NO keys and needs a full blessing." -ForegroundColor Yellow
    Write-Host "STAY AT THE BENCH. The reboot re-runs the whole DUT, and the PIR check waits up to 7.5s for motion." -ForegroundColor Yellow
}
else {
    Write-Host "Each launch MASS ERASES its device." -ForegroundColor Yellow
}

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
New-Item -ItemType Directory -Path $StatusDir -Force | Out-Null

# --- Launch ------------------------------------------------------------
# Start-Process rather than Start-Job: real separate processes, per-device stdout/stderr
# redirection, and a trustworthy ExitCode - no PS job serialisation in the way.
#
# One process per station is the whole isolation model. Each child is bound to its own
# probe by sn=, writes its own log and its own status file, and returns its own exit
# code, so a station that hangs, fails or has its probe yanked cannot affect the others.
foreach ($p in $plan) {
    # Seed the status file before launching. If the child dies so early it never writes
    # one (bad ExecutionPolicy, missing script), the UI still sees that station as
    # 'launching' and then stale, rather than showing no row at all.
    $seed = [pscustomobject]@{
        station = $p.Station; opCode = $p.OpCode; serialNumber = $p.SerialNumber
        devEui = ''; region = $Region; step = 'LAUNCH'; state = 'running'
        message = 'process starting'; exitCode = $null; pid = $null
        startedUtc = (Get-Date).ToUniversalTime().ToString('o')
        updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        elapsedSec = 0
    }
    [System.IO.File]::WriteAllText($p.StatusFile, ($seed | ConvertTo-Json -Depth 3))

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $deviceScript) + $p.Args
    $p.Process = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList `
        -RedirectStandardOutput $p.Log -RedirectStandardError $p.ErrLog `
        -PassThru -NoNewWindow

    # Touching .Handle NOW is what makes .ExitCode readable later. Without it, .NET
    # releases the handle when the process ends and ExitCode comes back empty - which
    # is exactly why the summary showed "no exit code" for devices that ran fine.
    # WaitForExit() alone does not fix it; verified both ways.
    $null = $p.Process.Handle

    Write-Host ("  launched station {0} SN {1} opcode {2} -> pid {3}" -f `
        $p.Station, $p.SerialNumber, $p.OpCode, $p.Process.Id) -ForegroundColor Cyan
}

# --- Hand off (service mode) -------------------------------------------
# The processes are running and each owns its probe. Return now so the caller - the
# blessing service - can poll $StatusDir and drive the UI at its own pace. Deliberately
# no cleanup here: killing the children on exit is exactly what must NOT happen.
if ($NoWait) {
    Write-Host ""
    Write-Host "$($plan.Count) station process(es) running independently." -ForegroundColor Green
    Write-Host "  status files : $StatusDir\station<N>.json"
    Write-Host "  pids         : $(($plan | ForEach-Object { '{0}={1}' -f $_.Station, $_.Process.Id }) -join '  ')"
    exit 0
}

# --- Monitor -----------------------------------------------------------
# Poll every station's status file and report each transition as it happens. Reading the
# files rather than the children's stdout keeps this loop immune to redirection buffering:
# a child can be mid-write and the worst case is one skipped poll.
function Read-StationStatus {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) }
    catch { return $null }   # caught mid-rename; next poll gets it
}

function Get-VerdictClass {
    <#
      'pass', 'fail' or '' for a logged verdict string. Used by the no-exit-code fallback
      and by -Secure, so the two can never disagree about what a pass is.

        - Get-VerdictProduct names the product that wrote the word, or $null if it is
          not a verdict. It lives in rig_layout.ps1 and flash_device.ps1 uses the same
          function, so this script cannot accept a word that one rejects.
        - A verdict from the other product's firmware is a fail, whatever its bits say.
        - Otherwise zero fault bits is a pass.

      '' means the string is not a verdict for any product.
    #>
    param([string]$Verdict)
    try { $v = [Convert]::ToUInt32($Verdict, 16) } catch { return '' }
    $wordProduct = Get-VerdictProduct -Word $v
    if (-not $wordProduct) { return '' }
    if ($wordProduct -ne $Product) { return 'fail' }
    if (($v -band $VERDICT_FAULT_MASK) -eq 0) { return 'pass' }
    return 'fail'
}

Write-Host ""
Write-Host "Monitoring $($plan.Count) station(s) in parallel (verdict timeout ${VerdictTimeoutSec}s, overall cap ${OverallTimeoutSec}s)..."
$deadline = (Get-Date).AddSeconds($OverallTimeoutSec)
while ((Get-Date) -lt $deadline) {
    foreach ($p in $plan) {
        $s = Read-StationStatus -Path $p.StatusFile
        if ($null -eq $s) { continue }
        # Only print when this station actually moved on, so a 3-minute verdict wait does
        # not bury the other stations' transitions in repeated lines.
        $key = "$($s.step)/$($s.state)"
        if ($key -eq $p.LastStep) { continue }
        $p.LastStep = $key

        $colour = switch ($s.state) {
            'passed' { 'Green' }
            'failed' { 'Red' }
            'error'  { 'Red' }
            default  { 'Gray' }
        }
        Write-Host ("  [{0:HH:mm:ss}] station {1}  {2,-12} {3,-7} {4}" -f `
            (Get-Date), $s.station, $s.step, $s.state, $s.message) -ForegroundColor $colour
    }

    $running = @($plan | Where-Object { -not $_.Process.HasExited })
    if ($running.Count -eq 0) { break }
    Start-Sleep -Milliseconds $MonitorPollMs
}

foreach ($p in $plan) {
    if (-not $p.Process.HasExited) {
        Write-Host ("  overall timeout - killing pid {0} (station {1}, SN {2})" -f `
            $p.Process.Id, $p.Station, $p.SerialNumber) -ForegroundColor Yellow
        try { $p.Process.Kill() } catch { }
        $p.Killed = $true

        # The child cannot write its own terminal status once killed, so stamp it here.
        # Otherwise the UI would keep showing that station mid-step forever.
        try {
            $s = Read-StationStatus -Path $p.StatusFile
            $lastStep = 'UNKNOWN'
            if ($null -ne $s) { $lastStep = $s.step }
            $killed = [pscustomobject]@{
                station = $p.Station; opCode = $p.OpCode; serialNumber = $p.SerialNumber
                devEui = $(if ($null -ne $s) { $s.devEui } else { '' })
                region = $Region; step = $lastStep; state = 'error'
                message = "killed after overall timeout ${OverallTimeoutSec}s"
                exitCode = $null; pid = $p.Process.Id
                startedUtc = $(if ($null -ne $s) { $s.startedUtc } else { '' })
                updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
                elapsedSec = $OverallTimeoutSec
            }
            [System.IO.File]::WriteAllText($p.StatusFile, ($killed | ConvertTo-Json -Depth 3))
        }
        catch { }
    }

    # WaitForExit() is what caches the exit code. Reading .ExitCode straight off a
    # -PassThru process object that has already gone away yields $null (or throws),
    # which made every device report "no exit code" even on a completely clean run.
    try {
        $p.Process.WaitForExit(5000) | Out-Null
        $p.ExitCode = $p.Process.ExitCode
    }
    catch {
        $p.ExitCode = $null
    }
}

# --- Summarise ---------------------------------------------------------
$codeMeaning = @{
    0 = 'PASS'; 1 = 'setup error'; 2 = 'erase failed'; 3 = 'keys write failed'
    4 = 'flash failed'; 5 = 'verdict timeout'; 6 = 'DUT FAIL'
}

# @() so a single-station run still yields an array: under Set-StrictMode -Version Latest,
# .Count on a lone [pscustomobject] throws instead of returning 1.
$summary = @(foreach ($p in $plan) {
    # Pull the DevEUI and verdict the child already reported, so the rig operator
    # gets one table instead of N logs.
    $devEui = ''
    $verdict = ''
    $faults = ''
    $mlx = ''
    # The status file is the structured source; fall back to scraping the log so a run
    # made without status files (or one whose child died before writing) still reports.
    $s = Read-StationStatus -Path $p.StatusFile
    if ($null -ne $s -and $s.devEui) { $devEui = $s.devEui }
    if ($null -ne $s -and $s.PSObject.Properties['verdict'] -and $s.verdict) { $verdict = $s.verdict }
    if ($null -ne $s -and $s.PSObject.Properties['faults'] -and $s.faults) { $faults = (@($s.faults) -join ', ') }
    if ($null -ne $s -and $s.PSObject.Properties['mlx'] -and $s.mlx) { $mlx = $s.mlx }
    if (Test-Path $p.Log) {
        $text = Get-Content $p.Log -Raw
        if (-not $devEui -and $text -match 'DevEUI:\s*([0-9A-Fa-f]{16})') { $devEui = $Matches[1] }
        if (-not $verdict -and $text -match 'verdict=(0x[0-9A-Fa-f]{8})') { $verdict = $Matches[1] }
        if (-not $faults -and $text -match '(?m)^\s*failed:\s*(.+)$') { $faults = $Matches[1].Trim() }
        if (-not $mlx -and $text -match 'verdict=0x[0-9A-Fa-f]{8}\s+mlx=(\S+)') { $mlx = $Matches[1] }
    }
    # Prefer the exit code; fall back to the verdict the child logged, so a process
    # bookkeeping problem here can never misreport a device that actually passed.
    $passed = $false
    if ($p.Killed) {
        $meaning = 'killed (overall timeout)'
    }
    elseif ($null -ne $p.ExitCode -and $codeMeaning.ContainsKey([int]$p.ExitCode)) {
        $meaning = $codeMeaning[[int]$p.ExitCode]
        $passed = ([int]$p.ExitCode -eq 0)
    }
    elseif ($null -ne $p.ExitCode) {
        $meaning = "unknown exit ($($p.ExitCode))"
    }
    elseif ($verdict) {
        # No exit code, but a verdict was logged. Decode it the same way
        # flash_device.ps1 does - see Get-VerdictClass. The pre-coded 1 and 2 are not
        # verdicts any more, so they fall through to "unrecognised" instead of being
        # reported as a pass or a fail.
        $class = Get-VerdictClass -Verdict $verdict
        if ($class -eq 'pass') {
            $meaning = 'PASS (from log; no exit code)'
            $passed = $true
        }
        elseif ($class -eq 'fail') {
            $meaning = 'DUT FAIL (from log; no exit code)'
        }
        else {
            $meaning = "unrecognised verdict $verdict (no exit code)"
        }
    }
    else {
        $meaning = 'no exit code and no verdict logged'
    }

    [pscustomobject]@{
        Station      = $p.Station
        SerialNumber = $p.SerialNumber
        OpCode       = $p.OpCode
        DevEUI       = $devEui
        Verdict      = $verdict
        Mlx          = $mlx
        Faults       = $faults
        Exit         = $p.ExitCode
        Result       = $meaning
        Passed       = $passed
        Killed       = $p.Killed
    }
})

# --- Secure the devices that cleanly passed ------------------------------
# Runs BEFORE any output, so the single JSON document below can carry both the verdicts
# and the securing result. Printing the JSON first and securing afterwards would leave
# the caller with no machine-readable record of the one step that erases and locks.
#
# Every station gets these three fields whether -Secure was used or not, so the consumer
# never has to branch on a conditional schema:
#   rdp1 = 'not requested'  -Secure was off
#          'skipped'        -Secure was on, this station did not qualify
#          'passed'         the RDP write returned 0
#          'failed'         the RDP write did not
$secureByStation = @{}
$secureRan       = $false
$secureFailed    = 0

if ($Secure) {
    # The pass test. Strict on purpose: exit 0 alone is not enough, because
    # flash_device.ps1 also exits 0 for "flashed and rebooted; DUT verdict not polled".
    # A clean pass is a PASS verdict for this run's product - see Get-VerdictClass. On
    # FSO that is exactly 0xD5000000; a TIM pass is 0xD5400000 or 0xD5420000. Decoded
    # numerically - the verdict is scraped from a log, so its case is not guaranteed.
    $secureTargets = @($summary | Where-Object {
        $clean = $false
        if ($_.Verdict) { $clean = ((Get-VerdictClass -Verdict $_.Verdict) -eq 'pass') }
        $clean -and $null -ne $_.Exit -and [int]$_.Exit -eq 0 -and -not $_.Killed
    } | ForEach-Object { $_.Station } | Sort-Object)

    foreach ($s in $summary) { $secureByStation[$s.Station] = 'skipped' }

    if ($secureTargets.Count -eq 0) {
        Write-Host ""
        Write-Host "-Secure: no station produced a clean $Product PASS verdict with exit 0. Nothing secured." -ForegroundColor Yellow
    }
    else {
        $secureRan = $true
        Write-Host ""
        Write-Host ("-Secure: clearing page $FACTORY_PAGE_NUM and setting RDP=$RDP_LEVEL_1 on station(s) {0}" -f `
            ($secureTargets -join ', ')) -ForegroundColor Red
        Write-Host "  undo with STM32_Programmer_CLI -ob RDP=0xAA, which mass erases the device" -ForegroundColor DarkGray

        # Connection string byte-for-byte what enable_security.bat used, which is proven
        # on this rig: -c port=SWD sn=<SN> mode=UR. mode=UR (under reset) matters for the
        # option-byte write - do not switch it to HOTPLUG without testing the RDP path.
        $connOf = {
            param($Sn)
            @('-c', 'port=SWD', "sn=$Sn", 'mode=UR')
        }
        $snOf = @{}
        foreach ($s in $summary) { $snOf[$s.Station] = $s.SerialNumber }

        # Deliberately NO verification on either step. No page read-back after the erase
        # and no option-byte read-back after the lock, so 'cleared' and 'locked' mean
        # "the CLI returned 0" and nothing more.
        $secureState = @{}
        foreach ($s in $secureTargets) { $secureState[$s] = [pscustomobject]@{ Cleared = $false; Locked = $false; Msg = '' } }

        # 1. Erase the key/region page. All stations at once.
        $eraseJobs = @($secureTargets | ForEach-Object {
            [pscustomobject]@{ Key = $_; CliArgs = (& $connOf $snOf[$_]) + @('-e', "$FACTORY_PAGE_NUM") }
        })
        foreach ($res in (Invoke-CliParallel -Items $eraseJobs)) {
            $st = [int]$res.Key
            if ($res.ExitCode -eq 0) { $secureState[$st].Cleared = $true }
            else {
                $secureState[$st].Msg = 'erase: ' + (Get-CliFailureLine -StdOut $res.StdOut -StdErr $res.StdErr -ExitCode $res.ExitCode)
            }
        }

        # 2. Set RDP=0xBB. Fired for every target REGARDLESS of whether its erase
        # succeeded, and the two results stay separate so a locked-but-not-cleared
        # device is visible rather than hidden behind one combined flag.
        $lockJobs = @($secureTargets | ForEach-Object {
            [pscustomobject]@{ Key = $_; CliArgs = (& $connOf $snOf[$_]) + @('-ob', "RDP=$RDP_LEVEL_1") }
        })
        foreach ($res in (Invoke-CliParallel -Items $lockJobs)) {
            $st = [int]$res.Key
            if ($res.ExitCode -eq 0) {
                $secureState[$st].Locked = $true
                $secureByStation[$st] = 'passed'
            }
            else {
                $secureByStation[$st] = 'failed'
                $lockErr = 'lock: ' + (Get-CliFailureLine -StdOut $res.StdOut -StdErr $res.StdErr -ExitCode $res.ExitCode)
                $secureState[$st].Msg = if ($secureState[$st].Msg) { "$($secureState[$st].Msg); $lockErr" } else { $lockErr }
            }
        }

        $secureFailed = @($secureTargets | Where-Object { $secureByStation[$_] -ne 'passed' }).Count
        $secureRows   = @($secureTargets | ForEach-Object {
            [pscustomobject]@{
                Station = $_
                Cleared = $secureState[$_].Cleared
                Locked  = $secureState[$_].Locked
                Rdp1    = $secureByStation[$_]
                Message = $secureState[$_].Msg
            }
        })

        if (-not $Json) {
            $secureRows | Sort-Object Station | Format-Table Station, Cleared, Locked, Rdp1, Message -AutoSize
            $odd = @($secureRows | Where-Object { $_.Locked -and -not $_.Cleared })
            if ($odd.Count -gt 0) {
                Write-Host ("{0} station(s) LOCKED BUT NOT CLEARED: {1} - keys still in flash, protected only by RDP1" -f `
                    $odd.Count, (($odd | ForEach-Object { $_.Station }) -join ', ')) -ForegroundColor Red
            }
            if (@($secureRows | Where-Object { $_.Locked }).Count -gt 0) {
                Write-Host "POWER CYCLE THE RIG - RDP1 only takes effect on a power-on reset." -ForegroundColor Yellow
            }
        }
    }
}

Write-Host ""
Write-Host "==== Rig summary ====" -ForegroundColor White
if ($Json) {
    # The whole of stdout in this mode. Field names are camelCase for the consumer and
    # nulls stay null rather than becoming "".
    #
    # Deliberately NOT included, because the consumer derives them itself:
    #   opCode  - kept out so the document does not change. It is NOT fixed per station
    #             any more: it follows the station's rank in the run (Get-RunOpCodes).
    #             Read it from station<N>.json, which carries the code actually written.
    #   faults  - decoded from the verdict bits
    #   result  - prose; exitCode carries the same classification as a number
    # The terminal tables still show all three; this is the machine feed only.
    #
    # verdictProduct IS included: the product that wrote the word (Get-VerdictProduct), so a
    # consumer can name a wrong-firmware board without a second copy of the decode.
    $doc = [pscustomobject]@{
        stations = @($summary | Sort-Object Station | ForEach-Object {
            # Always present, so the consumer never branches on a conditional schema.
            # 'not requested' when -Secure was off; see the securing block above.
            $r = 'not requested'
            if ($Secure -and $secureByStation.ContainsKey($_.Station)) { $r = $secureByStation[$_.Station] }
            # 'FSO', 'TIM', or $null when the word is missing or not a verdict.
            $vp = $null
            if ($_.Verdict) {
                try { $vp = Get-VerdictProduct -Word ([Convert]::ToUInt32($_.Verdict, 16)) } catch { $vp = $null }
            }
            [pscustomobject]@{
                station      = $_.Station
                serialNumber = $_.SerialNumber
                devEui       = $_.DevEUI
                verdict      = $_.Verdict
                verdictProduct = $vp
                exitCode     = $_.Exit
                passed       = $_.Passed
                killed       = $_.Killed
                rdp1         = $r
            }
        })
        total  = @($summary).Count
        passed = @($summary | Where-Object { $_.Passed }).Count
        failed = @($summary | Where-Object { -not $_.Passed }).Count
        # Securing roll-up. secureRequested lets the consumer tell "nothing qualified"
        # apart from "securing was never asked for".
        secureRequested = [bool]$Secure
        secured         = @($summary | Where-Object {
                              $Secure -and $secureByStation.ContainsKey($_.Station) -and
                              $secureByStation[$_.Station] -eq 'passed'
                          }).Count
        secureFailed    = $secureFailed
    }
    # .ToArray()-equivalent: pass a real array, since Windows PowerShell 5.1
    # ConvertTo-Json throws "Argument types do not match" on a List[object].
    ConvertTo-Json -InputObject $doc -Depth 5
}
elseif ($FullSummary) {
    $summary | Sort-Object Station |
        Format-Table Station, SerialNumber, OpCode, DevEUI, Verdict, Mlx, Faults, Exit, Result -AutoSize
}
else {
    # Two columns by default: station and verdict, which is what a bench run is read
    # for. Everything else is still on the objects, so -FullSummary brings it back.
    #
    # A station that never produced a verdict word - setup error, erase failure,
    # timeout, killed - would leave Verdict blank and the whole row uninformative. So
    # fall back to the result text for those, and the column always says something.
    #
    # TIM adds a third column, the MLX variant that answered, because that is the one
    # thing an operator cannot read off the verdict hex at a glance.
    $summary | Sort-Object Station | ForEach-Object {
        $shown = $_.Verdict
        if (-not $shown) { $shown = $_.Result }
        if ($Product -eq 'TIM') { [pscustomobject]@{ Station = $_.Station; Verdict = $shown; Mlx = $_.Mlx } }
        else { [pscustomobject]@{ Station = $_.Station; Verdict = $shown } }
    } | Format-Table -AutoSize
}


# --- Clean up -----------------------------------------------------------
# Everything worth reporting is already in the table above and in the transitions printed
# while the run was in flight, so by default the run directory goes away. Done here, after
# the summary, because building it reads the child logs.
if ($keepRunDir) {
    # Silenced on request: the run header already prints the same two paths (see the
    # "logs" and "status" lines above), so repeating them here only adds noise. The
    # branch itself must stay - the else below is what deletes the run directory.
    # Write-Host "Per-device logs  : $LogDir"
    # Write-Host "Per-station state: $StatusDir"
}
else {
    try {
        Remove-Item -LiteralPath $LogDir -Recurse -Force -ErrorAction Stop
        # Drop the %TEMP%\fso_rig parent too once the last run folder is gone, so nothing
        # of ours is left behind at all.
        $parent = Split-Path -Parent $LogDir
        if ((Test-Path $parent) -and -not (Get-ChildItem -LiteralPath $parent -Force)) {
            Remove-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
        }
    }
    catch {
        # Never fail a run over cleanup - a child still holding a log handle is the likely
        # cause, and the files are in %TEMP% where they are harmless.
        Write-Host "  (could not remove temporary run directory $LogDir - $($_.Exception.Message))" -ForegroundColor DarkGray
    }
}

$failed = @($summary | Where-Object { -not $_.Passed })
if ($failed.Count -eq 0) {
    Write-Host "ALL $($summary.Count) DEVICE(S) PASSED" -ForegroundColor Green
    # Blessing was clean. Securing may not have been: exit 3 keeps that distinguishable
    # from exit 0, so a caller cannot read "all passed" as "all shipped".
    if ($Secure -and $secureFailed -gt 0) {
        Write-Host "$secureFailed device(s) PASSED but were NOT secured - see the rdp1 column" -ForegroundColor Red
        exit 3
    }
    if ($Secure -and -not $secureRan) {
        Write-Host "nothing was secured: no station produced a clean PASS verdict" -ForegroundColor Yellow
        exit 3
    }
    exit 0
}
Write-Host "$($failed.Count) of $($summary.Count) device(s) did not pass" -ForegroundColor Red
if (-not $keepRunDir) {
    Write-Host "  re-run with -KeepLogs to keep each station's output, including the STM32_Programmer_CLI error text" -ForegroundColor DarkGray
}
exit 2
