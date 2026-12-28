# purview-content-explorer-export

[![Test](https://github.com/LukeEvansTech/purview-content-explorer-export/actions/workflows/test.yml/badge.svg)](https://github.com/LukeEvansTech/purview-content-explorer-export/actions/workflows/test.yml)
[![Lint](https://github.com/LukeEvansTech/purview-content-explorer-export/actions/workflows/lint.yml/badge.svg)](https://github.com/LukeEvansTech/purview-content-explorer-export/actions/workflows/lint.yml)
[![Docs](https://github.com/LukeEvansTech/purview-content-explorer-export/actions/workflows/docs.yml/badge.svg)](https://lukeevanstech.github.io/purview-content-explorer-export/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

📖 **Full documentation:** <https://lukeevanstech.github.io/purview-content-explorer-export/>

PowerShell tool for exporting **item-level data** from Microsoft Purview Content Explorer — one row per file/email — across all four Microsoft 365 workloads (Exchange, SharePoint, OneDrive, Teams) and across many tags (Sensitive Information Types, Sensitivity labels, Retention labels, Trainable Classifiers).

It wraps the [`Export-ContentExplorerData`](https://learn.microsoft.com/en-us/powershell/module/exchangepowershell/export-contentexplorerdata) cmdlet with the boring-but-essential plumbing: pagination, multi-workload fan-out, per-tag CSV files, a merged roll-up, skip-existing for resumable runs, and a CSV-driven include list so you can sweep only the SITs you actually care about.

> **Not affiliated with Microsoft.** "Microsoft Purview" and "Content Explorer" are Microsoft trademarks. This tool just calls a public PowerShell cmdlet.

---

## What you get out

For every `(TagType, TagName)` combination that has hits in your tenant, you get a CSV with one row per matching item. Columns include:

| Column                   | What it is                                                                                                  |
| ------------------------ | ----------------------------------------------------------------------------------------------------------- |
| `TagType`                | `SensitiveInformationType`, `Sensitivity`, `Retention`, or `TrainableClassifier`                            |
| `TagName`                | The label/SIT/classifier name (e.g. `Credit Card Number`)                                                   |
| `Workload`               | `EXO`, `ODB`, `SPO`, or `Teams`                                                                             |
| `Location`               | Same as workload (Microsoft includes both)                                                                  |
| `FileSourceUrl`          | Site / mailbox URL                                                                                          |
| `FileUrl`                | Full path to the file (SPO/ODB) — empty for EXO/Teams                                                       |
| `FileName`               | Filename (SPO/ODB), email subject (EXO), or "Posted in #channel" (Teams)                                    |
| `SensitiveInfoTypes`     | Comma-separated GUIDs of all SITs detected in this item                                                     |
| `SensitivityLabel`       | GUID of the sensitivity label applied (if any)                                                              |
| `RetentionLabel`         | Retention label name (if any)                                                                               |
| `TrainableClassifiers`   | Comma-separated GUIDs of trainable classifiers that fired                                                   |
| `UserCreated`            | Display name of creator                                                                                     |
| `UserModified`           | Display name of last modifier                                                                               |
| `LastModifiedTime`       | UTC timestamp                                                                                               |
| `SensitiveInfoTypesData` | JSON array with confidence-level match counts per SIT                                                       |
| `TargetConfidence`       | Confidence of the swept SIT in this item (`3-High`/`2-Medium`/`1-Low`/`0-None`, or `N/A` for bundles)       |
| `ItemMaxConfidence`      | Strongest confidence of any SIT in the item — sort/filter on this to find the most confident hits           |
| `SensitiveInfoTypeNames` | Friendly names for the `SensitiveInfoTypes` GUIDs, same order (e.g. `Credit Card Number, General Password`) |

A 15-row example is in [`examples/items_all.sample.csv`](examples/items_all.sample.csv) — fake but representative.

---

## Prerequisites

- **PowerShell 5.1+ or PowerShell 7+.** The scripts declare `#Requires -Version 5.1`, so they run on stock Windows PowerShell 5.1 as well as PowerShell 7 (macOS, Windows, Linux). On 5.1, CSV output is written as UTF-8 _with_ a BOM (PowerShell 7 omits it) — Excel, Power BI, and `Import-Csv` all read either form.
- **`ExchangeOnlineManagement` module** (provides `Connect-IPPSSession` and `Export-ContentExplorerData`). Use **v3 or later** — on Windows PowerShell 5.1 the connection probe prefers `Get-ConnectionInformation`, which v3+ supplies (it falls back to `Get-Label` on older modules):

  ```powershell
  Install-Module ExchangeOnlineManagement -Scope CurrentUser
  ```

- **`Pester` 5+** — only needed if you want to run the offline unit tests:

  ```powershell
  Install-Module Pester -Scope CurrentUser -SkipPublisherCheck
  ```

- **Microsoft 365 account with the `Content Explorer List Viewer` role group** assigned in Microsoft Purview. Without this, `Export-ContentExplorerData` returns "access denied" for every call.

---

## Install

Clone the repository and you're done — the scripts run in place:

```bash
git clone https://github.com/<you>/purview-content-explorer-export.git
cd purview-content-explorer-export
```

Mark the scripts executable if your shell needs it (already done in the repository):

```bash
chmod +x ./Invoke-CESweep.ps1 ./Export-CEItems.ps1
```

Verify Pester tests still pass:

```bash
pwsh -NoProfile -Command "Invoke-Pester ./tests -CI"
```

---

## Quick start

```powershell
# 1. Connect interactively (one-time per shell session, ~1h token life).
Connect-IPPSSession

# 2. Dry-run to see which SITs would be swept — no item exports yet.
./Invoke-CESweep.ps1 -DryRun

# 3. Sweep. Default is all SensitiveInformationTypes across all four workloads.
./Invoke-CESweep.ps1
```

Output lands in `./output/`:

- `items_<TagType>_<safe-name>.csv` — one per `(TagType, TagName)` that had at least one hit
- `items_all.csv` — concatenation of all per-tag files, schemas unioned (the file you load into Excel / Power BI)
- `sweep.log` — append-only timestamped status log

---

## Configuration / common scenarios

### Sweep a curated subset of SITs

Most users don't want all 300+ tenant SITs — they want the ~50 they actually have policies for. Maintain a CSV with a `Name` column and pass it via `-NamesFile`:

```powershell
./Invoke-CESweep.ps1 -NamesFile ./my-sits.csv
```

The example file [`examples/names-credentials.example.csv`](examples/names-credentials.example.csv) is a 52-name credentials-focused list (Tier 1 generic credential detectors + Tier 2 cloud provider secrets). Use it directly or as a template:

```powershell
./Invoke-CESweep.ps1 -NamesFile ./examples/names-credentials.example.csv
```

The orchestrator reads the `Name` column by default. Override with `-NamesColumn`:

```powershell
./Invoke-CESweep.ps1 -NamesFile ./list.csv -NamesColumn 'SIT Name'
```

After enumeration, names from your file that didn't match anything in the tenant are listed as a warning — useful for spotting typos or names that exist in your list but not in this tenant.

### Other tag types

```powershell
# Sensitivity labels only
./Invoke-CESweep.ps1 -TagTypes Sensitivity

# Multiple tag types
./Invoke-CESweep.ps1 -TagTypes SensitiveInformationType,Sensitivity,Retention

# Trainable classifiers (note: the cmdlet name varies by tenant — see Troubleshooting)
./Invoke-CESweep.ps1 -TagTypes TrainableClassifier
```

### Narrow by name pattern

```powershell
# All SITs whose name starts with "Credit"
./Invoke-CESweep.ps1 -NameLike 'Credit*'

# Sweep everything except the named patterns
./Invoke-CESweep.ps1 -NameNotLike 'Default *','General','Public'
```

### Subset of workloads

```powershell
./Invoke-CESweep.ps1 -Workloads EXO,SPO
```

### Force / resume

```powershell
# Re-run is safe — tags whose per-tag CSV already exists are skipped.
./Invoke-CESweep.ps1

# Force a complete re-export, overwriting existing CSVs.
./Invoke-CESweep.ps1 -Force
```

### One tag, by hand

```powershell
./Export-CEItems.ps1 -TagType SensitiveInformationType -TagName 'Credit Card Number'
```

---

## Recovery (the `Connect-IPPSSession` token expires after ~1h)

A typical 50-SIT credential sweep takes ~1–1.5 hours; a wider sweep can run for many hours. The session token from `Connect-IPPSSession` lives ~60 minutes, so longer runs _will_ hit token expiry mid-sweep.

**Recovery is automatic-ish:**

1. If any workload fails, the worker saves available rows in `.csv.partial`. The sweep logs `fail` with the incomplete workloads and continues to the next tag.
2. **Re-authenticate and re-run the same command.** Skip-existing means tags whose per-tag CSV already exists are skipped, so the sweep picks up where it left off:

   ```powershell
   Connect-IPPSSession      # re-auth
   ./Invoke-CESweep.ps1 -NamesFile ./my-sits.csv   # resume
   ```

3. Use `-Force` to refresh completed tags. The worker keeps the previous CSV as `.csv.previous` until a successful refresh. See [Recovery](docs/docs/recovery.md) for details.

The sweep exits with code 1 if any requested catalogue could not be read or any tag failed to export. A catalogue that returned no tags counts as a successful read. CI-style automation can re-run on non-zero exit.

---

## Working with non-canonical SIT names

A common gotcha: SIT lists exported from Microsoft documentation, planning spreadsheets, or DLP policy templates often use _almost_ the right names. Examples we've hit:

| What the spreadsheet says          | What the tenant actually returns    |
| ---------------------------------- | ----------------------------------- |
| `All credentials`                  | `All Credential Types`              |
| `Australia drivers license number` | `Australia Driver's License Number` |
| `Germany passport number`          | `German Passport Number`            |
| `Luxemburg passport number`        | `Luxembourg Passport Number`        |
| `U.A.E. identity card number`      | `UAE Identity Card Number`          |

The orchestrator's `-NameLike` is case-insensitive (PowerShell `-like`), so case differences resolve automatically. But "All credentials" vs "All Credential Types" is a real semantic mismatch and won't match.

The companion script [`scripts/Find-CESitMatch.ps1`](scripts/Find-CESitMatch.ps1) helps fix this. It connects to your tenant, dumps the canonical SIT list, and for each name in your input CSV suggests the closest tenant match using normalized-exact, substring, and Levenshtein-distance fallbacks:

```powershell
./scripts/Find-CESitMatch.ps1 -NamesFile ./my-sits.csv
# Inspect the printed sit_mappings.csv path (system temp folder by default) for
# the suggestions, hand-curate, then save back.
```

Use the printed name when editing your list. The [mapping CSV](docs/docs/find-cesitmatch.md#output-format) can add a leading quote to keep a name as text.

---

## Output schema

### Per-tag CSV — `items_<TagType>_<safe-name>.csv`

Columns are described in the [What you get out](#what-you-get-out) section above. Schema can vary slightly by workload — for example SPO/ODB rows have a real `FileUrl`, while EXO rows have an empty `FileUrl` and the email subject in `FileName`. The worker preserves every workload’s columns in order of first appearance, leaving unavailable fields blank.

### Roll-up — `items_all.csv`

Concatenation of every `items_*.csv` (excluding itself). Because per-tag files can have slightly different schemas across workloads and tag types, the roll-up collects the union of all column names and re-emits each row with that full column set, leaving missing fields blank. This means you can analyse a single CSV in Excel/Power BI without worrying about which workload contributed which columns.

### Text values that start with a sign

A text value that starts with `=`, `+`, `-`, `@`, a tab or a carriage return is written with a leading single quote, so a spreadsheet shows it as text. For example, the subject `-draft` is written as `'-draft`. Allow for the quote when you match such a value exactly.

### `sweep.log`

The sweep appends a timestamped line for each tag and each failed catalogue lookup. A catalogue failure has an empty tag name.

```text
2026-04-30T14:32:00Z  fail    Sensitivity                ""                            Get-Label enumeration failed
2026-04-30T14:32:01Z  ok      SensitiveInformationType   "Credit Card Number"          rows=42
2026-04-30T14:32:08Z  skip    SensitiveInformationType   "U.S. Social Security Number" exists
2026-04-30T14:32:09Z  fail    SensitiveInformationType   "Azure Storage Account Key"   <error message>
```

---

## Reporting helpers (`helpers/`)

The exporter above is the _producer_ — it writes raw per-tag CSVs. The `helpers/` folder is a
companion PowerShell module, `PurviewContentExplorerHelpers`, that _consumes_ that output to
answer common reporting questions. (It was previously the separate
`purview-content-explorer-helpers` repository, now consolidated here.)

```powershell
# Import the module by path from the repository root
Import-Module ./helpers/src/PurviewContentExplorerHelpers.psd1

# Where is unlabelled PII sitting?
Find-UnlabeledPII -Path ./output/

# Sensitivity-label coverage rate, per workload
Get-LabelCoverageByWorkload -Path ./output/

# What changed between two exports?
Compare-ExportDelta -Old ./output-2026-04/ -New ./output-2026-05/
```

See [`helpers/README.md`](helpers/README.md) and the **Helpers** section of the docs site for details.

---

## Troubleshooting

**`Get-Label -ResultSize 1` fails with "parameter cannot be found"** — fixed in current code. The connection probe uses `Get-ConnectionInformation` first and falls back to `Get-Label | Select-Object -First 1`.

**`Connect-IPPSSession` opens a browser window that the user can't see** — the popup sometimes hides behind other windows or doesn't focus. If after 60s nothing has happened, kill the pwsh process and try again. As an alternative, you can use device-code auth: `Connect-IPPSSession -UseDeviceAuthentication` (prints a code to paste into [microsoft.com/devicelogin](https://microsoft.com/devicelogin)).

**`Cannot index into a null array` from the worker** — happens when `Export-ContentExplorerData` emits `Write-Error` without throwing terminating, leaving `$response` null. The current code defensively checks for null and surfaces a clearer message ("server-side error the cmdlet did not throw").

The most common cause is a TagName that doesn't actually exist in the tenant for the requested workload — check enumeration coverage with `-DryRun`.

**`The property 'Count' cannot be found on this object`** — fixed. Caused by `Set-StrictMode -Version Latest` rejecting member-access enumeration on a scalar `FileInfo`. The roll-up now wraps `Get-ChildItem` in `@(...)`.

**CSV with a `#` column header has the header silently dropped** — fixed. `Import-Csv` treats lines starting with `#` as comments. The orchestrator now reads the header line manually and feeds it to `ConvertFrom-Csv -Header`.

**Trainable Classifier enumeration fails with "cmdlet 'Get-DlpTrainableClassifier' not available"** — the cmdlet name for listing trainable classifiers varies by tenant rollout. The sweep logs a discovery failure and continues with other tag types. Restore access to the cmdlet or omit `TrainableClassifier` from `-TagTypes` if you do not need it. `-NameLike` only filters tags after discovery.

**`Export-ContentExplorerData` returns `WARNING: The TotalCount value might be different from the total number of items returned`** — this is a benign warning emitted by the cmdlet on every call. Ignore it. To silence: edit the worker to add `-WarningAction SilentlyContinue` to the `Export-ContentExplorerData` call.

**Sweep is much slower than expected** — typical pace is 30–90s per tag depending on result size. Token expiry blocks at the ~60-min boundary. If a tag with millions of items is taking many minutes, that's expected — the cmdlet paginates 10k items per call. Use `-NamesFile` with a curated list to avoid sweeping high-volume SITs you don't care about.

**Roll-up `items_all.csv` is missing columns from some per-tag files** — fixed. Earlier versions used `Import-Csv | Export-Csv` which adopts the first object's schema and silently drops columns from later objects. The current code computes a column union before re-emitting.

---

## Tests

```powershell
Invoke-Pester ./tests -CI
```

`tests/CEHelpers.Tests.ps1` covers the pure-logic exporter helpers (`Get-CESafeName`, `Test-CETagNameFilter`, `Get-CETagTypeEnumeration`, the confidence/SIT-name parsers, and `ConvertTo-CETextRow`) and the text values that the two scripts write; `tests/Helpers.Tests.ps1` covers the `helpers/` reporting module against synthetic CSV fixtures.

Cmdlet integration is covered by manual smoke testing against a real M365 tenant — no offline equivalent exists for `Export-ContentExplorerData`.

---

## Architecture (for contributors)

```text
purview-content-explorer-export/
  Export-CEItems.ps1          # worker — one (TagType, TagName), N workloads
  Invoke-CESweep.ps1          # orchestrator — enumerate, filter, dispatch, roll-up
  lib/CEHelpers.psm1          # shared file and row helpers
  tests/CEHelpers.Tests.ps1   # Pester unit tests (exporter helpers)
  tests/Exports.Tests.ps1     # offline worker and sweep tests
  tests/Helpers.Tests.ps1     # Pester unit tests (helpers/ reporting module)
  scripts/Find-CESitMatch.ps1 # canonical-name matcher for non-canonical CSVs
  examples/
    items_all.sample.csv               # synthetic sample output
    names-credentials.example.csv      # sample curated SIT list (52 names)
  helpers/                    # PurviewContentExplorerHelpers — reporting module over the CSV output
    src/                      #   module (psd1/psm1 + Public/ + Private/)
    README.md
  output/                     # gitignored, created at runtime
```

The sweep checks for conflicting filenames before starting any workers. It runs a fresh worker script for each tag. The worker tries all requested workloads, keeps partial rows separately and reports any incomplete workloads to the sweep. The sweep logs `fail` and continues with the remaining tags.

---

## Contributing

PRs welcome. Please:

1. Keep `Set-StrictMode -Version Latest` and `$ErrorActionPreference = 'Stop'` in both top-level scripts.
2. Add Pester tests for any new pure-logic helper added to `lib/CEHelpers.psm1`.
3. Don't introduce a dependency on a third-party PowerShell module that isn't already required (e.g. don't pull in `ImportExcel` — read CSVs).
4. If you fix a footgun, add a one-line note in the Troubleshooting section so the next person doesn't hit it.

---

## License

MIT — see [LICENSE](LICENSE).
