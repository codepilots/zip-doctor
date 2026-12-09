# ZIP Doctor

`Zip-Doctor.ps1` is a PowerShell script that repairs ZIP files so they extract
cleanly on Windows. It works in Windows PowerShell 5.1 and later and needs no
extra modules.

## Usage

```powershell
powershell -ExecutionPolicy Bypass -File .\Zip-Doctor.ps1 -Directory 'C:\Path\To\Zips'
```

Only `.zip` files directly inside `-Directory` are processed; subdirectories
are not scanned. Full help is available with `Get-Help .\Zip-Doctor.ps1 -Full`.

> **Back up your ZIP files first.** Repaired archives replace the originals.

## What it fixes

Every fix applies to the outer ZIP and to any ZIPs nested inside it, at any depth.

| Problem | Fix |
| --- | --- |
| `__MACOSX` folders | Removed, with everything inside them. |
| Paths longer than 60 characters | Names are shortened to fit (see below). |
| Characters not allowed on Windows: `< > : " / \ \| ? *`, control characters, and commas | Replaced with `_`. |
| Names ending in a dot or space | Trailing dots and spaces are removed. |
| Reserved Windows names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`, …) | Prefixed with `_`, e.g. `CON.txt` becomes `_CON.txt`. |
| Names that clash after fixing (Windows ignores case) | A suffix is added: `~1`, `~2`, … |

### How the 60-character limit is measured

The limit covers the path inside each outer ZIP: folders, file names, and the
names of any nested ZIPs, joined with `/`. The outer ZIP's own filename and the
Windows folder that holds it are not counted. For example, in `outer.zip`:

```text
folder/inner.zip/sub/file.txt   <- 29 characters
```

When shortening, the script:

- keeps file extensions, and always keeps `.zip` on nested archives;
- shares the space between long folder and file names so each stays readable;
- falls back to very short names only when a path is too deeply nested for
  readable names to fit.

The outer ZIP is never renamed for length. It is renamed only if its name is
invalid, for example if it contains a comma.

## Output

- **`zip-doctor.txt`** is added to the root of every ZIP that was changed,
  including changed nested ZIPs, listing each removal and rename. ZIPs that need
  no changes are not rewritten and get no log. If a ZIP already has a
  `zip-doctor.txt` from an earlier run, the new entries are appended. A user's
  own file with that name is renamed rather than overwritten.
- **`zip-doctor-summary.md`** is written to the scanned directory, describing
  every change and any failures. It is overwritten on each run.

Running the script again on repaired ZIPs makes no further changes.

## Errors

A ZIP that can't be repaired is left untouched, its error is recorded in the
summary, and the remaining ZIPs are still processed. The script then exits with
an error. Causes include:

- corrupt, encrypted, or multi-volume ZIPs (including nested ones);
- duplicate entries for the same file;
- paths nested so deeply that they can't fit in 60 characters;
- a ZIP that can't be replaced, for example because it's read-only or open
  in another program.

## Limitations

- Changed ZIPs are recompressed. File contents and timestamps are preserved,
  but digital signatures on the archive will no longer be valid.
- Temporary disk space is needed for nested archives and the rebuilt output.

## Tests

The end-to-end tests build sample ZIPs in a temporary folder, run the script
on them, and check the results. They need no extra modules:

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Test-ZipDoctor.ps1
```

The run prints `PASS:` for each scenario and ends with `ALL TESTS PASSED`. The
`WARNING: FAILED:` lines in the output are expected; they come from the test
that checks broken ZIPs are reported and left untouched. The script stops and
exits with an error at the first failed check.

## License

[MIT](LICENSE)
