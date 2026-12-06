# PwB Loot officer uploader 0.1.55

Use the ZIP and matching SHA-256 manifest from the **uploader-v0.1.55**
GitHub release. The Windows uploader replays the addon's rules locally. It
does not change game files. Keep a separate uploader data folder for each
guild. Update recording officers before the next weekly reset.

This build includes the addon's configurable Council, Cap and Bid rules,
historical cap/decay handling for late credits, and public rendering of recorded
guild settings. Use it with addon 0.1.55; historical unmarked records retain
their original results. No journal is migrated automatically.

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
