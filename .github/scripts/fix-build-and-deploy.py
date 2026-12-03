#!/usr/bin/env python3
"""Make a rebased Unciv `buildAndDeploy.yml` build a normal tagged release.

Upstream Unciv marks a pushed tag as a full (non-pre-release) release whose
binaries are attached, but rebasing the Yandex Disk fork branch onto a newer
upstream release breaks that in two ways which are fixed here:

1. duplicate top-level `permissions` keys -> GitHub rejects the workflow file
   ("workflow file issue"), no jobs run, no binaries;
2. `check-version-tag` only accepts `X.Y.Z(-patchN)?`, so `X.Y.Z-yadisk`
   would be published as a *pre-release* and never marked Latest.

Result: a single `permissions: contents: write`, `-yadisk` tags count as real
releases, and svenstaro/upload-release-action publishes `prerelease: false`
with `make_latest: true`.
"""
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    text = fh.read()

# 1) Remove every top-level `permissions:` block (and a trailing blank line),
#    then insert exactly one `permissions: contents: write`. Job-level
#    `permissions` are indented and therefore left untouched.
perm_block = re.compile(r"(?m)^permissions:\n(?:[ \t]+\S.*\n)+\n?")
text = perm_block.sub("", text)
block = "permissions:\n  contents: write\n\n"
if re.search(r"(?m)^env:\n", text):
    text = re.sub(r"(?m)^env:\n", block + "env:\n", text, count=1)
else:
    text = re.sub(r"(?m)^jobs:\n", block + "jobs:\n", text, count=1)

# 2) Treat `X.Y.Z-yadisk` as a real release, not a test/pre-release.
text = text.replace("(-patch[0-9]+)?$", "(-patch[0-9]+)?(-yadisk)?$")

# `build-msi` recomputes the MSI version from the tag; accept `-yadisk` too.
text = text.replace(
    r"(?:-patch(\d+))?",
    r"(?:-patch(\d+))?(?:-yadisk)?",
)

# 3) `X.Y.Z-yadisk` must not be published as a pre-release...
text = text.replace(
    "prerelease: ${{ steps.check-version-tag.outputs.real_release != 'true' }}",
    "prerelease: false",
)

# 4) ...and it must be marked Latest.
if re.search(r"(?m)^\s+prerelease: false\s*$", text) and not re.search(
    r"(?m)^\s+make_latest:\s*true\s*$", text
):
    text = re.sub(
        r"(?m)^(\s+)prerelease: false\s*$",
        r"\1prerelease: false\n\1make_latest: true",
        text,
        count=1,
    )

with open(path, "w", encoding="utf-8") as fh:
    fh.write(text)
