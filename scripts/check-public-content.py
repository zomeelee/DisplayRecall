#!/usr/bin/env python3
"""Check a Git tree before publishing. Report locations without sensitive values."""

import argparse
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args])


blocked_file = re.compile(
    r"(^|/)(?:xcuserdata|DerivedData|[^/]+\.(?:xcarchive|xcresult|app))(?:/|$)"
    r"|(^|/)(?:layout-v1[^/]*\.json|command-status-v1[^/]*\.json|\.env(?:\.(?!example$)[^/]+)?)$"
    r"|\.(?:p12|pfx|p8|pem|key|mobileprovision|provisionprofile|cer|crt|der|dmg|log|xcuserstate)$",
    re.IGNORECASE,
)

rules = (
    ("private machine path", rb"/(?:Users/[^/\s]+/|home/[^/\s]+/|private/(?:tmp|var)/|Volumes/[^/\s]+/)"),
    ("private remote", rb"(?:https?://|git@)bitbucket[.]org[/ :]"),
    ("local signing settings", rb"^\s*(?:DEVELOPMENT_TEAM|PROVISIONING_PROFILE(?:_SPECIFIER)?)\s*[:=]\s*[\"']?(?:[A-Z0-9]{10}|[A-F0-9-]{36})\b"),
    ("signing identity", rb"(?:Apple Development|Apple Distribution|Developer ID Application):\s+[^\s]+"),
    ("private key", rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----"),
    ("access token", rb"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|(?:AKIA|ASIA)[A-Z0-9]{16}|sk-(?:proj-)?[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,})\b"),
    ("embedded URL credentials", rb"https?://[^/\s:@]+:[^/\s@]+@"),
)
rules = tuple((label, re.compile(pattern)) for label, pattern in rules)


def check_tree(tree):
    passed = True
    for entry in git("ls-tree", "-rz", tree).split(b"\0"):
        if not entry:
            continue
        metadata, raw_path = entry.split(b"\t", 1)
        _, kind, oid = metadata.split()
        if kind != b"blob":
            continue
        path = raw_path.decode("utf-8", errors="surrogateescape")
        if blocked_file.search(path):
            print(f"{path!r}: local artifact or signing material", file=sys.stderr)
            passed = False
            continue
        data = git("cat-file", "blob", oid.decode())
        if b"\0" in data:
            continue
        for number, line in enumerate(data.splitlines(), start=1):
            for label, pattern in rules:
                if pattern.search(line):
                    print(f"{path!r}:{number}: {label}", file=sys.stderr)
                    passed = False
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--staged", action="store_true", help="Check the staged tree")
    parser.add_argument("revisions", nargs="*", help="Commits or trees to check (default: HEAD)")
    args = parser.parse_args()
    if args.staged and args.revisions:
        parser.error("choose --staged or revisions")
    revisions = [git("write-tree").decode().strip()] if args.staged else args.revisions or ["HEAD"]
    passed = True
    for revision in revisions:
        if not check_tree(revision):
            print(f"Public content check failed for {revision}", file=sys.stderr)
            passed = False
    if passed:
        print(f"Public content check passed for {len(revisions)} Git tree(s).")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
