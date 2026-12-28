# Recovery & resumability

The `Connect-IPPSSession` token lives ~60 minutes. Sweeps wider than ~50 SITs almost certainly run longer than that, so you *will* hit token expiry mid-sweep.

## What happens at token expiry

If the token expires between pages, the worker keeps the rows it received and tries the remaining workloads. A failure in any workload leaves the tag incomplete. The sweep records the affected workloads in `sweep.log`.

```text
2026-04-30T14:32:09Z  fail    SensitiveInformationType   "Example"   Incomplete workloads: SPO. Retry this tag.
```

The sweep continues with the other tags. Check the log for failures before using the roll-up.

## How to resume

Reconnect and repeat the same sweep with the same workloads. Leave out `-Force`. The sweep skips completed tags and restarts incomplete tags from page one across all requested workloads. It never appends to partial results.

```powershell
Connect-IPPSSession                                    # re-auth
./Invoke-CESweep.ps1 -NamesFile ./my-sits.csv          # resume
```

Use `-Force` to refresh an existing CSV, including when you change the workload list. Older versions could publish a partial export under the completed filename. If earlier logs show a workload warning, refresh that tag once with `-Force`.

## Exit codes

The sweep exits with code 1 if any requested catalogue could not be read or any tag failed to export. A catalogue that returned no tags counts as a successful read. Useful for CI-style automation:

```bash
./Invoke-CESweep.ps1 -NamesFile ./my-sits.csv
if [ $? -ne 0 ]; then
    echo "some tags failed — re-run after re-auth"
fi
```

## Long-running unattended sweeps

For a fully unattended sweep (e.g. nightly), look at certificate-based authentication (CBA) with an Azure app registration assigned the **Content Explorer List Viewer** role group on its Service Principal. CBA tokens last much longer than interactive sign-in. This tool currently only supports interactive auth out of the box - extending it to CBA is a small change at the top of `Invoke-CESweep.ps1`.

See Microsoft's docs on [App-only authentication for Exchange Online PowerShell](https://learn.microsoft.com/en-us/powershell/exchange/app-only-auth-powershell-v2) for the setup.

## Files during recovery

The worker publishes `items_<TagType>_<safe-name>.csv` only after writing the entire export. A header alone means that all requested workloads finished and returned no rows. The sweep logs `skip` for an existing CSV.

- `.csv.partial` contains usable rows from an incomplete attempt. A failed attempt with zero rows leaves an earlier partial file in place.
- `.csv.previous` holds the last completed export during a forced refresh. Repeated failures leave it available for inspection.
- A successful retry replaces the per-tag CSV and removes both recovery files. The roll-up includes only completed CSVs. A failed refresh of the last completed tag removes the stale roll-up.

With a custom `-OutDir`, protect `.partial`, `.previous` and any `.tmp` files left by an interrupted run with the same access controls as the completed CSV. They can contain the same sensitive data.

Run one sweep at a time in each output directory. If a process stops unexpectedly, resume the sweep before using the roll-up.

## Conflicting filenames

Two names such as `A B` and `A_B` produce the same filename. The sweep stops before dispatch if a selected name collides with another name in the inventory, even when a filter excludes the other name. Export each individually with `Export-CEItems.ps1` and a separate `-OutDir`.

The worker and sweep also check the first row of existing exports and recovery files for a different tag name. Empty files and header-only exports have no stored name. If a tenant rename could have reused one of those filenames, choose a fresh directory.
