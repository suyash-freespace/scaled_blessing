<#
.SYNOPSIS
    Flash one FSO or TIM device: erase -> op-code/keys/region -> firmware -> reboot.

.DESCRIPTION
    The per-device primitive for the 6-station rig. bless_rig.ps1 fans this out, one
    process per ST-LINK probe.

        1. Read the chip UID and report the DevEUI. Pre-flight only: it catches a dead
           or absent probe BEFORE anything is erased, and the front-end needs the
           DevEUI anyway to register the device with the LNS.
        2. -e all
        3. Write the factory page at 0x0803F800: op-code, AppKey, JoinEUI, region
        4. Flash the merged SBSFU+app image, with -hardRst rebooting into it

    That is the whole job. The DEVICE owns its own status - the LED, and the verdict
    word at 0x20003400 - and the front-end reads it; this script does not wait for it.

    Pass -ReadVerdict to poll the verdict anyway. That makes this process own its probe
    for the entire run - DevEUI, erase, keys, flash, verdict - which is what the blessing
    UI wants: nothing else ever connects to that ST-LINK while a station is blessing, so
    there is no contention to lose a device to.

    Pass -StatusFile to get machine-readable progress for that UI (see the parameter).

    RDP is left at level 0.

    -RetryAsStation1 is the retry path. For a device that already passed its hardware
    and failed only its join, it reads the factory page back, rewrites it with op-code
    0x11, hard resets, and polls the verdict again. The AppKey, JoinEUI and region are
    preserved byte for byte, so the LNS still matches the device.

    0x11 means US915 channel 0 (EU868 LC1) and a zero join stagger - the widest and
    fastest join configuration the op-code map offers. The firmware and the image are
    never rewritten, because a board that failed only its join already holds both.

.PARAMETER Station
    Physical rig station 1-6. If rig_devices.csv is present, resolves the ST-LINK
    serial for that slot. It is also the station named in the status file and the log.
    On its own it sets the op-code via rig_layout.ps1, as station 4 -> 0x14.

.PARAMETER RunStations
    Optional. Every station in this run, e.g. "1,4". bless_rig.ps1 sends it. With it, the
    op-code follows this station's rank in the sorted list (Get-RunOpCodes), so station 4
    in "1,4" writes 0x22. Without it, the op-code is the station's fixed one.

.PARAMETER AppKey
    32 hex chars MSB-first, as the LNS shows it. Stored byte-reversed (see below).
    Defaults to the bring-up value; a front-end supplying generated keys passes this.

.PARAMETER Product
    FSO (the default) or TIM. ONE is accepted as another name for FSO, because the
    blessing server calls that product family ONE. It picks the default firmware image
    and the verdict rules: a TIM board writes its MLX status in byte 2 of the verdict,
    and a verdict from the other product's firmware fails as "wrong firmware".

.EXAMPLE
    .\flash_device.ps1 -Station 1
    .\flash_device.ps1 -Station 2 -AppKey <32 hex> -JoinEui <16 hex> -Region EU868

    # Station 4 in a run on stations 1 and 4: 2nd in the run, so op-code 0x22
    .\flash_device.ps1 -Station 4 -RunStations 1,4

    # Retry the join on an already-blessed station. Writes nothing.
    .\flash_device.ps1 -Station 3 -RetryAsStation1

.NOTES
    Exit codes: 0 flashed OK | 1 setup error | 2 erase failed | 3 keys failed
                4 flash failed
    With -ReadVerdict only: 5 verdict timeout | 6 DUT FAIL (0 then means PASS)

    Under -RetryAsStation1 the codes mean the same thing, but 2 and 4 can never occur:
    there is no mass erase and no firmware write. A refused op-code check and a failed
    reset both report 1. A failed page rewrite reports 3, and that board then has NO
    keys and needs a full blessing.
#>
param(
    [int]$Station = 1,

    # Every station in this run, as bless_rig.ps1 selected them, e.g. "1,4". Sent by
    # bless_rig.ps1 only. The op-code follows this station's rank in the list, sorted low
    # to high: with "1,4", station 1 writes 0x11 and station 4 writes 0x22. See
    # Get-RunOpCodes in rig_layout.ps1, which bless_rig.ps1 uses for its launch table too.
    #
    # Omit it and the op-code is the station's fixed one, exactly as before: station 4
    # writes 0x14. A direct call such as -ReadDevEuiOnly is unaffected.
    #
    # [string], NOT [int[]], for the same reason as bless_rig.ps1's -Stations: under
    # "powershell.exe -File", "1,4" coerced to an int silently becomes 14. Parsed by hand.
    [string]$RunStations,
    [ValidatePattern('^[0-9A-Fa-f]{32}$')][string]$AppKey = '2B7E151628AED2A6ABF7158809CF4F3C',
    [ValidatePattern('^[0-9A-Fa-f]{16}$')][string]$JoinEui = '0E0D0D010E01020E',
    [ValidateSet('AS923','AU915','CN470','CN779','EU433','EU868','KR920','IN865','US915','RU864')]
    [string]$Region = 'US915',

    # FSO or TIM. Picks the default image and the verdict decode rules. ONE is the
    # blessing server's name for the FSO family, so it is accepted and treated as FSO.
    [ValidateSet('FSO','ONE','TIM')][string]$Product = 'FSO',
    [string]$SerialNumber,
    [string]$FirmwarePath,
    [int]$Freq = 24000,

    # Off by default: the device reports its own status and the blessing service polls
    # 0x20003400 for it. Turn this on to have the script wait and report instead.
    [switch]$ReadVerdict,
    [int]$VerdictTimeoutSec = 180,

    # Gap between verdict reads while the DUT runs. One read costs about 138 ms measured
    # on this rig, so 400 ms gives roughly a 540 ms cycle and a mean detection lag near
    # 270 ms. It was 3000 ms, which added up to 3 s of dead time to every device AFTER it
    # had already finished - pure latency, since the device was done and nobody looked.
    #
    # The reads are HOTPLUG and never reset the device, so polling faster cannot disturb
    # the DUT or the join. Raise it if a marginal probe starts refusing connects.
    [int]$VerdictPollMs = 400,

    # Read the DevEUI and exit WITHOUT touching the device. For the blessing service's
    # pre-flash step: it needs the DevEUI to register the device with the LNS against
    # the keys it is about to write. Reimplementing GetUniqueId()'s byte order in the
    # service is exactly the kind of thing that silently goes wrong, so borrow this.
    [switch]$ReadDevEuiOnly,

    # Retry the LoRaWAN join on a device that is ALREADY blessed, as station 1.
    #
    # There is no mass erase and no firmware write: a board that passed its hardware and
    # failed only its join already holds a correct image and correct keys. The factory
    # page is read back, rewritten with op-code 0x11, and the board is reset.
    #
    # 0x11 means US915 channel 0 (EU868 LC1) and a zero join stagger. The op-code's HIGH
    # nibble selects the join channel, not just a stagger slot - see RegionUS915.c - so a
    # board blessed with 0x33 (slot 3) only ever joins on channel 2. This moves it to
    # channel 0 and drops the wait, which is the best odds the op-code map offers.
    #
    # The AppKey, JoinEUI and region are written back byte for byte, so the LNS still
    # matches the device.
    #
    # Page 127 only. The LoRaWAN NVM at 0x0803F000 (page 126) is untouched, so DevNonce
    # stays monotonic - a full re-bless would reset it and the LNS could reject the join
    # as a replay.
    #
    # TWO RISKS, both guarded below. A probe that drops between the erase and the write
    # leaves a blank factory page, recoverable only by a full blessing. A corrupt
    # read-back would write keys the LNS has never seen, which fails the join forever and
    # looks exactly like a gateway fault. So the page is read twice, the two reads must
    # agree, and the key and region bytes are sanity-checked before anything is erased.
    #
    # A board already holding 0x11 is reset without any rewrite, so a second retry costs
    # no flash cycle.
    #
    # Safe against a stale verdict: main() calls DutResult_Init() at every boot, which
    # clears 0x20003400 to 0x00000000. Test-VerdictWord rejects that, so the poll can
    # never read the previous run's result.
    #
    # The reboot re-runs the WHOLE DUT, hardware included. PirPreProdDut() waits up to
    # 7.5 s for motion, so the operator must be at the bench - an unattended retry can
    # report a PIR fault on a good board.
    #
    # Implies -ReadVerdict: a retry that never reads the result observes nothing.
    [switch]$RetryAsStation1,

    # Machine-readable progress for the blessing UI. This process overwrites the file
    # after every step transition, so whoever is watching it always sees the current
    # state of THIS station and nothing else - no log scraping, no shared file between
    # stations, and the last known state survives even if this process is killed.
    [string]$StatusFile
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'rig_layout.ps1')   # station -> op-code, one source of truth

# One spelling from here on. ValidateSet is case-insensitive, so 'tim' arrives as typed.
$Product = $Product.ToUpper()
if ($Product -eq 'ONE') { $Product = 'FSO' }

# =============================================================================
# EDIT THESE PATHS IF THEY MOVE
# =============================================================================
# Merged SBSFU + application image per product, flashed to 0x08000000. Used unless a
# caller passes -FirmwarePath explicitly. This is the only place the locations are defined.
$FIRMWARE_IMAGES = @{
    FSO = "C:\Freespace_Projects\Gen4\ScaledBlessing\BFU_FSO.bin"
    TIM = "C:\Freespace_Projects\Gen4\ScaledBlessing\BFU_TIM.bin"
}

$CLI = "C:\Program Files\STMicroelectronics\STM32Cube\STM32CubeProgrammer\bin\STM32_Programmer_CLI.exe"
# =============================================================================

$REGION_IDS = @{ 'AS923' = 0; 'AU915' = 1; 'CN470' = 2; 'CN779' = 3; 'EU433' = 4
                 'EU868' = 5; 'KR920' = 6; 'IN865' = 7; 'US915' = 8; 'RU864' = 9 }

$FACTORY_PAGE = 0x0803F800   # device_dut.h FACTORY_PROD_ADDRESS
$FACTORY_PAGE_NUM = 127      # STM32WL55 pages are 2 KB, so 0x0803F800 is page 127
$FACTORY_PAGE_LEN = 0x38     # 56 bytes: the exact span a blessing writes
$RETRY_OPCODE     = 0x11     # station 1: US915 ch 0 / EU868 LC1, zero join stagger
$VERDICT_ADDR = 0x20003400   # .dut_result, STM32WL55JCIX_FLASH.ld
$UID64        = 0x1FFF7580   # LL_FLASH_GetUDN / GetDeviceID / GetSTCompanyID

# Time limit for ONE SWD read in Read-Words. A normal read takes about 138 ms.
# Without a limit, one CLI call that never returns blocks the verdict poll for good. The
# poll checks its deadline only between reads, so the station then sits silent until
# bless_rig.ps1's overall cap kills it. The likely trigger is a HOTPLUG read that lands
# while a board sleeps in Stop2 between failed join attempts.
$READ_TIMEOUT_MS = 10000

# ---- DUT verdict word ------------------------------------------------------
# The layout, the $VERDICT_* masks and the product rule (Get-VerdictProduct,
# Get-VerdictMlx) live in rig_layout.ps1, shared with bless_rig.ps1 so the two scripts
# can never disagree about which word is a verdict.

# Bit -> operator-facing name, in the order faults are reported. "KTD I2C" and not
# "LED" on purpose: a clear bit only proves the KTD2026 answered on I2C, and says
# nothing about whether the LEDs light.
#
# A list of pairs, NOT a hashtable. An [ordered]@{} indexed by an integer key returns
# the element at that POSITION, not the value for that key - so [4] threw and [1]
# silently returned the wrong fault name. A plain @{} would fix the lookup but leaves
# the report order undefined.
#
# An entry with a Product names its bit only on that product's verdicts. Bit 3 means
# "no MLX answered" on TIM and is unassigned on FSO, so an FSO word with bit 3 set still
# reports it as unknown. "MLX I2C" for the same reason as "KTD I2C": the check is an I2C
# ACK only.
$VERDICT_FAULT_NAMES = @(
    @{ Bit = 0x0001L; Name = 'PIR' }
    @{ Bit = 0x0002L; Name = 'SPI flash' }
    @{ Bit = 0x0004L; Name = 'KTD I2C' }
    @{ Bit = 0x0008L; Name = 'MLX I2C'; Product = 'TIM' }
    @{ Bit = 0x0100L; Name = 'OTAA join' }
)

function Test-VerdictWord {
    <# True when the word is a verdict rather than stale RAM or a mid-run read. #>
    param([uint32]$Word)
    # The signature is the only thing that makes a word a verdict. The pre-coded 1 and 2
    # are NOT accepted: that firmware is not going to production, so a board still
    # holding it must report a verdict timeout rather than a pass or a fault name. The
    # timeout path names 1 and 2 explicitly, so the operator is told to reflash.
    #
    # A verdict for the OTHER product counts too. It ends the wait, and Get-VerdictDetail
    # then fails it as wrong firmware: waiting it out would only turn a clear "wrong
    # image" into a VERDICT TIMEOUT.
    return ($null -ne (Get-VerdictProduct -Word $Word))
}

function Get-VerdictDetail {
    <# Decode a verdict word into pass/fail, the named faults and, on TIM, the MLX variant. #>
    param([uint32]$Word)

    # Only ever called with a word Test-VerdictWord accepted, so the signature is
    # present and pass/fail is the fault bits alone - unless the word comes from the
    # other product's firmware.
    $wordProduct = Get-VerdictProduct -Word $Word
    $bits = $Word -band $VERDICT_FAULT_MASK
    $faults = New-Object System.Collections.Generic.List[string]

    # Checked first: a verdict from the other product's firmware is a fail, whatever its
    # bits say. FSO firmware on a TIM board writes 0xD5000000 - a clean FSO pass that
    # never looked for the MLX sensor.
    $wrongImage = ($wordProduct -ne $Product)
    if ($wrongImage) { $faults.Add("wrong firmware ($wordProduct verdict on a $Product run)") }

    $named = 0L
    foreach ($f in $VERDICT_FAULT_NAMES) {
        if ($f.Product -and $f.Product -ne $wordProduct) { continue }
        $named = $named -bor $f.Bit
        if (($bits -band $f.Bit) -ne 0) { $faults.Add($f.Name) }
    }

    # A bit this script has no name for must never vanish into a silent pass. Report
    # it, so newer firmware against an older rig fails loudly instead of shipping.
    $unknown = $bits -band ($VERDICT_FAULT_MASK -bxor $named)
    if ($unknown -ne 0) { $faults.Add(('unknown fault bits 0x{0:X4}' -f $unknown)) }

    # A stage-1 fault means the join was never attempted, because main() gates it on
    # g_bHwDutPassed. Say so rather than letting the reader infer a join failure.
    $note = ''
    if (($bits -band 0x00FF) -ne 0) { $note = 'join not attempted (hardware failed first)' }

    return [pscustomobject]@{
        Passed  = (($bits -eq 0) -and -not $wrongImage)
        Faults  = $faults.ToArray()
        Note    = $note
        Product = $wordProduct
        Mlx     = (Get-VerdictMlx -Word $Word)   # TIM only: the MLX variant that answered
    }
}

function Read-Words {
    param([uint32]$Address, [int]$Count, [string]$Mode = 'HOTPLUG')
    $c = "port=SWD freq=$Freq mode=$Mode"
    if ($SerialNumber) { $c += " sn=$SerialNumber" }
    $addrHex = '0x{0:X8}' -f $Address

    # A Process, not "& $CLI", so a call that hangs can be killed after $READ_TIMEOUT_MS.
    # A timed-out read throws like a failed one, so the verdict poll just tries again.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $CLI
    $psi.Arguments              = "-c $c -r32 $addrHex $($Count * 4)"
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    try {
        # Touching .Handle now keeps .ExitCode readable later. Same trap as bless_rig.ps1.
        $null = $p.Handle
        # Read both pipes asynchronously BEFORE waiting. A synchronous ReadToEnd after
        # WaitForExit deadlocks once the CLI writes more than the pipe buffer holds.
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $null    = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($READ_TIMEOUT_MS)) {
            try { $p.Kill() } catch { }   # it may exit on its own just before the kill
            $null = $p.WaitForExit(2000)
            throw "read at $addrHex timed out after $($READ_TIMEOUT_MS / 1000) s; the CLI call was killed"
        }
        $exitCode = $p.ExitCode
        $out = $outTask.Result -split "`r?`n"
    }
    finally {
        $p.Dispose()
    }
    if ($exitCode -ne 0) { throw "read at $addrHex failed (exit $exitCode)" }
    $w = New-Object System.Collections.Generic.List[uint32]
    foreach ($l in $out) {
        if ($l -match '^\s*0x[0-9A-Fa-f]+\s*:\s*(.+)$') {
            foreach ($t in ($Matches[1] -split '\s+')) {
                if ($t -match '^[0-9A-Fa-f]{8}$') { $w.Add([Convert]::ToUInt32($t, 16)) }
            }
        }
    }
    if ($w.Count -lt $Count) { throw ("expected $Count word(s) at 0x{0:X8}, parsed $($w.Count)" -f $Address) }
    return $w.ToArray()
}

# ---- per-station status reporting ------------------------------------------
# One file per station, owned by exactly one process. Mutable bits live in script
# scope so Write-Status can pick up the DevEUI and op-code once they are known.
$script:StartedUtc  = (Get-Date).ToUniversalTime()
$script:DevEui      = ''
$script:OpCode      = ''
$script:CurrentStep = 'START'
$script:Verdict     = ''    # raw verdict word as hex, once one has been read
$script:Faults      = @()   # decoded fault names for that word
$script:Mlx         = ''    # TIM only: MLX variant that answered, or 'none'

function Write-Status {
    param(
        [Parameter(Mandatory = $true)][string]$Step,
        [string]$State = 'running',        # running | passed | failed | error
        [string]$Message = '',
        $ExitCode = $null
    )
    # Tracked even when no status file was asked for, so the catch block can report
    # which step actually threw instead of guessing.
    $script:CurrentStep = $Step
    if (-not $StatusFile) { return }
    $now = (Get-Date).ToUniversalTime()
    $o = [pscustomobject]@{
        station      = $Station
        opCode       = $script:OpCode
        serialNumber = $SerialNumber
        devEui       = $script:DevEui
        region       = $Region
        product      = $Product
        step         = $Step
        state        = $State
        message      = $Message
        exitCode     = $ExitCode
        verdict      = $script:Verdict
        faults       = @($script:Faults)
        mlx          = $script:Mlx
        pid          = $PID
        startedUtc   = $script:StartedUtc.ToString('o')
        updatedUtc   = $now.ToString('o')
        elapsedSec   = [int]($now - $script:StartedUtc).TotalSeconds
    }
    # Write-then-rename so a reader polling the file never parses a half-written one.
    # Best effort throughout: a status write must never be able to fail a flash.
    try {
        $tmp = "$StatusFile.tmp"
        [System.IO.File]::WriteAllText($tmp, ($o | ConvertTo-Json -Depth 3))
        Move-Item -LiteralPath $tmp -Destination $StatusFile -Force
    }
    catch { }
}

# Report the terminal state and exit with the code the caller keys off. Kept in one
# place so no exit path can leave the status file stuck on a 'running' step.
function Complete-Run {
    param(
        [Parameter(Mandatory = $true)][int]$Code,
        [Parameter(Mandatory = $true)][string]$Step,
        [Parameter(Mandatory = $true)][string]$State,
        [string]$Message = ''
    )
    Write-Status -Step $Step -State $State -Message $Message -ExitCode $Code
    exit $Code
}

function Invoke-VerdictPoll {
    <#
      Poll the DUT verdict word until it is signed, or until the timeout expires, then
      report and exit. NEVER RETURNS - every path ends in Complete-Run.

      Shared by the normal flash path and by -RetryAsStation1, so a retry is judged by
      exactly the same rules as a first blessing. One copy only: a second decode of the
      verdict word is how a retry would quietly start passing boards the rig failed.

      HOTPLUG only: any reset runs SBSFU, whose .data starts at exactly 0x20003400, so
      a reset here would overwrite the verdict before the app ever wrote it.
      Only a word Test-VerdictWord accepts ends the wait - a signed 0xD5?????? code.
      0x00000000 means the DUT is still running (main() clears the word at every boot
      via DutResult_Init), and 0x00005776 (FLOW_CTRL_INIT_VALUE) means SBSFU has not
      handed over yet.
    #>
    Write-Status -Step 'WAIT_VERDICT' -Message 'device running DUT; polling verdict word'
    $deadline = (Get-Date).AddSeconds($VerdictTimeoutSec)
    $verdict = $null
    $last = $null
    while ((Get-Date) -lt $deadline) {
        try {
            $v = (Read-Words -Address $VERDICT_ADDR -Count 1)[0]
            $last = $v
            if (Test-VerdictWord -Word $v) { $verdict = $v; break }
        }
        catch { }   # a refused connect right after the reset is expected
        # Refresh on every poll so the UI can show this station is alive and how long it
        # has been waiting, rather than a step that looks frozen for up to VerdictTimeoutSec.
        $seenNow = 'no successful read yet'
        if ($null -ne $last) { $seenNow = 'last read 0x{0:X8}' -f $last }
        Write-Status -Step 'WAIT_VERDICT' -Message "DUT running; $seenNow"
        Start-Sleep -Milliseconds $VerdictPollMs
    }

    if ($null -eq $verdict) {
        $seen = 'no successful read'
        if ($null -ne $last) { $seen = '0x{0:X8}' -f $last }
        "VERDICT TIMEOUT after ${VerdictTimeoutSec}s (last read $seen)"
        # 1 and 2 are the pre-coded pass/fail values. They are no longer accepted as a
        # verdict, so name them here: the device booted and finished its DUT, but the
        # image on it predates the coded scheme and has to be replaced.
        if ($last -eq 1 -or $last -eq 2) {
            "  that is a pre-coded verdict, which this rig no longer accepts - reflash with a"
            "  build that writes the 0xD5 coded word, then bless again"
        }
        Complete-Run -Code 5 -Step 'WAIT_VERDICT' -State 'error' `
            -Message "no verdict within ${VerdictTimeoutSec}s (last read $seen)"
    }
    $hex = '0x{0:X8}' -f $verdict
    $detail = Get-VerdictDetail -Word $verdict
    $script:Verdict = $hex
    $script:Faults  = $detail.Faults
    $script:Mlx     = $detail.Mlx

    # TIM only: name the MLX variant on the verdict line and in the status message.
    $mlxLine = ''; $mlxMsg = ''
    if ($detail.Mlx) { $mlxLine = "  mlx=$($detail.Mlx)"; $mlxMsg = ", MLX $($detail.Mlx)" }

    if ($detail.Passed) {
        "VERDICT PASS  verdict=$hex$mlxLine"
        Complete-Run -Code 0 -Step 'DONE' -State 'passed' -Message "DUT PASS ($hex$mlxMsg)"
    }

    $what = 'no fault detail'
    if ($detail.Faults.Count -gt 0) { $what = ($detail.Faults -join ', ') }
    "VERDICT FAIL  verdict=$hex$mlxLine"
    "  failed: $what"
    if ($detail.Note) { "  $($detail.Note)" }
    if ($detail.Product -ne $Product) {
        "  the board runs $($detail.Product) firmware, but this run is for $Product."
        "  reflash it with the $Product image, or pass the right -Product."
    }
    if ($detail.Faults -contains 'OTAA join') {
        "  a fresh join needs a reachable gateway, and the AppKey/JoinEUI must already be"
        "  registered against this DevEUI."
        # Only when the join is the ONLY fault. A hardware bit means the board is bad and a
        # reboot proves nothing, so never point the operator at a retry that cannot help.
        # -Product goes in the command too. A retry does not reflash, so without it a TIM
        # board is retried as FSO, and its pass then fails as wrong firmware.
        if (-not $RetryAsStation1 -and $detail.Faults.Count -eq 1) {
            "  the hardware passed, so this can be retried WITHOUT re-flashing:"
            "    bless_rig.ps1 -DeviceList <list> -Stations $Station -Product $Product -RetryAsStation1 -Secure"
        }
    }
    Complete-Run -Code 6 -Step 'DONE' -State 'failed' -Message "DUT FAIL ($hex$mlxMsg): $what"
}

try {
    # Op-code. With -RunStations it follows this station's rank in the run; without it,
    # the station's fixed code. Checked here, before the probe is touched, so a bad list
    # fails as a setup error (exit 1) and never reaches the erase.
    if ($RunStations) {
        $runList = @()
        foreach ($tok in ($RunStations -split '[,\s]+')) {
            if (-not $tok) { continue }
            $n = 0
            if (-not [int]::TryParse($tok, [ref]$n) -or $VALID_STATIONS -notcontains $n) {
                throw "-RunStations '$RunStations' has '$tok', which is not a station ($($VALID_STATIONS -join ', '))."
            }
            if ($runList -contains $n) { throw "-RunStations '$RunStations' lists station $n more than once." }
            $runList += $n
        }
        if ($runList -notcontains $Station) {
            throw "-RunStations '$RunStations' does not include this station ($Station)."
        }
        $opCode = (Get-RunOpCodes -Stations $runList)[$Station]   # "1,4": 1 -> 0x11, 4 -> 0x22
    }
    else {
        $opCode = Get-StationOpCode -Station $Station             # station 4 -> 0x14
    }
    $script:OpCode = $opCode
    $slot = [Convert]::ToInt32($opCode, 16) -band 0x0F            # the low nibble is the slot
    Write-Status -Step 'START' -Message 'resolving station and probe'
    # Checked here, ahead of the erase, so a missing image cannot leave a wiped device.
    # Skipped for -ReadDevEuiOnly: that path never flashes, so requiring an image would
    # stop the rig reading DevEUIs on any machine without a current build.
    if (-not $ReadDevEuiOnly -and -not $RetryAsStation1) {
        if (-not $FirmwarePath) { $FirmwarePath = $FIRMWARE_IMAGES[$Product] }
        if (-not (Test-Path $FirmwarePath)) { throw "firmware image not found: $FirmwarePath" }
    }

    # Probe: explicit serial wins, else this station's row in rig_devices.csv, else
    # leave sn= off and let the CLI use the only attached probe.
    if (-not $SerialNumber) {
        $list = Join-Path $PSScriptRoot 'rig_devices.csv'
        if (Test-Path $list) {
            $row = @(Import-Csv $list | Where-Object { $_.Position -and [int]$_.Position -eq $Station })
            if ($row.Count -eq 1) { $SerialNumber = $row[0].SerialNumber }
        }
    }
    $connect = "port=SWD freq=$Freq mode=UR"
    if ($SerialNumber) { $connect += " sn=$SerialNumber" }

    "Station $Station  slot $slot  product $Product  opcode $opCode  region $Region  freq $Freq"
    if ($SerialNumber) { "ST-LINK $SerialNumber" }

    # ---- 1. DevEUI, before anything is erased --------------------------------
    # Mirrors GetUniqueId() in common/board/src/sys_app.c. Not stored on the factory
    # page - it comes from the chip UID - so the rig must read it off the device.
    Write-Status -Step 'DEVEUI' -Message 'reading chip UID'
    $u = Read-Words -Address $UID64 -Count 2
    $udn = $u[0]
    $id = New-Object byte[] 8
    if ($udn -eq [uint32]::MaxValue) {
        $u96 = Read-Words -Address 0x1FFF7590 -Count 3
        $a = [uint32](([uint64]$u96[0] + [uint64]$u96[2]) -band 0xFFFFFFFFL); $b = $u96[1]
        $id[7]=($a -shr 24) -band 0xFF; $id[6]=($a -shr 16) -band 0xFF
        $id[5]=($a -shr 8) -band 0xFF;  $id[4]=$a -band 0xFF
        $id[3]=($b -shr 24) -band 0xFF; $id[2]=($b -shr 16) -band 0xFF
        $id[1]=($b -shr 8) -band 0xFF;  $id[0]=$b -band 0xFF
    }
    else {
        $cid = ($u[1] -shr 8) -band 0xFFFFFF
        $id[0]=($cid -shr 16) -band 0xFF; $id[1]=($cid -shr 8) -band 0xFF; $id[2]=$cid -band 0xFF
        $id[3]=$u[1] -band 0xFF
        $id[4]=($udn -shr 24) -band 0xFF; $id[5]=($udn -shr 16) -band 0xFF
        $id[6]=($udn -shr 8) -band 0xFF;  $id[7]=$udn -band 0xFF
    }
    $devEui = (($id | ForEach-Object { '{0:X2}' -f $_ }) -join '')
    $script:DevEui = $devEui
    "DevEUI: $devEui"

    # Pre-flash query only: nothing has been erased yet, so this is safe to call at any
    # time, including on a device you do not intend to reflash.
    if ($ReadDevEuiOnly) { Complete-Run -Code 0 -Step 'DEVEUI' -State 'passed' -Message "DevEUI $devEui" }

    # ---- 2b. retry the join as station 1 ------------------------------------
    # For a device that already passed its hardware and failed only its join. It holds a
    # correct image and correct keys, so only the op-code changes: 0x11 puts it on
    # US915 channel 0 (EU868 LC1) with no join stagger.
    #
    # Returns through Invoke-VerdictPoll, so the MASS ERASE and the firmware write below
    # are never reached. That is structural, not a convention: a retry cannot mass erase
    # a board, because the code that does sits after a call that never returns.
    if ($RetryAsStation1) {
        # Read the WHOLE 56-byte page, and read it TWICE. These bytes go straight back
        # onto the device, so one corrupt read would replace good keys with rubbish the
        # LNS no longer matches - a board that then fails its join forever and looks
        # exactly like a gateway fault. Two matching reads is the cheapest guard there is.
        #
        # It also confirms the board holds a page a blessing wrote. An operator can point a
        # retry at a blank board or an already-secured board, and both look identical to a
        # good one once the page has been erased.
        Write-Status -Step 'OPCODE' -Message 'reading the factory page'
        $wordCount = $FACTORY_PAGE_LEN / 4
        $read1 = Read-Words -Address $FACTORY_PAGE -Count $wordCount
        $read2 = Read-Words -Address $FACTORY_PAGE -Count $wordCount
        for ($i = 0; $i -lt $wordCount; $i++) {
            if ($read1[$i] -ne $read2[$i]) {
                throw ("factory page read is not stable: word $i read 0x{0:X8}, then 0x{1:X8}. " -f $read1[$i], $read2[$i]) +
                      "Drop -Freq to 8000 and try again. Nothing was written."
            }
        }

        $onDevice = $read1[0]
        # Any of the six rig op-codes is accepted. The code on a board follows its rank in
        # the run that blessed it, so station 4 holds 0x14 after a full-rig run and 0x22
        # after a run on stations 1,4. This station cannot know which run that was, so it
        # can no longer tell a board from another slot. 0x11, left by an EARLIER retry, is
        # in the set too, so a second retry on the same board is accepted.
        $rigOpCodes = @($VALID_OPCODES | ForEach-Object { [Convert]::ToUInt32($_, 16) })
        $alreadyForced = ($onDevice -eq [uint32]$RETRY_OPCODE)

        if ($onDevice -eq [uint32]::MaxValue) {
            throw ("station $Station has no factory page: the op-code at 0x{0:X8} reads 0xFFFFFFFF. " -f $FACTORY_PAGE) +
                  "The board is blank or already secured, so a join retry cannot work. Bless it fully instead."
        }
        if ($rigOpCodes -notcontains $onDevice) {
            throw ("station $Station holds op-code 0x{0:X8}, which is not a rig op-code ({1}). " -f $onDevice, ($VALID_OPCODES -join ', ')) +
                  "The factory page was not written by a blessing. Bless it fully instead."
        }

        if ($alreadyForced) {
            # An earlier forced retry already set 0x11. Rewriting would spend a flash
            # erase cycle to change nothing, so skip straight to the reset.
            "OPCODE OK  0x11 already set by an earlier retry; no rewrite needed"
        }
        else {
            # Rebuild the page bytes exactly as the blessing wrote them: little-endian
            # per word, which is the order -r32 hands them back in.
            $pageBytes = New-Object byte[] $FACTORY_PAGE_LEN
            for ($i = 0; $i -lt $wordCount; $i++) {
                $w = $read1[$i]
                $pageBytes[$i * 4]     = [byte]( $w          -band 0xFF)
                $pageBytes[$i * 4 + 1] = [byte](($w -shr 8)  -band 0xFF)
                $pageBytes[$i * 4 + 2] = [byte](($w -shr 16) -band 0xFF)
                $pageBytes[$i * 4 + 3] = [byte](($w -shr 24) -band 0xFF)
            }

            # Refuse to preserve something that is not key material. Writing a junk page
            # back would strand the device with keys the LNS has never seen, and nothing
            # downstream would say why it stopped joining.
            # NOT $appKey: PowerShell variable names are case-insensitive, so that would
            # assign a byte array to this script's [ValidatePattern] $AppKey parameter and
            # throw before the page was ever checked. Caught on hardware; keep the suffix.
            $appKeyBytes = $pageBytes[0x10..0x1F]
            if (-not ($appKeyBytes | Where-Object { $_ -ne 0xFF })) {
                throw "the AppKey on this board reads all 0xFF, so the page holds no key material. Bless it fully instead."
            }
            if (-not ($appKeyBytes | Where-Object { $_ -ne 0x00 })) {
                throw "the AppKey on this board reads all zero, so the page holds no key material. Bless it fully instead."
            }
            $regionId = $pageBytes[0x30]
            if ($regionId -gt 9) {
                throw ("the region byte on this board reads 0x{0:X2}, which is not a region id (0-9). " -f $regionId) +
                      "The factory page is not intact. Bless it fully instead."
            }
            $regionName = @($REGION_IDS.GetEnumerator() | Where-Object { $_.Value -eq $regionId } |
                            ForEach-Object { $_.Key })[0]

            # Op-code -> 0x11, little-endian word at offset 0. Every other byte is
            # exactly what the board already held.
            $pageBytes[0] = [byte]$RETRY_OPCODE
            $pageBytes[1] = 0; $pageBytes[2] = 0; $pageBytes[3] = 0
            ("REKEY  op-code 0x{0:X2} -> 0x11, preserving AppKey, JoinEUI and region $regionName" -f $onDevice)

            # THE ONLY WRITE ANY RETRY MAKES. From the erase until the write verifies,
            # this board has no keys. The bytes are held in $pageBytes, so a failed write
            # is retried in place; only this process dying loses them, and that costs a
            # full re-bless. Page 127 only, so the LoRaWAN NVM on page 126 - and with it
            # DevNonce - survives.
            Write-Status -Step 'REKEY' -Message "erasing page $FACTORY_PAGE_NUM and rewriting with op-code 0x11"
            & $CLI -c $connect.Split(' ') -e "$FACTORY_PAGE_NUM" *> $null
            if ($LASTEXITCODE -ne 0) {
                "REKEY FAILED - erase ($LASTEXITCODE)"
                Complete-Run -Code 3 -Step 'REKEY' -State 'error' `
                    -Message "page $FACTORY_PAGE_NUM erase failed (CLI exit $LASTEXITCODE); the page is unchanged or only partly erased"
            }

            $pageBin = Join-Path ([System.IO.Path]::GetTempPath()) "fso_retry_$([guid]::NewGuid().ToString('N')).bin"
            $writeCode = 1
            try {
                [System.IO.File]::WriteAllBytes($pageBin, $pageBytes)
                # Two attempts. The page is already erased, so a second try costs nothing
                # and covers the likeliest failure here: a probe that glitched once.
                foreach ($attempt in 1..2) {
                    & $CLI -c $connect.Split(' ') -d $pageBin ('0x{0:X8}' -f $FACTORY_PAGE) -v *> $null
                    $writeCode = $LASTEXITCODE
                    if ($writeCode -eq 0) { break }
                    "  write attempt $attempt failed (CLI exit $writeCode)"
                }
            }
            finally {
                Remove-Item $pageBin -Force -ErrorAction SilentlyContinue
            }
            if ($writeCode -ne 0) {
                "REKEY FAILED - write ($writeCode)"
                Complete-Run -Code 3 -Step 'REKEY' -State 'error' `
                    -Message "factory page rewrite failed (CLI exit $writeCode). THE PAGE IS ERASED: this board has no keys and needs a full blessing."
            }
            "REKEY OK   op-code 0x11, keys and region preserved"
        }

        # Same connect string the flash step uses, which is proven on this rig.
        # -hardRst drives NRST, so SBSFU runs and main() clears the verdict word before
        # any DUT stage - the poll below can never read the previous run's result.
        Write-Status -Step 'RESET' -Message 'hard reset; device re-runs its DUT'
        & $CLI -c $connect.Split(' ') -hardRst *> $null
        if ($LASTEXITCODE -ne 0) {
            "RESET FAILED ($LASTEXITCODE)"
            Complete-Run -Code 1 -Step 'RESET' -State 'error' -Message "hard reset failed (CLI exit $LASTEXITCODE)"
        }
        "RESET OK"

        Invoke-VerdictPoll   # never returns
    }

    # ---- 2. erase -----------------------------------------------------------
    Write-Status -Step 'ERASE' -Message 'mass erase'
    & $CLI -c $connect.Split(' ') -e all *> $null
    if ($LASTEXITCODE -ne 0) {
        "ERASE FAILED ($LASTEXITCODE)"
        Complete-Run -Code 2 -Step 'ERASE' -State 'error' -Message "mass erase failed (CLI exit $LASTEXITCODE)"
    }
    "ERASE OK"

    # ---- 3. op-code + keys + region -----------------------------------------
    # AppKey and JoinEUI are stored BYTE-REVERSED: keys_update.c reads them back as
    # ptr[15-i] / ptr[7-i], so natural order yields a device that provisions cleanly
    # and then silently never joins. Region goes at offset 0x30 (0x0803F830), the
    # address keys_update.h defines and the firmware actually reads - NOT 0x0803F840.
    Write-Status -Step 'KEYS' -Message "writing op-code $opCode, AppKey, JoinEUI, region $Region"
    $page = New-Object byte[] 0x38
    for ($i = 0; $i -lt $page.Length; $i++) { $page[$i] = 0xFF }

    $op = [Convert]::ToInt32($opCode, 16)
    $page[0]=$op -band 0xFF; $page[1]=($op -shr 8) -band 0xFF
    $page[2]=($op -shr 16) -band 0xFF; $page[3]=($op -shr 24) -band 0xFF

    $k = New-Object byte[] 16
    for ($i = 0; $i -lt 16; $i++) { $k[$i] = [Convert]::ToByte($AppKey.Substring($i*2,2),16) }
    [Array]::Reverse($k); [Array]::Copy($k, 0, $page, 0x10, 16)

    $e = New-Object byte[] 8
    for ($i = 0; $i -lt 8; $i++) { $e[$i] = [Convert]::ToByte($JoinEui.Substring($i*2,2),16) }
    [Array]::Reverse($e); [Array]::Copy($e, 0, $page, 0x20, 8)

    $page[0x30] = [byte]$REGION_IDS[$Region]    # zero-extended to a LE word, matching
    $page[0x31] = 0; $page[0x32] = 0; $page[0x33] = 0   # already-provisioned devices

    $pageBin = Join-Path ([System.IO.Path]::GetTempPath()) "fso_page_$([guid]::NewGuid().ToString('N')).bin"
    [System.IO.File]::WriteAllBytes($pageBin, $page)
    & $CLI -c $connect.Split(' ') -d $pageBin ('0x{0:X8}' -f $FACTORY_PAGE) -v *> $null
    $keysCode = $LASTEXITCODE
    Remove-Item $pageBin -Force
    if ($keysCode -ne 0) {
        "KEYS FAILED ($keysCode)"
        Complete-Run -Code 3 -Step 'KEYS' -State 'error' -Message "factory page write failed (CLI exit $keysCode)"
    }
    "KEYS OK"

    # ---- 4. firmware --------------------------------------------------------
    # Last, with -hardRst, so the device boots into the DUT with keys already in place.
    # BFU_FSO.bin and BFU_TIM.bin share the SBSFU slot map, so both end well below
    # 0x0803F800 and cannot disturb what we just wrote.
    Write-Status -Step 'FLASH' -Message 'writing firmware image'
    & $CLI -c $connect.Split(' ') -d $FirmwarePath 0x08000000 -v -hardRst *> $null
    if ($LASTEXITCODE -ne 0) {
        "FLASH FAILED ($LASTEXITCODE)"
        Complete-Run -Code 4 -Step 'FLASH' -State 'error' -Message "firmware write failed (CLI exit $LASTEXITCODE)"
    }
    "FLASH OK"

    # The device is now running the new firmware and reporting its own status via the
    # LED and the verdict word at 0x20003400. Flashing is done; stop here unless the
    # caller explicitly asked us to wait for the DUT result.
    if (-not $ReadVerdict) {
        Complete-Run -Code 0 -Step 'FLASH' -State 'passed' -Message 'flashed and rebooted; DUT verdict not polled by this process'
    }

    # ---- 5. verdict (opt-in) ------------------------------------------------
    Invoke-VerdictPoll
}
catch {
    "SETUP FAILED: $($_.Exception.Message)"
    Complete-Run -Code 1 -Step $script:CurrentStep -State 'error' -Message $_.Exception.Message
}
