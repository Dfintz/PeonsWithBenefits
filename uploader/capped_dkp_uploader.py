# SPDX-License-Identifier: Apache-2.0
"""CappedDKP Uploader: a Windows 11 style window for the upload companion (standard library tkinter only).

Run "CappedDKP Uploader.exe" from the portable folder, or double-click "CappedDKP Uploader.pyw" (pythonw
capped_dkp_uploader.py) with an installed Python. The window does exactly what capped_dkp_companion.py does - it
reads SavedVariables\\CappedDKP.lua after each logout or /reload and keeps one pull request in the private ledger
repository up to date - but needs no command line:

  Overview   upload status and its next action; less-used checks in More actions > Troubleshooting; activity
  Settings   the WoW folder, GitHub repositories and a token pasted once (kept in Windows Credential Manager,
             never shown again or written to a file), plus upload, publishing, startup and update preferences

It shares settings, state and the log with the command-line companion (%LOCALAPPDATA%\\CappedDKP, or the data
folder next to the portable launcher), and only one of them can run at a time. It never merges anything.
The portable build also looks for a newer release of itself every few hours (capped_dkp_update.py) and installs it
at the next start without touching the settings folder.
The look (capped_dkp_fluent.py) follows the Windows light/dark setting and accent colour.
"""

import argparse
import os
import platform
import queue
import re
import struct
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import webbrowser
from dataclasses import dataclass
from pathlib import Path

_TOOLS = str(Path(__file__).resolve().parent)
if _TOOLS not in sys.path:
    sys.path.insert(0, _TOOLS)

import capped_dkp_companion as core  # noqa: E402
import capped_dkp_fluent as fluent  # noqa: E402
import capped_dkp_ledger as store  # noqa: E402
import capped_dkp_update as updates  # noqa: E402
from capped_dkp_ledger import ToolError  # noqa: E402

APP_NAME = "Peons with Benefits - DKP Uploader"
STARTUP_NAME = "CappedDKP Uploader"  # preserve existing Windows sign-in entries
LAUNCHER = "CappedDKP Uploader.exe"  # the portable folder's launcher
PREFS, PREFS_FORMAT = "uploader.json", "capped-dkp-uploader"
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
POLL_SECONDS, SETTLE_SECONDS, FOLLOW_MS = 15, 10, 2000
UPDATE_FIRST_SECONDS = 30  # the first look for a new version after the uploader starts
UPDATE_MIN_SECONDS = 60
ACTIVITY_LINES = 400
PULL_URL = re.compile(r"https://github\.com/[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}/pull/[0-9]{1,9}")
BADGES = {"setup": "accent", "ready": "accent", "waiting": "accent", "busy": "accent", "ok": "success",
          "attention": "critical"}


def brand_image(root, size):
    """Fit the existing guild-supplied logo inside a square for the header and Windows icons."""
    import tkinter as tk
    image = tk.PhotoImage(master=root, file=str(Path(__file__).with_name("pwb-logo.png")))
    factor = max(1, (max(image.width(), image.height()) + size - 1) // size)
    image = image.subsample(factor)
    square = tk.PhotoImage(master=root, width=size, height=size)
    square.tk.call(square, "copy", image, "-to", (size - image.width()) // 2, (size - image.height()) // 2)
    return square


def discovery_roots(environ):
    """Bounded install hints only: registry and common folders on fixed local drives, never a disk crawl."""
    roots, warnings = [], []
    for key in ("ProgramFiles", "ProgramFiles(x86)", "ProgramW6432"):
        if environ.get(key):
            roots.append(Path(environ[key]) / "World of Warcraft")
    if os.name == "nt":
        import ctypes
        import winreg
        drives = ctypes.windll.kernel32.GetLogicalDrives()
        if not drives:
            warnings.append("Could not enumerate local drives; use Browse for custom installations.")
        fixed_drives = set()
        for index in range(26):
            drive = f"{chr(65 + index)}:\\"
            if drives & (1 << index) and ctypes.windll.kernel32.GetDriveTypeW(ctypes.c_wchar_p(drive)) == 3:
                fixed_drives.add(drive[:2])
                roots.extend(Path(drive) / folder / "World of Warcraft"
                             for folder in ("", "Games", "Program Files", "Program Files (x86)"))
        for hive in (winreg.HKEY_LOCAL_MACHINE, winreg.HKEY_CURRENT_USER):
            for view in (winreg.KEY_WOW64_32KEY, winreg.KEY_WOW64_64KEY):
                try:
                    with winreg.OpenKey(hive, r"SOFTWARE\Blizzard Entertainment\World of Warcraft",
                                        0, winreg.KEY_READ | view) as key:
                        for name in ("InstallPath", "InstallLocation"):
                            try:
                                value, kind = winreg.QueryValueEx(key, name)
                            except FileNotFoundError:
                                continue
                            if kind in (winreg.REG_SZ, winreg.REG_EXPAND_SZ) and isinstance(value, str) and value:
                                roots.append(Path(winreg.ExpandEnvironmentStrings(value)))
                except FileNotFoundError:
                    pass
                except OSError as error:
                    warnings.append(f"Could not read a WoW install hint: {error.strerror or error}")
        roots = [root for root in roots if root.is_absolute() and root.drive.upper() in fixed_drives]
    return roots, warnings


@dataclass
class Status:
    tone: str
    headline: str
    detail: str
    action: str | None = None


def describe_status(config, state, has_token, automatic) -> Status:
    """Turn the companion's settings and last result into one plain-language headline."""
    if config is None:
        return Status("setup", "Finish setup",
                      "On the Settings page, choose your WoW folder and ledger repository, and add a GitHub token.",
                      "setup")
    if not has_token:
        return Status("attention", "GitHub token missing",
                      "Add a token on the Settings page. It is kept in Windows Credential Manager.", "token")
    habit = ("Uploads start by themselves after each logout or /reload." if automatic
             else "Automatic uploads are off: log out (or /reload), then submit saved records.")
    last = str(state.get("lastStatus") or "")
    number = state.get("pullNumber")
    if last.startswith("Failed: "):
        return Status("attention", "Needs attention",
                      last[len("Failed: "):] + " Fix the issue above, then retry the submission.", "retry_submission")
    if last.startswith("Retrying in "):
        return Status("attention", "GitHub could not be reached",
                      last + ". You can retry the submission when GitHub is available.", "retry_submission")
    published = state.get("publication")
    published = published if isinstance(published, dict) else None
    submitted_head = state.get("lastSubmittedHead")
    published_head = published.get("chainHead") if published else None
    # Publication reads only the approved private base, so a receipt for the last submission proves it was
    # merged even while the remembered pull request status still says the review is open.
    delivered = bool(config.get("publicRepository") and published
                     and (not submitted_head or published_head == submitted_head))
    master = config.get("publicationPolicy") == "guild-master"
    pending = state.get("publicationPending")
    if master and config.get("publicRepository") and isinstance(pending, dict) \
            and type(pending.get("events")) is int and type(pending.get("first")) is int and not delivered:
        return Status("ready", "Review needed",
                      f"Merged events {pending['first']}-{pending['events']} are waiting for the Guild Master's "
                      "review before they go public. Nothing is published until the Guild Master reviews "
                      "and authorizes this exact batch.", "review_publication")
    if last.startswith(("Opened", "Updated")) and not delivered:
        when = core.utc(state.get("lastSubmittedAt"))
        title = f"Waiting for approval of pull request #{number}" if type(number) is int else "Waiting for approval"
        reviewer = "The Guild Master reviews and merges it" if master else "A second officer reviews and merges it"
        detail = f"{last} ({when}). {reviewer}. {habit}"
        if state.get("publicationError"):
            detail += " Public publishing is available after the review is merged."
        return Status("waiting", title, detail, "review")
    merged = delivered or (last.startswith("Pull request #") and " was merged" in last)
    if config.get("publicRepository") and merged:
        if state.get("publicationError"):
            return Status("attention", "Public page needs attention", state["publicationError"] +
                          " Private upload status: " + (last or "nothing submitted"), "retry_publication")
        if delivered:
            return Status("ok", "Public data pushed", f"Through event {published['events']}. "
                          "The public repository deploys the page; deployment has not been checked here. " + habit)
        if isinstance(submitted_head, str) and published_head != submitted_head:
            return Status("ready", "Approved data ready to publish",
                          "The private review was merged. Publish the approved public standings and history; "
                          "this does not confirm that the page deployment has finished.", "publish")
    if config.get("publicRepository") and state.get("publicationError"):
        return Status("attention", "Public page needs attention", state["publicationError"] +
                      " Public publishing is available after the private review is merged.")
    if "closed without merging" in last:
        return Status("attention", "Pull request closed", last + ".")
    if "was merged" in last:
        return Status("ok", "Merged", f"{last}. {habit}")
    if last:
        return Status("ok", "Up to date", f"{last[:1].upper()}{last[1:]}. {habit}")
    return Status("ready", "Ready", "Nothing uploaded yet. " + habit, "submit")


@dataclass
class Banner:
    kind: str  # "ready", "available" or "failed"
    text: str
    action: str  # the button's label; empty when only the release notes make sense
    page: str


class LineSink:
    """File-like target for companion output that hands each finished line to the window."""

    def __init__(self, emit):
        self.emit, self.buffer = emit, ""

    def write(self, text):
        self.buffer += text
        while "\n" in self.buffer:
            line, self.buffer = self.buffer.split("\n", 1)
            self.emit(line)
        return len(text)

    def flush(self):
        pass


class RunKey:
    """HKEY_CURRENT_USER Run values: programs Windows starts when this user signs in (no admin rights needed)."""

    def get(self, name):
        import winreg
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
                value, _ = winreg.QueryValueEx(key, name)
        except FileNotFoundError:
            return None
        except OSError:
            raise ToolError("Could not read the Windows startup list") from None
        return value if isinstance(value, str) else None

    def set(self, name, value):
        import winreg
        try:
            with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as key:
                winreg.SetValueEx(key, name, 0, winreg.REG_SZ, value)
        except OSError:
            raise ToolError("Windows did not allow adding the uploader to the startup list") from None

    def delete(self, name):
        import winreg
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as key:
                winreg.DeleteValue(key, name)
        except FileNotFoundError:
            pass
        except OSError:
            raise ToolError("Windows did not allow removing the uploader from the startup list") from None


def portable_command(folder, home=None):
    """The command Windows runs at sign-in for the portable folder: its launcher, minimized."""
    parts = [str(Path(folder).resolve() / LAUNCHER), "--minimized"]
    if home:
        parts += ["--home", str(Path(home).resolve())]
    return subprocess.list2cmdline(parts)


def launch_command(script, home=None, executable=None):
    """The command Windows runs at sign-in: the windowless Python, this file, minimized."""
    runner = Path(executable or sys.executable)
    windowless = runner.with_name("pythonw.exe")
    parts = [str(windowless if windowless.is_file() else runner), str(Path(script).resolve()), "--minimized"]
    if home:
        parts += ["--home", str(Path(home).resolve())]
    return subprocess.list2cmdline(parts)


class Controller:
    """Everything the window does, without any window: each method runs one companion action and reports
    through `lines`. The window calls these on one worker thread, one at a time."""

    def __init__(self, home, environ=None, credentials=None, opener=None, clock=time.time, registry=None,
                 script=None, home_override=None, settle=SETTLE_SECONDS, command=None, portable=None,
                 updater=None):
        self.home = Path(home)
        self.environ = os.environ if environ is None else environ
        self.credentials = credentials or core.WindowsCredentials()
        self.opener, self.clock, self.settle = opener, clock, settle
        self.lines = queue.Queue()
        self.instance = core.InstanceLock(self.home / core.LOCK)
        self.registry = registry or RunKey()
        self.command = command or launch_command(script or __file__, home_override)
        self.home_override = home_override
        self.portable = Path(portable) if portable else None
        self.watcher = None
        self.last_review = None
        prefs = self.read_prefs()
        self.automatic, self.auto_update = prefs["autoUpload"], prefs["autoUpdate"]
        self.updater, self.update = updater, None
        self.update_next = self.clock() + UPDATE_FIRST_SECONDS
        self.report_update_result()

    # Plumbing ---------------------------------------------------------------------------------------
    def claim(self):
        self.instance.acquire()

    def close(self):
        self.instance.release()

    def companion(self, prompt=None):
        tool = core.Companion(self.home, self.environ, self.credentials, self.opener, LineSink(self.lines.put),
                              prompt, self.clock)
        tool.logging = True
        tool.recheck_hint = "Use Check GitHub to see whether it has been merged."
        tool.lock = self.instance if self.instance.handle is not None else None
        return tool

    def attempt(self, action, record=False, prompt=None) -> bool:
        tool = self.companion(prompt)
        try:
            action(tool)
            return True
        except ToolError as error:
            tool.say(f"ERROR: {error}")
            if record:
                tool.note_failure(error)
        except OSError as error:
            tool.say(f"ERROR: File operation failed: {type(error).__name__}: {error.strerror or error}")
        return False

    def crashed(self, details):
        tool = self.companion()
        tool.log(details)
        tool.say(f"ERROR: Something unexpected went wrong; details are in {self.home / core.LOG}")

    def read_prefs(self):
        path = self.home / PREFS
        try:
            document = store.read_json(path, core.SMALL_FILE, PREFS) if path.exists() else {}
        except ToolError:
            document = {}
        if not isinstance(document, dict) or document.get("format") != PREFS_FORMAT:
            document = {}
        return {"autoUpload": document.get("autoUpload") is not False,
                "autoUpdate": document.get("autoUpdate") is not False}

    def save_prefs(self, tool, automatic, auto_update):
        tool.save(PREFS, {"format": PREFS_FORMAT, "version": 1, "autoUpload": bool(automatic),
                          "autoUpdate": bool(auto_update)})

    # What the window shows --------------------------------------------------------------------------
    def config(self):
        return core.Companion(self.home, self.environ, self.credentials).read_document(core.CONFIG, core.CONFIG_FORMAT)

    def configured(self) -> bool:
        """True when setup has been saved; a damaged settings file counts as not configured."""
        try:
            return self.config() is not None
        except ToolError:
            return False

    def has_token(self) -> bool:
        if self.environ.get(core.TOKEN_VARIABLE, "").strip():
            return True
        try:
            return bool(self.credentials.read())
        except ToolError:
            return False

    def status(self) -> Status:
        try:
            tool = core.Companion(self.home, self.environ, self.credentials)
            config = tool.read_document(core.CONFIG, core.CONFIG_FORMAT)
            state = tool.state()
        except ToolError as error:
            return Status("attention", "Settings file is damaged", str(error), "repair_settings")
        return describe_status(config, state, self.has_token(), self.automatic)

    def settings(self):
        try:
            config = self.config() or {}
        except ToolError:
            config = {}
        return {"location": config.get("savedVariables", ""), "repository": config.get("repository", ""),
                "base": config.get("base", "main"), "branch": config.get("branch", core.DEFAULT_BRANCH),
                "ledgerPath": config.get("ledgerPath", "ledger"),
                "publicRepository": config.get("publicRepository", ""),
                "publicBranch": config.get("publicBranch", "main"), "publicPath": config.get("publicPath", "data")}

    def pull_url(self):
        try:
            url = core.Companion(self.home, self.environ, self.credentials).state().get("pullUrl")
        except ToolError:
            return None
        return url if isinstance(url, str) and PULL_URL.fullmatch(url) else None

    @staticmethod
    def accounts(location):
        """Account folders with CappedDKP data under a WoW folder; empty for a file or an unusable path."""
        path = Path(location.strip()) if location and location.strip() else None
        if path is None or not path.is_dir():
            return []
        try:
            return [name for name, _ in core.saved_variables_candidates(path)]
        except (ToolError, OSError):
            return []

    def discover(self):
        roots, warnings = discovery_roots(self.environ)
        found, seen = set(), set()
        for root in roots:
            try:
                root = root.resolve()
                if root in seen or not root.is_dir():
                    continue
                seen.add(root)
                found.update(path.resolve() for _, path in core.saved_variables_candidates(root) if path.is_file())
            except (OSError, ToolError) as error:
                warnings.append(f"Could not search {root}: {error}")
        for warning in warnings:
            self.lines.put("WARNING: " + warning)
        return sorted(found, key=lambda path: str(path).lower())

    def startup_enabled(self) -> bool:
        try:
            return self.registry.get(STARTUP_NAME) is not None
        except ToolError:
            return False

    def startup_elsewhere(self) -> bool:
        """True when Windows starts a different copy (for example after the portable folder was moved)."""
        try:
            value = self.registry.get(STARTUP_NAME)
        except ToolError:
            return False
        return value is not None and value != self.command

    # Actions ----------------------------------------------------------------------------------------
    def save_settings(self, form) -> bool:
        token = (form.get("token") or "").strip()
        location = (form.get("location") or "").strip()
        is_file = location.lower().endswith(".lua")
        args = argparse.Namespace(
            wow_root=None if is_file or not location else location,
            saved_variables=location if is_file else None,
            account=(form.get("account") or "").strip() or None,
            repository=(form.get("repository") or "").strip() or None,
            base=(form.get("base") or "").strip() or None,
            branch=(form.get("branch") or "").strip() or None,
            ledger_path=(form.get("ledgerPath") or "").strip() or None,
            public_repository=form.get("publicRepository"), public_branch=form.get("publicBranch"),
            public_path=form.get("publicPath"),
            replay_addon=None, lua=None, store_token=bool(token))
        self.watcher = None
        return self.attempt(lambda tool: tool.setup(args), prompt=lambda _text: token)

    def upload(self) -> bool:
        return self.attempt(lambda tool: tool.submit(argparse.Namespace(dry_run=False, force=False,
                                                                        adopt_branch=False)), record=True)

    def check_file(self) -> bool:
        return self.attempt(lambda tool: tool.check(argparse.Namespace()))

    def check_github(self) -> bool:
        return self.attempt(lambda tool: tool.status(argparse.Namespace(remote=True)))

    def publish(self) -> bool:
        def run(tool):
            try:
                tool.publish(argparse.Namespace(force=True, dry_run=False))
            except core.publication.ReviewPending as error:
                tool.say(str(error))
        return self.attempt(run)

    def guild_master_policy(self) -> bool:
        try:
            config = self.config() or {}
            return core.publication.resolve_policy(config)[0] == core.publication.GUILD_MASTER
        except ToolError:
            return False

    def review(self) -> bool:
        """Read-only: prints the review and remembers it for the confirmation dialog; publishes nothing."""
        self.last_review = None

        def run(tool):
            self.last_review = tool.publish(argparse.Namespace(review=True))
        return self.attempt(run)

    def authorize(self, events, chain_head) -> bool:
        """Publish exactly the batch that review() showed; refused if the ledger changed since."""
        return self.attempt(lambda tool: tool.publish(argparse.Namespace(
            force=False, dry_run=False, authorize=True, events=events, chain_head=chain_head)))

    def forget_token(self) -> bool:
        return self.attempt(lambda tool: tool.forget_token())

    def set_automatic(self, enabled) -> bool:
        def save(tool):
            self.save_prefs(tool, enabled, self.auto_update)
            self.automatic, self.watcher = bool(enabled), None
            tool.say("Automatic uploads are on: the uploader checks for a new logout every "
                     f"{POLL_SECONDS} seconds." if enabled else "Automatic uploads are off.")
        return self.attempt(save)

    def set_auto_update(self, enabled) -> bool:
        def save(tool):
            self.save_prefs(tool, self.automatic, enabled)
            self.auto_update = bool(enabled)
            self.update_next = self.clock()
            tool.say("The uploader keeps itself up to date; your settings are kept when it does." if enabled else
                     "Automatic updates are off. Use Check now to look for a new version yourself.")
        return self.attempt(save)

    def set_startup(self, enabled) -> bool:
        def change(tool):
            if enabled:
                self.registry.set(STARTUP_NAME, self.command)
                tool.say("The uploader now starts minimized when you sign in to Windows.")
            else:
                self.registry.delete(STARTUP_NAME)
                tool.say("The uploader no longer starts with Windows.")
        return self.attempt(change)

    def poll(self) -> bool:
        """One automatic-upload step; True when it tried an upload."""
        if not self.automatic:
            self.watcher = None
            return False
        try:
            if self.watcher is None:
                self.watcher = core.Watcher(self.companion(), self.settle)
            return self.watcher.poll()
        except ToolError:
            self.watcher = None
            return False
        except OSError as error:
            self.lines.put(f"ERROR: File operation failed: {type(error).__name__}: {error.strerror or error}")
            return True

    # Updates ----------------------------------------------------------------------------------------
    def report_update_result(self):
        """Say once what the launcher did with a waiting update when this copy started."""
        updater = self.updater
        if updater is None:
            return
        updater.say = self.lines.put
        found = updater.result()
        if found is None:
            return
        kind, version, message = found
        updater.acknowledge()
        if kind == "applied":
            self.lines.put(f"Updated to version {version}. Your settings were kept.")
            return
        reason = message or "Windows would not let the update replace the uploader's files."
        self.lines.put(f"ERROR: Version {version} could not be installed. {reason}")
        updater.note_failure(version, reason)
        self.update = updates.Outcome("failed", version, reason, True)

    def update_due(self) -> bool:
        """True when the uploader should look for a new version by itself now."""
        return self.updater is not None and self.auto_update and self.clock() >= self.update_next

    def check_updates(self, manual=False, install=False) -> bool:
        """One look for a newer version (on its own thread). Automatic looks stay quiet unless something changed.
        `manual` ignores the check interval; `install` also downloads and prepares the version, whatever the
        automatic-update setting says. Returns True when it reached GitHub."""
        updater = self.updater
        if updater is None:
            return False
        speak = manual or install
        self.update_next = self.clock() + updates.CHECK_SECONDS  # also when something unexpected goes wrong
        try:
            outcome = updater.run(stage=self.auto_update or install, force=speak)
        except (ToolError, OSError) as error:
            if speak:
                self.lines.put(f"ERROR: Could not look for a new version: {error}")
            return False
        self.update_next = self.clock() + (updates.CHECK_SECONDS if outcome.kind == "ready"
                                           else max(UPDATE_MIN_SECONDS, updater.wait()))
        if outcome.kind in ("available", "ready", "failed"):
            self.update = outcome
        elif outcome.kind == "current":
            self.update = None
        if outcome.kind == "unreachable":
            if speak:
                self.lines.put(f"WARNING: Could not look for a new version: {outcome.message}")
        elif outcome.kind == "current":
            if speak:
                self.lines.put(f"The uploader is up to date (version {updater.version}).")
        elif outcome.changed or speak:
            self.lines.put(f"ERROR: Version {outcome.version} could not be installed. {outcome.message}"
                           if outcome.kind == "failed" else outcome.message)
        return outcome.kind != "unreachable"

    def update_banner(self):
        """What the window says about a new version, or None."""
        outcome = self.update
        if self.updater is None or outcome is None:
            return None
        page = updates.release_page(outcome.page)
        if outcome.kind == "ready":
            return Banner("ready", f"Version {outcome.version} is ready. Restarting takes a few seconds and your "
                                   "settings are kept.", "Restart to update", page)
        if outcome.kind == "available":
            return Banner("available", f"Version {outcome.version} of the uploader is available.", "Update now",
                          page)
        if outcome.kind == "failed" and outcome.manual:
            return Banner("failed", outcome.message, "", page)
        if outcome.kind == "failed":
            return Banner("failed", f"Version {outcome.version} could not be installed. {outcome.message}",
                          "Try again", page)
        return None

    def restart_command(self, minimized=False):
        """The launcher, told to wait for this process to end and then install the update that is ready."""
        if self.portable is None:
            raise ToolError("Only the portable uploader can restart itself.")
        launcher = self.portable / LAUNCHER
        if not launcher.is_file():
            raise ToolError(f"{launcher} is missing.")
        command = [str(launcher), "--restart-after", str(os.getpid())]
        if minimized:
            command.append("--minimized")
        if self.home_override:
            command += ["--home", str(self.home_override)]
        return command

    def restart(self, minimized=False):
        """Start the launcher again; the caller then closes the window so the launcher can swap the files in."""
        command = self.restart_command(minimized)
        flags = getattr(subprocess, "DETACHED_PROCESS", 0) | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        try:
            subprocess.Popen(command, cwd=str(self.portable), close_fds=True, creationflags=flags,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as error:
            raise ToolError(f"Windows could not restart the uploader: {error.strerror or error}") from None


def make_dpi_aware():
    """Without this Windows stretches the window and its text looks blurry on high-DPI screens. Also give the
    process its own taskbar identity, so the window groups and pins as the uploader rather than as pythonw."""
    if os.name != "nt":
        return
    try:
        import ctypes
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except (AttributeError, OSError):
        pass
    try:
        import ctypes
        ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID(ctypes.c_wchar_p("CappedDKP.Uploader"))
    except (AttributeError, OSError):
        pass


class Window:
    """The uploader window: a scrollable Overview and Settings page using the Windows 11 styles from
    capped_dkp_fluent. Companion work runs on one worker thread."""

    def __init__(self, root, controller, minimized=False, theme=None):
        import tkinter as tk
        from tkinter import ttk
        self.tk, self.ttk = tk, ttk
        self.root, self.controller = root, controller
        self.jobs, self.results = queue.Queue(), queue.Queue()
        self.pending, self.busy = 0, False
        self.updating, self.update_done = False, queue.Queue()
        self.restart_failed = False
        self.theme = theme or fluent.Theme(root)
        self.px, self.m = self.theme.px, self.theme.margin
        px = self.px
        root.title(APP_NAME)
        height = min(px(720), max(px(560), root.winfo_screenheight() - px(96)))
        root.geometry(f"{px(760)}x{height}")
        root.minsize(px(600), px(540))
        self.icons = [brand_image(root, size) for size in (48, 32, 16)]
        root.iconphoto(True, *self.icons)
        self.focus_ring = fluent.FocusRing(root)
        self.build()
        self.theme.listen(self.recolour)
        self.worker = threading.Thread(target=self.work, name="uploader-worker", daemon=True)
        self.worker.start()
        root.protocol("WM_DELETE_WINDOW", self.on_close)
        root.bind("<Control-Tab>", lambda _event: self.step_page(1))
        root.bind_all("<MouseWheel>", self.on_wheel, add="+")
        root.bind_all("<FocusIn>", self.reveal, add="+")
        self.refresh()
        self.show("overview" if controller.configured() else "settings")
        root.after(150, self.pump)
        root.after(POLL_SECONDS * 1000, self.tick)
        root.after(FOLLOW_MS, self.follow)
        if not self.location.get():
            self.on_find()
        if minimized:
            root.iconify()

    # Layout -----------------------------------------------------------------------------------------
    def build(self):
        tk, ttk, px, m = self.tk, self.ttk, self.px, self.m
        self.root.columnconfigure(0, weight=1)
        self.root.rowconfigure(1, weight=1)
        nav = ttk.Frame(self.root, padding=(px(24) - m, px(8), px(24) - m, 0))
        nav.grid(row=0, column=0, sticky="ew")
        nav.columnconfigure(1, weight=1)
        self.logo = brand_image(self.root, px(96))
        ttk.Label(nav, image=self.logo).grid(row=0, column=0, rowspan=2, padx=(0, px(16)), sticky="w")
        ttk.Label(nav, text="Peons with Benefits", style="Strong.TLabel").grid(row=0, column=1, sticky="sw")
        ttk.Label(nav, text="DKP officer uploader", style="Caption.TLabel").grid(
            row=1, column=1, sticky="nw", pady=(px(4), px(8)))
        self.page = tk.StringVar(value="overview")
        self.nav = {}
        for column, (name, text) in enumerate((("overview", "Overview"), ("settings", "Settings"))):
            button = ttk.Radiobutton(nav, text=text, value=name, variable=self.page, style="Nav.TRadiobutton",
                                     command=lambda chosen=name: self.show(chosen))
            button.grid(row=2, column=column, padx=(0, px(4)), sticky="w")
            button.bind("<Left>", lambda _event: self.step_page(-1, focus=True))
            button.bind("<Right>", lambda _event: self.step_page(1, focus=True))
            self.nav[name] = button
        self.pages = {"overview": self.build_overview(), "settings": self.build_settings()}

    def wrap(self, label, parent, reserve):
        """Keep a label's text wrapped to its parent's width minus `reserve` pixels."""
        parent.bind("<Configure>", lambda event: label.configure(
            wraplength=max(self.px(200), event.width - reserve)), add="+")

    def card(self, parent, row, padding):
        frame = self.ttk.Frame(parent, style="Card.TFrame", padding=padding)
        frame.grid(row=row, column=0, sticky="ew", padx=self.m)
        frame.columnconfigure(0, weight=1)
        return frame

    def heading(self, parent, row, text, top):
        self.ttk.Label(parent, text=text, style="Strong.TLabel").grid(
            row=row, column=0, sticky="w", padx=self.m, pady=(top, self.px(8)))

    def build_overview(self):
        tk, ttk, px, m = self.tk, self.ttk, self.px, self.m
        page = ttk.Frame(self.root)
        page.columnconfigure(0, weight=1)
        page.columnconfigure(1, minsize=px(12))
        page.rowconfigure(0, weight=1)
        canvas = tk.Canvas(page, highlightthickness=0, borderwidth=0, yscrollincrement=px(16))
        canvas.grid(row=0, column=0, sticky="nsew")
        scroll = ttk.Scrollbar(page, orient="vertical", command=canvas.yview)
        canvas.configure(yscrollcommand=scroll.set)
        body = ttk.Frame(canvas, padding=(px(24) - m, px(16), px(24) - m, px(24) - m))
        body.columnconfigure(0, weight=1)
        body.rowconfigure(5, weight=1)
        item = canvas.create_window(0, 0, window=body, anchor="nw")
        self.overview_canvas, self.overview_scroll, self.overview_body = canvas, scroll, body
        body.bind("<Configure>", lambda _event: self.sync_overview_scroll())
        canvas.bind("<Configure>", lambda event: (
            canvas.itemconfigure(item, width=event.width), self.sync_overview_scroll()))

        status = self.card(body, 0, (px(20) - m, px(20) - m, px(20) - m, px(20) - m))
        status.columnconfigure(0, weight=0)
        status.columnconfigure(1, weight=1)
        self.glyph = ttk.Label(status, style="Glyph.Card.TLabel", compound="center", anchor="center")
        self.glyph.grid(row=0, column=0, rowspan=3, sticky="n", padx=(m, px(16) - m), pady=(m, 0))
        self.headline = ttk.Label(status, style="Subtitle.Card.TLabel")
        self.headline.grid(row=0, column=1, sticky="w", padx=m, pady=(m, 0))
        self.detail = ttk.Label(status, style="Secondary.Card.TLabel", justify="left")
        self.detail.grid(row=1, column=1, sticky="nw", padx=m, pady=(px(2), 0))
        # Room for two lines, so the card (and everything below it) does not jump when the text gets shorter.
        status.rowconfigure(1, minsize=px(2) + 2 * self.theme.fonts["body"].metrics("linespace"))
        self.wrap(self.detail, status, px(40) + px(16) + 2 * px(20) + 2 * m)
        self.progress = fluent.Progress(status, self.theme)
        self.progress.widget.grid(row=2, column=1, sticky="ew", padx=m, pady=(px(12), px(12) - m))
        actions = ttk.Frame(status, style="CardFill.TFrame")
        actions.grid(row=3, column=1, sticky="w")
        self.upload_button = ttk.Button(actions, text="Submit saved records", style="Accent.TButton",
                                        command=self.on_upload)
        gap = max(0, px(8) - 2 * m)
        self.upload_button.grid(row=0, column=0, padx=(0, gap))
        self.actions_menu = tk.Menu(self.root, tearoff=False)
        self.actions_menu.add_command(label="Submit saved records", command=self.on_upload)
        self.actions_menu.add_command(label="Open review", command=self.on_open_pull)
        self.actions_menu.add_separator()
        self.troubleshooting_menu = tk.Menu(self.actions_menu, tearoff=False)
        self.troubleshooting_menu.add_command(label="Check GitHub", command=self.on_check_github)
        self.troubleshooting_menu.add_command(label="Check local file", command=self.on_check_file)
        self.actions_menu.add_cascade(label="Troubleshooting", menu=self.troubleshooting_menu)
        self.actions_menu.add_command(label="Publish approved data", command=self.on_publish)
        self.actions_menu.add_separator()
        self.actions_menu.add_command(label="Open settings folder", command=self.on_open_folder)
        self.more_button = ttk.Menubutton(actions, text="More actions", menu=self.actions_menu)
        self.more_button.grid(row=0, column=1, sticky="w")

        self.banner = self.card(body, 1, (px(16) - m, px(12) - m, px(16) - m, px(12) - m))
        self.banner.grid_configure(pady=(px(12), 0))
        self.banner.columnconfigure(0, weight=1)
        self.banner_text = ttk.Label(self.banner, style="Card.TLabel", justify="left")
        self.banner_text.grid(row=0, column=0, sticky="w", padx=m)
        self.wrap(self.banner_text, self.banner, px(300))
        banner_buttons = ttk.Frame(self.banner, style="CardFill.TFrame")
        banner_buttons.grid(row=0, column=1, sticky="e")
        self.update_button = ttk.Button(banner_buttons, text="Update now", style="Accent.TButton",
                                        command=self.on_update)
        self.notes_button = ttk.Button(banner_buttons, text="What's new", command=self.on_release_notes)
        self.update_button.grid(row=0, column=0, padx=(0, gap))
        self.notes_button.grid(row=0, column=1)
        self.banner.grid_remove()

        header = ttk.Frame(body)
        header.grid(row=4, column=0, sticky="ew", pady=(px(28) - m, px(8) - m))
        header.columnconfigure(0, weight=1)
        ttk.Label(header, text="Activity", style="Strong.TLabel").grid(row=0, column=0, sticky="w", padx=m)
        box = ttk.Frame(body, style="Card.TFrame", padding=(px(6), px(6), px(4), px(6)))
        box.grid(row=5, column=0, sticky="nsew", padx=m)
        box.columnconfigure(0, weight=1)
        box.rowconfigure(0, weight=1)
        self.activity = tk.Text(box, height=5, wrap="word", state="disabled", relief="flat", borderwidth=0,
                                font=self.theme.fonts["body"], padx=px(10), pady=px(6), highlightthickness=0,
                                spacing1=px(2), spacing3=px(2))
        self.activity.grid(row=0, column=0, sticky="nsew")
        scroll = ttk.Scrollbar(box, orient="vertical", command=self.activity.yview,
                               style="Card.Vertical.TScrollbar")
        scroll.grid(row=0, column=1, sticky="ns")
        box.columnconfigure(1, minsize=scroll.winfo_reqwidth())  # hiding the bar must not re-wrap the text

        def autohide(first, last):
            scroll.set(first, last)
            if float(first) <= 0.0 and float(last) >= 1.0:
                scroll.grid_remove()
            else:
                scroll.grid()
        self.activity.configure(yscrollcommand=autohide)
        self.activity.configure(state="normal")
        self.activity.insert("end", "Uploads, checks and anything that needs attention appear here.",
                             ("time", "placeholder"))
        self.activity.configure(state="disabled")
        return page

    def switch_row(self, parent, row, title, note, variable, command):
        ttk, px = self.ttk, self.px
        text = ttk.Frame(parent, style="CardFill.TFrame")
        text.grid(row=row, column=0, sticky="ew", pady=px(13))
        ttk.Label(text, text=title, style="Card.TLabel").grid(row=0, column=0, sticky="w")
        caption = ttk.Label(text, text=note, style="Caption.Card.TLabel", justify="left")
        caption.grid(row=1, column=0, sticky="w")
        self.wrap(caption, parent, px(150))
        label = self.tk.StringVar(value="On" if variable.get() else "Off")
        variable.trace_add("write", lambda *_: label.set("On" if variable.get() else "Off"))
        ttk.Checkbutton(parent, textvariable=label, variable=variable, command=command,
                        style="Switch.TCheckbutton").grid(row=row, column=1, sticky="e", padx=(px(16), 0))
        return caption

    def build_settings(self):
        tk, ttk, px, m = self.tk, self.ttk, self.px, self.m
        values = self.controller.settings()
        self.location = tk.StringVar(value=values["location"])
        self.account = tk.StringVar()
        self.repository = tk.StringVar(value=values["repository"])
        self.token = tk.StringVar()
        self.base = tk.StringVar(value=values["base"])
        self.branch = tk.StringVar(value=values["branch"])
        self.ledger_path = tk.StringVar(value=values["ledgerPath"])
        self.public_repository = tk.StringVar(value=values["publicRepository"])
        self.public_branch = tk.StringVar(value=values["publicBranch"])
        self.public_path = tk.StringVar(value=values["publicPath"])
        self.expanded = tk.BooleanVar(value=False)

        page = ttk.Frame(self.root)
        page.columnconfigure(0, weight=1)
        page.columnconfigure(1, minsize=px(12))
        page.rowconfigure(0, weight=1)
        canvas = tk.Canvas(page, highlightthickness=0, borderwidth=0, yscrollincrement=px(16))
        canvas.grid(row=0, column=0, sticky="nsew")
        scroll = ttk.Scrollbar(page, orient="vertical", command=canvas.yview)
        canvas.configure(yscrollcommand=scroll.set)
        body = ttk.Frame(canvas, padding=(px(24) - m, px(16), px(12) - m, px(24)))
        body.columnconfigure(0, weight=1)
        item = canvas.create_window(0, 0, window=body, anchor="nw")
        self.settings_canvas, self.settings_scroll, self.settings_body = canvas, scroll, body
        body.bind("<Configure>", lambda _event: self.sync_scroll())
        canvas.bind("<Configure>", lambda event: (canvas.itemconfigure(item, width=event.width), self.sync_scroll()))
        card_padding = (px(16) - m, px(14), px(16) - m, px(16))
        entries = []

        def label(parent, row, text, top=0):
            ttk.Label(parent, text=text, style="Card.TLabel").grid(row=row, column=0, columnspan=2, sticky="w",
                                                                  padx=m, pady=(top, px(6)))

        def caption(parent, row, text=""):
            widget = ttk.Label(parent, text=text, style="Caption.Card.TLabel", justify="left")
            widget.grid(row=row, column=0, columnspan=2, sticky="w", padx=m, pady=(px(6), 0))
            self.wrap(widget, parent, px(40))
            return widget

        def entry(parent, row, variable, button=None, **options):
            widget = ttk.Entry(parent, textvariable=variable, **options)
            widget.grid(row=row, column=0, columnspan=1 if button else 2, sticky="ew", padx=(m, 0 if button else m))
            if button:
                button.grid(row=row, column=1, padx=(px(8) - m, 0))
            entries.append(widget)
            return widget

        self.heading(body, 0, "World of Warcraft", px(4))
        wow = self.card(body, 1, card_padding)
        label(wow, 0, "Game folder or SavedVariables file")
        where = self.location_box = ttk.Combobox(wow, textvariable=self.location)
        where.grid(row=1, column=0, sticky="ew", padx=(m, 0))
        entries.append(where)
        ttk.Button(wow, text="Browse\u2026", command=self.on_browse).grid(row=1, column=1, padx=(px(8) - m, 0))
        where.bind("<FocusOut>", lambda _event: self.detect(), add="+")
        where.bind("<<ComboboxSelected>>", lambda _event: self.detect(), add="+")
        self.find_button = ttk.Button(wow, text="Find automatically", command=self.on_find)
        self.find_button.grid(row=2, column=0, sticky="w", pady=(px(8), 0))
        self.found = caption(wow, 3)
        account_label = ttk.Label(wow, text="WoW account", style="Card.TLabel")
        account_label.grid(row=4, column=0, columnspan=2, sticky="w", padx=m, pady=(px(16), px(6) - m))
        self.account_box = ttk.Combobox(wow, textvariable=self.account, state="disabled", width=28)
        self.account_box.grid(row=5, column=0, columnspan=2, sticky="w")
        self.account_box.bind("<MouseWheel>", lambda event: (self.on_wheel(event), "break")[1])
        account_note = caption(wow, 6, "Several WoW accounts on this PC have CappedDKP data. Choose the one "
                                       "you raid with.")
        self.account_rows = (account_label, self.account_box, account_note)

        self.heading(body, 2, "GitHub", px(28))
        github = self.card(body, 3, card_padding)
        label(github, 0, "Ledger repository")
        entry(github, 1, self.repository)
        caption(github, 2, "owner/name of the private GitHub repository that holds the ledger.")
        label(github, 3, "GitHub token", px(16))
        self.forget_button = ttk.Button(github, text="Remove", command=self.on_forget)
        entry(github, 4, self.token, self.forget_button, show="\u2022")
        self.token_hint = caption(github, 5)
        label(github, 6, "Public repository (optional)", px(16))
        entry(github, 7, self.public_repository)
        caption(github, 8, "For PWB: Dfintz/PeonsWithBenefits. Leave blank to disable local publishing. "
                           "Only approved public standings/history are sent; private Actions can remain off. "
                           "Configure it on the designated publishing PC. A Guild Master-only policy is turned on "
                           "there with setup --publication-policy guild-master (see the uploader guide).")
        caption(github, 9, "The token needs Contents read/write on both repositories and Pull requests read/write "
                           "on the private one. No private-repository Actions secret is needed.")

        self.heading(body, 4, "Advanced", px(28))
        advanced = self.card(body, 5, px(2))
        ttk.Checkbutton(advanced, text="Branches and ledger folder", variable=self.expanded,
                        style="Expander.TCheckbutton", command=self.on_expand).grid(row=0, column=0, sticky="ew")
        self.advanced_rows = ttk.Frame(advanced, style="CardFill.TFrame", padding=(px(14), 0, px(14), px(4)))
        self.advanced_rows.columnconfigure(0, weight=1)
        for index, (title, note, variable) in enumerate((
                ("Base branch", "Where the approved ledger lives.", self.base),
                ("Submission branch", "Give every officer's uploader its own branch.", self.branch),
                ("Ledger folder", "Folder inside the repository.", self.ledger_path),
                ("Public branch", "Branch the public site builds from.", self.public_branch),
                ("Public data folder", "Sanitized standings and history only.", self.public_path))):
            ttk.Frame(self.advanced_rows, style="Divider.TFrame", height=self.theme.line).grid(
                row=2 * index, column=0, columnspan=2, sticky="ew")
            text = ttk.Frame(self.advanced_rows, style="CardFill.TFrame")
            text.grid(row=2 * index + 1, column=0, sticky="ew", pady=px(11))
            ttk.Label(text, text=title, style="Card.TLabel").grid(row=0, column=0, sticky="w")
            ttk.Label(text, text=note, style="Caption.Card.TLabel").grid(row=1, column=0, sticky="w")
            field = ttk.Entry(self.advanced_rows, textvariable=variable, width=24)
            field.grid(row=2 * index + 1, column=1, sticky="e", padx=(px(16), 0))
            entries.append(field)

        self.heading(body, 6, "Preferences", px(28))
        preferences = self.card(body, 7, (px(16), px(2), px(16) - m, px(2)))
        self.automatic = tk.BooleanVar(value=self.controller.automatic)
        self.startup = tk.BooleanVar(value=self.controller.startup_enabled())
        self.switch_row(preferences, 0, "Keep ledger and approved public data up to date",
                        "After logout or /reload, submit new private ledger records for a second officer to review. "
                        "Configure the public repository on the designated publishing PC; it publishes only "
                        "approved standings and history every minute (with the Guild Master-only policy, only after "
                        "the Guild Master reviews each batch). This never approves or merges a private "
                        "pull request.",
                        self.automatic, self.on_automatic)
        ttk.Frame(preferences, style="Divider.TFrame", height=self.theme.line).grid(
            row=1, column=0, columnspan=2, sticky="ew")
        self.startup_note = self.switch_row(preferences, 2, "Start with Windows",
                                            "Opens minimized when you sign in to Windows.", self.startup,
                                            self.on_startup)
        if self.controller.updater is not None:
            ttk.Frame(preferences, style="Divider.TFrame", height=self.theme.line).grid(
                row=3, column=0, columnspan=2, sticky="ew")
            self.keep_updated = tk.BooleanVar(value=self.controller.auto_update)
            self.update_note = self.switch_row(preferences, 4, "Keep the uploader up to date", "", self.keep_updated,
                                               self.on_keep_updated)
            self.check_button = ttk.Button(self.update_note.master, text="Check now", command=self.on_check_updates)
            self.check_button.grid(row=2, column=0, sticky="w", pady=(px(8), 0))

        buttons = ttk.Frame(body)
        buttons.grid(row=8, column=0, sticky="w", pady=(px(24) - m, 0))
        self.save_button = ttk.Button(buttons, text="Save settings", style="Accent.Base.TButton",
                                      command=self.on_save)
        self.save_button.grid(row=0, column=0, padx=(0, max(0, px(8) - 2 * m)))
        self.test_button = ttk.Button(buttons, text="Test connection", style="Base.TButton",
                                      command=self.on_check_github)
        self.test_button.grid(row=0, column=1)
        home = self.controller.home
        note = (f"Portable mode: settings, state and the log are kept in {home}. The GitHub token is kept in this "
                "PC's Windows Credential Manager, so paste it once on each PC you use." if self.controller.portable
                else f"Settings, state and the log are kept in {home}. The GitHub token is kept in Windows "
                     "Credential Manager.")
        where_note = ttk.Label(body, text=note, style="Caption.TLabel", justify="left")
        where_note.grid(row=9, column=0, sticky="w", padx=m, pady=(px(16) - m, 0))
        self.wrap(where_note, body, px(60))
        for widget in entries:
            widget.bind("<Return>", lambda _event: self.on_save() if self.save_button.instate(["!disabled"])
                        else None)
        self.detect()
        return page

    def show(self, name):
        self.page.set(name)
        for key, frame in self.pages.items():
            if key == name:
                frame.grid(row=1, column=0, sticky="nsew")
            else:
                frame.grid_remove()
        if name == "overview":
            self.root.after_idle(self.sync_overview_scroll)
        elif name == "settings":
            self.root.after_idle(self.sync_scroll)

    def step_page(self, delta, focus=False):
        names = list(self.pages)
        chosen = names[(names.index(self.page.get()) + delta) % len(names)]
        self.show(chosen)
        if focus:
            self.focus_ring.keyboard = True
            self.nav[chosen].focus_set()
        return "break"

    def sync_scroll(self):
        canvas, body = self.settings_canvas, self.settings_body
        height = body.winfo_reqheight()
        canvas.configure(scrollregion=(0, 0, canvas.winfo_width(), height))
        if height > canvas.winfo_height() + 1:
            self.settings_scroll.grid(row=0, column=1, sticky="ns")
        else:
            self.settings_scroll.grid_remove()
            canvas.yview_moveto(0)

    def sync_overview_scroll(self):
        canvas, body = self.overview_canvas, self.overview_body
        height = body.winfo_reqheight()
        canvas.configure(scrollregion=(0, 0, canvas.winfo_width(), height))
        if height > canvas.winfo_height() + 1:
            self.overview_scroll.grid(row=0, column=1, sticky="ns")
        else:
            self.overview_scroll.grid_remove()
            canvas.yview_moveto(0)

    def on_wheel(self, event):
        if self.page.get() == "settings":
            canvas, scroll = self.settings_canvas, self.settings_scroll
        elif self.page.get() == "overview":
            canvas, scroll = self.overview_canvas, self.overview_scroll
        else:
            return
        if not scroll.winfo_ismapped():
            return
        try:
            under = str(self.root.tk.call("winfo", "containing", "-displayof", self.root, event.x_root,
                                          event.y_root))
        except self.tk.TclError:
            return
        if under.startswith(str(canvas)):
            canvas.yview_scroll(-3 * round(event.delta / 120) or (-1 if event.delta > 0 else 1), "units")

    def reveal(self, event):
        """Scroll a settings control that gets keyboard focus into view."""
        widget = event.widget
        if self.page.get() == "settings":
            body, canvas, scroll = self.settings_body, self.settings_canvas, self.settings_scroll
        elif self.page.get() == "overview":
            body, canvas, scroll = self.overview_body, self.overview_canvas, self.overview_scroll
        else:
            return
        if not isinstance(widget, self.tk.Misc) or not str(widget).startswith(str(body) + "."):
            return
        if not scroll.winfo_ismapped():
            return
        total = max(1, body.winfo_height())
        top = widget.winfo_rooty() - body.winfo_rooty()
        bottom = top + widget.winfo_height()
        first, last = (fraction * total for fraction in canvas.yview())
        margin = self.px(16)
        if top < first + margin:
            canvas.yview_moveto(max(0.0, (top - margin) / total))
        elif bottom > last - margin:
            canvas.yview_moveto((bottom + margin - canvas.winfo_height()) / total)

    def recolour(self, palette):
        def colour(name):
            return fluent.rgb_hex(getattr(palette, name))
        self.activity.configure(background=colour("card"), foreground=colour("text"),
                                insertbackground=colour("text"), selectbackground=colour("accent"),
                                selectforeground=colour("on_accent"), inactiveselectbackground=colour("divider"))
        self.activity.tag_configure("time", foreground=colour("secondary"))
        self.activity.tag_configure("error", foreground=colour("critical"))
        self.overview_canvas.configure(background=colour("base"))
        self.settings_canvas.configure(background=colour("base"))
        try:  # the account list's drop-down is a separate Tk window that the theme cannot reach
            popdown = self.root.tk.call("ttk::combobox::PopdownWindow", self.account_box)
            self.root.tk.call(f"{popdown}.f.l", "configure", "-background", colour("card"),
                              "-foreground", colour("text"), "-selectbackground", colour("accent"),
                              "-selectforeground", colour("on_accent"), "-font", self.theme.fonts["body"])
        except self.tk.TclError:
            pass
        fluent.title_bar(self.root, palette)

    def follow(self):
        try:
            self.theme.follow()
        except self.tk.TclError:
            return
        self.root.after(FOLLOW_MS, self.follow)

    # Background work --------------------------------------------------------------------------------
    def run(self, label, action, user=True, after=None):
        self.pending += 1
        if user:
            self.set_busy(label)
        self.jobs.put((label, action, user, after))

    def work(self):
        while True:
            job = self.jobs.get()
            if job is None:
                return
            label, action, user, after = job
            try:
                ok = bool(action())
            except Exception:  # noqa: BLE001 - a crash must never leave the window stuck
                ok = False
                self.controller.crashed(traceback.format_exc())
            self.results.put((ok, user, after))

    def pump(self):
        try:
            while True:
                self.append(self.controller.lines.get_nowait())
        except queue.Empty:
            pass
        changed = False
        try:
            while True:
                ok, user, after = self.results.get_nowait()
                self.pending -= 1
                # An automatic poll that found nothing to upload changed nothing on screen; skip the refresh
                # (it reads settings, state and Credential Manager on the UI thread every 15 seconds).
                changed = changed or user or ok
                if user:
                    self.set_busy(None)
                if after:
                    after(ok)
        except queue.Empty:
            pass
        try:
            while True:
                self.update_done.get_nowait()
                self.updating = False
                changed = True
        except queue.Empty:
            pass
        if changed:
            self.refresh()
        self.root.after(150, self.pump)

    def tick(self):
        if self.automatic.get() and self.pending == 0:
            self.run("automatic upload", self.controller.poll, user=False)
        if self.controller.update_due() and not self.updating:
            self.start_update()
        elif self.restart_when_idle():
            return  # the window is gone; nothing more to schedule
        self.root.after(POLL_SECONDS * 1000, self.tick)

    # Updates ----------------------------------------------------------------------------------------
    def start_update(self, manual=False, install=False):
        """Look for (and prepare) a new version on its own thread, so a download never holds up an upload."""
        if self.updating or self.controller.updater is None:
            return

        def look():
            try:
                self.controller.check_updates(manual, install)
            except Exception:  # noqa: BLE001 - a crash must never leave the window stuck
                self.controller.crashed(traceback.format_exc())
            finally:
                self.update_done.put(True)
        self.updating = True
        self.refresh_updates()
        threading.Thread(target=look, name="uploader-update", daemon=True).start()

    def restart_when_idle(self) -> bool:
        """Install a prepared update by restarting, but only while the window is minimized and nothing is running,
        so the uploader never disappears under someone who is using it. True when the window was closed."""
        controller = self.controller
        outcome = controller.update
        if (controller.updater is None or not controller.auto_update or outcome is None or outcome.kind != "ready"
                or self.restart_failed or self.updating or self.pending or self.busy
                or self.root.state() != "iconic"):
            return False
        return self.restart(minimized=True)

    def restart(self, minimized=False) -> bool:
        try:
            self.controller.restart(minimized)
        except (ToolError, OSError) as error:
            self.restart_failed = True
            self.controller.lines.put(f"ERROR: {error}")
            return False
        self.close()
        return True

    def refresh_updates(self):
        controller = self.controller
        banner = controller.update_banner()
        if banner is None:
            self.banner.grid_remove()
        else:
            self.banner_text.configure(text=banner.text)
            self.update_button.configure(text=banner.action)
            if banner.action:
                self.update_button.grid()
            else:
                self.update_button.grid_remove()
            self.update_button.state(["disabled"] if self.updating else ["!disabled"])
            self.banner.grid()
        if controller.updater is None:
            return
        idle = not self.updating
        self.check_button.state(["!disabled"] if idle else ["disabled"])
        base = f"This is version {controller.updater.version}. "
        self.update_note.configure(text=base + (
            "Looking for a new version\u2026" if self.updating else
            "Looks for a new version every few hours. It is installed when the uploader restarts, and your "
            "settings are kept." if controller.auto_update else
            "Automatic checks are off. Use Check now to look for a new version."))

    # Display ----------------------------------------------------------------------------------------
    def append(self, line):
        widget = self.activity
        widget.configure(state="normal")
        placeholder = widget.tag_ranges("placeholder")
        if placeholder:
            widget.delete(*placeholder)
            widget.tag_delete("placeholder")
        widget.insert("end", time.strftime("%H:%M:%S  "), "time")
        widget.insert("end", line + "\n", "error" if line.startswith("ERROR") else ())
        excess = int(widget.index("end-1c").split(".")[0]) - ACTIVITY_LINES
        if excess > 0:
            widget.delete("1.0", f"{excess + 1}.0")
        widget.configure(state="disabled")
        widget.see("end")

    def refresh(self):
        status = self.controller.status()
        if self.busy:
            status = Status("busy", self.busy, "Working\u2026", status.action)
        tone = status.tone if status.tone in fluent.GLYPHS else "setup"
        self.glyph.configure(image=self.theme.images[f"badge-{BADGES.get(tone, 'accent')}"],
                             text=fluent.glyph(self.theme.fonts, tone))
        self.headline.configure(text=status.headline)
        self.detail.configure(text=status.detail)
        self.root.title(f"{APP_NAME} \u2013 {status.headline}")
        if self.busy:
            self.progress.start()
        else:
            self.progress.stop()
        configured = self.controller.configured()
        idle = not self.busy
        has_token = self.controller.has_token()
        can_submit = configured and has_token
        pull_url = self.controller.pull_url()
        primary_actions = {
            "setup": ("Complete setup", lambda: self.show("settings")),
            "token": ("Add GitHub token", lambda: self.show("settings")),
            "repair_settings": ("Repair settings", lambda: self.show("settings")),
            "submit": ("Submit saved records", self.on_upload),
            "retry_submission": ("Retry submission", self.on_upload),
            "review": ("Open review", self.on_open_pull),
            "publish": ("Publish approved data", self.on_publish),
            "review_publication": ("Review and publish\u2026", self.on_publish),
            "retry_publication": ("Retry publication", self.on_publish),
        }
        action = status.action
        if action == "review" and not pull_url:
            action = "refresh_review"
        if action == "refresh_review":
            label, command = "Refresh review status", self.on_check_github
        elif action in primary_actions:
            label, command = primary_actions[action]
        else:
            label, command = None, None
        if label:
            self.upload_button.configure(text=label, command=command)
            self.upload_button.grid()
            self.upload_button.state(["!disabled"] if idle else ["disabled"])
        else:
            self.upload_button.grid_remove()
        self.actions_menu.entryconfigure("Submit saved records",
                                         state="normal" if idle and can_submit else "disabled")
        self.actions_menu.entryconfigure("Open review", state="normal" if idle and pull_url else "disabled")
        self.actions_menu.entryconfigure(
            "Publish approved data",
            state="normal" if idle and status.action in ("publish", "retry_publication", "review_publication")
            else "disabled")
        self.troubleshooting_menu.entryconfigure("Check GitHub", state="normal" if idle and configured else "disabled")
        self.troubleshooting_menu.entryconfigure("Check local file",
                                                 state="normal" if idle and configured else "disabled")
        self.save_button.state(["!disabled"] if idle else ["disabled"])
        self.forget_button.state(["!disabled"] if idle and has_token else ["disabled"])
        self.token_hint.configure(text=(
            "A token is saved in Windows Credential Manager. Paste a new one only to replace it." if has_token
            else "Use a fine-grained token for the ledger repository, with Contents and Pull requests set to "
                 "Read and write."))
        self.startup_note.configure(text=(
            "Windows starts a copy of the uploader from another folder. Turn this off and on again to start this "
            "copy instead." if self.controller.startup_elsewhere() else
            "Opens minimized when you sign in to Windows."))
        self.refresh_updates()

    def set_busy(self, label):
        self.busy = {"upload": "Uploading", "check github": "Checking GitHub", "check file": "Checking the file",
                     "save": "Saving settings", "forget": "Removing the token"}.get(label, label) if label else False
        self.root.configure(cursor=("starting" if os.name == "nt" else "watch") if label else "")
        self.refresh()

    def detect(self):
        location = self.location.get().strip()
        names = self.controller.accounts(location)
        self.account_box.configure(values=names, state="readonly" if len(names) > 1 else "disabled")
        if self.account.get() not in names:
            self.account.set(names[0] if len(names) == 1 else "")
        for widget in self.account_rows:
            if len(names) > 1:
                widget.grid()
            else:
                widget.grid_remove()
        if not location:
            text = "The World of Warcraft folder, or the SavedVariables\\CappedDKP.lua file itself."
        elif location.lower().endswith(".lua"):
            text = "Using this SavedVariables file." if Path(location).is_file() else \
                "That file does not exist yet: log in once with CappedDKP enabled, then log out."
        elif not Path(location).is_dir():
            text = "That folder does not exist."
        elif not names:
            text = "No CappedDKP data in this folder yet: log in once with the addon enabled, then log out."
        elif len(names) == 1:
            text = f"Found CappedDKP data for account {names[0]}."
        else:
            text = f"CappedDKP data found for {len(names)} accounts: choose yours below."
        self.found.configure(text=text)

    # Buttons ----------------------------------------------------------------------------------------
    def on_find(self):
        if "disabled" in self.find_button.state():
            return
        self.find_button.state(["disabled"])
        self.found.configure(text="Looking for SavedVariables in known local WoW installations\u2026")
        original, paths = self.location.get(), []

        def find():
            paths.extend(self.controller.discover())
            return True

        def done(ok):
            self.find_button.state(["!disabled"])
            if not ok:
                self.found.configure(text="Could not search for the file. See Activity, or use Browse.")
                return
            self.location_box.configure(values=[str(path) for path in paths])
            if self.location.get() != original:
                self.detect()
                return
            if len(paths) == 1 and not original.strip():
                self.location.set(str(paths[0]))
                self.detect()
            elif paths:
                self.found.configure(text=f"Found {len(paths)} saved file(s). Choose the full path in the box above; "
                                          "your current choice has not changed.")
            else:
                self.found.configure(text="No saved file found in known folders. Log out once with the addon "
                                          "enabled, then try again, or Browse to your custom WoW folder.")
        self.run("find file", find, user=False, after=done)

    def on_upload(self):
        self.run("upload", self.controller.upload)

    def on_check_github(self):
        self.run("check github", self.controller.check_github)

    def on_check_file(self):
        self.run("check file", self.controller.check_file)

    def on_publish(self):
        if not self.controller.guild_master_policy():
            self.run("publish page", self.controller.publish)
            return
        from tkinter import messagebox

        def reviewed(ok):
            result = self.controller.last_review
            if not ok or result is None:
                return
            if not result.publishable:
                messagebox.showinfo(APP_NAME, "\n".join(result.lines), parent=self.root)
                return
            text = "\n".join(line for line in result.lines if not line.lstrip().startswith("publish --authorize"))
            if messagebox.askokcancel(
                    APP_NAME, f"{text}\n\nPublish exactly this batch to the public page? Only you, the Guild "
                              "Master, can authorize this.", parent=self.root):
                self.run("publish page", lambda: self.controller.authorize(result.events, result.chain_head))
        self.run("review page", self.controller.review, after=reviewed)

    def on_save(self):
        form = {"location": self.location.get(), "account": self.account.get(), "repository": self.repository.get(),
                "token": self.token.get(), "base": self.base.get(), "branch": self.branch.get(),
                "ledgerPath": self.ledger_path.get(), "publicRepository": self.public_repository.get(),
                "publicBranch": self.public_branch.get(), "publicPath": self.public_path.get()}
        self.token.set("")

        def done(ok):
            if ok:
                values = self.controller.settings()
                self.location.set(values["location"])
                self.detect()
                self.show("overview")
        self.run("save", lambda: self.controller.save_settings(form), after=done)

    def on_forget(self):
        from tkinter import messagebox
        if messagebox.askyesno(APP_NAME, "Remove the GitHub token from Windows Credential Manager?\n\n"
                                         "Uploads stop until you paste a token again.", parent=self.root):
            self.run("forget", self.controller.forget_token)

    def on_expand(self):
        if self.expanded.get():
            self.advanced_rows.grid(row=1, column=0, sticky="ew")
        else:
            self.advanced_rows.grid_remove()

    def on_automatic(self):
        enabled = self.automatic.get()
        self.run("automatic", lambda: self.controller.set_automatic(enabled), user=False)

    def on_startup(self):
        enabled = self.startup.get()
        self.run("startup", lambda: self.controller.set_startup(enabled), user=False,
                 after=lambda ok: self.startup.set(self.controller.startup_enabled()))

    def on_keep_updated(self):
        enabled = self.keep_updated.get()
        self.run("updates", lambda: self.controller.set_auto_update(enabled), user=False)

    def on_check_updates(self):
        self.start_update(manual=True)

    def on_update(self):
        from tkinter import messagebox
        banner = self.controller.update_banner()
        if banner is None:
            return
        if banner.kind != "ready":
            self.start_update(install=True)
        elif not (self.pending and self.busy) or messagebox.askokcancel(
                APP_NAME, "An action is still running. Restart anyway?", parent=self.root):
            self.restart()

    def on_release_notes(self):
        banner = self.controller.update_banner()
        if banner is not None:
            webbrowser.open(banner.page)

    def on_open_pull(self):
        url = self.controller.pull_url()
        if url:
            webbrowser.open(url)

    def on_open_folder(self):
        self.controller.home.mkdir(parents=True, exist_ok=True)
        if os.name == "nt":
            os.startfile(self.controller.home)  # noqa: S606 - opens Explorer on the settings folder
        else:
            webbrowser.open(self.controller.home.as_uri())

    def on_browse(self):
        from tkinter import filedialog
        start = self.location.get().strip()
        folder = filedialog.askdirectory(parent=self.root, title="Choose the World of Warcraft folder",
                                         initialdir=start if start and Path(start).is_dir() else None)
        if folder:
            self.location.set(str(Path(folder)))
            self.detect()

    def on_close(self):
        from tkinter import messagebox
        if self.pending and self.busy:
            if not messagebox.askokcancel(APP_NAME, "An action is still running. Close anyway?", parent=self.root):
                return
        elif self.automatic.get() and self.controller.configured():
            if not messagebox.askokcancel(
                    APP_NAME, "Closing stops automatic uploads until you open the uploader again.\n\n"
                              "Minimize the window instead to keep uploading. Close anyway?", parent=self.root):
                return
        self.close()

    def close(self):
        self.jobs.put(None)
        self.progress.stop()
        for job in self.root.tk.splitlist(self.root.tk.call("after", "info")):
            self.root.after_cancel(job)  # pump, tick and follow must not fire into a destroyed window
        self.root.destroy()


class Offline:
    """Credential store and startup list stand-ins for --self-check, so it never reads or changes the real ones."""

    @staticmethod
    def read():
        return None

    @staticmethod
    def write(_token):
        raise ToolError("Not available during the self-check")

    @staticmethod
    def delete(*_args):
        return False

    @staticmethod
    def get(_name):
        return None

    @staticmethod
    def set(_name, _value):
        raise ToolError("Not available during the self-check")


def self_check(out=None):
    """Prove this Python can run the uploader: HTTPS with the Windows certificate store, Tk, and the whole window
    built once (hidden) on an empty settings folder. Used to verify the portable build."""
    out = out or sys.stdout
    try:
        import ssl
        import tkinter as tk
        authorities = len(ssl.create_default_context().get_ca_certs())
        if Path(__file__).with_name("addon").is_dir():
            replay = core.Companion.publication_replay({})
            if store.lua_rows(replay.addon, replay.lua, [], {"version": store.snapshot.DB_VERSION}) != []:
                raise ToolError("Bundled Lua replay returned unexpected empty-journal rows")
        with tempfile.TemporaryDirectory() as scratch:
            root = tk.Tk()
            root.withdraw()
            patchlevel = root.tk.call("info", "patchlevel")
            controller = Controller(Path(scratch), environ={}, credentials=Offline(), registry=Offline(),
                                    command="self-check", updater=updates.Updater(Path(scratch), version="0.0.0"))
            controller.discover = lambda: []  # the self-check never searches this PC's game data
            window = Window(root, controller)
            root.update()
            headline = window.headline.cget("text")
            window.close()
    except Exception as error:  # noqa: BLE001 - report any missing piece of the runtime
        print(f"failed: {type(error).__name__}: {error}", file=out)
        return 1
    if not authorities:
        print("failed: no trusted certificate authorities were found, so HTTPS to GitHub would fail", file=out)
        return 1
    if headline != "Finish setup":
        print(f"failed: the window showed {headline!r} on an empty settings folder", file=out)
        return 1
    print(f"ok: Python {platform.python_version()} {struct.calcsize('P') * 8}-bit, {ssl.OPENSSL_VERSION}, "
          f"Tk {patchlevel}, {authorities} trusted certificate authorities", file=out)
    return 0


def resolve_paths(args, environ=None):
    """Settings folder and startup command: %LOCALAPPDATA%\\CappedDKP normally; the portable folder's `data`
    folder and its launcher when started by the portable launcher (--portable)."""
    environ = os.environ if environ is None else environ
    if args.portable:
        folder = Path(args.portable).resolve()
        home = Path(args.home).resolve() if args.home else folder / "data"
        return {"home": home, "home_override": args.home, "command": portable_command(folder, args.home),
                "portable": folder}
    return {"home": Path(args.home) if args.home else core.default_home(environ), "home_override": args.home,
            "command": None, "portable": None}


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ToolError(message)


def main(argv=None):
    parser = Parser(description="CappedDKP Uploader window")
    parser.add_argument("--home", metavar="DIR", help="settings folder (default %LOCALAPPDATA%\\CappedDKP)")
    parser.add_argument("--minimized", action="store_true", help="start minimized (used at Windows sign-in)")
    parser.add_argument("--portable", metavar="DIR", help="the portable folder (set by its launcher)")
    parser.add_argument("--self-check", action="store_true", help="check this Python can run the uploader, then exit")
    try:
        import tkinter as tk
        from tkinter import messagebox
    except ImportError:
        print("This Python has no tkinter. Reinstall Python from python.org with 'tcl/tk and IDLE' ticked, "
              "or use capped_dkp_companion.py from a terminal.", file=sys.stderr)
        return 1
    make_dpi_aware()
    try:
        args = parser.parse_args(sys.argv[1:] if argv is None else argv)
    except ToolError as error:
        args, problem = None, str(error)
    else:
        problem = None
    if args is not None and args.self_check:
        return self_check()
    root = tk.Tk()
    controller = None
    if args is not None:
        try:
            paths = resolve_paths(args)
            updater = None
            if paths["portable"] and updates.current_version(paths["portable"]):
                try:
                    updater = updates.Updater(paths["portable"])
                except ToolError:
                    updater = None  # an uploader that cannot update itself is still an uploader
            controller = Controller(paths["home"], home_override=paths["home_override"], command=paths["command"],
                                    portable=paths["portable"], updater=updater)
            controller.claim()
        except ToolError as error:
            problem = str(error)
    if problem:
        root.withdraw()
        messagebox.showinfo(APP_NAME, problem, parent=root)
        root.destroy()
        return 1
    try:
        Window(root, controller, args.minimized)
        root.mainloop()
    finally:
        controller.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
