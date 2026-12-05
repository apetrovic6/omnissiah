"""task-round-findings: the review loop's read-only view of a PR (HOM-64), on stygies.

Ryza's gateway worker runs this over its pinned ssh transport as a constant remote command, with one
versioned JSON request on stdin (nothing is interpolated into the remote shell). It answers one JSON
object on stdout. It holds no state of its own: the review loop's ledger is on ryza.

Requests: {"version": 1, "op": "identity" | "reconcile" | "findings", "forge", "owner", "repo",
"number"} plus, for findings, "head" and "review_ids".

Only GET requests with the existing runtime PAT of the configured forge (HERMES_ROUND_FINDINGS_CONFIG,
rendered by Nix: host, token file, enrolled upstream repos). Never a URL from a request, no redirects,
bounded pages, size and time, and errors never echo a response body.

Findings are filtered mechanically before any model sees them: submitted reviews by the review bot or
manjo, not dismissed or stale, on exactly the expected head; inline comments by the same allowlist, of
an accepted review, on that head and on the new side. Everything else is left out and reported as
`partial`. Bodies are truncated (2 KiB each, 32 KiB in all).
"""

import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import UTC, datetime

VERSION = 1
SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}")
SUBMITTED = {"APPROVED", "REQUEST_CHANGES", "COMMENT"}
OCR_HEADER = re.compile(r"### 🤖 (.{1,80}) review")
ESTIMATE = re.compile(r"· ~\$(\d{1,5}(?:\.\d{1,4})?)")
PAGE_LIMIT = 50
MAX_PAGES = 10
MAX_RESPONSE = 4 * 1024 * 1024
TIMEOUT = 15
BODY_CAP = 2048
TOTAL_CAP = 32 * 1024
MAX_REVIEW_IDS = 50


class Refused(Exception):
    """Answered as {"error": ...}; the message never contains forge data."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def load_config():
    raw = os.environ.get("HERMES_ROUND_FINDINGS_CONFIG")
    if not raw:
        raise Refused("HERMES_ROUND_FINDINGS_CONFIG is not set")
    with open(raw, encoding="utf-8") as stream:
        cfg = json.load(stream)
    if cfg.get("version") != VERSION:
        raise Refused("unsupported config version")
    return cfg


def read_request(stream):
    data = stream.read(65536)
    try:
        request = json.loads(data)
    except ValueError:
        raise Refused("request is not JSON") from None
    if not isinstance(request, dict) or request.get("version") != VERSION:
        raise Refused("unsupported request version")
    return request


class Forge:
    def __init__(self, cfg, request, opener=None):
        forge = request.get("forge")
        forges = cfg.get("forges") or {}
        if not isinstance(forge, str) or forge not in forges:
            raise Refused("unknown forge")
        self.forge = forges[forge]
        owner, repo, number = request.get("owner"), request.get("repo"), request.get("number")
        if not all(isinstance(v, str) and NAME.fullmatch(v) for v in (owner, repo)):
            raise Refused("invalid owner or repo")
        if f"{owner}/{repo}" not in (self.forge.get("repos") or []):
            raise Refused("repository not enrolled")
        if type(number) is not int or number <= 0:
            raise Refused("invalid PR number")
        self.owner, self.repo, self.number = owner, repo, number
        self.host = self.forge["host"]
        self.opener = opener or urllib.request.build_opener(NoRedirect)
        self._token = None

    def token(self):
        if self._token is None:
            try:
                with open(self.forge["token_file"], encoding="utf-8") as stream:
                    self._token = stream.readline().strip()
            except OSError:
                raise Refused("forge token unreadable") from None
            if not self._token:
                raise Refused("forge token empty")
        return self._token

    def get(self, path, query=None):
        url = f"https://{self.host}/api/v1/repos/{self.owner}/{self.repo}/pulls/{self.number}{path}"
        if query:
            url += "?" + urllib.parse.urlencode(query)
        request = urllib.request.Request(url, method="GET", headers={
            "Authorization": f"token {self.token()}", "Accept": "application/json"})
        what = path.split("/")[1] if path else "pull"
        try:
            with self.opener.open(request, timeout=TIMEOUT) as response:
                if response.status != 200:
                    raise Refused(f"forge answered HTTP {response.status} for {what}")
                body = response.read(MAX_RESPONSE + 1)
        except urllib.error.HTTPError as error:
            raise Refused(f"forge answered HTTP {error.code} for {what}") from None
        except (urllib.error.URLError, OSError, TimeoutError) as error:
            raise Refused(f"forge unreachable ({type(error).__name__})") from None
        if len(body) > MAX_RESPONSE:
            raise Refused(f"forge answer too large for {what}")
        try:
            return json.loads(body)
        except ValueError:
            raise Refused(f"forge answer is not JSON for {what}") from None

    def pages(self, path):
        """All items, or (items, False) when the page cap was hit."""
        items = []
        for page in range(1, MAX_PAGES + 1):
            batch = self.get(path, {"page": page, "limit": PAGE_LIMIT})
            if not isinstance(batch, list):
                raise Refused("forge list answer is not a list")
            items.extend(batch)
            if len(batch) < PAGE_LIMIT:
                return items, True
        return items, False


def login(obj):
    user = obj.get("user") if isinstance(obj, dict) else None
    value = user.get("login") if isinstance(user, dict) else None
    return value if isinstance(value, str) else None


def full_name(side):
    repo = side.get("repo") if isinstance(side, dict) else None
    value = repo.get("full_name") if isinstance(repo, dict) else None
    return value if isinstance(value, str) else None


def identity(pr, now):
    head = pr.get("head") if isinstance(pr.get("head"), dict) else {}
    base = pr.get("base") if isinstance(pr.get("base"), dict) else {}
    created = pr.get("created_at")
    age = None
    if isinstance(created, str):
        try:
            age = int((now - datetime.fromisoformat(created.replace("Z", "+00:00"))).total_seconds())
        except ValueError:
            age = None
    sha = head.get("sha")
    return {
        "state": pr.get("state") if pr.get("state") in ("open", "closed") else "unknown",
        "merged": bool(pr.get("merged")),
        "draft": bool(pr.get("draft")),
        "author": login(pr),
        "base_repo": full_name(base),
        "base_ref": base.get("ref") if isinstance(base.get("ref"), str) else None,
        "head_repo": full_name(head),
        "head_ref": head.get("ref") if isinstance(head.get("ref"), str) else None,
        "head_sha": sha if isinstance(sha, str) and SHA.fullmatch(sha) else None,
        "age_seconds": age,
    }


def label_of(body):
    if not isinstance(body, str):
        return None
    first = body.split("\n", 1)[0].strip()
    match = OCR_HEADER.fullmatch(first)
    return match.group(1) if match else None


def review_row(review):
    rid = review.get("id")
    if type(rid) is not int or rid <= 0:
        return None
    commit = review.get("commit_id")
    return {
        "id": rid,
        "login": login(review),
        "state": review.get("state") if isinstance(review.get("state"), str) else None,
        "commit_id": commit if isinstance(commit, str) and SHA.fullmatch(commit) else None,
        "dismissed": bool(review.get("dismissed")),
        "stale": bool(review.get("stale")),
        "label": label_of(review.get("body")),
    }


SUFFIX = " [truncated]"


def truncate(text, cap):
    """(text, cut) with len(text.encode()) <= cap, the marker included; nothing for cap too small."""
    if not isinstance(text, str):
        return "", False
    data = text.encode("utf-8")
    if len(data) <= cap:
        return text, False
    room = cap - len(SUFFIX.encode())
    if room <= 0:
        return "", True
    return data[:room].decode("utf-8", "ignore") + SUFFIX, True


def files_of(forge):
    items, complete = forge.pages("/files")
    files = []
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("filename"), str):
            return None, False
        entry = {"filename": item["filename"], "additions": item.get("additions"),
                 "deletions": item.get("deletions")}
        if isinstance(item.get("previous_filename"), str) and item["previous_filename"]:
            entry["previous_filename"] = item["previous_filename"]
        files.append(entry)
    return files, complete


def op_identity(cfg, forge, now):
    return {"pr": identity(forge.get(""), now)}


def op_reconcile(cfg, forge, now):
    pr = identity(forge.get(""), now)
    raw, complete = forge.pages("/reviews")
    if not complete:
        # Never advance on a truncated review list (plan-v2 A).
        raise Refused("too many reviews to enumerate")
    reviews = [row for row in (review_row(r) for r in raw if isinstance(r, dict)) if row]
    files, files_complete = files_of(forge)
    return {"pr": pr, "reviews": reviews, "files": files, "files_complete": files_complete}


def op_findings(cfg, forge, request, now):
    head = request.get("head")
    ids = request.get("review_ids")
    if not isinstance(head, str) or not SHA.fullmatch(head):
        raise Refused("invalid head")
    if (not isinstance(ids, list) or not ids or len(ids) > MAX_REVIEW_IDS
            or not all(type(i) is int and i > 0 for i in ids)):
        raise Refused("invalid review ids")
    pr = identity(forge.get(""), now)
    answer = {"state": pr["state"] if not pr["merged"] else "merged", "head_sha": pr["head_sha"],
              "reviews": [], "untrusted_findings": [], "partial": False}
    if pr["head_sha"] != head or pr["state"] != "open":
        return answer
    bot, human = cfg["bot_login"], cfg["human_login"]
    raw, complete = forge.pages("/reviews")
    if not complete:
        raise Refused("too many reviews to enumerate")
    by_id = {r.get("id"): r for r in raw if isinstance(r, dict)}
    budget = TOTAL_CAP
    for rid in sorted(set(ids)):
        review = by_id.get(rid)
        row = review_row(review) if review else None
        if (row is None or row["login"] not in (bot, human) or row["state"] not in SUBMITTED
                or row["dismissed"] or row["stale"] or row["commit_id"] != head):
            answer["partial"] = True
            continue
        kind = "bot" if row["login"] == bot else "human"
        if kind == "bot" and row["label"] is None:
            answer["partial"] = True
            continue
        body = review.get("body") if isinstance(review.get("body"), str) else ""
        estimate = None
        if kind == "bot":
            match = ESTIMATE.search(body[:4000])
            estimate = float(match.group(1)) if match else None
        answer["reviews"].append({"id": rid, "kind": kind, "login": row["login"], "label": row["label"],
                                  "estimate_usd": estimate})
        text, cut = truncate(body.strip(), min(BODY_CAP, budget)) if budget > 0 else ("", bool(body.strip()))
        answer["partial"] |= cut
        if text:
            budget -= len(text.encode("utf-8"))
            answer["untrusted_findings"].append({"id": f"R{rid}", "review_id": rid, "author": row["login"],
                                                 "body": text})
        comments = forge.get(f"/reviews/{rid}/comments")
        if not isinstance(comments, list):
            raise Refused("forge comment answer is not a list")
        for comment in comments:
            if not isinstance(comment, dict):
                continue
            cid, author = comment.get("id"), login(comment)
            commit = comment.get("commit_id")
            position = comment.get("position")
            if (type(cid) is not int or author not in (bot, human)
                    or comment.get("pull_request_review_id") != rid or commit != head
                    or type(position) is not int or position <= 0):
                answer["partial"] = True
                continue
            if budget <= 0:
                answer["partial"] = True
                continue
            text, cut = truncate(comment.get("body"), min(BODY_CAP, budget))
            answer["partial"] |= cut
            if not text:
                continue
            budget -= len(text.encode("utf-8"))
            path = comment.get("path") if isinstance(comment.get("path"), str) else ""
            finding = {"id": f"C{cid}", "review_id": rid, "author": author, "body": text}
            if path and len(path) <= 300 and "\n" not in path:
                finding["path"] = path
                finding["line"] = position
                finding["where"] = f"{path}:{position}"
            answer["untrusted_findings"].append(finding)
    return answer


def main(argv=None, stdin=None, stdout=None, now=None, opener=None):
    stdin, stdout = stdin or sys.stdin, stdout or sys.stdout
    now = now or datetime.now(UTC)
    try:
        cfg = load_config()
        request = read_request(stdin)
        op = request.get("op")
        if op not in ("identity", "reconcile", "findings"):
            raise Refused("unknown op")
        forge = Forge(cfg, request, opener)
        if op == "identity":
            answer = op_identity(cfg, forge, now)
        elif op == "reconcile":
            answer = op_reconcile(cfg, forge, now)
        else:
            answer = op_findings(cfg, forge, request, now)
    except Refused as error:
        answer = {"error": str(error)}
    except (OSError, ValueError, KeyError) as error:
        answer = {"error": f"helper failed ({type(error).__name__})"}
    stdout.write(json.dumps({"version": VERSION, **answer}) + "\n")
    stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
