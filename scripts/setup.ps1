<#
.SYNOPSIS
    Installs this case into the shared n8n 3.4.3 and TimescaleDB stack.
    Safe to run again. Windows PowerShell 5.1 or newer.

.DESCRIPTION
    1. creates .env with random passwords if it is missing
    2. writes n8n.env (non-secret SMM_ settings) from .env
    3. creates the roles and the database smm_metering, applies db/init.sql and
       db/configure.sql (psql runs inside the PostgreSQL container)
    4. imports the smm-* credentials into n8n
    5. imports and publishes workflows/*.json (only ids that start with "smm-")

    Secrets travel to the containers through standard input only. They are never
    on a command line and the rendered credentials file lives in memory
    (/dev/shm) until the import has finished.

    Only .env is used as the source of settings, never variables of this shell.

.PARAMETER ApplyN8nEnv
    Recreate ONLY the n8n service of the shared stack ("docker compose up -d
    --no-deps n8n") when the running n8n does not have the values of n8n.env yet.
    Needs -SharedComposeFile (or SHARED_COMPOSE_FILE in .env): the compose file of
    the shared stack. There is no guessed default. Needed on the first run and
    after changing a value of n8n.env.

.PARAMETER SharedComposeFile
    Compose file of the shared n8n stack, for example D:\stack\docker-compose.yml.

.PARAMETER RestartN8n
    Restart only the n8n container at the end.

.PARAMETER ClearTestMarker
    Used by scripts\run-tests.ps1 -Restore after it has removed the test data:
    allows the real .env while the test marker exists and deletes the marker when
    everything succeeded.

.PARAMETER TolerateTriggerFailure
    Test only (check A5): a workflow that n8n cannot activate is reported as a
    warning instead of an error.

.PARAMETER NoPublish
    Quiet mode: apply the configuration (n8n variables, credentials, workflow
    import) but leave ALL smm workflows unpublished and verify that. Used by
    run-tests.ps1 so that the real Telegram configuration never meets a running
    alert path. Publishing for real use is the normal run without this switch.

.PARAMETER BreakDbCredential
    Test only (check A6): import smm-db with a wrong password (use with
    -SkipDatabase). Run setup.ps1 again normally to repair it.

.EXAMPLE
    First run:
    powershell -ExecutionPolicy RemoteSigned -File scripts\setup.ps1 -ApplyN8nEnv -SharedComposeFile D:\stack\docker-compose.yml
    Later runs: the same command without -ApplyN8nEnv -SharedComposeFile.

    The script exits with a non-zero code when a workflow is not active, when a
    test workflow is active while it must not be, or when the running n8n does not
    have the values of n8n.env.
#>
[CmdletBinding()]
param(
    [string]$EnvFile,
    [string]$WorkflowsDir,
    [string]$SharedComposeFile,
    [switch]$ApplyN8nEnv,
    [switch]$RestartN8n,
    [switch]$SkipDatabase,
    [switch]$ClearTestMarker,
    [switch]$TolerateTriggerFailure,
    [switch]$BreakDbCredential,
    [switch]$NoPublish
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$Root = Split-Path -Parent $PSScriptRoot
if (-not $EnvFile) { $EnvFile = Join-Path $Root '.env' }
if (-not $WorkflowsDir) { $WorkflowsDir = Join-Path $Root 'workflows' }
$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Step([string]$Text) { Write-Host "setup: $Text" }

# --- settings -----------------------------------------------------------------

$RequiredSecrets = @('METER_DB_PASSWORD', 'GRAFANA_DB_PASSWORD', 'GRAFANA_ADMIN_PASSWORD',
    'MQTT_N8N_PASSWORD', 'MQTT_SIM_PASSWORD', 'MQTT_TEST_PASSWORD')

function New-RandomHex {
    $bytes = New-Object byte[] 24
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    return -join ($bytes | ForEach-Object { $_.ToString('x2') })
}

if (-not (Test-Path -LiteralPath $EnvFile)) {
    $lines = [IO.File]::ReadAllLines((Join-Path $Root '.env.example'), $Utf8) | ForEach-Object {
        if ($_ -match '^([A-Z0-9_]+)=$' -and $RequiredSecrets -contains $Matches[1]) {
            $_ + (New-RandomHex)
        } else { $_ }
    }
    [IO.File]::WriteAllText($EnvFile, (($lines -join "`n") + "`n"), $Utf8)
    Step "created $EnvFile with random passwords; add the Telegram and Anthropic values"
}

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

foreach ($name in $RequiredSecrets) {
    $value = Get-Setting $name
    if ($value -eq '' -or $value -match '[\s:''"\\$]') {
        throw "$name in $EnvFile is empty or contains a space, ':', quote, backslash or '`$'"
    }
}

# Container output is shown on failures; known secret values never are.
$SecretValues = @($Settings.Keys | Where-Object { $_ -match '(PASSWORD|TOKEN|API_KEY|ENCRYPTION_KEY)$' } |
        ForEach-Object { $Settings[$_] } | Where-Object { $_.Length -ge 6 } |
        Sort-Object -Property Length -Descending)
function Protect-Text([string]$Text) {
    foreach ($value in $SecretValues) { $Text = $Text.Replace($value, '[REDACTED]') }
    return $Text
}

# A test run that was killed leaves the shared n8n on mock credentials: real
# alerts would be swallowed silently. Never go on as if nothing happened.
$Marker = Join-Path $Root '.test-config-active'
$IsRealEnv = (Resolve-Path -LiteralPath $EnvFile).Path -eq (Join-Path $Root '.env')
if ($IsRealEnv -and (Test-Path -LiteralPath $Marker) -and -not $ClearTestMarker) {
    throw ("a test run did not finish: the shared n8n may still use the TEST configuration " +
        "(mock Telegram). Run: powershell -ExecutionPolicy RemoteSigned -File scripts\run-tests.ps1 " +
        "-Restore -SharedComposeFile <compose file of the shared stack>")
}

$N8n = Get-Setting 'SHARED_N8N_CONTAINER' 'n8n-local-n8n-1'
$Pg = Get-Setting 'SHARED_POSTGRES_CONTAINER' 'n8n-local-postgres-1'
$TestMode = (Get-Setting 'TEST_MODE' 'false') -eq 'true'
$ErrorTest = (Get-Setting 'ERROR_TEST_ENABLED' 'false') -eq 'true'

# --- container helpers ----------------------------------------------------------

# Runs a shell script inside a container. The script is sent through standard
# input, so nothing in it shows up in a process list.
function Invoke-InContainer([string]$Container, [string]$Script, [string]$What) {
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
    $bytes = $Utf8.GetBytes(("# smm`nset -eu`n" + $Script + "`n").Replace("`r`n", "`n"))
    $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    # closing the raw stream avoids the encoding preamble (BOM) that the writer adds on close
    $process.StandardInput.BaseStream.Close()
    $process.WaitForExit()

    if ($process.ExitCode -ne 0) {
        Write-Host (Protect-Text $stdout.Result)
        Write-Host (Protect-Text $stderr.Result)
        throw "$What failed (exit code $($process.ExitCode))"
    }
    return $stdout.Result
}

function New-Heredoc([string]$Command, [string]$Content) {
    $marker = 'SMM_END_OF_FILE'
    if ($Content -match "(?m)^$marker\r?$") { throw "content contains the line $marker" }
    return "$Command <<'$marker'`n$Content`n$marker"
}

function Test-Running([string]$Container) {
    $state = & docker ps --filter "name=^/$Container$" --filter 'status=running' --format '{{.Names}}'
    if ($state -ne $Container) {
        throw "container $Container is not running. Start the shared n8n stack first (see docker-compose.shared.example.yml)."
    }
}

Test-Running $N8n
Test-Running $Pg

$version = (Invoke-InContainer $N8n 'n8n --version' 'reading the n8n version').Trim()
if ($version -notmatch '3\.4\.3') { Write-Warning "built and verified with n8n 3.4.3, found: $version" }

# --- n8n.env ---------------------------------------------------------------------

$n8nEnv = [ordered]@{
    SMM_APP_ENV            = Get-Setting 'APP_ENV' 'demo'
    SMM_TELEGRAM_CHAT_ID   = Get-Setting 'TELEGRAM_CHAT_ID'
    SMM_ANTHROPIC_BASE_URL = (Get-Setting 'ANTHROPIC_BASE_URL' 'https://api.anthropic.com').TrimEnd('/')
    SMM_ANTHROPIC_MODEL    = Get-Setting 'ANTHROPIC_MODEL' 'claude-haiku-5-5'
    SMM_ALERT_EMAIL_FROM   = Get-Setting 'ALERT_EMAIL_FROM' 'n8n@example.test'
    SMM_ALERT_EMAIL_TO     = Get-Setting 'ALERT_EMAIL_TO' 'oncall@example.test'
    SMM_N8N_BASE_URL       = (Get-Setting 'N8N_BASE_URL' 'http://127.0.0.1:5678/').TrimEnd('/') + '/'
    SMM_GRAFANA_PUBLIC_URL = (Get-Setting 'GRAFANA_PUBLIC_URL' 'http://127.0.0.1:3001').TrimEnd('/')
}
$content = "# Generated by scripts/setup.ps1 from .env. Non-secret values only.`n"
foreach ($key in $n8nEnv.Keys) { $content += "$key=$($n8nEnv[$key])`n" }
[IO.File]::WriteAllText((Join-Path $Root 'n8n.env'), $content, $Utf8)
Step 'wrote n8n.env'

function Test-N8nEnvApplied {
    $current = @{}
    $out = Invoke-InContainer $N8n "printenv | grep '^SMM_' || true" 'reading SMM_ variables'
    foreach ($line in ($out -split "`n")) {
        if ($line -match '^(SMM_[A-Z0-9_]+)=(.*)$') { $current[$Matches[1]] = $Matches[2].TrimEnd("`r") }
    }
    foreach ($key in $n8nEnv.Keys) {
        if (-not $current.ContainsKey($key) -or $current[$key] -cne $n8nEnv[$key]) { return $false }
    }
    return $true
}

$envApplied = Test-N8nEnvApplied
if (-not $envApplied -and $ApplyN8nEnv) {
    # No guessed default: a wrong guess would touch an unrelated compose project.
    if (-not $SharedComposeFile) { $SharedComposeFile = Get-Setting 'SHARED_COMPOSE_FILE' }
    if (-not $SharedComposeFile) {
        throw '-ApplyN8nEnv needs -SharedComposeFile (or SHARED_COMPOSE_FILE in .env): the compose file of the shared n8n stack'
    }
    if (-not (Test-Path -LiteralPath $SharedComposeFile)) { throw "shared compose file not found: $SharedComposeFile" }
    Step "applying n8n.env: docker compose -f $SharedComposeFile up -d --no-deps n8n (recreates n8n only)"
    & docker compose -f $SharedComposeFile up -d --no-deps n8n
    if ($LASTEXITCODE -ne 0) { throw 'docker compose up of the shared n8n service failed' }
    $deadline = (Get-Date).AddSeconds(90)
    do {
        Start-Sleep -Seconds 3
        $ready = $true
        try { $null = Invoke-InContainer $N8n 'wget -q -O /dev/null http://127.0.0.1:5678/healthz' 'health check' 6>$null }
        catch { $ready = $false }
    } until ($ready -or (Get-Date) -gt $deadline)
    $envApplied = Test-N8nEnvApplied
}

# --- database --------------------------------------------------------------------

if (-not $SkipDatabase) {
    $psql = 'psql -X -q -o /dev/null -v ON_ERROR_STOP=1 -U "$POSTGRES_USER"'

    $bootstrap = "\set smm_app_pw '$(Get-Setting 'METER_DB_PASSWORD')'`n" +
        "\set smm_grafana_pw '$(Get-Setting 'GRAFANA_DB_PASSWORD')'`n" +
        [IO.File]::ReadAllText((Join-Path $Root 'db\bootstrap.sql'), $Utf8)
    $null = Invoke-InContainer $Pg (New-Heredoc "$psql -d postgres" $bootstrap) 'db/bootstrap.sql'
    Step 'roles smm_app, smm_grafana_ro and database smm_metering are in place'

    $init = [IO.File]::ReadAllText((Join-Path $Root 'db\init.sql'), $Utf8)
    $null = Invoke-InContainer $Pg (New-Heredoc "$psql -d smm_metering" $init) 'db/init.sql'
    Step 'applied db/init.sql'

    # numbers only; anything else must not reach the psql command
    $timeout = [int](Get-Setting 'NO_DATA_TIMEOUT_S' '45')
    $window = [int](Get-Setting 'ERROR_WINDOW_MIN' '15')
    $aiEnabled = if ((Get-Setting 'ANTHROPIC_API_KEY') -ne '') { 'true' } else { 'false' }
    $grafanaUrl = $n8nEnv.SMM_GRAFANA_PUBLIC_URL
    if ($grafanaUrl -match "['\\]") { throw 'GRAFANA_PUBLIC_URL contains a quote or backslash' }
    $configure = "\set no_data_timeout_s $timeout`n\set error_window_min $window`n" +
        "\set ai_enabled $aiEnabled`n\set grafana_url '$grafanaUrl'`n" +
        [IO.File]::ReadAllText((Join-Path $Root 'db\configure.sql'), $Utf8)
    $null = Invoke-InContainer $Pg (New-Heredoc "$psql -d smm_metering" $configure) 'db/configure.sql'
    Step "applied settings (ai_enabled=$aiEnabled)"
}

# --- credentials -----------------------------------------------------------------

function New-Credential([string]$Id, [string]$Type, $Data) {
    return [ordered]@{ id = $Id; name = $Id; type = $Type; data = $Data }
}

# a placeholder keeps the import valid; the service then rejects calls clearly
$credentials = @(
    (New-Credential 'smm-db' 'postgres' ([ordered]@{
            host = 'postgres'; port = 5432; database = 'smm_metering'; user = 'smm_app'
            password = $(if ($BreakDbCredential) { 'wrong-password-for-test' } else { Get-Setting 'METER_DB_PASSWORD' })
            ssl = 'disable'
            allowUnauthorizedCerts = $false; sshTunnel = $false; maxConnections = 15
        })),
    (New-Credential 'smm-mqtt' 'mqtt' ([ordered]@{
            protocol = 'mqtt'; host = 'smm-mosquitto'; port = 1883; passwordless = $false
            username = 'n8n'; password = Get-Setting 'MQTT_N8N_PASSWORD'
            # random client ID per connection: a fixed one would be taken over
            clientId = ''; clean = $true; ssl = $false
        })),
    (New-Credential 'smm-telegram' 'telegramApi' ([ordered]@{
            accessToken = Get-Setting 'TELEGRAM_BOT_TOKEN' 'not-configured'
            baseUrl = (Get-Setting 'TELEGRAM_BASE_URL' 'https://api.telegram.org').TrimEnd('/')
        })),
    (New-Credential 'smm-smtp' 'smtp' ([ordered]@{
            host = 'smm-mailpit'; port = 1025; user = ''; password = ''
            secure = $false; disableStartTls = $true
        })),
    (New-Credential 'smm-anthropic' 'httpHeaderAuth' ([ordered]@{
            name = 'x-api-key'; value = Get-Setting 'ANTHROPIC_API_KEY' 'not-configured'
        }))
)
$json = ConvertTo-Json -InputObject $credentials -Depth 5 -Compress

$script = @'
umask 077
file=/dev/shm/smm-credentials.$$.json
trap 'rm -f "$file"' EXIT
'@
$script += "`n" + (New-Heredoc 'cat > "$file"' $json) + "`n" + 'n8n import:credentials --input="$file"'
$out = Invoke-InContainer $N8n $script 'credential import'
if ($out -notmatch 'Successfully imported 5 credentials') { Write-Host (Protect-Text $out); throw 'credential import did not succeed' }
Step 'imported credentials smm-db, smm-mqtt, smm-telegram, smm-smtp, smm-anthropic'

# --- case services the workflows need -----------------------------------------------

# (Compose reads the real .env of the folder: test overrides apply to n8n only.)
# The MQTT trigger of meter-ingest connects to the broker when it is activated, and
# the fallback email needs Mailpit. Without them the activation fails.
Step 'starting mosquitto and mailpit (needed when the workflows are activated)'
$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& docker compose -f (Join-Path $Root 'docker-compose.yml') up -d --wait mosquitto mailpit
$composeExit = $LASTEXITCODE
$ErrorActionPreference = $previousPreference
if ($composeExit -ne 0) { throw 'could not start mosquitto and mailpit of this case' }

# --- workflows -------------------------------------------------------------------

function Read-Workflows([string]$Dir) {
    if (-not (Test-Path -LiteralPath $Dir)) { return }
    foreach ($file in (Get-ChildItem -LiteralPath $Dir -Filter '*.json' -File | Sort-Object Name)) {
        $text = [IO.File]::ReadAllText($file.FullName, $Utf8)
        $workflow = $text | ConvertFrom-Json
        $id = if ($workflow.PSObject.Properties['id']) { [string]$workflow.id } else { '' }
        # the guard that keeps this script away from other projects on the instance
        if ($id -cnotmatch '^smm-[A-Za-z0-9_-]{1,32}$') {
            throw "$($file.Name): the workflow needs a fixed id that starts with 'smm-' (found '$id')"
        }
        $calls = @()
        foreach ($node in $workflow.nodes) {
            if ($node.type -ne 'n8n-nodes-base.executeWorkflow') { continue }
            $ref = $node.parameters.workflowId
            if ($ref -is [string]) { $calls += $ref } else { $calls += [string]$ref.value }
        }
        if ($workflow.PSObject.Properties['settings'] -and $workflow.settings.PSObject.Properties['errorWorkflow']) {
            $calls += [string]$workflow.settings.errorWorkflow
        } elseif ($id -ne 'smm-error-handler') {
            Write-Warning "$($file.Name): settings.errorWorkflow is not set"
        }
        New-Object PSObject -Property @{ Id = $id; Text = $text; Calls = $calls }
    }
}

$workflows = @(Read-Workflows $WorkflowsDir)
$testWorkflows = @(Read-Workflows (Join-Path $WorkflowsDir 'test'))
if ($TestMode) { $workflows += $testWorkflows }

if ($workflows.Count -eq 0) {
    Step 'no workflow files found, nothing to import'
} else {
    $byId = @{}
    foreach ($w in $workflows) {
        if ($byId.ContainsKey($w.Id)) { throw "two workflow files share the id $($w.Id)" }
        $byId[$w.Id] = $w
    }

    # the error workflow and sub-workflows are published before their callers
    $ordered = New-Object System.Collections.ArrayList
    $seen = @{}
    function Add-Ordered($Workflow) {
        if ($seen.ContainsKey($Workflow.Id)) { return }
        $seen[$Workflow.Id] = $true
        foreach ($called in $Workflow.Calls) {
            if ($byId.ContainsKey($called)) { Add-Ordered $byId[$called] }
        }
        $null = $ordered.Add($Workflow)
    }
    foreach ($w in $workflows) { Add-Ordered $w }

    $publish = @($ordered | Where-Object { $ErrorTest -or $_.Id -ne 'smm-error-test' } | ForEach-Object { $_.Id })
    if ($NoPublish) { $publish = @() }

    $script = @'
dir="$(mktemp -d /tmp/smm-workflows.XXXXXX)"
trap 'rm -rf "$dir"' EXIT
'@
    foreach ($w in $ordered) {
        $script += "`n" + (New-Heredoc "cat > `"`$dir/$($w.Id).json`"" $w.Text)
    }
    # import also unpublishes the imported workflows; publishing follows
    $script += "`n" + 'n8n import:workflow --separate --input="$dir"'
    foreach ($id in $publish) { $script += "`nn8n publish:workflow --id=$id </dev/null" }
    if ($NoPublish) {
        foreach ($w in $ordered) { $script += "`nn8n unpublish:workflow --id=$($w.Id) </dev/null >/dev/null 2>&1 || true" }
    }
    if (-not $TestMode) {
        foreach ($w in $testWorkflows) {
            # fails harmlessly when the workflow was never imported
            $script += "`nn8n unpublish:workflow --id=$($w.Id) </dev/null >/dev/null 2>&1 || true"
        }
    }
    $script += "`necho SMM_ACTIVE_LIST" + "`n" + 'n8n list:workflow --active=true --onlyId </dev/null'

    Step "importing $($ordered.Count) workflows and publishing $($publish.Count)"
    $out = Invoke-InContainer $N8n $script 'workflow import'
    if ($out -notmatch "Successfully imported $($ordered.Count) workflow") { Write-Host (Protect-Text $out); throw 'workflow import did not succeed' }

    # the CLI can report a failed publish with exit code 0, so verify
    $active = @(($out -split 'SMM_ACTIVE_LIST')[-1] -split "`n" | ForEach-Object { $_.Trim() })
    $missing = @($publish | Where-Object { $active -notcontains $_ })
    if ($missing.Count -gt 0) { Write-Host (Protect-Text $out); throw "not published: $($missing -join ', ')" }
    Step "published: $($publish -join ', ')"

    # The running server applies publications from an outbox table that it polls
    # every 15 s. Wait for it, so the workflows really listen when we return.
    $query = 'SELECT DISTINCT ON ("workflowId") "workflowId", status FROM workflow_publication_outbox ' +
        "WHERE `"workflowId`" LIKE 'smm-%' ORDER BY `"workflowId`", id DESC;"
    $check = New-Heredoc 'psql -X -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' $query
    $deadline = (Get-Date).AddSeconds(90)
    do {
        Start-Sleep -Seconds 3
        $rows = @((Invoke-InContainer $Pg $check 'reading the publication status') -split "`n" |
                ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $waiting = @($rows | Where-Object { $_ -match '\|(pending|in_progress|processing)$' })
    } until ($waiting.Count -eq 0 -or (Get-Date) -gt $deadline)

    $known = @($workflows + $testWorkflows | ForEach-Object { $_.Id }) + 'smm-error-test'
    $problems = @($rows | Where-Object { $known -contains ($_ -split '\|')[0] -and $_ -notmatch '\|completed$' })
    if ($problems.Count -gt 0) {
        $text = "n8n has not activated: $($problems -join ', '). Check 'docker logs $N8n'."
        if ($TolerateTriggerFailure) { Write-Warning $text } else { throw $text }
    } else {
        Step 'the running n8n has activated them, no restart needed'
    }

    # test workflows must be off unless asked for (error-inject has no authentication)
    $mustBeOff = @($testWorkflows | ForEach-Object { $_.Id })
    if (-not $ErrorTest) { $mustBeOff += 'smm-error-test' }
    if ($TestMode) { $mustBeOff = @($mustBeOff | Where-Object { $_ -eq 'smm-error-test' }) }
    if ($NoPublish) { $mustBeOff = @($ordered | ForEach-Object { $_.Id }) }
    $stillOn = @($mustBeOff | Where-Object { $active -contains $_ })
    if ($stillOn.Count -gt 0) { throw "test workflows are active but must not be: $($stillOn -join ', ')" }
}

# --- finish ----------------------------------------------------------------------

if ($RestartN8n) {
    Step "restarting $N8n"
    $null = & docker restart $N8n
    if ($LASTEXITCODE -ne 0) { throw 'restart failed' }
}

if (-not $envApplied) {
    throw ("the running n8n does not have the values of n8n.env. Run setup.ps1 -ApplyN8nEnv " +
        "-SharedComposeFile <compose file of the shared stack>")
}
if ($ClearTestMarker -and $IsRealEnv -and (Test-Path -LiteralPath $Marker)) {
    Remove-Item -LiteralPath $Marker
    Step 'test marker removed'
}
Step 'done'
