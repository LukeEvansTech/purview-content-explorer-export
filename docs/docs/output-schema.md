# Output schema

## Per-tag CSV - `items_<TagType>_<safe-name>.csv`

One per `(TagType, TagName)` combination that had at least one hit. Filename uses a safe-name transform (any character outside `[A-Za-z0-9._-]` is replaced with `_`) so e.g. `Credit Card Number` → `items_SensitiveInformationType_Credit_Card_Number.csv`.

### Columns

| Column | Source | Notes |
|---|---|---|
| `TagType` | added by worker | One of `SensitiveInformationType`, `Sensitivity`, `Retention`, `TrainableClassifier` |
| `TagName` | added by worker | The full label/SIT name |
| `Workload` | added by worker | `EXO`, `ODB`, `SPO`, or `Teams` |
| `Location` | from cmdlet | Same as `Workload` (Microsoft includes both) |
| `FileSourceUrl` | from cmdlet | Site/mailbox URL - for SPO/ODB this is the site root, for EXO/Teams it's the user's UPN |
| `FileUrl` | from cmdlet | Full path to the file (SPO/ODB only). Empty for EXO/Teams |
| `FileName` | from cmdlet | Filename (SPO/ODB), email subject (EXO), or "Posted in #channel" (Teams) |
| `SensitiveInfoTypes` | from cmdlet | Comma-separated GUIDs of all SITs detected in this item |
| `SensitivityLabel` | from cmdlet | GUID of the sensitivity label applied (if any) |
| `RetentionLabel` | from cmdlet | Retention label name (if any) |
| `TrainableClassifiers` | from cmdlet | Comma-separated GUIDs of trainable classifiers that fired |
| `UserCreated` | from cmdlet | Display name of the creator |
| `UserModified` | from cmdlet | Display name of the last modifier |
| `LastModifiedTime` | from cmdlet | UTC timestamp |
| `SensitiveInfoTypesData` | from cmdlet | JSON array - see below |
| `TargetConfidence` | added by worker | Confidence of the swept SIT in this item - see [Confidence columns](#confidence-columns) |
| `ItemMaxConfidence` | added by worker | Strongest confidence of any SIT in this item - see [Confidence columns](#confidence-columns) |
| `SensitiveInfoTypeNames` | added by worker | Friendly names for the `SensitiveInfoTypes` GUIDs, in the same order - see [SIT names](#sit-names) |

### `SensitiveInfoTypesData` JSON

For each detected SIT, this column contains a confidence-level breakdown:

```json
[
  {
    "Id": "50842eb5-1a3c-44a2-8aa4-1ae3a5e92c10",
    "LowConfidenceMatch": 0,
    "MediumConfidenceMatch": 3,
    "HighConfidenceMatch": 1
  }
]
```

The `Id` matches one of the GUIDs in the `SensitiveInfoTypes` column. Numbers are match counts at each confidence level - useful for ranking or filtering ("show me only files with at least one high-confidence Credit Card match").

### Confidence columns

The worker distils the JSON above into two sortable columns so you can filter and rank in Excel/Power BI without parsing JSON. Both use the labels `3-High`, `2-Medium`, `1-Low`, `0-None` - the numeric prefix means a plain ascending/descending sort orders by strength.

| Column | Meaning |
|---|---|
| `TargetConfidence` | The confidence of **the SIT you swept for** in this item (matched by GUID). `N/A` for non-SIT sweeps and for **bundle** SITs such as "All Credential Types" - the bundle's own GUID isn't in the item data, only its constituents. |
| `ItemMaxConfidence` | The strongest confidence of **any** SIT detected in the item. Always populated; this is the reliable signal for bundle sweeps. |

To surface the most confident hits: filter `TargetConfidence` (or `ItemMaxConfidence` for bundles) to `3-High`, or sort that column descending.

### SIT names

`SensitiveInfoTypes` lists the **GUIDs** of every SIT detected in an item. The worker enumerates the
tenant's SITs once (`Get-DlpSensitiveInformationType`) to build a GUID → name map, then emits
`SensitiveInfoTypeNames` - the friendly names in the same order - so the detection detail is readable
without manual lookups. A GUID with no matching name (e.g. a SIT deleted since the data was produced)
falls back to printing the raw GUID, so nothing is silently dropped. These are SIT names only;
`SensitivityLabel` and `TrainableClassifiers` GUIDs are left as-is.

### Text values that start with a sign

A text value that starts with `=`, `+`, `-`, `@`, a tab or a carriage return (also after leading whitespace) is written with a leading single quote, so a spreadsheet shows it as text. For example, the subject `-draft` is written as `'-draft`. This applies to every text column, in the per-tag files and in the roll-up.

The exporter lists the identity and tag columns it quoted in `CEQuotedFields`, separated by commas. The helpers remove only marked quotes for comparisons. Unmarked quotes are literal. To recover the original identities in older files with added quotes but no marker column, export the files again.

A per-tag file from an earlier version is not rewritten; `items_all.csv` has the quote in either case.

## Roll-up - `items_all.csv`

Concatenation of every per-tag `items_*.csv` (excluding `items_all.csv` itself). Schemas can vary across workloads (SPO/ODB rows have a real `FileUrl`, EXO rows don't), so the roll-up **column-unions** all per-tag files: it collects every property name across all rows and re-emits each row with that full column set, leaving missing fields blank.

This means you can analyse a single CSV in Excel/Power BI without worrying about which workload contributed which columns.

## `sweep.log`

The sweep appends a timestamped line for each tag and each failed catalogue lookup. A catalogue failure has an empty tag name.

```text
2026-04-30T14:32:00Z  fail    Sensitivity                ""                            Get-Label enumeration failed
2026-04-30T14:32:01Z  ok      SensitiveInformationType   "Credit Card Number"          rows=42
2026-04-30T14:32:08Z  skip    SensitiveInformationType   "U.S. Social Security Number" exists
2026-04-30T14:32:09Z  fail    SensitiveInformationType   "Azure Storage Account Key"   <error message>
```

Status values:

- `ok` - worker completed, per-tag CSV written (`rows=N` is the number of items)
- `skip` - per-tag CSV already existed, worker not invoked (`exists`)
- `fail` - the catalogue lookup or tag export failed and will be retried on the next run

## Sample output

The repository includes a 15-row synthetic sample at [`examples/items_all.sample.csv`](https://github.com/LukeEvansTech/purview-content-explorer-export/blob/main/examples/items_all.sample.csv) covering all four workloads, multiple SITs, and the various row shapes you'll see (full file URL for SPO/ODB, empty `FileUrl` + email subject for EXO, channel reference for Teams).
