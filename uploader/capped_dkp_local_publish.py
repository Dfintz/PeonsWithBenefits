# SPDX-License-Identifier: Apache-2.0
"""Publish approved private ledger projections from an officer's PC, without Git or private Actions."""

import tempfile
from pathlib import Path
from typing import NamedTuple

import capped_dkp_ci as ci
import capped_dkp_github as gh
import capped_dkp_ledger as store
import capped_dkp_publish as public
from capped_dkp_ledger import IntegrityError, RemoteError, ToolError

MAX_REVISIONS = 500
FILES = (store.JOURNAL, store.ROWS, store.MANIFEST)
INDEPENDENT, GUILD_MASTER = "independent", "guild-master"
POLICIES = (INDEPENDENT, GUILD_MASTER)
NEEDS_POLICY = ("Reviewing and authorizing belong to the Guild Master publication policy; choose it with "
                "setup --publication-policy guild-master --guild-master GITHUB_USERNAME first")


class ReviewPending(ToolError):
    """Not a failure: merged events wait for the Guild Master's explicit review before they go public."""

    def __init__(self, events, chain_head, first):
        self.events, self.chain_head, self.first = events, chain_head, first
        super().__init__(
            f"Waiting for the Guild Master's review: events {first}-{events} are merged but not public. Run "
            f"publish --review, then publish --authorize --events {events} --chain-head {chain_head}.")


class Review(NamedTuple):
    events: int
    chain_head: str
    publishable: bool
    lines: list


class Plan(NamedTuple):
    ledger: object
    entries: list
    public_count: int
    merges: list
    reviewer: object


def resolve_policy(config):
    """The configured publication policy as (policy, Guild Master GitHub login), refusing anything unclear.

    The Guild Master policy is an explicit opt-in. A missing, misspelled or half-configured policy is an
    error: it never falls back to another policy and never takes the name from a typed WoW character.
    """
    policy, master = config.get("publicationPolicy", INDEPENDENT), config.get("guildMaster")
    if not isinstance(policy, str) or policy not in POLICIES:
        raise ToolError("Unknown publication policy in the companion settings; use setup --publication-policy "
                        f"{INDEPENDENT} or {GUILD_MASTER}")
    if policy == INDEPENDENT:
        if master is not None:
            raise ToolError("The companion settings name a Guild Master but the publication policy is "
                            f"{INDEPENDENT}; --guild-master is only for the {GUILD_MASTER} policy")
        return INDEPENDENT, None
    if not isinstance(master, str) or not ci.LOGIN.fullmatch(master):
        raise ToolError("The Guild Master publication policy needs the GitHub username of the Guild Master "
                        "(letters, digits and single hyphens, no spaces); a WoW character name is not one")
    return GUILD_MASTER, master


def choose_policy(previous, policy, login):
    """The publicationPolicy/guildMaster settings a setup command asks for; {} means the default policy."""
    if policy is None and login is None:
        keys = {key: previous[key] for key in ("publicationPolicy", "guildMaster") if key in previous}
    elif policy is None:
        if previous.get("publicationPolicy") != GUILD_MASTER:
            raise ToolError(f"Give --publication-policy {GUILD_MASTER} together with --guild-master")
        keys = {"publicationPolicy": GUILD_MASTER, "guildMaster": login.strip()}
    else:
        keys = {"publicationPolicy": policy}
        if login is not None:
            keys["guildMaster"] = login.strip()
        elif policy == GUILD_MASTER and "guildMaster" in previous:
            keys["guildMaster"] = previous["guildMaster"]
    return keys if resolve_policy(keys)[0] == GUILD_MASTER else {}


def authenticate(github, master):
    """The signed-in GitHub login, which must be the configured Guild Master; nothing else can stand in."""
    login = github.login()
    if login.lower() != master.lower():
        raise ToolError(f"This token belongs to {login}, who is not the Guild Master ({master}); only the Guild "
                        "Master's own GitHub account can review or authorize public data")
    return login


def reviewed(state, scope, events, chain_head):
    review = state.get("publicationReview")
    return isinstance(review, dict) and review.get("scope") == scope and review.get("events") == events \
        and review.get("chainHead") == chain_head


class RemoteHistory:
    """Read-only Git adapter for the existing approval gate, pinned to immutable commit IDs."""

    def __init__(self, github, folder, policy=INDEPENDENT):
        self.github, self.folder, self.policy = github, folder, policy
        self.commits, self.listings, self.merges = {}, {}, []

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
            if self.policy == GUILD_MASTER:
                number, author = ci.gate_merge(self.github, sha, branch)
                self.merges.append({"number": number, "author": author,
                                    "first": previous.count + 1 if previous is not None else 1,
                                    "last": current.count})
            else:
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


def scope_of(config, policy, master, repository, branch, folder):
    """What a receipt is valid for; a different policy or Guild Master never reuses another one's receipt."""
    scope = [config["repository"].lower(), config["base"], config["ledgerPath"],
             repository.lower(), branch, folder]
    return scope + [GUILD_MASTER, master.lower()] if policy == GUILD_MASTER else scope


def plan_publication(companion, config, private, target, source_tip, target_tip, folder, policy, master):
    """Validate the private history and work out what the public repository needs. Writes nothing."""
    reviewer = authenticate(private, master) if policy == GUILD_MASTER else None
    history = RemoteHistory(private, config["ledgerPath"], policy)
    if not history.listing(source_tip["sha"]):
        raise ToolError("No recorded ledger on the private base branch yet; a reference manifest is not DKP")
    ledger = history.approved_ledger(source_tip["sha"], config["base"], companion.publication_replay(config),
                                     companion.download)
    standings, events, _ = public.public_documents(ledger)
    public.check_public(standings, events)
    files = {"standings.json": store.indented(standings),
             "history.json": (store.canonical(events) + "\n").encode("ascii")}
    current = target.listing(folder, target_tip["sha"]) or {}
    public_count = 0
    if any(name in current for name in files):
        if any(current.get(name, {}).get("type") != "file" for name in files):
            raise IntegrityError("Public data is incomplete; restore it before publishing")
        old = target.file_at(f"{folder}/history.json", target_tip["sha"])
        if old is None or gh.blob_sha(old) != current["history.json"]["sha"]:
            raise RemoteError("The public history response did not match its pinned blob")
        public_count, chain = ci.history_marker(old, "The public history")
        if public_count > ledger.count or ledger.heads[public_count] != chain:
            raise IntegrityError("Public history is newer or divergent; nothing was pushed")
    entries = [(name, content) for name, content in files.items()
               if current.get(name, {}).get("sha") != gh.blob_sha(content)]
    return Plan(ledger, entries, public_count, history.merges, reviewer)


def tips(config, private, target, branch):
    source_tip, target_tip = private.branch(config["base"]), target.branch(branch)
    if source_tip is None or target_tip is None:
        raise RemoteError("The private base or public destination branch does not exist")
    return source_tip, target_tip


def review(companion, config):
    """Everything the Guild Master should read before authorizing the next public batch. Writes nothing."""
    policy, master = resolve_policy(config)
    if policy != GUILD_MASTER:
        raise ToolError(NEEDS_POLICY)
    repository, branch, folder = destination(config)
    with companion.github(config) as private, gh.GitHub(companion.token(), repository, companion.opener) as target:
        source_tip, target_tip = tips(config, private, target, branch)
        planned = plan_publication(companion, config, private, target, source_tip, target_tip, folder,
                                   policy, master)
    ledger, first = planned.ledger, planned.public_count + 1
    head = ledger.heads[-1]
    fresh = [event for event in public.project_events(ledger)[0] if event["id"] >= first]
    lines = [f"Review for the Guild Master, signed in to GitHub as {planned.reviewer}.",
             f"Public page: {repository}@{branch}, folder {folder}; it shows {planned.public_count} of "
             f"{ledger.count} recorded events. Chain head {head}."]
    batches = [merge for merge in planned.merges if merge["last"] >= first]
    if batches:
        lines.append("Merged private pull requests in this batch:")
    for merge in batches:
        span = f"event {merge['first']}" if merge["first"] == merge["last"] else \
            f"events {merge['first']}-{merge['last']}"
        stranger = "" if merge["author"].lower() == master.lower() else " (not the Guild Master)"
        lines.append(f"  #{merge['number']} by {merge['author']}{stranger}: {span}")
    lines.append("What would become public (private records are never listed):")
    lines += ci.event_lines(ledger, first)
    hidden = (ledger.count - planned.public_count) - len(fresh)
    if hidden > 0:
        lines.append(f"{hidden} private or unlisted record{'s' if hidden != 1 else ''} stay off the public page.")
    if planned.entries:
        lines.append("To publish exactly this batch, run:")
        lines.append(f"  publish --authorize --events {ledger.count} --chain-head {head}")
    else:
        lines.append("Nothing to publish: the public data already matches the private ledger.")
    return Review(ledger.count, head, bool(planned.entries), lines)


def publish(companion, config, state, *, force=False, dry_run=False, authorize=None):
    policy, master = resolve_policy(config)
    if authorize is not None and policy != GUILD_MASTER:
        raise ToolError(NEEDS_POLICY)
    repository, branch, folder = destination(config)
    scope = scope_of(config, policy, master, repository, branch, folder)
    with companion.github(config) as private, gh.GitHub(companion.token(), repository, companion.opener) as target:
        source_tip, target_tip = tips(config, private, target, branch)
        receipt = state.get("publication") or {}
        if authorize is None and not force and receipt.get("scope") == scope \
                and receipt.get("source") == source_tip["sha"] and receipt.get("target") == target_tip["sha"]:
            if state.pop("publicationError", None):
                companion.save("state.json", state)
                return True
            return False
        pending = state.get("publicationPending") or {}
        if policy == GUILD_MASTER and authorize is None and not force and pending.get("scope") == scope \
                and pending.get("source") == source_tip["sha"] and pending.get("target") == target_tip["sha"] \
                and type(pending.get("events")) is int and type(pending.get("first")) is int \
                and isinstance(pending.get("chainHead"), str) \
                and not reviewed(state, scope, pending["events"], pending["chainHead"]):
            raise ReviewPending(pending["events"], pending["chainHead"], pending["first"])
        planned = plan_publication(companion, config, private, target, source_tip, target_tip, folder,
                                   policy, master)
        ledger, entries = planned.ledger, planned.entries
        head = ledger.heads[-1]
        if authorize is not None and authorize != (ledger.count, head):
            raise ToolError(f"The private ledger has changed since it was reviewed: it now has {ledger.count} "
                            f"events and chain head {head}. Run publish --review again")
        if policy == GUILD_MASTER and entries:
            if authorize is not None:
                if not dry_run:
                    state["publicationReview"] = {"scope": scope, "events": ledger.count, "chainHead": head,
                                                  "reviewer": planned.reviewer,
                                                  "reviewedAt": int(companion.clock())}
                    state.pop("publicationPending", None)
                    companion.save("state.json", state)
            elif not reviewed(state, scope, ledger.count, head):
                if not dry_run:
                    state["publicationPending"] = {
                        "scope": scope, "source": source_tip["sha"], "target": target_tip["sha"],
                        "events": ledger.count, "chainHead": head, "first": planned.public_count + 1}
                    companion.save("state.json", state)
                raise ReviewPending(ledger.count, head, planned.public_count + 1)
        if dry_run:
            companion.say(f"Dry run: {'approved' if policy == INDEPENDENT else 'validated'} event {ledger.count}; "
                          f"would update {len(entries)} public files in {repository}@{branch}. "
                          "Nothing was written.")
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
        state.pop("publicationPending", None)
        companion.save("state.json", state)
        reviewer = f" after {planned.reviewer}'s review" if policy == GUILD_MASTER and entries else ""
        companion.say(f"Public data {'pushed' if entries else 'already current'}: {repository}@{branch}, "
                      f"event {ledger.count}{reviewer}. GitHub Pages deployment is handled by the public "
                      "repository.")
        return True
