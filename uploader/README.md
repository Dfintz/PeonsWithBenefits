# PwB Loot officer uploader 0.1.61

Use the ZIP and matching SHA-256 manifest from the **uploader-v0.1.61**
GitHub release. The Windows uploader replays the addon's rules locally. It
does not change game files. Keep a separate uploader data folder for each
guild. Update recording officers before the next weekly reset.

In game, the addon's only command is `/pwb`; the old `/cdkp` alias has been
removed, so type `/pwb` wherever an older step names `/cdkp`.

**Breaking change since 0.1.57:** use this uploader with addon 0.1.61. Old ledgers and
0.1.53–0.1.56 officer clients are refused; all participating officers must
update. Updating does not migrate an old ledger. Keep a verified backup.
Counts-only Council publishes attendance and loot, not zero balances; a
corrected free award now reads “Award corrected”. The guild runs the addon
on the native WoW: Forever client, including officer sync between two officers.

## Build from this public source

From the repository root, stage the two source folders in the layout the
builder expects. Use a new, empty build directory. Do not copy a game
installation, an officer's uploader data or a SavedVariables file.

```powershell
$build = Join-Path $env:TEMP ("pwb-loot-build-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $build | Out-Null
Copy-Item -Recurse -LiteralPath .\addon\CappedDKP -Destination (Join-Path $build 'CappedDKP')
Copy-Item -Recurse -LiteralPath .\uploader -Destination (Join-Path $build 'tools')
python "$build\tools\build_uploader_portable.py" --lua-runtime "C:\path\to\lua-5.1.5_Win64_dllw6_lib.zip" --out "$build\dist"
```

Use 64-bit python.org Python for Windows (3.13 with Tcl/Tk), the .NET Framework
4 C# compiler, and the official LuaBinaries 5.1.5 Win64 **dllw6** library ZIP.
The builder verifies the archive SHA-256
`353564351aee748dca5d2ef98376cb93305679a3e94170b12936d7526afe8a6c`,
reads the version from the addon TOC, bundles the publisher and matching Lua
rules, and runs a self-check before writing the ZIP and manifest.

`LICENSE`, `NOTICE` and `THIRD-PARTY.md` cover the project source. The portable
build contains further notices for its bundled runtime. Artwork retains its own rights.
