# SPDX-License-Identifier: Apache-2.0
"""Publish approved private ledger projections from an officer's PC, without Git or private Actions."""

import tempfile
from pathlib import Path

import capped_dkp_ci as ci
import capped_dkp_github as gh
import capped_dkp_ledger as store
import capped_dkp_publish as public
from capped_dkp_ledger import IntegrityError, RemoteError, ToolError

MAX_REVISIONS = 500
FILES = (store.JOURNAL, store.ROWS, store.MANIFEST)


class RemoteHistory:
    """Read-only Git adapter for the existing approval gate, pinned to immutable commit IDs."""

    def __init__(self, github, folder):
        self.github, self.folder = github, folder
        self.commits, self.listings = {}, {}

    def commit(self, sha):
        if sha not in self.commits:
            self.commits[sha] = self.github.commit(sha)
        return self.commits[sha]

    def first_parent(self, sha):
        parents = self.commit(sha)["parents"]
        return parents[0] if parents else None

    def blob(self, revision, path):
        return self.github.file_at(path, revision)

    def listing(self, sha):
        if sha is None:
            return {}
        if sha not in self.listings:
            self.listings[sha] = self.github.listing(self.folder, sha) or {}
        return self.listings[sha]

    def revisions(self, tip):
        result, sha = [], tip
        while sha:
            if len(result) >= MAX_REVISIONS:
                raise IntegrityError(f"Approval history exceeds {MAX_REVISIONS} commits; nothing was published")
            result.append(sha)
            sha = self.first_parent(sha)
        return reversed(result)

    def ledger(self, sha, download):
        listing = self.listing(sha)
        if not listing:
            return None
        if any(listing.get(name, {}).get("type") != "file" for name in FILES):
            raise IntegrityError(f"The private ledger at {sha[:12]} is incomplete; nothing was published")
        with tempfile.TemporaryDirectory(prefix="cdkp-approved-") as folder:
            for name in FILES:
                content = download(self.github, f"{self.folder}/{name}", sha, listing[name]["sha"])
                Path(folder, name).write_bytes(content)
            return store.load_ledger(folder)

    def approved_ledger(self, tip, branch, replay, download):
        if not replay.enabled:
            raise ToolError("Public publishing requires a local Lua 5.1 addon replay; configure replay first")
        previous, previous_listing = None, {}
        for sha in self.revisions(tip):
            listing = self.listing(sha)
            if listing == previous_listing:
                continue
            current = self.ledger(sha, download)
            if current is None:
                raise IntegrityError("Private history deletes the ledger; nothing was published")
            ci.gate_commit(self, self.github, sha, branch)
            if previous is not None:
                store.check_extends(previous, current)
            store.check_replay(current, replay)
            previous, previous_listing = current, listing
        if previous is None:
            raise ToolError("No recorded ledger on the private base branch yet; a reference manifest is not DKP")
        return previous


def destination(config):
    repository = gh.check_repository(config["publicRepository"])
    if repository.lower() == config["repository"].lower():
        raise ToolError("The public repository must differ from the private ledger repository")
    branch = gh.check_branch(config.get("publicBranch") or "main", "public branch")
    folder = gh.check_path(config.get("publicPath") or "data", "public data folder")
    return repository, branch, folder


def publish(companion, config, state, *, force=False, dry_run=False):
    repository, branch, folder = destination(config)
    scope = [config["repository"].lower(), config["base"], config["ledgerPath"],
             repository.lower(), branch, folder]
    with companion.github(config) as private, gh.GitHub(companion.token(), repository, companion.opener) as target:
        source_tip, target_tip = private.branch(config["base"]), target.branch(branch)
        if source_tip is None or target_tip is None:
            raise RemoteError("The private base or public destination branch does not exist")
        receipt = state.get("publication") or {}
        if not force and receipt.get("scope") == scope and receipt.get("source") == source_tip["sha"] \
                and receipt.get("target") == target_tip["sha"]:
            if state.pop("publicationError", None):
                companion.save("state.json", state)
                return True
            return False
        history = RemoteHistory(private, config["ledgerPath"])
        if not history.listing(source_tip["sha"]):
            raise ToolError("No recorded ledger on the private base branch yet; a reference manifest is not DKP")
        ledger = history.approved_ledger(source_tip["sha"], config["base"], companion.publication_replay(config),
                                         companion.download)
        standings, events, _ = public.public_documents(ledger)
        public.check_public(standings, events)
        files = {"standings.json": store.indented(standings),
                 "history.json": (store.canonical(events) + "\n").encode("ascii")}
        current = target.listing(folder, target_tip["sha"]) or {}
        if any(name in current for name in files):
            if any(current.get(name, {}).get("type") != "file" for name in files):
                raise IntegrityError("Public data is incomplete; restore it before publishing")
            old = target.file_at(f"{folder}/history.json", target_tip["sha"])
            if old is None or gh.blob_sha(old) != current["history.json"]["sha"]:
                raise RemoteError("The public history response did not match its pinned blob")
            count, chain = ci.history_marker(old, "The public history")
            if count > ledger.count or ledger.heads[count] != chain:
                raise IntegrityError("Public history is newer or divergent; nothing was pushed")
        entries = [(name, content) for name, content in files.items()
                   if current.get(name, {}).get("sha") != gh.blob_sha(content)]
        if dry_run:
            companion.say(f"Dry run: approved event {ledger.count}; would update {len(entries)} public files "
                          f"in {repository}@{branch}. Nothing was written.")
            return True
        # A concurrent private merge must be checked on the next attempt, not silently published here.
        if private.branch_head(config["base"]) != source_tip["sha"]:
            raise RemoteError("The private base changed during validation; retry publication")
        target_sha = target_tip["sha"]
        if entries:
            tree = target.create_tree([target.file_entry(f"{folder}/{name}", data) for name, data in entries],
                                      target_tip["tree"])
            target_sha = target.create_commit(
                f"Publish DKP standings through event {ledger.count}\n\nChain head {ledger.heads[-1]}\n",
                tree, [target_tip["sha"]])
            target.move_branch(branch, target_sha, exists=True, force=False)
        state["publication"] = {"scope": scope, "source": source_tip["sha"], "target": target_sha,
                                "events": ledger.count, "chainHead": ledger.heads[-1],
                                "publishedAt": int(companion.clock())}
        state.pop("publicationError", None)
        companion.save("state.json", state)
        companion.say(f"Public data {'pushed' if entries else 'already current'}: {repository}@{branch}, "
                      f"event {ledger.count}. GitHub Pages deployment is handled by the public repository.")
        return True
