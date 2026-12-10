<#
.SYNOPSIS
    Runs the automated tests (design.md section 10) or one measurement (section 9)
    against the shared stack. Windows PowerShell 5.1 or newer.

.DESCRIPTION
    Switches this case to a test configuration (mock Telegram and Anthropic) with
    setup.ps1, runs pytest in the "tests" container, performs the steps that need
    Docker control, and restores the configuration of .env afterwards.

    NOTE: the first switch RECREATES the n8n container of the SHARED stack (only
    that service), and so does the restore. Other projects on that instance are
    interrupted for a few seconds each time. That is why -SharedComposeFile is
    required.

    While the test configuration is active the file .test-config-active exists.
    If a run is killed, the next run (or run-tests.ps1 -Restore) restores the real
    configuration; setup.ps1 refuses to run with the real .env while the file
    exists. The marker stays if the restore failed.

    QUIET END STATE (every run and every restore): the real credentials and SMM_
    values of .env are applied, but ALL smm workflows are UNPUBLISHED and the
    simulator is STOPPED; the case tables hold no incidents, notifications or meter
    state. The restore first unpublishes everything and removes the test data, then
    applies the real configuration, and verifies all of it. Nothing that can send a
    message is running while the real Telegram token is in n8n. To use the case for
    real afterwards, publish it explicitly: scripts\setup.ps1 (without -NoPublish),
    then "docker compose up -d".

    The test phases never use the real Telegram token: it is not written to
    .env.test, and after each switch the Telegram configuration is read back from
    the n8n container (flags only) and the run stops unless it is the mock one.
    -RealTelegram (latency measurement) needs -ConfirmRealTelegram.

    The tests delete incidents, notifications and logs in the database
    smm_metering. They touch nothing without the "smm" prefix.

.EXAMPLE
    powershell -ExecutionPolicy RemoteSigned -File scripts\run-tests.ps1 -SharedComposeFile D:\stack\docker-compose.yml

.EXAMPLE
    ... -Only C3,E2          # a subset
    ... -LongWindow          # adds E2 with the 15-minute window (about 18 minutes more)
    ... -Restore             # only restore the real configuration
    ... -Measure latency -Count 30
#>
[CmdletBinding()]
param(
    # test ids: UNIT, A1, C1, A4C, E5, A7, C3, C2, A2, A3, A4A, A4B, E2, E4, A5, A6, REPORTS, E3, E1, C4, E2L
    [string[]]$Only,
    # latency, throughput, aicost; several may be given, separated by commas
    [string[]]$Measure,
    # compose file of the shared n8n stack (needed to recreate its n8n service)
    [string]$SharedComposeFile,
    [switch]$Restore,
    # also run E2 with the real 15-minute window
    [switch]$LongWindow,
    # repetitions of the C2 set
    [int]$Rounds = 3,
    # seconds between setup.ps1 and "docker compose up" in C1
    [int]$C1DelaySeconds = 240,
    # injections (latency, default 30) or incidents (aicost, default 100)
    [int]$Count,
    [string]$Rates = '10,25,50,100,200',
    [int]$StepSeconds = 120,
    # measurements only: use the Telegram / Anthropic values of .env
    [switch]$RealTelegram,
    # needed with -RealTelegram: a real message goes to the real chat
    [switch]$ConfirmRealTelegram,
    [switch]$RealAi,
    [switch]$NoAi,
    [double]$PriceIn = -1,
    [double]$PriceOut = -1,
    [string]$PriceDate,
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env'
$TestEnvFile = Join-Path $Root '.env.test'   # ignored by git (.env.*)
$MarkerFile = Join-Path $Root '.test-config-active'
$ComposeFile = Join-Path $Root 'docker-compose.yml'
$Results = Join-Path $Root 'test-results'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# result names per test id; every selected name starts as NOT RUN
$Plan = [ordered]@{
    UNIT    = @('UNIT')
    A1      = @('A1')
    C1      = @('C1', 'C1-services')
    A4C     = @('A4c')
    E5      = @('E5')
    A7      = @('A7', 'A7-values', 'A7-roles')
    C3      = @('C3', 'C3-executions')
    C2      = @('C2')
    A2      = @('A2', 'A2-empty-key')
    A3      = @('A3')
    A4A     = @('A4a')
    A4B     = @('A4b-active', 'A4b-inactive', 'A4b-restored')
    E2      = @('E2')
    E4      = @('E4')
    A5      = @('A5-payload', 'A5-real-trigger', 'A5-restored')
    A6      = @('A6')
    REPORTS = @('reports-daily', 'reports-digest')
    E3      = @('E3')
    E1      = @('E1', 'E1-link')
    C4      = @('C4-prepare', 'C4-stopped', 'C4-recovered')
    E2L     = @('E2-15min')
}

$Measures = @($Measure | Where-Object { $_ } | ForEach-Object { $_ -split ',' } |
        ForEach-Object { $_.Trim().ToLower() })
$wrong = @($Measures | Where-Object { @('latency', 'throughput', 'aicost') -notcontains $_ })
if ($wrong.Count -gt 0) { throw "unknown measurement: $($wrong -join ', ')" }

$Selected = @($Plan.Keys | Where-Object { $_ -ne 'E2L' })
if ($Only) {
    $Selected = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToUpper() })
    $unknown = @($Selected | Where-Object { -not $Plan.Contains($_) })
    if ($unknown.Count -gt 0) { throw "unknown test id: $($unknown -join ', ')" }
}
if ($LongWindow -and $Selected -notcontains 'E2L') { $Selected += 'E2L' }

if (-not (Test-Path -LiteralPath $EnvFile)) { throw ".env is missing: run scripts\setup.ps1 first" }
$null = New-Item -ItemType Directory -Force -Path $Results

$Settings = @{}
foreach ($line in [IO.File]::ReadAllLines($EnvFile, $Utf8)) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$') {
        $Settings[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
    }
}
function Get-Setting([string]$Name, [string]$Default = '') {
    if ($Settings.ContainsKey($Name) -and $Settings[$Name] -ne '') { return $Settings[$Name] }
    return $Default
}
$N8n = Get-Setting 'SHARED_N8N_CONTAINER' 'n8n-local-n8n-1'
$Pg = Get-Setting 'SHARED_POSTGRES_CONTAINER' 'n8n-local-postgres-1'
if (-not $SharedComposeFile) { $SharedComposeFile = Get-Setting 'SHARED_COMPOSE_FILE' }

# Validate the shared compose file before anything is changed (no docker, no n8n, no marker).
# Needed whenever n8n variables are applied: restore, measurements, or any suite beyond UNIT/A1.
$needsSharedCompose = $Restore -or ($Measures.Count -gt 0) -or (Test-Path -LiteralPath $MarkerFile) -or
    (@($Selected | Where-Object { @('UNIT', 'A1') -notcontains $_ }).Count -gt 0)
if ($needsSharedCompose) {
    if (-not $SharedComposeFile) {
        throw '-SharedComposeFile is required (or SHARED_COMPOSE_FILE in .env): compose file of the shared n8n stack'
    }
    if (-not (Test-Path -LiteralPath $SharedComposeFile -PathType Leaf)) {
        throw "shared compose file not found: $SharedComposeFile (nothing was changed)"
    }
}

$script:Outcome = [ordered]@{}
$script:Measured = [ordered]@{}
$script:TestConfigActive = $false

function Say([string]$Text) { Write-Host "run-tests: $Text" }

function Get-Epoch { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0 }

function Format-Number([double]$Value) {
    return $Value.ToString([Globalization.CultureInfo]::InvariantCulture)
}

# --- docker helpers --------------------------------------------------------------

# Native tools write progress to stderr; that must not stop the script.
function Invoke-Native([scriptblock]$Command, [string]$What, [switch]$AllowFailure) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Command } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0 -and -not $AllowFailure) { throw "$What failed (exit code $LASTEXITCODE)" }
}

function Compose([string[]]$Arguments, [switch]$AllowFailure) {
    Invoke-Native { docker compose -f $ComposeFile --profile test @Arguments | Out-Host } `
        "docker compose $($Arguments[0])" -AllowFailure:$AllowFailure
}

# Runs a shell script in a container; the script travels through standard input.
function Invoke-Container([string]$Container, [string]$Script) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'docker'
    $psi.Arguments = "exec -i $Container sh -s"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $Utf8
    $psi.StandardErrorEncoding = $Utf8
    # without this, a UTF-8 console would prepend a byte order mark
    try { [Console]::InputEncoding = $Utf8 } catch { }
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $bytes = $Utf8.GetBytes(("# smm`n" + $Script + "`n").Replace("`r`n", "`n"))
    $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    # closing the raw stream avoids the encoding preamble (BOM) that the writer adds on close
    $process.StandardInput.BaseStream.Close()
    $process.WaitForExit()
    return New-Object PSObject -Property @{ ExitCode = $process.ExitCode; Output = ($stdout.Result + $stderr.Result) }
}

# SQL in the shared PostgreSQL container, as the superuser.
function Invoke-Sql([string]$Database, [string]$Sql) {
    $script = "psql -X -At -v ON_ERROR_STOP=1 -U `$POSTGRES_USER -d $Database <<'SMM_SQL'`n$Sql`nSMM_SQL"
    $result = Invoke-Container $Pg $script
    if ($result.ExitCode -ne 0) { throw "psql failed: $($result.Output)" }
    return @($result.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-N8nDatabaseName {
    $name = Invoke-Native { docker exec $Pg printenv POSTGRES_DB } 'reading POSTGRES_DB'
    return ([string]$name).Trim()
}

# Reads the execution status of this case's workflows only.
function Get-FailedExecutions([string]$WorkflowId, [string]$Since) {
    if ($WorkflowId -notmatch '^smm-[a-z-]+$') { throw "not a workflow of this case: $WorkflowId" }
    $sql = "SELECT id, status FROM execution_entity WHERE `"workflowId`" = '$WorkflowId' " +
        "AND status IN ('error', 'crashed') AND `"startedAt`" > '$Since';"
    return Invoke-Sql (Get-N8nDatabaseName) $sql
}

function Get-ActiveWorkflows {
    $out = Invoke-Native { docker exec $N8n n8n list:workflow --active=true --onlyId } 'listing active workflows'
    return @($out | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -like 'smm-*' })
}

function Get-WorkflowIds([string]$Dir) {
    if (-not (Test-Path -LiteralPath $Dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -Filter '*.json' | ForEach-Object {
            [string]([IO.File]::ReadAllText($_.FullName, $Utf8) | ConvertFrom-Json).id })
}

# --- configuration ----------------------------------------------------------------

$MockToken = '123456789:' + ('m' * 35)
$TestDefaults = [ordered]@{
    TELEGRAM_BOT_TOKEN = $MockToken
    TELEGRAM_BASE_URL  = 'http://smm-mock:8080'
    TELEGRAM_CHAT_ID   = '-1000000000001'
    ANTHROPIC_API_KEY  = 'mock-key-not-real'
    ANTHROPIC_BASE_URL = 'http://smm-mock:8080'
    APP_ENV            = 'demo'
    N8N_BASE_URL       = 'http://127.0.0.1:5678/'
    ALERT_EMAIL_FROM   = 'n8n@example.test'
    ALERT_EMAIL_TO     = 'oncall@example.test'
    NO_DATA_TIMEOUT_S  = '45'
    ERROR_WINDOW_MIN   = '1'
    TEST_MODE          = 'true'
    ERROR_TEST_ENABLED = 'false'
}

function Invoke-Setup([string]$File, [string[]]$Extra = @(), [switch]$ApplyN8nEnv) {
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'RemoteSigned', '-File',
        (Join-Path $PSScriptRoot 'setup.ps1'), '-EnvFile', $File)
    if ($ApplyN8nEnv) {
        if (-not $SharedComposeFile) { throw '-SharedComposeFile is required (compose file of the shared n8n stack)' }
        Say 'checking n8n variables: if they differ, the n8n service of the SHARED stack is RECREATED'
        $arguments += @('-ApplyN8nEnv', '-SharedComposeFile', $SharedComposeFile)
    }
    $arguments += $Extra
    Invoke-Native { powershell @arguments | Out-Host } 'setup.ps1'
}

# Test configuration = .env (same database and MQTT passwords) plus overrides.
function Use-Config($Extra = @{}, [string[]]$SetupArguments = @(), [switch]$ApplyN8nEnv, $Base = $TestDefaults,
    [switch]$AllowReal) {
    $values = [ordered]@{}
    foreach ($key in $Base.Keys) { $values[$key] = $Base[$key] }
    foreach ($key in $Extra.Keys) { $values[$key] = $Extra[$key] }

    $lines = @([IO.File]::ReadAllLines($EnvFile, $Utf8) | Where-Object {
            -not ($_ -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=' -and $values.Contains($Matches[1]))
        })
    foreach ($key in $values.Keys) { $lines += "$key=$($values[$key])" }
    [IO.File]::WriteAllText($TestEnvFile, (($lines -join "`n") + "`n"), $Utf8)
    if (-not $AllowReal) { Assert-TestEnvFileSafe }

    # the marker comes first: if anything below is killed, the next run restores
    [IO.File]::WriteAllText($MarkerFile, "test configuration active since $((Get-Date).ToString('s'))`n", $Utf8)
    $script:TestConfigActive = $true
    Invoke-Setup $TestEnvFile $SetupArguments -ApplyN8nEnv:$ApplyN8nEnv
    if ($ApplyN8nEnv) { Wait-N8n }
    if (-not $AllowReal) { Assert-N8nConfig 'mock' }
}

function Ensure-TestConfig {
    if (-not $script:TestConfigActive) { Use-Config -ApplyN8nEnv }
}

function Wait-N8n {
    $deadline = (Get-Date).AddSeconds(90)
    while ($true) {
        try {
            $null = Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 'http://127.0.0.1:5678/healthz'
            return
        } catch {
            if ((Get-Date) -gt $deadline) { throw 'n8n did not become healthy' }
            Start-Sleep -Seconds 3
        }
    }
}

# --- fail-closed guards: nothing of a test may reach the real Telegram chat ----------

# The real token and chat id must not be in .env.test. Deletes the file otherwise.
function Assert-TestEnvFileSafe {
    $text = [IO.File]::ReadAllText($TestEnvFile, $Utf8)
    foreach ($name in @('TELEGRAM_BOT_TOKEN', 'TELEGRAM_CHAT_ID')) {
        $real = Get-Setting $name
        if ($real.Length -ge 4 -and $real -ne $TestDefaults[$name] -and $text.Contains($real)) {
            Remove-Item -LiteralPath $TestEnvFile -ErrorAction SilentlyContinue
            throw "the real value of $name would be in the test configuration: refusing to continue"
        }
    }
}

# Reads back, inside the n8n container, which Telegram configuration is active.
# Prints names and flags only: never the token or the chat id.
function Get-N8nProbe {
    $script = @'
echo "NAMES $(printenv | grep '^SMM_' | cut -d= -f1 | sort | tr '\n' ' ')"
if [ "$SMM_TELEGRAM_CHAT_ID" = "-1000000000001" ]; then echo "CHAT mock"; else echo "CHAT other"; fi
f=/dev/shm/smm-probe.$$.json
trap 'rm -f "$f"' EXIT
n8n export:credentials --id=smm-telegram --decrypted --output="$f" >/dev/null 2>&1 || { echo "PROBE_FAILED"; exit 0; }
echo "URL $(grep -o '"baseUrl": *"[^"]*"' "$f" | head -1 | sed 's/.*: *"//; s/"$//')"
if grep -Eq '"accessToken": *"123456789:(m{35}|invalidm{30})"' "$f"; then echo "TOKEN mock"; else echo "TOKEN other"; fi
'@
    $result = Invoke-Container $N8n $script
    if ($result.ExitCode -ne 0 -or $result.Output -match 'PROBE_FAILED') {
        throw 'could not read back the Telegram configuration of n8n: failing closed'
    }
    $probe = @{}
    foreach ($line in ($result.Output -split "`n")) {
        if ($line -match '^(NAMES|CHAT|URL|TOKEN) ?(.*)$') { $probe[$Matches[1]] = $Matches[2].Trim() }
    }
    return $probe
}

function Assert-N8nConfig([ValidateSet('mock', 'real')][string]$Expect) {
    $probe = Get-N8nProbe
    $required = @([IO.File]::ReadAllLines((Join-Path $Root 'n8n.env.example'), $Utf8) |
            Where-Object { $_ -match '^(SMM_[A-Z0-9_]+)=' } | ForEach-Object { ($_ -split '=')[0] })
    $names = @(([string]$probe['NAMES']) -split '\s+' | Where-Object { $_ })
    $missing = @($required | Where-Object { $names -notcontains $_ })
    if ($missing.Count -gt 0) { throw "n8n lacks variables: $($missing -join ', ')" }
    $mockUrl = $TestDefaults['TELEGRAM_BASE_URL']
    $isMock = ($probe['CHAT'] -eq 'mock') -and ($probe['TOKEN'] -eq 'mock') -and ($probe['URL'] -eq $mockUrl)
    $isReal = ($probe['CHAT'] -ne 'mock') -and ($probe['TOKEN'] -ne 'mock') -and ($probe['URL'] -ne $mockUrl)
    Say "n8n Telegram configuration read back: chat=$($probe['CHAT']), token=$($probe['TOKEN']), url=$($probe['URL'])"
    if ($Expect -eq 'mock' -and -not $isMock) { throw 'n8n is NOT fully on the mock Telegram configuration: failing closed' }
    if ($Expect -eq 'real' -and -not $isReal) { throw 'n8n does not have the configuration of .env: failing closed' }
}

# Every smm workflow off, and the server has applied it (the outbox is polled every 15 s).
function Wait-Outbox {
    $sql = 'SELECT DISTINCT ON ("workflowId") "workflowId" || ''|'' || status FROM workflow_publication_outbox ' +
        'WHERE "workflowId" LIKE ''smm-%'' ORDER BY "workflowId", id DESC;'
    $deadline = (Get-Date).AddSeconds(120)
    do {
        Start-Sleep -Seconds 3
        $rows = @(Invoke-Sql (Get-N8nDatabaseName) $sql)
        # 'failed' is terminal: old failed publications stay as the newest row once n8n
        # prunes the completed ones. Whether a workflow is off is checked by Assert-Quiet.
        $open = @($rows | Where-Object { $_ -match '\|(pending|in_progress)$' })
    } until ($open.Count -eq 0 -or (Get-Date) -gt $deadline)
    if ($open.Count -gt 0) { throw "n8n has not applied the unpublish: $($open -join ', ')" }
}

function Suspend-Workflows {
    $ids = @(Get-WorkflowIds (Join-Path $Root 'workflows')) + @(Get-WorkflowIds (Join-Path $Root 'workflows\test'))
    $lines = @($ids | ForEach-Object {
            if ($_ -cnotmatch '^smm-[A-Za-z0-9_-]+$') { throw "$_ is not an smm- id" }
            "n8n unpublish:workflow --id=$_ </dev/null >/dev/null 2>&1 || true"
        })
    Say 'unpublishing all smm workflows (quiet state)'
    $null = Invoke-Container $N8n ($lines -join "`n")
    Start-Sleep -Seconds 20
    Wait-Outbox
}

function Get-CaseCounts {
    $rows = @(Invoke-Sql 'smm_metering' ('SELECT (SELECT count(*) FROM notifications) || ''|'' || ' +
            '(SELECT count(*) FROM incidents) || ''|'' || (SELECT count(*) FROM meter_state);'))
    return ($rows -join '')
}

# The state every run and every restore ends in.
function Assert-Quiet {
    $active = @(Get-ActiveWorkflows)
    if ($active.Count -gt 0) { throw "smm workflows are still active: $($active -join ', ')" }
    Wait-Outbox
    $running = "$(Invoke-Native { docker compose -f $ComposeFile ps --status running -q simulator } 'ps')"
    if ($running.Trim()) { throw 'the simulator is still running' }
    if ((Get-CaseCounts) -ne '0|0|0') { throw "case data left behind (notifications|incidents|meter_state = $(Get-CaseCounts))" }
    Say 'quiet state verified: no smm workflow active, simulator stopped, no notifications, incidents or meter state'
}

# --- test container -----------------------------------------------------------------

# Only what the tests read is mounted: never .env or .env.test.
function Get-RepoMounts {
    $mounts = @()
    foreach ($name in @('db', 'docs', 'grafana', 'mosquitto', 'scripts', 'workflows', 'docker-compose.yml',
            'docker-compose.shared.example.yml', '.env.example', 'n8n.env', 'n8n.env.example',
            '.gitignore', '.gitattributes', 'README.md')) {
        $path = Join-Path $Root $name
        if (Test-Path -LiteralPath $path) { $mounts += @('-v', "${path}:/repo/${name}:ro") }
    }
    return $mounts
}

function Invoke-InTests([string[]]$Command, $Variables = @{}, [switch]$AllowFailure) {
    $arguments = @('run', '--rm', '-T') + (Get-RepoMounts)
    foreach ($key in $Variables.Keys) { $arguments += @('-e', "$key=$($Variables[$key])") }
    $arguments += 'tests'
    $arguments += $Command
    Compose $arguments -AllowFailure:$AllowFailure
}

function Set-Result([string]$Name, [bool]$Passed, [string]$Note) {
    $status = 'FAIL'
    if ($Passed) { $status = 'PASS' }
    $script:Outcome[$Name] = "$status $Note"
}

# One pytest run; PASS only if at least one test ran and none failed.
function Invoke-Pytest([string]$Name, [string[]]$Selection, $Variables = @{}) {
    $report = Join-Path $Results "junit-$Name.xml"
    if (Test-Path -LiteralPath $report) { Remove-Item -LiteralPath $report }
    Say "=== $Name ==="
    $command = @('python', '-m', 'pytest') + $Selection +
        @('-v', '-rs', '--tb=short', "--junitxml=/results/junit-$Name.xml")
    $started = Get-Date
    Invoke-InTests $command $Variables -AllowFailure
    $seconds = [int]((Get-Date) - $started).TotalSeconds

    $status = 'ERROR (no report)'
    if (Test-Path -LiteralPath $report) {
        $suite = ([xml][IO.File]::ReadAllText($report, $Utf8)).SelectSingleNode('//testsuite')
        $bad = [int]$suite.failures + [int]$suite.errors
        $ran = [int]$suite.tests - [int]$suite.skipped
        if ($bad -gt 0) { $status = "FAIL ($bad of $ran)" }
        elseif ($ran -eq 0) { $status = 'SKIPPED' }
        else { $status = "PASS ($ran)" }
    }
    $script:Outcome[$Name] = "$status, $seconds s"
}

# Removes the test data of the case. Falls back to SQL when the container fails.
function Clear-TestData {
    try {
        Invoke-InTests @('python', '-m', 'tests.cleanup', '--fresh')
        return $true
    } catch {
        Write-Warning "cleanup in the tests container failed: $_"
    }
    try {
        $sql = 'DELETE FROM notifications; DELETE FROM ai_calls; DELETE FROM incidents; ' +
            'DELETE FROM detector_state; DELETE FROM meter_state; DELETE FROM rejected_messages; ' +
            'DELETE FROM error_windows; DELETE FROM error_log; DELETE FROM monitor_heartbeat;'
        $null = Invoke-Sql 'smm_metering' $sql
        return $true
    } catch {
        Write-Warning "cleanup with SQL failed: $_"
        return $false
    }
}

# Back to the configuration of .env, QUIET: the real credentials and SMM_ values are
# applied, but every smm workflow stays unpublished and the simulator stopped.
# Order matters: nothing that can send is running before the real token is in n8n.
# Publishing for real use is a separate step: scripts\setup.ps1 (without -NoPublish).
function Restore-Configuration {
    Say 'restoring the configuration of .env (quiet: workflows stay unpublished)'
    Compose @('stop', 'simulator') -AllowFailure
    Suspend-Workflows
    if (-not (Clear-TestData)) {
        throw ('RESTORE NOT DONE: the test data could not be removed. The workflows are off, so nothing ' +
            'can be sent; the mock configuration stays. Fix the cause and run run-tests.ps1 -Restore. ' +
            'Marker: ' + $MarkerFile)
    }
    if ((Get-CaseCounts) -ne '0|0|0') { throw "RESTORE NOT DONE: case data remains ($(Get-CaseCounts))" }
    Invoke-Setup $EnvFile @('-ClearTestMarker', '-NoPublish') -ApplyN8nEnv
    Wait-N8n
    Assert-N8nConfig 'real'
    Compose @('up', '-d', '--wait', 'mosquitto', 'grafana', 'mailpit')
    Compose @('rm', '--stop', '--force', 'mock')
    Assert-Quiet
    if (Test-Path -LiteralPath $MarkerFile) { throw "the marker is still there after the restore: $MarkerFile" }
    $script:TestConfigActive = $false
    Say 'restored: configuration of .env applied, all smm workflows UNPUBLISHED, simulator stopped, mock removed'
}

function Export-Workflows {
    # test-results\ is ignored by git; the copy is only used by E5
    $target = Join-Path $Results 'exported'
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
    $null = New-Item -ItemType Directory -Force -Path $target
    $ids = @(Get-WorkflowIds (Join-Path $Root 'workflows')) + @(Get-WorkflowIds (Join-Path $Root 'workflows\test'))
    $commands = @('rm -rf /tmp/smm-export', 'mkdir -p /tmp/smm-export')
    foreach ($id in $ids) {
        if ($id -cnotmatch '^smm-[A-Za-z0-9_-]+$') { throw "$id is not an smm- id" }
        $commands += "n8n export:workflow --id=$id --output=/tmp/smm-export/$id.json"
    }
    $joined = $commands -join ' && '
    Invoke-Native { docker exec $N8n sh -c $joined | Out-Host } 'workflow export'
    Invoke-Native { docker cp "${N8n}:/tmp/smm-export/." $target | Out-Host } 'copying the export'
    Invoke-Native { docker exec $N8n rm -rf /tmp/smm-export } 'removing the export'
}

# A7 on the host: no secret VALUE of .env in any file of the repository.
function Test-SecretValues {
    $names = @($Settings.Keys | Where-Object {
            $_ -match '(PASSWORD|TOKEN|API_KEY|ENCRYPTION_KEY)$' -and $Settings[$_].Length -ge 8
        })
    $files = Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Where-Object {
        $_.FullName -notmatch '\\(test-results|\.git|__pycache__)\\' -and
        ($_.Name -notlike '.env*' -or $_.Name -eq '.env.example') -and
        $_.Extension -notin @('.png', '.jpg', '.gif')
    }
    $found = @()
    foreach ($file in $files) {
        $text = [IO.File]::ReadAllText($file.FullName, $Utf8)
        foreach ($name in $names) {
            if ($text.Contains($Settings[$name])) { $found += "$($file.Name): value of $name" }
        }
    }
    $found | ForEach-Object { Say "SECRET FOUND $_" }
    Set-Result 'A7-values' ($found.Count -eq 0) "($($names.Count) secret values, $(@($files).Count) files)"

    $sql = "\getenv n8n_db POSTGRES_DB`nSELECT has_database_privilege('smm_app', :'n8n_db', 'CONNECT'), " +
        "has_database_privilege('smm_grafana_ro', :'n8n_db', 'CONNECT');"
    $rows = @(Invoke-Sql 'postgres' $sql)
    Set-Result 'A7-roles' (($rows -join '') -eq 'f|f') '(CONNECT on the n8n database: smm_app|smm_grafana_ro = f|f expected)'
}

function Test-Healthy {
    $bad = @()
    foreach ($service in @('mosquitto', 'grafana', 'mailpit', 'mock', 'simulator')) {
        $id = [string](Invoke-Native { docker compose -f $ComposeFile --profile test ps -q $service } 'ps')
        if (-not $id) { $bad += "$service (no container)"; continue }
        $state = [string](Invoke-Native {
                docker inspect --format '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' $id
            } 'inspect')
        if ($state -notin @('running', 'running/healthy')) { $bad += "$service ($state)" }
    }
    return $bad
}

# A1: test_db.sql in a throwaway server with a unique name, removed afterwards.
function Invoke-SqlSuite {
    Say '=== A1 (test_db.sql in a throwaway TimescaleDB container) ==='
    $name = 'smm-sqltest-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $log = Join-Path $Results 'sql-tests.log'
    $started = Get-Date
    try {
        Invoke-Native {
            docker run -d --rm --name $name -e POSTGRES_HOST_AUTH_METHOD=trust `
                -v "$(Join-Path $Root 'db'):/db:ro" -v "$(Join-Path $PSScriptRoot 'test_db.sql'):/test_db.sql:ro" `
                timescale/timescaledb:2.32.2-pg16 | Out-Null
        } 'starting the throwaway database'
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 2
            $ready = Invoke-Container $name 'pg_isready -q -h 127.0.0.1 && psql -q -U postgres -h 127.0.0.1 -c "select 1" >/dev/null'
        } until ($ready.ExitCode -eq 0 -or (Get-Date) -gt $deadline)
        # the image restarts the server once after its init scripts: wait for it to settle
        Start-Sleep -Seconds 3
        $script = @'
set -e
psql -q -U postgres -h 127.0.0.1 -c "create role smm_app" -c "create role smm_grafana_ro" -c "create database smm_metering"
psql -q -o /dev/null -U postgres -h 127.0.0.1 -d smm_metering -f /db/init.sql
psql -U postgres -h 127.0.0.1 -d smm_metering -f /test_db.sql
'@
        $result = Invoke-Container $name $script
        [IO.File]::WriteAllText($log, $result.Output, $Utf8)
        $ok = $result.ExitCode -eq 0 -and $result.Output -match 'ALL TESTS PASSED: (\d+) assertions'
        $note = ''
        if ($ok) { $note = "($($Matches[1]) assertions)" } else { $note = "(see $log)" }
        $seconds = [int]((Get-Date) - $started).TotalSeconds
        $status = 'FAIL'
        if ($ok) { $status = 'PASS' }
        $script:Outcome['A1'] = "$status $note, $seconds s"
    } finally {
        Invoke-Native { docker rm -f $name | Out-Null } 'removing the throwaway database' -AllowFailure
    }
}

# --- suites -----------------------------------------------------------------------

function Invoke-Suite {
    $handler = 'tests/test_error_handler.py'
    $relay = 'tests/test_a4_relay.py'
    $needsC1 = ($Selected -contains 'C1') -or ($Selected -contains 'A4C')

    if ($Selected -contains 'UNIT') { Invoke-Pytest 'UNIT' @('tests/test_unit.py') }
    if ($Selected -contains 'A1') { Invoke-SqlSuite }

    if ($needsC1) {
        # The documented first-run order: setup.ps1, then "docker compose up" (here after
        # a delay of minutes). setup.ps1 starts the broker itself, so the MQTT trigger
        # can be activated. The silent fleet also exercises the watchdog (A4c).
        Say 'C1: removing the case services (volumes are kept), then setup, a pause, and up'
        Compose @('up', '-d', 'mock')
        Compose @('stop', 'simulator')
        Invoke-InTests @('python', '-m', 'tests.cleanup', '--fresh')
        Compose @('rm', '--stop', '--force', 'mosquitto', 'grafana', 'mailpit', 'simulator')
        Use-Config -ApplyN8nEnv
        $setupDone = Get-Epoch
        Say "C1: waiting $C1DelaySeconds s between setup.ps1 and docker compose up"
        Start-Sleep -Seconds $C1DelaySeconds
        $started = Get-Epoch
        Compose @('up', '-d', 'mosquitto', 'grafana', 'mailpit', 'simulator', 'mock')
        $variables = @{ STARTED_AT = (Format-Number $started); SETUP_DONE_AT = (Format-Number $setupDone); C1_DELAY_S = "$C1DelaySeconds" }
        if ($Selected -contains 'C1') {
            Invoke-Pytest 'C1' @('tests/test_c1_startup.py', '-k', 'c1_data') $variables
            $bad = @(Test-Healthy)
            $active = @(Get-ActiveWorkflows)
            $note = "($($active.Count) smm workflows active"
            if ($bad.Count -gt 0) { $note += "; unhealthy: $($bad -join ', ')" }
            Set-Result 'C1-services' ($bad.Count -eq 0 -and $active.Count -ge 10) "$note)"
        }
        if ($Selected -contains 'A4C') {
            Invoke-Pytest 'A4c' @('tests/test_c1_startup.py', '-k', 'a4c') $variables
        }
    }

    if (@('E5', 'A7') | Where-Object { $Selected -contains $_ }) {
        Ensure-TestConfig
        if ($Selected -contains 'E5') {
            Export-Workflows
            Invoke-Pytest 'E5' @('tests/test_static.py', '-k', 'e5')
        }
        if ($Selected -contains 'A7') {
            if (-not (Test-Path -LiteralPath (Join-Path $Results 'exported'))) { Export-Workflows }
            Invoke-Pytest 'A7' @('tests/test_static.py', '-k', 'a7') @{ N8N_DB_NAME = (Get-N8nDatabaseName) }
            Test-SecretValues
        }
    }

    if ($Selected -contains 'C3') {
        Ensure-TestConfig
        $since = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss+00')
        Invoke-Pytest 'C3' @('tests/test_c3_bad_messages.py')
        $failed = @(Get-FailedExecutions 'smm-meter-ingest' $since)
        Set-Result 'C3-executions' ($failed.Count -eq 0) "($($failed.Count) failed meter-ingest executions)"
    }
    if ($Selected -contains 'C2') {
        Ensure-TestConfig
        Invoke-Pytest 'C2' @('tests/test_c2_anomalies.py') @{ C2_ROUNDS = $Rounds }
    }
    if ($Selected -contains 'A2') { Ensure-TestConfig; Invoke-Pytest 'A2' @('tests/test_a2_ai_fallback.py') }
    if ($Selected -contains 'A3') { Ensure-TestConfig; Invoke-Pytest 'A3' @('tests/test_a3_outage.py') }
    if ($Selected -contains 'A4A') { Ensure-TestConfig; Invoke-Pytest 'A4a' @($relay, '-k', 'a4a') }
    if ($Selected -contains 'A4B') {
        Ensure-TestConfig
        Invoke-Pytest 'A4b-active' @($relay, '-k', 'a4b_active')
        Say 'A4b: unpublishing the relay workflow smm-telegram-send'
        Invoke-Native { docker exec $N8n n8n unpublish:workflow --id=smm-telegram-send } 'unpublish of the relay'
        try {
            Invoke-Pytest 'A4b-inactive' @($relay, '-k', 'a4b_inactive')
        } finally {
            Say 'A4b: publishing the relay workflow again'
            Invoke-Native { docker exec $N8n n8n publish:workflow --id=smm-telegram-send } 'publish of the relay'
        }
        Invoke-Pytest 'A4b-restored' @($relay, '-k', 'a4b_restored')
    }
    if ($Selected -contains 'E2') { Ensure-TestConfig; Invoke-Pytest 'E2' @($handler, '-k', 'e2') }
    if ($Selected -contains 'E4') { Ensure-TestConfig; Invoke-Pytest 'E4' @($handler, '-k', 'e4') }
    if ($Selected -contains 'A5') { Ensure-TestConfig; Invoke-Pytest 'A5-payload' @($handler, '-k', 'a5_trigger_shaped') }

    if ($Selected -contains 'REPORTS') {
        Ensure-TestConfig
        $reports = 'tests/test_reports.py'
        Invoke-Pytest 'reports-prepare' @($reports, '-k', 'prepare')
        foreach ($pair in @(@('daily', 'smm-daily-report'), @('digest', 'smm-error-digest'))) {
            Say "running $($pair[1]) once (n8n execute)"
            Invoke-Native { docker exec -e N8N_RUNNERS_BROKER_PORT=5690 $N8n n8n execute --id=$($pair[1]) | Out-Host } "execute $($pair[1])" -AllowFailure
            Invoke-Pytest "reports-$($pair[0])" @($reports, '-k', $pair[0])
        }
        foreach ($key in @('reports-prepare')) { $script:Outcome.Remove($key) }
    }

    if ($Selected -contains 'A2') {
        Use-Config @{ ANTHROPIC_API_KEY = '' }
        Invoke-Pytest 'A2-empty-key' @('tests/test_a2_ai_fallback.py', '-k', 'empty_key') @{ AI_DISABLED = 'true' }
    }
    if ($Selected -contains 'E3') {
        Use-Config @{ TELEGRAM_BOT_TOKEN = ('123456789:invalid' + ('m' * 30)) }
        Invoke-Pytest 'E3' @($handler, '-k', 'e3') @{ HOST_STEP = 'e3' }
    }
    if ($Selected -contains 'E1') {
        $null = Clear-TestData
        $idFile = Join-Path $Results 'e1_execution_id.txt'
        if (Test-Path -LiteralPath $idFile) { Remove-Item -LiteralPath $idFile }
        Use-Config @{ ERROR_TEST_ENABLED = 'true'; ERROR_WINDOW_MIN = '15' }
        Invoke-Pytest 'E1' @($handler, '-k', 'e1') @{ HOST_STEP = 'e1' }
        Use-Config   # unpublishes error-test again
        if (Test-Path -LiteralPath $idFile) {
            $id = [int](Get-Content -LiteralPath $idFile -Raw)
            $rows = @(Invoke-Sql (Get-N8nDatabaseName) ("SELECT status FROM execution_entity " +
                        "WHERE id = $id AND `"workflowId`" = 'smm-error-test';"))
            Set-Result 'E1-link' (($rows -join '') -eq 'error') "(execution $id in the message exists with status '$($rows -join '')')"
        }
    }
    if ($Selected -contains 'A5') {
        $null = Clear-TestData
        Say 'A5: giving n8n a wrong MQTT password (only the credential smm-mqtt)'
        try {
            Use-Config @{ MQTT_N8N_PASSWORD = 'wrong-password-for-test' } @('-TolerateTriggerFailure')
            Invoke-Pytest 'A5-real-trigger' @($handler, '-k', 'a5_real') @{ HOST_STEP = 'a5' }
        } finally {
            Use-Config
        }
        Invoke-Pytest 'A5-restored' @($handler, '-k', 'a5_ingestion_recovers') @{ HOST_STEP = 'a5r' }
    }
    if ($Selected -contains 'A6') {
        Say 'A6: stopping the simulator and giving n8n a wrong database password (credential smm-db only)'
        Compose @('stop', 'simulator')
        $null = Clear-TestData
        try {
            Use-Config @{} @('-SkipDatabase', '-BreakDbCredential')
            Invoke-Pytest 'A6' @('tests/test_a6_db_down.py') @{ HOST_STEP = 'a6' }
        } finally {
            Use-Config
            Compose @('start', 'simulator')
        }
    }
    if ($Selected -contains 'E2L') {
        Use-Config @{ ERROR_WINDOW_MIN = '15' }
        Invoke-Pytest 'E2-15min' @($handler, '-k', 'e2') @{ E2_LONG = 'true' }
        Use-Config
    }
    if ($Selected -contains 'C4') {
        Use-Config   # default test configuration, simulator running
        Compose @('up', '-d', 'simulator')
        Invoke-Pytest 'C4-prepare' @('tests/test_c4_no_data.py', '-k', 'prepare') @{ STOPPED_AT = '0' }
        $stopped = Get-Epoch
        Compose @('stop', 'simulator')
        try {
            Invoke-Pytest 'C4-stopped' @('tests/test_c4_no_data.py', '-k', 'within_75') @{
                STOPPED_AT = (Format-Number $stopped) }
        } finally {
            $restarted = Get-Epoch
            Compose @('start', 'simulator')
        }
        Invoke-Pytest 'C4-recovered' @('tests/test_c4_no_data.py', '-k', 'after_restart') @{
            STOPPED_AT = (Format-Number $stopped); RESTARTED_AT = (Format-Number $restarted) }
    }
}

# --- measurements ------------------------------------------------------------------

function Invoke-Measurement([string]$Name) {
    Say "=== measurement: $Name ==="
    $extra = @{ ERROR_WINDOW_MIN = '15'; TEST_MODE = 'false' }
    $telegram = 'mock'
    $ai = 'mock'

    if ($RealTelegram) {
        if ($Name -ne 'latency') { throw '-RealTelegram is for the latency measurement' }
        if (-not $ConfirmRealTelegram) {
            throw '-RealTelegram sends real messages to the real chat: add -ConfirmRealTelegram if that is intended'
        }
        if (-not (Get-Setting 'TELEGRAM_BOT_TOKEN') -or -not (Get-Setting 'TELEGRAM_CHAT_ID')) {
            throw 'TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID are needed in .env'
        }
        $extra.TELEGRAM_BOT_TOKEN = Get-Setting 'TELEGRAM_BOT_TOKEN'
        $extra.TELEGRAM_CHAT_ID = Get-Setting 'TELEGRAM_CHAT_ID'
        $extra.TELEGRAM_BASE_URL = Get-Setting 'TELEGRAM_BASE_URL' 'https://api.telegram.org'
        $telegram = 'real'
    }
    if ($RealAi) {
        if (-not (Get-Setting 'ANTHROPIC_API_KEY')) { throw 'ANTHROPIC_API_KEY is needed in .env' }
        $extra.ANTHROPIC_API_KEY = Get-Setting 'ANTHROPIC_API_KEY'
        $extra.ANTHROPIC_BASE_URL = Get-Setting 'ANTHROPIC_BASE_URL' 'https://api.anthropic.com'
        $ai = 'real'
    }
    if ($NoAi -or $Name -eq 'throughput') {
        $extra.ANTHROPIC_API_KEY = ''
        $ai = 'disabled'
    }

    # n8n is recreated only if its SMM_ values differ from the running ones
    Use-Config $extra -ApplyN8nEnv -AllowReal:$RealTelegram
    Wait-N8n
    Compose @('up', '-d', 'mosquitto', 'grafana', 'mailpit', 'simulator', 'mock')
    $variables = @{ MEASURE_TELEGRAM = $telegram; MEASURE_AI = $ai }

    if ($Name -eq 'latency') {
        $n = 30
        if ($Count -gt 0) { $n = $Count }
        Invoke-InTests @('python', '-m', 'measure.latency', '--count', "$n") $variables
    } elseif ($Name -eq 'aicost') {
        $n = 100
        if ($Count -gt 0) { $n = $Count }
        $command = @('python', '-m', 'measure.ai_cost', '--count', "$n")
        if ($PriceIn -ge 0 -and $PriceOut -ge 0) {
            $command += @('--price-in', (Format-Number $PriceIn), '--price-out', (Format-Number $PriceOut))
            if ($PriceDate) { $command += @('--price-date', $PriceDate) }
        }
        Invoke-InTests $command $variables
    } else {
        # CPU and memory of the containers involved, sampled during the run
        $stats = Join-Path $Results ('docker-stats-{0:yyyyMMdd-HHmmss}.csv' -f (Get-Date))
        [IO.File]::WriteAllText($stats, "time,container,cpu,memory`n", $Utf8)
        $mosquitto = [string](Invoke-Native { docker compose -f $ComposeFile ps -q mosquitto } 'ps')
        $containers = @($N8n, $Pg, $mosquitto)
        $others = @(Invoke-Native { docker ps --format '{{.Names}}' } 'docker ps')
        Say "containers running during the measurement: $($others -join ', ')"
        $job = Start-Job -ArgumentList $stats, $containers -ScriptBlock {
            param($File, $Containers)
            while ($true) {
                $now = (Get-Date).ToString('s')
                docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}' @Containers |
                    ForEach-Object { Add-Content -LiteralPath $File -Value "$now,$_" }
                Start-Sleep -Seconds 5
            }
        }
        try {
            Invoke-InTests @('python', '-m', 'measure.throughput', '--rates', $Rates,
                '--seconds', "$StepSeconds") $variables
        } finally {
            Stop-Job $job
            Remove-Job $job -Force
        }
        Say "container statistics: $stats"
    }
    $script:Measured[$Name] = "completed (telegram=$telegram, ai=$ai)"
}

# --- main -----------------------------------------------------------------------

$failure = $null
try {
    # a stale .env.test is never trusted
    Remove-Item -LiteralPath $TestEnvFile -ErrorAction SilentlyContinue

    if ($Restore -or (Test-Path -LiteralPath $MarkerFile)) {
        if (Test-Path -LiteralPath $MarkerFile) {
            Write-Warning 'a previous test run did not finish (marker found): restoring the real configuration first'
        }
        # the tests image must exist for the cleanup
        if (-not $SkipBuild) { Compose @('build') }
        Compose @('up', '-d', 'mock')
        $script:TestConfigActive = $true
        Restore-Configuration
        if ($Restore) { return }
    }

    # no demo schedule while testing, whatever .env says (restored below)
    $env:SIM_SCHEDULE = 'off'
    if (-not $SkipBuild) { Compose @('build') }
    # a measurement run has no suite tests: nothing is listed as NOT RUN
    if ($Measures.Count -eq 0) {
        foreach ($id in $Selected) { foreach ($name in $Plan[$id]) { $script:Outcome[$name] = 'NOT RUN' } }
    }
    # No simulator yet: with real Telegram values in .env, nothing of this run may
    # produce an alert before the mock configuration is in n8n.
    Compose @('up', '-d', 'mosquitto', 'grafana', 'mailpit', 'mock')
    $needsStack = @($Selected | Where-Object { @('UNIT', 'A1') -notcontains $_ }).Count -gt 0
    if ($Measures.Count -gt 0 -or $needsStack) {
        # quiet before anything changes: no workflow running, no data, no pending notification
        Compose @('stop', 'simulator')
        Suspend-Workflows
        if (-not (Clear-TestData)) { throw 'the case data could not be cleaned before the run' }
    }
    if ($Measures.Count -eq 0 -and $needsStack) {
        Use-Config -ApplyN8nEnv
        Compose @('up', '-d', 'simulator')
    }
    if ($Measures.Count -gt 0) { foreach ($name in $Measures) { Invoke-Measurement $name } }
    else { Invoke-Suite }
} catch {
    $failure = $_
    Write-Warning "run aborted: $_"
    Write-Host $_.ScriptStackTrace
} finally {
    Remove-Item Env:SIM_SCHEDULE -ErrorAction SilentlyContinue
    try {
        if ($script:TestConfigActive -and -not $Restore) { Restore-Configuration }
    } catch {
        Write-Warning "$_"
        if (-not $failure) { $failure = $_ }
    } finally {
        # the test file never stays on disk, also when the restore failed
        Remove-Item -LiteralPath $TestEnvFile -ErrorAction SilentlyContinue
    }
    if ($Measures.Count -gt 0) {
        $lines = @("Measurements of $((Get-Date).ToString('yyyy-MM-dd HH:mm')) (no suite tests were run)")
        foreach ($name in $Measures) {
            $state = 'NOT COMPLETED'
            if ($script:Measured.Contains($name)) { $state = $script:Measured[$name] }
            $lines += ('{0,-16} {1}' -f $name, $state)
        }
        $lines | Out-Host
        $file = 'measurement-summary-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date)
        [IO.File]::WriteAllLines((Join-Path $Results $file), [string[]]$lines, $Utf8)
    } elseif ($script:Outcome.Count -gt 0) {
        $lines = @("Results of $((Get-Date).ToString('yyyy-MM-dd HH:mm')) (Telegram and Anthropic are MOCKED)")
        foreach ($key in $script:Outcome.Keys) { $lines += ('{0,-16} {1}' -f $key, $script:Outcome[$key]) }
        $lines | Out-Host
        $name = 'summary-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date)
        [IO.File]::WriteAllLines((Join-Path $Results $name), [string[]]$lines, $Utf8)
    }
}

if ($failure) { exit 1 }
if ($Measures.Count -gt 0) {
    if (@($Measures | Where-Object { -not $script:Measured.Contains($_) }).Count -gt 0) { exit 1 }
    exit 0
}
if (@($script:Outcome.Values | Where-Object { $_ -notmatch '^PASS' }).Count -gt 0) { exit 1 }
