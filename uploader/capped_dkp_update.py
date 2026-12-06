# SPDX-License-Identifier: Apache-2.0
"""Original self-update for the portable uploader (standard library only).

A new build is published as a GitHub release of the public repository: the portable zip plus its manifest. The
uploader looks for a newer release, downloads the zip, checks it against the manifest's SHA-256 and sizes, unpacks
it into update\\staging (never touching data\\, where the settings live), runs the new build's own self-check with
its own bundled Python and, only if that passes, moves it to update\\ready. The launcher swaps the folders in at
the next start (and rolls back if that fails), so a running program is never overwritten.

Updates are as trusted as write access to the release repository: the download is protected by HTTPS and the
manifest's hashes, not by a signature. No token is ever sent; only github.com and its download hosts are contacted.
"""

import hashlib
import http.client
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from typing import NamedTuple

_TOOLS = str(Path(__file__).resolve().parent)
if _TOOLS not in sys.path:
    sys.path.insert(0, _TOOLS)

from capped_dkp_ledger import ToolError, indented, write_atomic  # noqa: E402

REPOSITORY = "Dfintz/PeonsWithBenefits"
API = "https://api.github.com"
USER_AGENT = "CappedDKP-Uploader-Updater/1.0"
API_VERSION = "2022-11-28"
HOSTS = ("api.github.com", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com",
         "github-releases.githubusercontent.com")
PROTOCOL = 1  # the newest manifest "updateProtocol" this code knows how to install
CHECK_SECONDS = 6 * 3600
RETRY_SECONDS = 24 * 3600  # a version that failed to install is tried again this much later
SOON_SECONDS = 30 * 60  # when GitHub could not be reached
TIMEOUT_SECONDS = 30
MAX_RELEASES_BYTES = 2 * 1024 * 1024
MAX_MANIFEST_BYTES = 2 * 1024 * 1024
MAX_ZIP_BYTES = 120 * 1024 * 1024
MAX_UNPACKED_BYTES = 300 * 1024 * 1024
MAX_ENTRIES = 5000
MAX_PATH_CHARS = 200
SELF_CHECK_SECONDS = 180
SPARE_BYTES = 64 * 1024 * 1024
VERSION_FILE = "version.json"
BUILD_FORMAT = "capped-dkp-uploader-build"
MANIFEST_FORMAT = "capped-dkp-uploader-portable"
LAUNCHER = "CappedDKP Uploader.exe"
# The only top-level entries an update may bring. data\ (settings) and update\ are never part of one.
TOP_LEVEL = (LAUNCHER, "app", "runtime", "README.txt", "LICENSE.txt", "THIRD-PARTY-NOTICES.txt")
REQUIRED = (LAUNCHER, "app/capped_dkp_uploader.py", "app/" + VERSION_FILE, "runtime/python.exe",
            "runtime/pythonw.exe")
ASSET = re.compile(r"CappedDKP-Uploader-(\d{1,6}(?:\.\d{1,6}){0,3})-win64(\.zip|-manifest\.json)")
VERSION = re.compile(r"\d{1,6}(?:\.\d{1,6}){0,3}")
SHA256 = re.compile(r"[0-9a-f]{64}")
RESERVED = {"CON", "PRN", "AUX", "NUL", *(f"COM{n}" for n in range(1, 10)), *(f"LPT{n}" for n in range(1, 10))}
RESULTS = ("applied", "failed", "broken")


class UpdateError(ToolError):
    """An update step failed. transient: GitHub could not be reached (try again soon, stay quiet); manual: this
    version cannot be installed by this uploader and must be downloaded by hand."""

    def __init__(self, message, transient=False, manual=False):
        super().__init__(message)
        self.transient, self.manual = transient, manual


class Release(NamedTuple):
    version: str
    page: str
    zip_name: str
    zip_url: str
    zip_bytes: int
    manifest_url: str
    manifest_bytes: int
    digest: str


class Outcome(NamedTuple):
    """kind: current, available, ready, failed, unreachable or idle. changed: worth telling the user (once)."""
    kind: str
    version: str = ""
    message: str = ""
    changed: bool = False
    page: str = ""
    manual: bool = False


# Versions and names -----------------------------------------------------------------------------------------------
def parse_version(text) -> tuple:
    text = str(text).strip()
    if not VERSION.fullmatch(text):
        raise UpdateError(f"{text[:40]!r} is not a version number")
    parts = [int(part) for part in text.split(".")]
    return tuple(parts + [0] * (4 - len(parts)))


def current_version(root):
    """The version of the build in this portable folder, or None for a source checkout (which does not update)."""
    try:
        document = json.loads((Path(root) / "app" / VERSION_FILE).read_text(encoding="utf-8"))
        if isinstance(document, dict) and document.get("format") == BUILD_FORMAT:
            version = str(document.get("version", ""))
            parse_version(version)
            return version
    except (OSError, ValueError, UpdateError):
        pass
    return None


def safe_parts(path: str) -> tuple:
    """The parts of a relative path inside the folder, or UpdateError for anything Windows could misplace."""
    parts = path.split("/") if isinstance(path, str) else []
    bad = (not parts or len(path) > MAX_PATH_CHARS or path.startswith("/") or ":" in path or "\\" in path)
    for part in parts:
        bad = bad or part in ("", ".", "..") or part != part.rstrip(" .") \
            or part.split(".")[0].rstrip(" ").upper() in RESERVED \
            or any(ord(char) < 32 or char in '<>"|?*' for char in part)
    if bad:
        raise UpdateError(f"The update contains an unsafe file name ({str(path)[:80]!r})")
    return tuple(parts)


# Talking to GitHub ------------------------------------------------------------------------------------------------
class SafeRedirect(urllib.request.HTTPRedirectHandler):
    """Follows redirects only to https on GitHub's own hosts."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        url = urllib.parse.urlsplit(newurl)
        if url.scheme != "https" or url.hostname not in HOSTS or url.port not in (None, 443):
            raise urllib.error.URLError("redirected away from GitHub's servers")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def default_opener():
    return urllib.request.build_opener(SafeRedirect)


def fetch(opener, url, accept, limit, consume):
    """Open url (never with credentials) and hand the response to consume(answer); network trouble becomes a
    transient UpdateError."""
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or parts.hostname not in HOSTS or parts.port not in (None, 443):
        raise UpdateError("The update address is not on GitHub", manual=True)
    request = urllib.request.Request(url, headers={"Accept": accept, "User-Agent": USER_AGENT,
                                                   "X-GitHub-Api-Version": API_VERSION})
    try:
        with opener.open(request, timeout=TIMEOUT_SECONDS) as answer:
            return consume(answer)
    except urllib.error.HTTPError as error:
        headers = error.headers or {}
        if error.code == 429 or (error.code == 403 and (str(headers.get("x-ratelimit-remaining", "")) == "0"
                                                        or headers.get("retry-after"))):
            raise UpdateError("GitHub's limit for anonymous requests was reached; the uploader tries again later.",
                              transient=True) from None
        raise UpdateError(f"GitHub answered HTTP {error.code} while checking for updates.", transient=True) from None
    except (OSError, http.client.HTTPException, ValueError) as error:
        reason = getattr(error, "reason", None) or error
        raise UpdateError(f"Could not reach GitHub to look for an update ({str(reason)[:100]}).",
                          transient=True) from None


def read_limited(answer, limit):
    body = answer.read(limit + 1)
    if len(body) > limit:
        raise UpdateError("GitHub sent more data than expected; the update was ignored.")
    return body


def json_from(opener, url, limit):
    body = fetch(opener, url, "application/vnd.github+json", limit, lambda answer: read_limited(answer, limit))
    try:
        return json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeError, RecursionError):
        raise UpdateError("GitHub sent an answer the uploader could not read.", transient=True) from None


def release_page(page, repository=REPOSITORY) -> str:
    """The release page to open for a version: `page` if it really is one of the repository's, else the list."""
    base = f"https://github.com/{repository}/releases"
    if isinstance(page, str) and (page.lower() == base.lower() or page.lower().startswith(base.lower() + "/")) \
            and not any(char.isspace() or ord(char) < 32 for char in page):
        return page
    return base


def find_release(opener, repository=REPOSITORY):
    """The newest published (not draft, not pre-release) release that has both the portable zip and its manifest
    for the same version, or None."""
    owner, name = repository.split("/", 1)
    quoted = f"{urllib.parse.quote(owner)}/{urllib.parse.quote(name)}"
    releases = json_from(opener, f"{API}/repos/{quoted}/releases?per_page=30", MAX_RELEASES_BYTES)
    if not isinstance(releases, list):
        raise UpdateError("GitHub sent an answer the uploader could not read.", transient=True)
    prefix = f"https://github.com/{repository}/releases/download/".lower()
    best = None
    for release in releases:
        if not isinstance(release, dict) or release.get("draft") or release.get("prerelease"):
            continue
        found = {}
        for asset in release.get("assets") or ():
            if not isinstance(asset, dict) or asset.get("state") not in (None, "uploaded"):
                continue
            match = ASSET.fullmatch(str(asset.get("name", "")))
            url, size = asset.get("browser_download_url"), asset.get("size")
            if not match or not isinstance(url, str) or not url.lower().startswith(prefix) \
                    or not isinstance(size, int) or isinstance(size, bool) or size <= 0:
                continue
            digest = str(asset.get("digest") or "").lower()
            digest = digest[7:] if digest.startswith("sha256:") and SHA256.fullmatch(digest[7:]) else ""
            found.setdefault(match.group(1), {})[match.group(2)] = (asset["name"], url, size, digest)
        for version, files in found.items():
            if ".zip" not in files or "-manifest.json" not in files:
                continue
            number = parse_version(version)
            if best is not None and number <= best[0]:
                continue
            zip_name, zip_url, zip_size, digest = files[".zip"]
            _, manifest_url, manifest_size, _ = files["-manifest.json"]
            best = (number, Release(version, release_page(release.get("html_url"), repository), zip_name, zip_url,
                                    zip_size, manifest_url, manifest_size, digest))
    return best[1] if best else None


def download(opener, url, target: Path, limit: int):
    """Stream url into target while hashing it; returns (sha256 hex, byte count)."""
    def unwritable(error):
        return UpdateError(f"The update could not be written to the uploader folder ({error.strerror or error}).")

    def save(answer):
        digest, count = hashlib.sha256(), 0
        try:
            out = open(target, "wb")
        except OSError as error:
            raise unwritable(error) from None
        with out:
            while True:
                block = answer.read(1 << 20)
                if not block:
                    return digest.hexdigest(), count
                count += len(block)
                if count > limit:
                    raise UpdateError("The download is larger than expected; the update was ignored.")
                digest.update(block)
                try:
                    out.write(block)
                except OSError as error:
                    raise unwritable(error) from None
    return fetch(opener, url, "application/octet-stream", limit, save)


# Checking what was downloaded -------------------------------------------------------------------------------------
def check_manifest(document, release: Release) -> dict:
    """The manifest's file list as {path: (bytes, sha256)}; raises UpdateError when it does not describe this
    release or this uploader cannot install it."""
    if not isinstance(document, dict) or document.get("format") != MANIFEST_FORMAT:
        raise UpdateError("The update's manifest is not a portable uploader manifest.")
    if document.get("version") != release.version or document.get("zip") != release.zip_name:
        raise UpdateError("The update's manifest does not match its release.")
    protocol = document.get("updateProtocol", 1)
    if not isinstance(protocol, int) or isinstance(protocol, bool) or protocol < 1:
        raise UpdateError("The update's manifest is not valid.")
    if protocol > PROTOCOL:
        raise UpdateError(f"Version {release.version} needs a newer updater than this one: download it from the "
                          "release page and copy your data folder into it.", manual=True)
    size, digest = document.get("zipBytes"), document.get("zipSha256")
    if not isinstance(size, int) or isinstance(size, bool) or not 0 < size <= MAX_ZIP_BYTES \
            or not isinstance(digest, str) or not SHA256.fullmatch(digest):
        raise UpdateError("The update's manifest is not valid.")
    if size != release.zip_bytes or (release.digest and release.digest != digest):
        raise UpdateError("The update's manifest does not match its download.")
    files, seen = {}, set()
    entries = document.get("files")
    if not isinstance(entries, list) or not 0 < len(entries) <= MAX_ENTRIES:
        raise UpdateError("The update's manifest is not valid.")
    for entry in entries:
        path = entry.get("path") if isinstance(entry, dict) else None
        safe_parts(path)
        count, sha = entry.get("bytes"), entry.get("sha256")
        if not isinstance(count, int) or isinstance(count, bool) or count < 0 or count > MAX_UNPACKED_BYTES \
                or not isinstance(sha, str) or not SHA256.fullmatch(sha) or path.lower() in seen:
            raise UpdateError("The update's manifest is not valid.")
        seen.add(path.lower())
        if path.split("/")[0] != "data":
            files[path] = (count, sha)
    missing = [path for path in REQUIRED if path not in files]
    if missing:
        raise UpdateError(f"The update is incomplete: {missing[0]} is missing.")
    if any(path.split("/")[0] not in TOP_LEVEL for path in files):
        raise UpdateError("The update contains a folder this uploader does not install.")
    if sum(count for count, _ in files.values()) > MAX_UNPACKED_BYTES:
        raise UpdateError("The update is larger than expected; it was ignored.")
    return files


def extract(zip_path: Path, files: dict, top: str, staging: Path) -> None:
    """Unpack the zip's files into staging, checking each against the manifest. Anything outside the top folder,
    unsafe, unlisted, or not matching its size and SHA-256 aborts the update. data\\ entries are skipped."""
    try:
        archive = zipfile.ZipFile(zip_path)
    except (zipfile.BadZipFile, OSError) as error:
        raise UpdateError(f"The downloaded file is not a valid zip ({error})") from None
    seen, done = set(), set()
    with archive:
        infos = archive.infolist()
        if len(infos) > MAX_ENTRIES + 100:
            raise UpdateError("The update has more files than expected; it was ignored.")
        for info in infos:
            name = info.filename
            if not name.startswith(top + "/"):
                raise UpdateError(f"The update contains a file outside its folder ({name[:80]!r})")
            rest = name[len(top) + 1:]
            if not rest:
                continue
            if info.is_dir():
                safe_parts(rest.rstrip("/"))
                continue
            parts = safe_parts(rest)
            if rest.lower() in seen:
                raise UpdateError(f"The update lists {rest} twice.")
            seen.add(rest.lower())
            if parts[0] == "data":
                continue
            if info.flag_bits & 0x1 or stat.S_ISLNK(info.external_attr >> 16):
                raise UpdateError(f"The update contains a link or encrypted file ({rest[:80]!r}).")
            expected = files.get(rest)
            if expected is None or expected[0] != info.file_size:
                raise UpdateError(f"The update contains a file its manifest does not list ({rest[:80]!r}).")
            destination = staging.joinpath(*parts)
            destination.parent.mkdir(parents=True, exist_ok=True)
            digest, count = hashlib.sha256(), 0
            with archive.open(info) as source, open(destination, "wb") as out:
                while True:
                    block = source.read(1 << 20)
                    if not block:
                        break
                    count += len(block)
                    if count > expected[0]:
                        break
                    digest.update(block)
                    out.write(block)
            if count != expected[0] or digest.hexdigest() != expected[1]:
                raise UpdateError(f"{rest} in the update does not match its checksum.")
            done.add(rest)
    absent = sorted(set(files) - done)
    if absent:
        raise UpdateError(f"The update is incomplete: {absent[0]} is missing from the zip.")


def clean_environment():
    """What the new build's self-check runs with: no Python or Tcl settings, Windows on PATH."""
    environ = {key: value for key, value in os.environ.items()
               if not key.upper().startswith(("PYTHON", "TCL_", "TK_", "VIRTUAL_ENV"))}
    system = os.environ.get("SystemRoot", r"C:\Windows")
    environ["PATH"] = os.pathsep.join([str(Path(system) / "System32"), system])
    return environ


def self_check(staging: Path, timeout=SELF_CHECK_SECONDS) -> None:
    """Run the staged build's own Python on its own self-check; UpdateError unless it prints ok."""
    python, script = staging / "runtime" / "python.exe", staging / "app" / "capped_dkp_uploader.py"
    try:
        with tempfile.TemporaryDirectory() as elsewhere:
            result = subprocess.run([str(python), "-B", str(script), "--self-check"], capture_output=True,
                                    text=True, errors="replace", env=clean_environment(), cwd=elsewhere,
                                    timeout=timeout, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except subprocess.TimeoutExpired:
        raise UpdateError("The new version did not finish its start-up check in time.") from None
    except OSError as error:
        raise UpdateError(f"The new version could not be started ({error.strerror or error}).") from None
    line = (result.stdout.strip().splitlines() or [""])[-1]
    if result.returncode or not line.startswith("ok:"):
        detail = " ".join((result.stdout + result.stderr).split())[-200:]
        raise UpdateError(f"The new version failed its start-up check: {detail}")


def clear(path: Path):
    shutil.rmtree(path, ignore_errors=True)
    if path.exists():
        raise UpdateError(f"Could not remove {path.name} from the update folder; close anything that uses it.")


# The updater ------------------------------------------------------------------------------------------------------
class Updater:
    """Looks for, downloads and stages updates for the portable folder `root`. `opener` and `verify` are
    replaceable for tests; `say` receives progress lines."""

    def __init__(self, root, version=None, repository=REPOSITORY, opener=None, clock=time.time, verify=None,
                 say=None):
        self.root, self.folder = Path(root), Path(root) / "update"
        self.version = version or current_version(root)
        if not self.version:
            raise UpdateError("This is not a portable build, so it cannot update itself.")
        self.repository, self.opener = repository, opener or default_opener()
        self.clock, self.verify, self.say = clock, verify or self_check, say or (lambda _line: None)

    # State ------------------------------------------------------------------------------------------
    def load(self) -> dict:
        try:
            document = json.loads((self.folder / "state.json").read_text(encoding="utf-8"))
        except (OSError, ValueError, UnicodeError):
            return {}
        return document if isinstance(document, dict) else {}

    def save(self, state: dict):
        try:
            write_atomic(self.folder / "state.json", indented(state), durable=False)
        except OSError:
            pass  # bookkeeping only: a failed write just means one more check later

    def wait(self) -> float:
        """Seconds until the next check is due."""
        checked = self.load().get("checked")
        if not isinstance(checked, (int, float)):
            return 0
        return max(0.0, CHECK_SECONDS - (self.clock() - checked))

    def newer(self, version) -> bool:
        try:
            return parse_version(version) > parse_version(self.version)
        except UpdateError:
            return False

    def pending(self):
        """The version waiting in update\\ready for the next start, or None (a leftover that does not belong to
        this build is removed)."""
        ready = self.folder / "ready"
        try:
            lines = (ready / "update.txt").read_text(encoding="utf-8").splitlines()
        except (OSError, UnicodeError):
            lines = []
        if len(lines) >= 2 and self.newer(lines[0].strip()) and lines[1].strip() == self.version:
            return lines[0].strip()
        if ready.exists():
            shutil.rmtree(ready, ignore_errors=True)
        return None

    def result(self):
        """What the launcher did at the last start: (kind, version, message), or None."""
        try:
            text = (self.folder / "result.txt").read_bytes()[:4096].decode("utf-8-sig")
        except (OSError, UnicodeError):
            return None
        lines = text.splitlines()
        if len(lines) < 2 or lines[0].strip() not in RESULTS:
            return None
        return lines[0].strip(), lines[1].strip(), "\n".join(lines[2:]).strip()

    def acknowledge(self):
        try:
            (self.folder / "result.txt").unlink()
        except OSError:
            pass

    def note_failure(self, version, reason, manual=False):
        state = self.load()
        state["failed"] = {"version": version, "at": self.clock(), "reason": reason, "manual": manual}
        self.save(state)

    # The check --------------------------------------------------------------------------------------
    def report(self, state: dict) -> Outcome:
        available = state.get("available")
        if not isinstance(available, dict) or not self.newer(available.get("version", "")):
            return Outcome("current", self.version, "The uploader is up to date.")
        version, page = available["version"], str(available.get("page", ""))
        failed = state.get("failed")
        if isinstance(failed, dict) and failed.get("version") == version:
            return Outcome("failed", version, str(failed.get("reason", "")), False, page, bool(failed.get("manual")))
        return Outcome("available", version, f"Version {version} is available.", False, page)

    def run(self, stage=True, force=False) -> Outcome:
        """One check. stage=True also downloads and prepares a newer version; force=True ignores the check
        interval and the wait after a failed install."""
        ready = self.pending()
        if ready:
            return Outcome("ready", ready, f"Version {ready} is ready and installs the next time the uploader "
                                           "starts. Your settings are kept.")
        state, now = self.load(), self.clock()
        checked = state.get("checked")
        due = force or not isinstance(checked, (int, float)) or now - checked >= CHECK_SECONDS
        if not due:
            return self.report(state)
        try:
            release = find_release(self.opener, self.repository)
        except UpdateError as error:
            return self.unreachable(state, error, now)
        state["checked"] = now
        if release is None or not self.newer(release.version):
            state.pop("available", None)
            state.pop("failed", None)
            self.save(state)
            return Outcome("current", self.version, "The uploader is up to date.")
        before = (state.get("available") or {}).get("version") if isinstance(state.get("available"), dict) else None
        state["available"] = {"version": release.version, "page": release.page}
        failed = state.get("failed")
        if isinstance(failed, dict) and failed.get("version") != release.version:
            state.pop("failed")
            failed = None
        if not stage:
            self.save(state)
            outcome = self.report(state)
            return outcome._replace(changed=before != release.version)
        if failed and not force and isinstance(failed.get("at"), (int, float)) and now - failed["at"] < RETRY_SECONDS:
            self.save(state)
            return self.report(state)
        try:
            self.stage(release)
        except UpdateError as error:
            if error.transient:
                return self.unreachable(state, error, now)
            state["failed"] = {"version": release.version, "at": now, "reason": str(error), "manual": error.manual}
            self.save(state)
            return Outcome("failed", release.version, str(error), True, release.page, error.manual)
        state.pop("failed", None)
        state.pop("available", None)
        self.save(state)
        return Outcome("ready", release.version, f"Version {release.version} is downloaded and installs the next "
                                                 "time the uploader starts. Your settings are kept.", True,
                       release.page)

    def unreachable(self, state, error, now) -> Outcome:
        state["checked"] = now - CHECK_SECONDS + SOON_SECONDS
        self.save(state)
        return Outcome("unreachable", "", str(error))

    # Staging ----------------------------------------------------------------------------------------
    def stage(self, release: Release):
        try:
            self.prepare(release)
        except OSError as error:
            raise UpdateError(f"The update could not be written to the uploader folder "
                              f"({error.strerror or error}).") from None

    def prepare(self, release: Release):
        folder = self.folder
        folder.mkdir(parents=True, exist_ok=True)
        download_folder, staging, ready = folder / "download", folder / "staging", folder / "ready"
        for old in (download_folder, staging):
            clear(old)
        if release.zip_bytes > MAX_ZIP_BYTES or release.manifest_bytes > MAX_MANIFEST_BYTES:
            raise UpdateError("The update is larger than expected; it was ignored.")
        manifest = fetch(self.opener, release.manifest_url, "application/octet-stream", MAX_MANIFEST_BYTES,
                         lambda answer: read_limited(answer, MAX_MANIFEST_BYTES))
        try:
            document = json.loads(manifest.decode("utf-8-sig"))
        except (ValueError, UnicodeError, RecursionError):
            raise UpdateError("The update's manifest could not be read.") from None
        files = check_manifest(document, release)
        unpacked = sum(count for count, _ in files.values())
        if shutil.disk_usage(self.root).free < unpacked + release.zip_bytes + SPARE_BYTES:
            raise UpdateError("There is not enough free disk space to download the update.")
        try:
            download_folder.mkdir()
            archive = download_folder / (release.zip_name + ".part")
            self.say(f"Downloading uploader {release.version} ({release.zip_bytes / 1048576:.0f} MB)\u2026")
            digest, count = download(self.opener, release.zip_url, archive, MAX_ZIP_BYTES)
            if count != document["zipBytes"] or digest != document["zipSha256"]:
                raise UpdateError("The download does not match the checksum in its manifest; it was discarded.")
            staging.mkdir()
            extract(archive, files, release.zip_name[:-len(".zip")], staging)
            build = current_version(staging)
            if build != release.version:
                raise UpdateError("The update does not report the version it was published as.")
            self.say(f"Checking uploader {release.version} before installing it\u2026")
            self.verify(staging)
            (staging / "update.txt").write_text(f"{release.version}\n{self.version}\n", encoding="utf-8")
            clear(ready)
            os.replace(staging, ready)
        finally:
            shutil.rmtree(download_folder, ignore_errors=True)
            shutil.rmtree(staging, ignore_errors=True)
