#!/usr/bin/env python3
"""Write the latest stable GitHub release into the deployed pages.

Each `<span data-release="owner/repo">X.Y.Z</span>` gets the tag of that
repository's latest release (drafts and prereleases excluded). The version in
the source is only a fallback for local previews: it is kept when GitHub can't
be reached, so a deploy never fails because of this step.

    GH_TOKEN=... python3 website/stamp_release.py _site/index.html
    python3 website/stamp_release.py --self-test
"""
import functools
import json
import os
import re
import sys
import urllib.request

SPAN = re.compile(r'(<span data-release="([\w.-]+/[\w.-]+)">)([^<]*)(</span>)')
SEMVER = re.compile(r"\d+\.\d+\.\d+")


def stamp(html, latest):
    """Replace each release span's text with `latest(repo)`, when it returns a version."""
    def replace(match):
        version = latest(match.group(2))
        return match.group(1) + (version or match.group(3)) + match.group(4)

    return SPAN.sub(replace, html)


@functools.cache
def latest_release(repo):
    request = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/releases/latest",
        headers={"Accept": "application/vnd.github+json"},
    )
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            tag = json.load(response)["tag_name"].removeprefix("v")
    except Exception as error:  # Keep the fallback rather than failing the deploy.
        print(f"warning: {repo}: {error}", file=sys.stderr)
        return None
    version = tag if SEMVER.fullmatch(tag) else None
    print(f"{repo}: {version or f'kept the fallback version (latest tag is {tag!r})'}")
    return version


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        html = '<b><span data-release="o/a">1.0.0</span> <span data-release="o/b">2.0.0</span></b>'
        assert stamp(html, {"o/a": "1.4.2"}.get) == '<b><span data-release="o/a">1.4.2</span> <span data-release="o/b">2.0.0</span></b>'
        print("stamp_release self-test passed")
    else:
        for path in sys.argv[1:]:
            with open(path) as file:
                html = file.read()
            with open(path, "w") as file:
                file.write(stamp(html, latest_release))
