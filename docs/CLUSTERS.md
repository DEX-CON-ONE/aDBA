# Failover clusters and availability groups

How to install aDBA where SQL Server can move to another server, and what it then reports.

**What has been tested.** Availability groups: two SQL Server 2022 servers on Linux, with a manual
failover, a suspended database and a stopped replica. Failover cluster instances: the logic is
tested with simulated moves between nodes, but not yet on a real Windows cluster. Try it on a
non-production cluster first.

## Failover cluster instance

One SQL Server that runs on one node at a time, with its databases on shared storage.

1. Install PowerShell 7 (`pwsh`) on **every** node. The Notify job runs on whichever node is active.
2. Copy the `scripts` folder and `notify.secrets.json` to a folder on a **clustered drive** that
   belongs to the SQL Server role, for example `S:\aDBA\scripts`. A local folder would have to be
   kept the same on every node.
3. Let the account that runs SQL Server Agent read that folder, and nobody else who does not need
   to: it holds your mail and chat credentials.
4. Install once, using the **cluster network name**, not a node name:

   ```powershell
   ./Install-aDBA.ps1 -SqlInstance 'SQLCLUSTER01' -SenderScriptPath 'S:\aDBA\scripts\Send-aDBANotifications.ps1'
   ```

5. Check that `backup_destination` in `adba.config` is on a clustered drive or a network share.
6. Send a test message from each node: fail over, then run
   `Send-aDBANotifications.ps1 -SqlInstance 'SQLCLUSTER01' -TestMessage` there.

The database, its history and the jobs move with the instance, so nothing needs doing after a
failover.

## Availability groups

Several SQL Servers, each with its own copy of the databases.

- Install aDBA on **every replica**, using the replica's own name and **not** the listener. Each
  one watches itself and has its own jobs.
- Do **not** add the aDBA database to the availability group. The secondary copy would be
  read-only, and that server would stop being monitored.
- Run the installer on each replica again to upgrade.

aDBA follows the group's own settings:

| Work | Where it happens |
|---|---|
| Full and log backup checks (B1, B2) and backups aDBA takes | the preferred backup replica |
| CHECKDB age (C1), free space, statistics and index checks | the primary |
| Everything about the server itself | every replica |

After a failover the new replica may alert that a database was never backed up. SQL Server keeps
backup history on the server that took the backup, so aDBA cannot see the earlier ones. The alert
clears after the first backup there.

## What is reported

| Check | Meaning | Severity |
|---|---|---|
| I1 | SQL Server restarted, or failed over to this server, in the last hour. The alert says from where to where | Warning |
| I2 | A cluster node or witness is down or paused, so the next failover may not work | Critical |
| I3 | An availability group copy is disconnected, suspended or not healthy | Critical |
| I4 | A copy is more than 5 minutes (warning) or 15 minutes (critical) behind | Warning |

The history is kept:

```sql
SELECT event_time, subject, event_type, from_value, to_value
FROM adba.availability_event ORDER BY event_id DESC;
```

Failing over on purpose? Start a [quiet period](notification-fabric-impl.md#3b-quiet-periods) first.
In an availability group, start it on each replica.
