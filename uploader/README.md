# PwB Loot officer uploader 0.1.62

Use the ZIP and matching SHA-256 manifest from the **uploader-v0.1.62**
GitHub release. The Windows uploader replays the addon's rules locally. It
does not change game files. Keep a separate uploader data folder for each
guild. Update recording officers before the next weekly reset.

In game, the addon's only command is `/pwb`; the old `/cdkp` alias has been
removed, so type `/pwb` wherever an older step names `/cdkp`.

**Breaking change since 0.1.57:** use this uploader with addon 0.1.62. Old ledgers and
0.1.53–0.1.56 officer clients are refused; all participating officers must
update. Updating does not migrate an old ledger. Keep a verified backup.
Counts-only Council publishes attendance and loot, not zero balances; a
corrected free award now reads “Award corrected”. The guild runs the addon
on the native WoW: Forever client, including officer sync between two officers.

## Guild Master-only publishing (opt-in, new in 0.1.62)

By default the public page is published only after a second officer approves
the private pull request on GitHub. A guild whose other officers have no GitHub
accounts can instead let the **Guild Master review and authorize every public
batch**. Turn it on only on the Guild Master's PC, from a terminal in the
uploader folder; `--guild-master` is the Guild Master's GitHub username, not a
character name:

```powershell
runtime\python.exe app\capped_dkp_companion.py --home data setup --publication-policy guild-master --guild-master GM-GITHUB-LOGIN
runtime\python.exe app\capped_dkp_companion.py --home data publish --review
runtime\python.exe app\capped_dkp_companion.py --home data publish --authorize --events N --chain-head HASH-FROM-REVIEW
runtime\python.exe app\capped_dkp_companion.py --home data status
```

In the window, **More actions > Review and publish...** does the review and
authorization. The token on that PC must authenticate as the Guild Master;
merged events are never published without that review, a merge is not an
authorization, and a later merge needs a new review. The ledger is still only
added to, replayed through the addon's rules, and published as the same
allowlisted public data. This is enforced by the uploader on that PC, not by
GitHub: keep write access to the public repository on that PC only.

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
