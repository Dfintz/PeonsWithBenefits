# SPDX-License-Identifier: Apache-2.0
"""Original upload companion for CappedDKP officers (Windows; standard library only).

After each logout or /reload WoW rewrites SavedVariables\\CappedDKP.lua. The companion reads it (never runs
it), rebuilds the journal and the character rows the addon copied at logout, checks them against the ledger
already on the base branch, and keeps ONE pull request in the private ledger repository up to date. It never
merges: a second officer approves and merges. Optional local public publication replaces private Actions.

  setup   remember the SavedVariables file and repository; --store-token saves a GitHub token in Windows
          Credential Manager (typed at a hidden prompt, never on the command line);
          --publication-policy guild-master --guild-master LOGIN opts in to Guild Master-only publication
  status  show the configuration and the last submission; --remote also checks repository access
  check   read and validate SavedVariables locally (no network)
  submit  upload new events as the pull request (--dry-run compares with GitHub but writes nothing)
  watch   submit automatically whenever the SavedVariables file changes; leave it running
  publish validate the merged ledger and push only public standings/history (opt-in destination);
          under the Guild Master policy, --review prints what would go public (writes nothing) and
          --authorize --events N --chain-head HASH publishes exactly that reviewed batch

The token comes from CAPPED_DKP_GITHUB_TOKEN or Credential Manager. Use a fine-grained token limited to the
ledger repository with Contents and Pull requests read/write only.
"""

import argparse
import contextlib
import getpass
import json
import os
import sys
import tempfile
import time
from collections import Counter
from pathlib import Path

_TOOLS = str(Path(__file__).resolve().parent)
if _TOOLS not in sys.path:
    sys.path.insert(0, _TOOLS)

import capped_dkp_github as gh  # noqa: E402
import capped_dkp_ledger as store  # noqa: E402
import capped_dkp_savedvars as savedvars  # noqa: E402
import capped_dkp_local_publish as publication  # noqa: E402
from capped_dkp_ledger import IntegrityError, RemoteError, ToolError  # noqa: E402

HOME_VARIABLE = "CAPPED_DKP_COMPANION_HOME"
TOKEN_VARIABLE = "CAPPED_DKP_GITHUB_TOKEN"
CREDENTIAL_TARGET = "CappedDKP/GitHub"
CONFIG, STATE, LOG, LOCK = "companion.json", "state.json", "companion.log", "companion.lock"
CACHE = "cache"
CONFIG_FORMAT, STATE_FORMAT = "capped-dkp-companion", "capped-dkp-companion-state"
LOG_LIMIT = 1024 * 1024
SMALL_FILE = 256 * 1024
LEDGER_FILES = (store.JOURNAL, store.ROWS, store.MANIFEST)
DEFAULT_BRANCH = "cdkp/submission"
RETRY_FIRST, RETRY_LIMIT, RATE_LIMIT_LIMIT = 60, 900, 3600
PUBLISH_INTERVAL = 60
PUBLICATION_STATE = ("publication", "publicationError", "publicationPending", "publicationReview")


def utc(seconds) -> str:
    if type(seconds) is not int or seconds <= 0:
        return "unknown time"
    return time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(seconds))


class WindowsCredentials:
    """Generic credential in the current user's Windows Credential Manager (DPAPI-protected by Windows)."""
    ERROR_NOT_FOUND = 1168

    def __init__(self, target=CREDENTIAL_TARGET):
        self.target = target

    def _api(self):
        if os.name != "nt":
            raise ToolError(f"Credential Manager is only available on Windows; set {TOKEN_VARIABLE} instead")
        import ctypes
        from ctypes import wintypes

        class Credential(ctypes.Structure):
            _fields_ = [("Flags", wintypes.DWORD), ("Type", wintypes.DWORD), ("TargetName", wintypes.LPWSTR),
                        ("Comment", wintypes.LPWSTR), ("LastWritten", wintypes.FILETIME),
                        ("CredentialBlobSize", wintypes.DWORD),
                        ("CredentialBlob", ctypes.POINTER(ctypes.c_ubyte)), ("Persist", wintypes.DWORD),
                        ("AttributeCount", wintypes.DWORD), ("Attributes", ctypes.c_void_p),
                        ("TargetAlias", wintypes.LPWSTR), ("UserName", wintypes.LPWSTR)]

        library = ctypes.WinDLL("advapi32", use_last_error=True)
        pointer = ctypes.POINTER(Credential)
        library.CredReadW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.POINTER(pointer)]
        library.CredReadW.restype = wintypes.BOOL
        library.CredWriteW.argtypes = [pointer, wintypes.DWORD]
        library.CredWriteW.restype = wintypes.BOOL
        library.CredDeleteW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD]
        library.CredDeleteW.restype = wintypes.BOOL
        library.CredFree.argtypes = [ctypes.c_void_p]
        library.CredFree.restype = None
        return ctypes, Credential, pointer, library

    def read(self):
        ctypes, _, pointer, library = self._api()
        found = pointer()
        if not library.CredReadW(self.target, 1, 0, ctypes.byref(found)):
            if ctypes.get_last_error() == self.ERROR_NOT_FOUND:
                return None
            raise ToolError("Windows Credential Manager could not be read")
        try:
            size = found.contents.CredentialBlobSize
            return ctypes.string_at(found.contents.CredentialBlob, size).decode("utf-8")
        finally:
            library.CredFree(found)

    def write(self, token: str):
        ctypes, Credential, _, library = self._api()
        data = token.encode("utf-8")
        blob = (ctypes.c_ubyte * len(data)).from_buffer_copy(data)
        credential = Credential()
        credential.Type, credential.Persist = 1, 2
        credential.TargetName, credential.UserName = self.target, "CappedDKP companion"
        credential.CredentialBlobSize = len(data)
        credential.CredentialBlob = ctypes.cast(blob, ctypes.POINTER(ctypes.c_ubyte))
        if not library.CredWriteW(ctypes.byref(credential), 0):
            raise ToolError("Windows Credential Manager refused to store the token")

    def delete(self) -> bool:
        ctypes, _, _, library = self._api()
        if library.CredDeleteW(self.target, 1, 0):
            return True
        if ctypes.get_last_error() == self.ERROR_NOT_FOUND:
            return False
        raise ToolError("Windows Credential Manager could not delete the token")


class InstanceLock:
    """Lets only one uploader (window, watch or submit) work with a settings folder at a time.
    The operating system drops the lock when the process ends, so a crash never leaves it stuck."""

    def __init__(self, path):
        self.path = Path(path)
        self.handle = None

    def acquire(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        handle = open(self.path, "a+b")
        try:
            handle.seek(0)
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            handle.close()
            raise ToolError("Another CappedDKP uploader is already running with these settings (the window, "
                            "watch or submit); use that one or close it first") from None
        self.handle = handle

    def release(self):
        handle, self.handle = self.handle, None
        if handle is None:
            return
        try:
            if os.name == "nt":
                import msvcrt
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
        except OSError:
            pass
        finally:
            handle.close()


class Companion:
    def __init__(self, home, environ=None, credentials=None, opener=None, out=None, prompt=None,
                 clock=time.time):
        self.home = Path(home)
        self.environ = os.environ if environ is None else environ
        self.credentials = credentials or WindowsCredentials()
        self.opener = opener
        self.out = out or sys.stdout
        self.prompt = prompt or getpass.getpass
        self.clock = clock
        self.logging = False
        self.lock = None
        self.recheck_hint = "Use --force to check GitHub again."

    @contextlib.contextmanager
    def exclusive(self):
        if self.lock is not None:
            yield
            return
        lock = InstanceLock(self.home / LOCK)
        lock.acquire()
        self.lock = lock
        try:
            yield
        finally:
            self.lock = None
            lock.release()

    # Output and files -------------------------------------------------------------------------------
    def say(self, text):
        text = gh.mask(text)
        print(text, file=self.out, flush=True)
        if self.logging:
            self.log(text)

    def log(self, text):
        path = self.home / LOG
        try:
            self.home.mkdir(parents=True, exist_ok=True)
            if path.exists() and path.stat().st_size > LOG_LIMIT:
                os.replace(path, path.with_name(LOG + ".1"))
            stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(self.clock()))
            with open(path, "a", encoding="utf-8") as handle:
                for line in gh.mask(text).splitlines() or [""]:
                    handle.write(f"{stamp} {line}\n")
        except OSError:
            pass

    def read_document(self, name, form):
        path = self.home / name
        if not path.exists():
            return None
        document = store.read_json(path, SMALL_FILE, str(path))
        if not isinstance(document, dict) or document.get("format") != form or document.get("version") != 1:
            raise ToolError(f"{path} is not a CappedDKP companion file; fix or delete it and run setup again")
        return document

    def config(self):
        config = self.read_document(CONFIG, CONFIG_FORMAT)
        if config is None:
            raise ToolError("Run setup first: capped_dkp_companion.py setup --wow-root <WoW folder> "
                            "--repository owner/name --store-token")
        return config

    def state(self):
        return self.read_document(STATE, STATE_FORMAT) or {"format": STATE_FORMAT, "version": 1}

    def save(self, name, document):
        self.home.mkdir(parents=True, exist_ok=True)
        store.write_atomic(self.home / name, store.indented(document))

    def token(self):
        token = self.environ.get(TOKEN_VARIABLE, "").strip() or self.credentials.read()
        if not token:
            raise ToolError(f"No GitHub token: run setup --store-token, or set {TOKEN_VARIABLE}")
        return gh.check_token(token)

    def github(self, config):
        return gh.GitHub(self.token(), config["repository"], self.opener)

    # Ledger file cache ------------------------------------------------------------------------------
    # Copies of ledger files keyed by their Git blob ID, so the base ledger is downloaded only when someone
    # else changed it. A copy is used only when its content still hashes to its name.
    def cached(self, sha):
        path = self.home / CACHE / sha
        try:
            content = path.read_bytes()
        except OSError:
            return None
        if gh.blob_sha(content) == sha:
            return content
        with contextlib.suppress(OSError):
            path.unlink()
        return None

    def remember(self, contents, keep=()):
        """Cache contents and drop every other copy except the blob IDs in keep. The cache is optional."""
        folder = self.home / CACHE
        wanted = {gh.blob_sha(content): content for content in contents}
        try:
            for sha, content in wanted.items():
                if not (folder / sha).is_file():
                    store.write_atomic(folder / sha, content, durable=False)
            for path in folder.iterdir():
                if path.name not in wanted and path.name not in keep:
                    path.unlink()
        except OSError:
            pass

    def download(self, github, path, ref, sha):
        content = self.cached(sha)
        if content is None:
            content = github.file_at(path, ref)
            if content is None or gh.blob_sha(content) != sha:
                raise RemoteError(f"GitHub returned unexpected content for {path}; retry in a moment")
            with contextlib.suppress(OSError):
                store.write_atomic(self.home / CACHE / sha, content, durable=False)
        return content

    @staticmethod
    def replay(config):
        if config.get("publicRepository"):
            return Companion.publication_replay(config)
        if not config.get("replayAddon"):
            return store.Replay()
        return store.Replay(Path(config["replayAddon"]), store.find_lua(config.get("lua")))

    @staticmethod
    def publication_replay(config):
        tools = Path(__file__).resolve().parent
        bundled = tools / "addon"
        addon = Path(config["replayAddon"]) if config.get("replayAddon") else (
            bundled if bundled.is_dir() else tools.parent / "CappedDKP")
        runtime = tools.parent / "runtime" / "lua5.1.dll"
        lua = config.get("lua") or (str(runtime) if runtime.is_file() else None)
        return store.Replay(addon, store.find_lua(lua))

    # Commands ---------------------------------------------------------------------------------------
    def setup(self, args):
        previous = self.read_document(CONFIG, CONFIG_FORMAT) or {}
        saved = args.saved_variables or (find_saved_variables(args.wow_root, args.account) if args.wow_root
                                         else previous.get("savedVariables"))
        if not saved:
            raise ToolError("Give --wow-root (the World of Warcraft folder) or --saved-variables FILE")
        repository = args.repository or previous.get("repository")
        if not repository:
            raise ToolError("Give --repository owner/name (the private ledger repository)")
        if args.replay_addon and not Path(args.replay_addon, "Ledger.lua").is_file():
            raise ToolError(f"{args.replay_addon} is not the CappedDKP addon folder")
        config = {
            "format": CONFIG_FORMAT, "version": 1,
            "savedVariables": str(Path(saved).resolve()),
            "repository": gh.check_repository(repository),
            "base": gh.check_branch(args.base or previous.get("base") or "main", "base branch"),
            "branch": gh.check_branch(args.branch or previous.get("branch") or DEFAULT_BRANCH),
            "ledgerPath": gh.check_path(args.ledger_path or previous.get("ledgerPath") or "ledger", "ledger path"),
            "replayAddon": str(Path(args.replay_addon).resolve()) if args.replay_addon
            else previous.get("replayAddon"),
            "lua": args.lua or previous.get("lua"),
        }
        for argument, key, default in (("public_repository", "publicRepository", ""),
                                       ("public_branch", "publicBranch", "main"),
                                       ("public_path", "publicPath", "data")):
            value = getattr(args, argument, None)
            config[key] = previous.get(key, default) if value is None else value.strip()
        if config["publicRepository"]:
            publication.destination(config)
        config.update(publication.choose_policy(previous, getattr(args, "publication_policy", None),
                                                getattr(args, "guild_master", None)))
        if config["branch"] == config["base"]:
            raise ToolError("The submission branch must differ from the base branch")
        if config["replayAddon"]:
            store.find_lua(config["lua"])
        publication_keys = ("repository", "base", "ledgerPath", "publicRepository", "publicBranch", "publicPath",
                            "publicationPolicy", "guildMaster")
        if any(config.get(key) != previous.get(key) for key in publication_keys):
            state = self.state()
            receipts = [key for key in PUBLICATION_STATE if key in state]
            if receipts:
                for key in receipts:
                    del state[key]
                self.save(STATE, state)
        if args.store_token:
            token = gh.check_token(self.prompt("Paste the GitHub token (input is hidden): "))
            self.credentials.write(token)
            self.say(f"Token stored in Windows Credential Manager as {self.credentials.target}.")
        self.save(CONFIG, config)
        self.say(f"Configuration saved to {self.home / CONFIG}.")
        self.say(f"SavedVariables: {config['savedVariables']}")
        if not Path(config["savedVariables"]).is_file():
            self.say("That file does not exist yet: log in once with CappedDKP enabled, then log out.")
        self.say(f"Pull requests go from {config['branch']} to {config['base']} in {config['repository']}.")
        if config["publicRepository"]:
            self.say(f"After approval and merge, this PC publishes public data to {config['publicRepository']}.")

    def status(self, args):
        config, state = self.config(), self.state()
        for label, key in (("SavedVariables", "savedVariables"), ("Repository", "repository"),
                           ("Base branch", "base"), ("Submission branch", "branch"), ("Ledger folder", "ledgerPath")):
            self.say(f"{label}: {config[key]}")
        self.say("Local replay: " + (config["replayAddon"] or "off (the repository workflow replays every PR)"))
        self.say("Guild binding: " + state.get("guildKey", "not set; binds on first non-dry-run upload"))
        has_token = bool(self.environ.get(TOKEN_VARIABLE, "").strip()) or bool(self.credentials.read())
        self.say("Token: " + ("available" if has_token else "missing (run setup --store-token)"))
        self.say("Local public publishing: " + (config.get("publicRepository") or "off"))
        try:
            policy, master = publication.resolve_policy(config)
            self.say("Publication policy: " + (f"Guild Master only (GitHub account {master})"
                                               if master else "independent officer approval (officers.json)"))
        except ToolError as error:
            self.say(f"Publication policy needs attention: {error}")
        if state.get("publicationError"):
            self.say("Public publishing needs attention: " + state["publicationError"])
        elif isinstance(state.get("publicationPending"), dict):
            pending = state["publicationPending"]
            self.say(f"Public publishing is waiting for the Guild Master's review of events "
                     f"{pending.get('first')}-{pending.get('events')} (run publish --review).")
        elif state.get("publication"):
            self.say(f"Last public data: event {state['publication']['events']} (not a Pages deployment check).")
        if state.get("lastSubmittedHead"):
            self.say(f"Last submission: {state.get('lastSubmittedEvents')} events, chain head "
                     f"{state['lastSubmittedHead']}, {state.get('pullUrl') or 'no pull request'}")
        if state.get("lastStatus"):
            self.say(f"Last result: {state['lastStatus']}")
        if args.remote:
            with self.github(config) as github:
                self.check_remote(github, config, state)

    def check_remote(self, github, config, state):
        head = github.branch_head(config["base"])
        if head is None:
            raise RemoteError(f"{config['repository']} has no branch {config['base']}")
        journal = github.file_at(f"{config['ledgerPath']}/{store.MANIFEST}", head)
        self.say(f"GitHub access works; {config['base']} is at {head[:12]}.")
        if journal is None:
            self.say("No ledger on the base branch yet; the first submission creates it.")
        else:
            manifest = json.loads(journal.decode("utf-8"))
            self.say(f"The ledger on {config['base']} has {manifest.get('eventCount')} events.")
        self.refresh_pull(github, state)

    def refresh_pull(self, github, state):
        """Report the tracked pull request and remember when it was merged or closed."""
        number = state.get("pullNumber")
        if type(number) is not int or number <= 0:
            return
        pull = github.get(f"pulls/{number}", allow=(404,))
        if not isinstance(pull, dict):
            self.say(f"Pull request #{number} was not found; the next logout opens a new one.")
            return
        if pull.get("merged") or pull.get("merged_at"):
            text = f"Pull request #{number} was merged; public deployment has not been checked"
        elif pull.get("state") == "closed":
            text = f"Pull request #{number} was closed without merging; the next logout opens a new one"
        else:
            self.say(f"Pull request #{number} is open and waiting for a second officer's approval.")
            return
        self.say(text + ".")
        if str(state.get("lastStatus", "")).startswith(("Opened", "Updated")):
            state["lastStatus"] = text
            self.save(STATE, state)

    def forget_token(self):
        removed = self.credentials.delete()
        self.say("Token removed from Windows Credential Manager." if removed
                 else "No token was stored in Windows Credential Manager.")

    def publish(self, args):
        config = self.config()
        if not config.get("publicRepository"):
            raise ToolError("Set the public repository in Settings or setup --public-repository owner/name first")
        review, authorize = getattr(args, "review", False), getattr(args, "authorize", False)
        if review and authorize:
            raise ToolError("Use either --review or --authorize, not both")
        if not authorize and (getattr(args, "events", None) is not None or getattr(args, "chain_head", None)):
            raise ToolError("--events and --chain-head belong to --authorize")
        approval = None
        if review or authorize:
            if publication.resolve_policy(config)[0] != publication.GUILD_MASTER:
                raise ToolError(publication.NEEDS_POLICY)
        if authorize:
            events, chain_head = getattr(args, "events", None), getattr(args, "chain_head", None)
            if type(events) is not int or events < 1 or not isinstance(chain_head, str) \
                    or not publication.ci.HEX64.fullmatch(chain_head):
                raise ToolError("--authorize needs --events N and --chain-head HEX from publish --review")
            approval = (events, chain_head)
        with self.exclusive():
            if review:
                result = publication.review(self, config)
                for line in result.lines:
                    self.say(line)
                return result
            try:
                return publication.publish(self, config, self.state(), force=getattr(args, "force", False),
                                           dry_run=getattr(args, "dry_run", False), authorize=approval)
            except publication.ReviewPending:
                raise
            except (ToolError, OSError) as error:
                state = self.state()
                state["publicationError"] = store.clip(gh.mask(str(error)), 300)
                self.save(STATE, state)
                raise

    def check(self, args):
        config = self.config()
        saved = savedvars.read_saved(config["savedVariables"])
        bound_guild = self.state().get("guildKey")
        if bound_guild is not None and bound_guild != saved.guild_key:
            raise IntegrityError(f"This companion is bound to guild {bound_guild}, but SavedVariables belong to "
                                 f"guild {saved.guild_key}; use separate companion settings for each guild")
        replay = self.replay(config)
        if replay.enabled:
            store.report(store.row_differences(saved.rows, store.lua_rows(
                replay.addon, replay.lua, saved.document["database"]["events"],
                {key: value for key, value in saved.document["database"].items() if key != "events"})),
                "Balances or caps differ from an independent addon replay")
        self.say(f"SavedVariables OK: {saved.events} events, {len(saved.rows)} character rows, "
                 f"chain head {saved.chain_head}, written at logout {utc(saved.saved_at)}.")
        self.say(f"Guild identity: {saved.guild_key}.")
        self.say("Balances were replayed through the addon rules." if replay.enabled
                 else "Balances were not replayed locally; the repository workflow replays them.")
        if self.state().get("lastSubmittedHead") == saved.chain_head:
            self.say("These events were already submitted.")

    def submit(self, args):
        self.config()
        with self.exclusive():
            self.upload(args)

    def upload(self, args):
        config, state = self.config(), self.state()
        saved = savedvars.read_saved(config["savedVariables"])
        bound_guild = state.get("guildKey")
        if bound_guild is not None and bound_guild != saved.guild_key:
            raise IntegrityError(f"This companion is bound to guild {bound_guild}, but SavedVariables belong to "
                                 f"guild {saved.guild_key}; use separate companion settings for each guild")
        if state.get("lastSubmittedHead") == saved.chain_head and not args.force:
            if bound_guild is None and not args.dry_run:
                state["guildKey"] = saved.guild_key
                self.save(STATE, state)
            self.say(f"Nothing new: event {saved.events} (chain head {saved.chain_head[:12]}) was already "
                     f"submitted. {self.recheck_hint}")
            return
        github = self.github(config)
        with github:
            self.send(github, config, state, saved, args)

    def send(self, github, config, state, saved, args):
        base, branch, folder = config["base"], config["branch"], config["ledgerPath"]
        head = github.branch(base)
        if head is None:
            raise RemoteError(f"{config['repository']} has no branch {base}")
        base_sha = head["sha"]
        listing = github.listing(folder, base_sha) or {}
        known = {name: listing[name]["sha"] for name in LEDGER_FILES
                 if name in listing and listing[name]["type"] == "file"}
        present = [name for name in LEDGER_FILES if name in known]
        if present and len(present) != len(LEDGER_FILES):
            raise IntegrityError(f"The ledger on {base} is incomplete (has only {', '.join(present)}); "
                                 "an officer must repair it before uploads continue")
        remote = {name: self.download(github, f"{folder}/{name}", base_sha, known[name]) for name in present}
        with tempfile.TemporaryDirectory(prefix="cdkp-companion-") as scratch:
            scratch = Path(scratch)
            ledger = scratch / "ledger"
            ledger.mkdir()
            for name in present:
                (ledger / name).write_bytes(remote[name])
            savedvars.export_files(saved, scratch / "journal-export.json", scratch / "characters-export.json",
                                   durable=False)
            try:
                result = store.ingest(ledger, scratch / "journal-export.json", scratch / "characters-export.json",
                                      self.replay(config), durable=False)
            except IntegrityError as error:
                raise IntegrityError(
                    f"{error} (compared with {config['repository']}@{base}). Nothing was uploaded. If {base} is "
                    "ahead, log in so the addon syncs the newer journal, then log out and the companion retries") \
                    from None
            files = {name: (ledger / name).read_bytes() for name in LEDGER_FILES}
        existing = result["events"] - result["added"]
        self.record(state, saved, None, None)
        if result["status"] == "unchanged":
            state["guildKey"] = saved.guild_key
            state["lastStatus"] = f"{base} already had all {saved.events} events"
            self.save(STATE, state)
            self.remember(remote.values())
            self.say(f"{base} already has all {saved.events} events; nothing to upload.")
            return
        added_events = saved.document["database"]["events"][existing:]
        title, body, message = describe_submission(added_events, existing, saved, result["replayed"])
        if args.dry_run:
            self.say(f"Dry run: would upload {result['added']} new events ({existing + 1}-{saved.events}) to "
                     f"{branch} and open or update the pull request into {base}. Nothing was written.")
            return
        entries = [github.file_entry(f"{folder}/{name}", content) for name, content in files.items()
                   if known.get(name) != gh.blob_sha(content)]
        tree = github.create_tree(entries, head["tree"]) if entries else head["tree"]
        current = github.branch(branch)
        commit_sha = None
        if current is not None:
            if current["tree"] == tree and current["parents"] == [base_sha]:
                commit_sha = current["sha"]
            elif current["sha"] != state.get("branchSha") and not args.adopt_branch:
                raise IntegrityError(
                    f"Branch {branch} already exists and was not last written by this companion. Nothing was "
                    "overwritten. Merge or close its pull request and delete the branch, or rerun submit with "
                    "--adopt-branch to replace it")
        if commit_sha is None:
            commit_sha = github.create_commit(message, tree, [base_sha])
            github.move_branch(branch, commit_sha, exists=current is not None, force=True)
        pull = github.open_pull(branch, base)
        if pull is None:
            pull = github.create_pull(title, body, branch, base)
            verb = "Opened"
        else:
            pull = github.update_pull(pull.get("number"), title, body)
            verb = "Updated"
        url = pull.get("html_url") if isinstance(pull, dict) else None
        self.record(state, saved, commit_sha, pull)
        state["guildKey"] = saved.guild_key
        state["lastStatus"] = f"{verb} pull request with events {existing + 1}-{saved.events}"
        self.save(STATE, state)
        self.remember(files.values(), keep=set(known.values()))
        self.say(f"{verb} pull request {url or ''}: {result['added']} new events ({existing + 1}-{saved.events}), "
                 f"chain head {saved.chain_head[:12]}.")
        self.say("A second officer reviews and approves it; merging publishes the standings.")

    def record(self, state, saved, commit_sha, pull):
        state.update({"lastSubmittedHead": saved.chain_head, "lastSubmittedEvents": saved.events,
                      "lastSubmittedAt": int(self.clock())})
        if commit_sha:
            state["branchSha"] = commit_sha
        if isinstance(pull, dict):
            state["pullNumber"], state["pullUrl"] = pull.get("number"), pull.get("html_url")

    def watch(self, args, sleep=time.sleep, cycles=None):
        watcher = Watcher(self, args.settle)
        with self.exclusive():
            self.logging = True
            self.say(f"Watching {watcher.path}. Changes are submitted after each logout or /reload. "
                     "Press Ctrl+C to stop.")
            count = 0
            while cycles is None or count < cycles:
                count += 1
                watcher.poll()
                sleep(args.interval)

    def note_failure(self, error, prefix="Failed: "):
        try:
            state = self.state()
            state["lastStatus"] = prefix + store.clip(gh.mask(str(error)), 300)
            self.save(STATE, state)
        except (ToolError, OSError):
            pass


class Watcher:
    """One step of automatic uploading, shared by `watch` and the Windows window: once the SavedVariables
    file has stopped changing for `settle` seconds, submit it; back off on network errors and wait for the
    next logout after a bad file."""

    def __init__(self, companion, settle):
        self.companion = companion
        self.path = Path(companion.config()["savedVariables"])
        self.settle = settle
        self.processed = self.seen = None
        self.stable_since = self.retry_at = 0.0
        self.delay = 0
        self.publish_at, self.publish_delay = 0.0, 0
        self.waiting_for = None

    def poll(self) -> bool:
        uploaded = self.poll_upload()
        return self.poll_publication() or uploaded

    def poll_publication(self) -> bool:
        now = self.companion.clock()
        if not self.companion.config().get("publicRepository") or now < self.publish_at:
            return False
        self.publish_at = now + PUBLISH_INTERVAL
        try:
            changed = self.companion.publish(argparse.Namespace(force=False, dry_run=False))
            self.publish_delay, self.waiting_for = 0, None
            return changed
        except publication.ReviewPending as error:
            # Waiting for the Guild Master is not a failure: say it once per batch and check again later.
            if error.chain_head == self.waiting_for:
                return False
            self.waiting_for = error.chain_head
            self.companion.say(str(error))
            return True
        except (ToolError, OSError) as error:
            self.publish_delay = min(max(RETRY_FIRST, self.publish_delay * 2), RETRY_LIMIT)
            wait = max(self.publish_delay, min(int(getattr(error, "retry_after", 0) or 0), RATE_LIMIT_LIMIT))
            self.publish_at = now + wait
            self.companion.say(f"ERROR: Public publishing: {error} Retrying in {wait} seconds. "
                               "Private submissions are unaffected.")
            return True

    def poll_upload(self) -> bool:
        """Return True when this step tried an upload."""
        signature = file_signature(self.path)
        now = self.companion.clock()
        if signature != self.seen:
            self.seen, self.stable_since = signature, now
        if signature is None or signature == self.processed or now - self.stable_since < self.settle \
                or now < self.retry_at:
            return False
        try:
            self.companion.submit(argparse.Namespace(dry_run=False, force=False, adopt_branch=False))
            self.processed, self.delay = signature, 0
        except RemoteError as error:
            self.delay = min(max(RETRY_FIRST, self.delay * 2), RETRY_LIMIT)
            wait = max(self.delay, min(int(getattr(error, "retry_after", 0) or 0), RATE_LIMIT_LIMIT))
            self.retry_at = now + wait
            self.companion.say(f"ERROR: {error} Retrying in {wait} seconds.")
            self.companion.note_failure(error, f"Retrying in {wait} seconds: ")
        except ToolError as error:
            self.processed = signature
            self.companion.say(f"ERROR: {error}")
            self.companion.say("Waiting for the next logout or /reload.")
            self.companion.note_failure(error)
        return True


def describe_submission(events, existing, saved, replayed):
    first, last = existing + 1, existing + len(events)
    kinds = Counter(event["kind"] for event in events)
    counted = ", ".join(f"{kind} x{number}" for kind, number in sorted(kinds.items()))
    title = f"Ledger update: events {first}-{last} ({len(events)} new)"
    body = "\n".join([
        "Submitted automatically by the CappedDKP upload companion after a logout or /reload.",
        "",
        f"- New events: {first}-{last} ({len(events)}); the ledger will have {last} events",
        f"- Event kinds: {counted}",
        f"- Chain head: `{saved.chain_head}`",
        f"- Written by the addon at logout: {utc(saved.saved_at)}",
        "- Balances " + ("were replayed through the addon rules on the submitter's PC."
                         if replayed else "were not replayed on the submitter's PC; the validate workflow replays them."),
        "",
        "Review: a correct update only adds lines to `journal.json`. A second officer approves; merging publishes.",
        "This pull request is replaced automatically after each later logout until it is merged.",
    ])
    message = f"Ledger: events {first}-{last}\n\nChain head {saved.chain_head}\nSubmitted by the CappedDKP companion."
    return title, body, message


def file_signature(path):
    try:
        info = Path(path).stat()
    except OSError:
        return None
    return info.st_mtime_ns, info.st_size


def saved_variables_candidates(root):
    """Every SavedVariables\\CappedDKP.lua under a WoW folder, as (account folder name, path)."""
    folder = Path(root)
    if not folder.is_dir():
        raise ToolError(f"{folder} is not a folder; give the World of Warcraft installation folder")
    found = sorted(set(folder.glob("WTF/Account/*/SavedVariables/CappedDKP.lua"))
                   | set(folder.glob("*/WTF/Account/*/SavedVariables/CappedDKP.lua")))
    return [(path.parents[1].name, path) for path in found]


def find_saved_variables(root, account=None):
    folder = Path(root)
    found = [path for name, path in saved_variables_candidates(folder)
             if not account or name.lower() == account.lower()]
    if not found:
        raise ToolError("No SavedVariables\\CappedDKP.lua under that folder: log in once with CappedDKP enabled, "
                        "log out, then run setup again (or give --saved-variables FILE)")
    if len(found) > 1:
        names = ", ".join(str(path.relative_to(folder)) for path in found)
        raise ToolError(f"Several WoW accounts have CappedDKP data ({names}); choose one with --account NAME "
                        "or give --saved-variables FILE")
    return found[0]


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ToolError(message)


def positive(low, high):
    def parse(text):
        try:
            value = int(text)
        except ValueError:
            raise argparse.ArgumentTypeError(f"{text!r} is not a whole number") from None
        if not low <= value <= high:
            raise argparse.ArgumentTypeError(f"must be between {low} and {high}")
        return value
    return parse


def build_parser():
    root = Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    root.add_argument("--home", metavar="DIR", help=f"settings folder (default: %LOCALAPPDATA%\\CappedDKP or "
                                                    f"{HOME_VARIABLE})")
    commands = root.add_subparsers(dest="command", required=True)
    setup = commands.add_parser("setup", help="save the configuration (and optionally the token)")
    where = setup.add_mutually_exclusive_group()
    where.add_argument("--wow-root", metavar="DIR", help="World of Warcraft folder; finds SavedVariables\\CappedDKP.lua")
    where.add_argument("--saved-variables", metavar="FILE", help="the CappedDKP.lua SavedVariables file")
    setup.add_argument("--account", metavar="NAME", help="WTF\\Account folder name when several exist")
    setup.add_argument("--repository", metavar="OWNER/NAME", help="private ledger repository")
    setup.add_argument("--base", metavar="BRANCH", help="branch the ledger lives on (default main)")
    setup.add_argument("--branch", metavar="BRANCH", help=f"submission branch (default {DEFAULT_BRANCH}); "
                                                          "give each officer's companion its own")
    setup.add_argument("--ledger-path", metavar="DIR", help="ledger folder inside the repository (default ledger)")
    setup.add_argument("--public-repository", metavar="OWNER/NAME",
                       help="opt in to local public publishing; empty string disables it")
    setup.add_argument("--public-branch", metavar="BRANCH", help="public branch (default main)")
    setup.add_argument("--public-path", metavar="DIR", help="public data folder (default data)")
    setup.add_argument("--publication-policy", choices=publication.POLICIES, metavar="POLICY",
                       help="who authorizes public data: independent (default; officers.json and an approving "
                            "GitHub review) or guild-master (only the Guild Master's GitHub account, "
                            "via publish --review and --authorize)")
    setup.add_argument("--guild-master", metavar="GITHUB_USERNAME",
                       help="the Guild Master's GitHub account; required with --publication-policy guild-master "
                            "(a WoW character name is not accepted)")
    setup.add_argument("--replay-addon", metavar="DIR", help="optional CappedDKP addon folder for a local replay")
    setup.add_argument("--lua", metavar="PATH", help="Lua 5.1 for the local replay (default: lua on PATH)")
    setup.add_argument("--store-token", action="store_true", help="prompt for the token and store it")
    status = commands.add_parser("status", help="show configuration and the last submission")
    status.add_argument("--remote", action="store_true", help="also check GitHub access and the base ledger")
    commands.add_parser("check", help="validate SavedVariables locally (no network)")
    submit = commands.add_parser("submit", help="upload new events as the pull request")
    submit.add_argument("--dry-run", action="store_true", help="read GitHub and report; write nothing")
    submit.add_argument("--force", action="store_true", help="check GitHub even if these events were submitted")
    submit.add_argument("--adopt-branch", action="store_true",
                        help="replace a submission branch this companion did not write")
    publish = commands.add_parser("publish", help="validate and publish approved public data from this PC")
    publish.add_argument("--dry-run", action="store_true", help="validate and compare without public writes")
    publish.add_argument("--force", action="store_true", help="revalidate even when neither repository changed")
    publish.add_argument("--review", action="store_true",
                         help="Guild Master policy: show exactly what would become public; writes nothing")
    publish.add_argument("--authorize", action="store_true",
                         help="Guild Master policy: publish the batch shown by --review (needs --events and "
                              "--chain-head)")
    publish.add_argument("--events", type=int, metavar="N", help="with --authorize: the event count shown by --review")
    publish.add_argument("--chain-head", metavar="HEX", help="with --authorize: the chain head shown by --review")
    watch = commands.add_parser("watch", help="submit automatically after each logout or /reload")
    watch.add_argument("--interval", type=positive(2, 3600), default=15, metavar="SECONDS")
    watch.add_argument("--settle", type=positive(0, 600), default=10, metavar="SECONDS",
                       help="wait until the file has not changed for this long")
    return root


def default_home(environ):
    if environ.get(HOME_VARIABLE):
        return Path(environ[HOME_VARIABLE])
    base = environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
    return Path(base) / "CappedDKP"


def main(argv=None, environ=None, credentials=None, opener=None, out=None, prompt=None, sleep=time.sleep,
         clock=time.time):
    environ = os.environ if environ is None else environ
    argv = sys.argv[1:] if argv is None else list(argv)
    errors = sys.stderr
    try:
        args = build_parser().parse_args(argv)
        companion = Companion(args.home or default_home(environ), environ, credentials, opener, out, prompt, clock)
        if args.command == "watch":
            companion.watch(args, sleep)
        else:
            getattr(companion, args.command)(args)
    except KeyboardInterrupt:
        print("Stopped.", file=errors)
        return 130
    except ToolError as error:
        print(f"ERROR: {gh.mask(str(error), environ.get(TOKEN_VARIABLE, ''))}", file=errors)
        return error.code
    except OSError as error:
        print(f"ERROR: File operation failed: {type(error).__name__}: {error.strerror or error}", file=errors)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
