# `sql/dbo/`: embedded SQLWATCH objects

This folder holds the curated subset of [SQLWATCH](https://github.com/marcingminski/sqlwatch)
**4.11.0.576** that aDBA ships inside its single DACPAC. The objects keep their original
`dbo.sqlwatch_*` names so the engine stays recognisable and traceable to upstream (ADR-001).

- **What is included, and every change from upstream:** [VENDORED.md](../../VENDORED.md)
- **What is left out, and why:** [DROP_LIST.md](../../DROP_LIST.md) and [ADR-002](../../docs/adr/ADR-002-drop-list.md)
- **Licence and credit:** [NOTICE.md](../../NOTICE.md)

## Changing something here

1. Treat these files as vendored. Put aDBA's own logic in the `adba` schema instead. Dependencies
   run from `adba` to `dbo`, never the other way.
2. If a change here is unavoidable, record the difference and the reason in `VENDORED.md`.
3. Keep the foreign-key chains intact: logger facts, then meta dimensions, then the snapshot
   header, then configuration.
4. No CLR objects. `TRUSTWORTHY` stays `OFF` (ADR-010).

`aDBA.Database.sqlproj` picks up new `.sql` files in this folder automatically.
