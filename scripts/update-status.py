#!/usr/bin/env python3
"""Fetch Actions runs for the default repos and write status.json.

Runs inside GitHub Actions with the built-in GITHUB_TOKEN, so the
iOS app polls this static file instead of the rate-limited
unauthenticated API. No user token is involved anywhere.
Only rewrites status.json when the runs payload actually changed,
so unchanged cycles produce no commit.
"""
import json
import os
import sys
import urllib.request
from datetime import datetime, timezone

REPOS = [
    "dlyuanfen/workflow-ios",
    "dlyuanfen/telegram-lite-ios",
    "dlyuanfen/imusic",
    "dlyuanfen/hongguo",
    "dlyuanfen/yuedu",
    "dlyuanfen/github-store-ios",
]
FIELDS = ["id", "name", "display_title", "status", "conclusion",
          "html_url", "created_at", "run_number", "head_branch"]


def fetch(repo, token):
    url = f"https://api.github.com/repos/{repo}/actions/runs?per_page=5"
    req = urllib.request.Request(url, headers={
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "Authorization": f"Bearer {token}",
        "User-Agent": "workflow-ios-status",
    })
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.load(resp)
    return [{k: run.get(k) for k in FIELDS} for run in data.get("workflow_runs", [])]


def main():
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token:
        print("GITHUB_TOKEN missing", file=sys.stderr)
        return 1
    repos = {}
    for repo in REPOS:
        try:
            repos[repo] = fetch(repo, token)
        except Exception as exc:  # keep other repos updating
            print(f"{repo}: {exc}", file=sys.stderr)
    if not repos:
        return 1
    path = os.path.join(os.path.dirname(__file__), "..", "status.json")
    old = {}
    if os.path.exists(path):
        with open(path) as f:
            old = json.load(f)
    if old.get("repos") == repos:
        print("unchanged")
        return 0
    payload = {
        "updated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "repos": repos,
    }
    with open(path, "w") as f:
        json.dump(payload, f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print("updated")
    return 0


if __name__ == "__main__":
    sys.exit(main())
