# Central view: every server on one page

One aDBA server can watch the others. Each server sends it a short summary every five minutes. The
central server shows them all on one page, and alerts you when one **stops reporting**, which a
server that has gone down cannot do for itself.

Every server still collects, checks, fixes and alerts on its own. If the central server is down,
nothing else stops.

```
 SQL server 1 --\
 SQL server 2 ----  signed summary over HTTPS  -->  receiver --> central aDBA database --> page, alerts
 SQL server 3 --/
```

- No linked servers, and no passwords or keys in any database.
- The servers need no open port. Only the central machine accepts connections, on one port.
- The central server never sends anything to the others. It cannot run anything on them.

## What you need

- aDBA on every server, the central one included. Any of them can be the central server.
- [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell) on
  the machine that runs the receiver. The central SQL Server machine itself is a good place.
- A TLS certificate for that machine that the other servers trust.

If a SQL Server has only a self-signed certificate, add `-TrustServerCertificate` to the commands
below that connect to it from another machine.

## Set it up

### 1. Make one server the central one

```powershell
./Install-aDBA.ps1 -SqlInstance 'CENTRAL01' -NodeRole central
```

Running the installer again on an existing install is safe. Add the switches you normally use, such
as `-DetectionOnly`.

### 2. Start the receiver

It needs a SQL login that may hand summaries in and nothing else:

```sql
USE [aDBA];
CREATE USER [DOMAIN\svc-adba-receiver] FOR LOGIN [DOMAIN\svc-adba-receiver];
ALTER ROLE adba_rollup_receiver ADD MEMBER [DOMAIN\svc-adba-receiver];
```

Then choose how it gets HTTPS.

**With a proxy (Linux or Windows).** Keep the receiver on its default address, which only this
machine can reach, and let a web server with a certificate pass requests on. For nginx:

```nginx
server {
    listen 443 ssl;
    server_name central01.example.com;
    ssl_certificate     /etc/ssl/central01.crt;
    ssl_certificate_key /etc/ssl/central01.key;
    location /rollup  { proxy_pass http://localhost:8620; }
    location /healthz { proxy_pass http://localhost:8620; }
}
```

Another proxy must send `Host: localhost:8620` to the receiver, as nginx does here; otherwise the
receiver answers 404.

```powershell
./scripts/Start-aDBARollupReceiver.ps1 -SqlInstance 'CENTRAL01'
```

**Directly on Windows.** Allow the port in the firewall for your SQL Servers only. Give Windows the certificate for the port, once, as an administrator:

```powershell
netsh http add sslcert ipport=0.0.0.0:8620 certhash=CERTIFICATE_THUMBPRINT appid='{4f0e4a53-5d8e-4a5c-9a63-0d8f4f3f7a10}'
netsh http add urlacl url=https://+:8620/ user='DOMAIN\svc-adba-receiver'
```

```powershell
./scripts/Start-aDBARollupReceiver.ps1 -SqlInstance 'CENTRAL01' -Prefix 'https://+:8620/'
```

**Keep it running** with a Scheduled Task that starts at boot and restarts on failure (Windows), or
a systemd service or container (Linux). For a SQL login instead of a Windows one, set
`ADBA_ROLLUP_SQL_USER` and `ADBA_ROLLUP_SQL_PASS` for the receiver's account.

### 3. Add each server

On the central machine, make a key for the server. Every server gets its own.

```powershell
./scripts/Set-aDBAFleetServer.ps1 -NewKey prod-01 -CentralUrl 'https://central01.example.com/rollup'
```

It prints a `"rollup"` block, once. On the new server, set the role and put that block in
`scripts/notify.secrets.json` (copy `notify.secrets.example.json` if the file is not there yet):

```powershell
./Install-aDBA.ps1 -SqlInstance 'PROD-01' -NodeRole agent
```

The next run of the `aDBA - Notify` job sends the first summary. **On Linux, in a container or on
Managed Instance** that job cannot send, so run the
[sender beside the server](notification-fabric-impl.md#5a-linux-containers-and-managed-instance).
To send summaries but leave alerts alone, add `-RollupOnly` to it.

### 4. Approve it

A new server waits until you approve it. Until then only its name, version, edition, environment and
host name are kept. On the central
machine, check that the name and key belong together, then approve:

```powershell
./scripts/Set-aDBAFleetServer.ps1 -SqlInstance 'CENTRAL01' | Format-Table
./scripts/Set-aDBAFleetServer.ps1 -SqlInstance 'CENTRAL01' -Approve PROD-01
```

### 5. Publish the page

```powershell
./scripts/Export-aDBAFleetReport.ps1 -CentralInstance 'CENTRAL01' -OutputDirectory C:\aDBA\report
```

This writes `index.html`, with a page for each server behind it. Run it on a schedule, for example
every five minutes, and serve the folder from a site that only your team can open: it lists your
servers and what is wrong with them. In SQL, `SELECT * FROM adba.vw_fleet_status` and
`adba.vw_fleet_finding` on the central server hold the same information.

## When a server stops reporting

| What happened | What you get |
|---|---|
| No summary for 15 minutes | A **Critical** alert, and the server moves to the top of the page |
| Summaries arrive, but its checks have not run for an hour | A **Warning**: its score is out of date |
| Two or more servers fall silent together while the receiver runs | One **Critical** alert for all of them, pointing at the certificate, proxy or network |
| It reports again | The incident closes, and an Info notice goes into the next daily digest email |
| The receiver itself is down | One Critical alert about the receiver. No server is blamed, and each gets its normal 15 minutes once the receiver is back |

You get one alert per outage, with a reminder every four hours. Alerts go to the channels the
central server is [set up for](../QUICKSTART.md#8-notifications-optional), so set up at least one there.
A [quiet period](notification-fabric-impl.md#3b-quiet-periods) on the central server holds these
alerts back too, so for work on one server use `-Mute` instead.

**Planned work.** `-Mute` silences the alerts; the server still shows as stopped. If it is still
down when the mute ends, you get the alert then.

```powershell
./scripts/Set-aDBAFleetServer.ps1 -SqlInstance 'CENTRAL01' -Mute PROD-01 -Hours 4
```

Limits are in `adba.config` on the central server: `fleet_stale_after_minutes`,
`fleet_checks_stale_minutes` and `fleet_alert_repeat_minutes` (0 turns reminders off). For one server
that needs longer: `-Edit PROD-01 -StaleAfterMinutes 60`.

**Watch the watcher.** If the whole central machine goes down, it cannot tell you. Have another
monitor call the receiver's `/healthz` address, which answers 200 while the receiver and its database
work, or check that the page's "Updated" time is recent.

## What a server sends

The health score, open findings, automatic fixes from the last day, waiting approvals, and the state
of aDBA itself. That includes the names of servers, databases, jobs and checks, and the error text of
a failed fix. It does not include query text, table data or passwords. To read exactly what a server
would send:

```sql
DECLARE @s nvarchar(max);
EXEC adba.usp_rollup_emit @debug = 1, @summary = @s OUTPUT;
SELECT @s;
```

If the central server cannot be reached, the server keeps only its newest summary and tries again.

## How it is protected

- Each request is signed with that server's own key and is valid for five minutes, so the clocks of
  the servers must agree to within that.
- A key works for one server only. It cannot report as another server or as the central one.
- Repeating an old summary does not count as a sign of life.
- The sender refuses plain HTTP to another machine. If the network between them is already encrypted,
  such as a VPN, `"allowHttp": true` in the `rollup` block permits it.
- The keys are in `scripts/rollup.keys.json` on the central machine. Only administrators and the
  account that ran `-NewKey` can read it at first, so **give the receiver's account read access**
  after you make the first key. Later changes keep the permissions you set. If the receiver cannot
  read the file it refuses every summary and says why in its log. Git ignores the file.

**Replace a key:** `-NewKey prod-01 -Force`, then put the new block on the server.
**Remove a server:** `-Remove PROD-01` deletes it with its key and history. Its page goes with the
next export. If you rename the central server itself, remove its old name the same way.

## Upgrading

Upgrade the central server first. A summary in a newer format than it knows is refused with a message
that says so.

## Limits

- One central server. There is no standby for it.
- A server's page shows up to 100 findings, 50 fixes and 50 approvals. For day-by-day history, run
  `Export-aDBAReport.ps1` on the server itself.
- Fixes are approved on the server that asked, not centrally. `-Edit PROD-01 -ApprovalsUrl ...` puts
  a link to its approval page on the server's page.
- Each server sends its own alerts. The central server adds only the ones in the table above.
- A server name can be at most 32 characters.

Tested on every change: on Linux, with SQL Server 2022 as the central server and SQL Server 2022 and
2019 reporting to it; and on Windows, with two SQL Server 2022 instances on one machine, the
certificate steps above and the scheduled jobs sending. HTTPS through nginx was tested by hand.
Sending between two separate Windows machines has not been tested.
