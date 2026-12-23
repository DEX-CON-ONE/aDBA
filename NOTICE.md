# NOTICE

## Licensing of this repository

- The **aDBA layer** — everything in the `adba` schema, the installer and PowerShell tooling,
  the check/action catalogs, thresholds, remediation engine, approval workflow, notification
  fabric, and documentation — is licensed under the **Functional Source License, Version 1.1,
  MIT Future License (FSL-1.1-MIT)**. See [LICENSE.md](LICENSE.md).
  Licensor: **Dexteritas Consulting Ltd (trading as SQLOPTIMISE)**.
- The **vendored SQLWATCH engine** — the curated subset of `dbo.sqlwatch_*` objects under
  `sql/dbo/` (upstream tag 4.11.0.576; provenance and deviations in
  [VENDORED.md](VENDORED.md)) — is and remains **MIT licensed** by its upstream author. The
  original copyright and MIT permission notice are preserved below, as the MIT licence
  requires.
- **One artifact, two licences:** the shipped `aDBA.dacpac` compiles MIT (vendored) and
  FSL-licensed (aDBA layer) objects into a single file. The distributed artifact is governed
  by FSL-1.1-MIT **as a whole**; the vendored SQLWATCH source objects retain their MIT status
  and may be taken from source under MIT.
- Each aDBA release additionally becomes available under plain **MIT two years after that
  release is made available**, per the Grant of Future License in LICENSE.md. See
  [STEWARDSHIP.md](STEWARDSHIP.md).

---

## Vendored SQLWATCH — original MIT attribution

Source: [github.com/marcingminski/sqlwatch](https://github.com/marcingminski/sqlwatch)
(SQLWATCH, [sqlwatch.io](https://sqlwatch.io/)), author Marcin Gminski.

```
MIT License

Copyright (c) 2018 Marcin Gminski https://marcin.gminski.net

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

Per the upstream SQLWATCH LICENSE file, some parts of the SQLWATCH code originate from the
Microsoft MSSQL Tiger Team toolbox
([github.com/microsoft/tigertoolbox](https://github.com/microsoft/tigertoolbox)):

```
Microsoft SQL Server Sample Code
Copyright (c) Microsoft Corporation
All rights reserved.
MIT License.
```

---

## Optional external components (not vendored, not redistributed here)

The installer can optionally download and deploy community tools directly from their upstream
sources at install time. They are **not** included in this repository or in `aDBA.dacpac`, and
each remains under its own licence: Brent Ozar's First Responder Kit (MIT), Ola Hallengren's
SQL Server Maintenance Solution (MIT), Adam Machanic's sp_WhoIsActive (GPL-3.0), and Darling
Data scripts (MIT). Consult each project's own licence before use.
