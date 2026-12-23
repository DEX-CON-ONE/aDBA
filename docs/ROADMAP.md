# Roadmap

What is planned but not in the product yet. There are no dates here on purpose. For what works
today, see the [implementation status](ARCHITECTURE.md#implementation-status).

| Area | What is planned | Design |
|---|---|---|
| Central view | More from the [central server](central-view.md): full detail from a server on demand, one place to send every server's alerts from, and approving new servers by link | [ADR-003](adr/ADR-003-fleet-central-rollup.md) |
| Performance history | The slowest queries over time, from Query Store | |
| Capacity | A forecast of when each drive will be full | |
| Test restores | Replaying differential and log backups after the full one | [Checks](check-catalog-impl.md) |
| Change management | Change requests, the `change_managed` mode, then ServiceNow, Jira Service Management and Azure DevOps connectors | [Change management](CHANGE_MANAGEMENT.md) |
| Least privilege | A limited login for the remediation worker. Detection already has one (`-LeastPrivilege`) | [ADR-010](adr/ADR-010-security-model.md) |
| Updates | An opt-in job that installs new releases inside a maintenance window. Today you upgrade by running the installer again with the newer DACPAC | [ADR-009](adr/ADR-009-install-autoupdate.md) |
| Platforms | AWS RDS for SQL Server, then Azure SQL Database | [ADR-011](adr/ADR-011-multi-platform-support.md) |

Want to help with one of these, or need something that is not listed? Open an issue.
