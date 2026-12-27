<#
.SYNOPSIS
    aDBA notification-fabric LOCAL secret loader (ADR-010).

.DESCRIPTION
    Resolves the notification secrets — SMTP host/port/from/to, per-channel webhook URLs,
    and the HMAC signing key — from a LOCAL secret store, in this precedence:

        1. Environment variables (ADBA_NOTIFY_*)            <- highest
        2. A gitignored JSON config (notify.secrets.json)
        3. The provided -ConfigPath JSON file

    NOTHING is ever read from the database or the repository. A channel whose secret is
    absent resolves to $null so the caller SKIPS that channel (logged) — absent Teams/Slack/
    Discord URLs must not break the run. The HMAC key is required only by the sender (to mint
    tokens) and the endpoint (to verify them); both load it from the SAME store.

    This module exposes Get-aDBANotifySecrets which returns a normalised hashtable. It NEVER
    writes a secret to disk or to any log, and the returned object is intended to stay in
    memory for the lifetime of the run only.

.NOTES
    Env var names (override any file value):
      ADBA_NOTIFY_SMTP_HOST, ADBA_NOTIFY_SMTP_PORT, ADBA_NOTIFY_SMTP_USESSL,
      ADBA_NOTIFY_SMTP_FROM, ADBA_NOTIFY_SMTP_TO, ADBA_NOTIFY_SMTP_USER, ADBA_NOTIFY_SMTP_PASS,
      ADBA_NOTIFY_WEBHOOK_TEAMS, ADBA_NOTIFY_WEBHOOK_SLACK, ADBA_NOTIFY_WEBHOOK_DISCORD,
      ADBA_NOTIFY_WEBHOOK_PAGER, ADBA_NOTIFY_HMAC_KEY,
      ADBA_NOTIFY_SQL_USER, ADBA_NOTIFY_SQL_PASS  (sender's SQL login; blank = Windows sign-in),
      ADBA_ROLLUP_URL, ADBA_ROLLUP_KEY_ID, ADBA_ROLLUP_KEY, ADBA_ROLLUP_ALLOW_HTTP  (central server),
      ADBA_NOTIFY_APPROVAL_BASEURL, ADBA_NOTIFY_TOKEN_TTL_MINUTES
#>

Set-StrictMode -Version Latest

function Get-aDBANotifySecrets {
    [CmdletBinding()]
    param(
        # Optional explicit JSON config path. Defaults to notify.secrets.json beside this module.
        [string]$ConfigPath
    )

    # --- Load the JSON file layer (if present). Missing file is fine: env may supply all. ---
    $fileCfg = $null
    $candidatePaths = @()
    if ($ConfigPath) { $candidatePaths += $ConfigPath }
    $candidatePaths += (Join-Path $PSScriptRoot 'notify.secrets.json')

    foreach ($p in $candidatePaths) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            try {
                $fileCfg = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
                Write-Verbose "Loaded notify secrets file: $p"
            }
            catch {
                throw "Failed to parse notify secrets JSON '$p': $($_.Exception.Message)"
            }
            break
        }
    }

    # Helper: env override -> file value -> default. Empty/whitespace counts as ABSENT.
    function Resolve-Value {
        param([string]$EnvName, [object]$FileValue, [object]$Default = $null)
        $envVal = [Environment]::GetEnvironmentVariable($EnvName)
        if (-not [string]::IsNullOrWhiteSpace($envVal)) { return $envVal }
        if ($null -ne $FileValue -and -not [string]::IsNullOrWhiteSpace([string]$FileValue)) { return $FileValue }
        return $Default
    }

    $smtpNode     = if ($fileCfg -and $fileCfg.PSObject.Properties['smtp'])     { $fileCfg.smtp }     else { $null }
    $graphNode    = if ($fileCfg -and $fileCfg.PSObject.Properties['graph'])    { $fileCfg.graph }    else { $null }
    $webhookNode  = if ($fileCfg -and $fileCfg.PSObject.Properties['webhooks']) { $fileCfg.webhooks } else { $null }
    $sqlNode      = if ($fileCfg -and $fileCfg.PSObject.Properties['sql'])      { $fileCfg.sql }      else { $null }
    $hmacNode     = if ($fileCfg -and $fileCfg.PSObject.Properties['hmac'])     { $fileCfg.hmac }     else { $null }
    $approvalNode = if ($fileCfg -and $fileCfg.PSObject.Properties['approval']) { $fileCfg.approval } else { $null }

    $rollupNode   = if ($fileCfg -and $fileCfg.PSObject.Properties['rollup'])   { $fileCfg.rollup }   else { $null }

    function NodeVal { param($Node, [string]$Name) if ($Node -and $Node.PSObject.Properties[$Name]) { $Node.$Name } else { $null } }

    $smtpPortRaw = Resolve-Value 'ADBA_NOTIFY_SMTP_PORT' (NodeVal $smtpNode 'port') '25'
    $ttlRaw      = Resolve-Value 'ADBA_NOTIFY_TOKEN_TTL_MINUTES' (NodeVal $approvalNode 'tokenTtlMinutes') '1440'

    $secrets = [ordered]@{
        Smtp = [ordered]@{
            Host   = Resolve-Value 'ADBA_NOTIFY_SMTP_HOST'   (NodeVal $smtpNode 'host')
            Port   = [int]$smtpPortRaw
            UseSsl = [System.Convert]::ToBoolean((Resolve-Value 'ADBA_NOTIFY_SMTP_USESSL' (NodeVal $smtpNode 'useSsl') 'false'))
            From   = Resolve-Value 'ADBA_NOTIFY_SMTP_FROM'   (NodeVal $smtpNode 'from') 'adba-notify@localhost'
            To     = Resolve-Value 'ADBA_NOTIFY_SMTP_TO'     (NodeVal $smtpNode 'to')
            User   = Resolve-Value 'ADBA_NOTIFY_SMTP_USER'   (NodeVal $smtpNode 'user')
            Pass   = Resolve-Value 'ADBA_NOTIFY_SMTP_PASS'   (NodeVal $smtpNode 'pass')
        }
        # Microsoft 365 without SMTP. Used for email instead of smtp.host when tenantId is set.
        Graph = [ordered]@{
            TenantId     = Resolve-Value 'ADBA_NOTIFY_GRAPH_TENANT_ID'     (NodeVal $graphNode 'tenantId')
            ClientId     = Resolve-Value 'ADBA_NOTIFY_GRAPH_CLIENT_ID'     (NodeVal $graphNode 'clientId')
            ClientSecret = Resolve-Value 'ADBA_NOTIFY_GRAPH_CLIENT_SECRET' (NodeVal $graphNode 'clientSecret')
            LoginUrl     = Resolve-Value 'ADBA_NOTIFY_GRAPH_LOGIN_URL'     (NodeVal $graphNode 'loginUrl') 'https://login.microsoftonline.com'
            ApiUrl       = Resolve-Value 'ADBA_NOTIFY_GRAPH_API_URL'       (NodeVal $graphNode 'apiUrl')   'https://graph.microsoft.com'
        }
        Webhooks = [ordered]@{
            Teams   = Resolve-Value 'ADBA_NOTIFY_WEBHOOK_TEAMS'   (NodeVal $webhookNode 'teams')
            Slack   = Resolve-Value 'ADBA_NOTIFY_WEBHOOK_SLACK'   (NodeVal $webhookNode 'slack')
            Discord = Resolve-Value 'ADBA_NOTIFY_WEBHOOK_DISCORD' (NodeVal $webhookNode 'discord')
            Pager   = Resolve-Value 'ADBA_NOTIFY_WEBHOOK_PAGER'   (NodeVal $webhookNode 'pager')
        }
        Sql = [ordered]@{
            User = Resolve-Value 'ADBA_NOTIFY_SQL_USER' (NodeVal $sqlNode 'user')
            Pass = Resolve-Value 'ADBA_NOTIFY_SQL_PASS' (NodeVal $sqlNode 'pass')
        }
        Rollup = [ordered]@{
            Url       = Resolve-Value 'ADBA_ROLLUP_URL'    (NodeVal $rollupNode 'url')
            KeyId     = Resolve-Value 'ADBA_ROLLUP_KEY_ID' (NodeVal $rollupNode 'keyId')
            Key       = Resolve-Value 'ADBA_ROLLUP_KEY'    (NodeVal $rollupNode 'key')
            AllowHttp = [System.Convert]::ToBoolean((Resolve-Value 'ADBA_ROLLUP_ALLOW_HTTP' (NodeVal $rollupNode 'allowHttp') 'false'))
        }
        HmacSigningKey  = Resolve-Value 'ADBA_NOTIFY_HMAC_KEY' (NodeVal $hmacNode 'signingKey')
        ApprovalBaseUrl = Resolve-Value 'ADBA_NOTIFY_APPROVAL_BASEURL' (NodeVal $approvalNode 'baseUrl') 'http://localhost:8615/'
        TokenTtlMinutes = [int]$ttlRaw
    }

    return $secrets
}

# Email can go through Microsoft 365 or an SMTP server. True when either is set up.
function Test-aDBAEmailConfigured {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable]$Secrets)
    return -not ([string]::IsNullOrWhiteSpace($Secrets.Graph.TenantId) -and [string]::IsNullOrWhiteSpace($Secrets.Smtp.Host))
}

# Map a logical channel name to its configured webhook URL (or $null if absent).
function Get-aDBAChannelWebhook {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable]$Secrets,
        [Parameter(Mandatory)] [string]$Channel
    )
    switch ($Channel.ToUpperInvariant()) {
        'TEAMS'   { return $Secrets.Webhooks.Teams }
        'SLACK'   { return $Secrets.Webhooks.Slack }
        'DISCORD' { return $Secrets.Webhooks.Discord }
        'PAGER'   { return $Secrets.Webhooks.Pager }
        default   { return $null }
    }
}

Export-ModuleMember -Function Get-aDBANotifySecrets, Test-aDBAEmailConfigured, Get-aDBAChannelWebhook
