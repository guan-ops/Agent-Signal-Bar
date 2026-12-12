#!/usr/bin/env bash
# Check that a release tag follows docs/VERSIONING.md.
#
#   ./script/check_release_tag.sh v1.8.0           # check the existing tag (the release workflow does this)
#   ./script/check_release_tag.sh v1.8.0 --local   # before tagging: check HEAD as if it were v1.8.0
#   --main-ref <ref>                                # branch the tag must be on (default origin/main)
#
# Checks: the tag is vX.Y.Z; VERSION at that commit says the same version; the commit is on main
# or is a hotfix release; the version is the next patch, minor or major after the latest other tag
# and BUILD is above every other tag's; CHANGELOG.md has a row for it; docs/releases/<tag>.md
# exists and has no TODO left.
set -euo pipefail

ROOT_DIR="${AGENT_SIGNAL_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
TAG=""
LOCAL=0
MAIN_REF="origin/main"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --local) LOCAL=1 ;;
    --main-ref)
      [[ $# -ge 2 ]] || { echo "--main-ref needs a ref" >&2; exit 2; }
      MAIN_REF="$2"
      shift
      ;;
    -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) TAG="$1" ;;
  esac
  shift
done

[[ -n "$TAG" ]] || { echo "usage: $0 vX.Y.Z [--local] [--main-ref <ref>]" >&2; exit 2; }

FAILURES=0
fail() {
  echo "FAIL: $*" >&2
  FAILURES=$((FAILURES + 1))
}
ok() {
  echo "ok:   $*"
}

git_() {
  git -C "$ROOT_DIR" "$@"
}

if [[ ! "$TAG" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  echo "FAIL: tag $TAG is not vX.Y.Z" >&2
  exit 1
fi
VERSION="${TAG#v}"

if [[ "$LOCAL" -eq 1 ]]; then
  if git_ rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    fail "tag $TAG already exists; published tags can never be reused, pick the next version"
  fi
  REF="HEAD"
else
  git_ rev-parse -q --verify "refs/tags/$TAG^{commit}" >/dev/null || { echo "FAIL: no tag $TAG" >&2; exit 1; }
  REF="$TAG"
fi
COMMIT="$(git_ rev-parse "$REF^{commit}")"

# version_at <ref> <key>: a key from the VERSION file at that ref, empty when missing.
version_at() {
  { git_ show "$1:VERSION" 2>/dev/null || true; } | awk -F= -v key="$2" '$1 == key { print $2; exit }'
}

# landed_on_main <commit>: true when every file <commit> changed since it forked from main reached
# main with exactly that content (CHANGELOG.md excepted: its rows may be merged differently). That is
# the durable trace of a hotfix squash-merged into main; a commit with code main never received
# fails, and MISSING_PATH names the first such file.
MISSING_PATH=""
landed_on_main() {
  local commit="$1" base path want found c have
  base="$(git_ merge-base "$commit" "$MAIN_REF")" || return 1
  while IFS= read -r path; do
    [[ "$path" == "CHANGELOG.md" ]] && continue
    want="$(git_ rev-parse -q --verify "$commit:$path" 2>/dev/null || echo deleted)"
    found=0
    while IFS= read -r c; do
      have="$(git_ rev-parse -q --verify "$c:$path" 2>/dev/null || echo deleted)"
      if [[ "$have" == "$want" ]]; then
        found=1
        break
      fi
    done < <(git_ rev-list "$MAIN_REF" -- "$path")
    if (( ! found )); then
      MISSING_PATH="$path"
      return 1
    fi
  done < <(git_ diff --name-only "$base" "$commit")
  return 0
}

# version_lt a b: true when version a < version b.
version_lt() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      if (x[i] + 0 < y[i] + 0) exit 0
      if (x[i] + 0 > y[i] + 0) exit 1
    }
    exit 1
  }'
}

# 1. VERSION matches the tag.
FILE_VERSION="$(version_at "$COMMIT" VERSION)"
FILE_BUILD="$(version_at "$COMMIT" BUILD)"
if [[ "$FILE_VERSION" == "$VERSION" ]]; then
  ok "VERSION=$FILE_VERSION matches $TAG"
else
  fail "VERSION at $REF is '${FILE_VERSION:-missing}', tag is $TAG (run ./script/bump_version.sh first)"
fi
if [[ "$FILE_BUILD" =~ ^[0-9]+$ ]]; then
  ok "BUILD=$FILE_BUILD"
else
  fail "BUILD at $REF is '${FILE_BUILD:-missing}', expected an integer"
fi

# 2. Released only from main, or as a hotfix. A hotfix is cut from the last tag, tagged on its
#    hotfix/* branch and squash-merged into main afterwards (the repository allows no merge commits),
#    so its tagged commit never lands on main. It counts while its hotfix/* branch exists, and after
#    that once every file it changed reached main with the same content (landed_on_main), so a
#    re-run of the release workflow still passes after the branch is deleted.
HOTFIX_REF="$(git_ for-each-ref --contains "$COMMIT" --format='%(refname:short)' \
  refs/heads/hotfix/ refs/remotes/origin/hotfix/ | head -n 1)"
if ! git_ rev-parse -q --verify "$MAIN_REF^{commit}" >/dev/null; then
  fail "main ref $MAIN_REF not found (fetch it, or pass --main-ref)"
elif git_ merge-base --is-ancestor "$COMMIT" "$MAIN_REF"; then
  ok "$REF is on $MAIN_REF"
elif [[ -n "$HOTFIX_REF" ]]; then
  ok "$REF is on $HOTFIX_REF (hotfix release; squash-merge it into main afterwards)"
elif landed_on_main "$COMMIT"; then
  ok "$REF is a hotfix release already merged into $MAIN_REF (all its changes are on $MAIN_REF)"
elif [[ -n "$MISSING_PATH" ]]; then
  fail "$REF ($COMMIT) is not on $MAIN_REF or a hotfix/* branch, and its $MISSING_PATH never reached $MAIN_REF; tag main after the release PR is merged"
else
  fail "$REF ($COMMIT) is not on $MAIN_REF or a hotfix/* branch; tag main after the release PR is merged"
fi

# 3. Follows the latest existing release: the next patch/minor/major after the highest other tag
#    (a stale version prepared before a newer release fails), and a BUILD above every other tag's.
LATEST=""
MAX_BUILD=""
MAX_BUILD_TAG=""
while IFS= read -r candidate; do
  [[ "$candidate" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
  [[ "$candidate" == "$TAG" ]] && continue
  if [[ -z "$LATEST" ]] || version_lt "${LATEST#v}" "${candidate#v}"; then
    LATEST="$candidate"
  fi
  candidate_build="$(version_at "$candidate" BUILD)"
  if [[ "$candidate_build" =~ ^[0-9]+$ ]] && { [[ -z "$MAX_BUILD" ]] || (( candidate_build > MAX_BUILD )); }; then
    MAX_BUILD="$candidate_build"
    MAX_BUILD_TAG="$candidate"
  fi
done < <(git_ tag -l 'v[0-9]*')

if [[ -z "$LATEST" ]]; then
  ok "no other vX.Y.Z tag; first release"
else
  IFS=. read -r PMAJ PMIN PPAT <<< "${LATEST#v}"
  NEXT_PATCH="$PMAJ.$PMIN.$((PPAT + 1))"
  NEXT_MINOR="$PMAJ.$((PMIN + 1)).0"
  NEXT_MAJOR="$((PMAJ + 1)).0.0"
  case "$VERSION" in
    "$NEXT_PATCH") ok "$LATEST -> $TAG is a patch release" ;;
    "$NEXT_MINOR") ok "$LATEST -> $TAG is a minor release" ;;
    "$NEXT_MAJOR") ok "$LATEST -> $TAG is a major release" ;;
    *)
      if version_lt "$VERSION" "${LATEST#v}"; then
        fail "$TAG is older than the latest release $LATEST; expected v$NEXT_PATCH, v$NEXT_MINOR or v$NEXT_MAJOR"
      else
        fail "$TAG skips versions after $LATEST; expected v$NEXT_PATCH, v$NEXT_MINOR or v$NEXT_MAJOR"
      fi
      ;;
  esac
fi
if [[ -z "$MAX_BUILD" ]]; then
  ok "no other tag has a BUILD to compare"
elif [[ "$FILE_BUILD" =~ ^[0-9]+$ ]] && (( FILE_BUILD > MAX_BUILD )); then
  ok "BUILD $FILE_BUILD is above every other tag (highest: $MAX_BUILD_TAG BUILD=$MAX_BUILD)"
else
  fail "BUILD must be higher than $MAX_BUILD_TAG's BUILD=$MAX_BUILD (updaters compare it), got '${FILE_BUILD:-missing}'"
fi

# 4. Changelog row and release notes.
# Read the file first: piping into grep -q would SIGPIPE git show on a large file under pipefail.
CHANGELOG_TEXT="$(git_ show "$COMMIT:CHANGELOG.md" 2>/dev/null || true)"
if grep -q "^| ${VERSION//./\\.} |" <<< "$CHANGELOG_TEXT"; then
  ok "CHANGELOG.md has a $VERSION row"
else
  fail "CHANGELOG.md has no '| $VERSION |' row"
fi
NOTES="docs/releases/$TAG.md"
if NOTES_TEXT="$(git_ show "$COMMIT:$NOTES" 2>/dev/null)"; then
  if grep -q '^- TODO$' <<< "$NOTES_TEXT"; then
    fail "$NOTES still has TODO lines"
  else
    ok "$NOTES exists"
  fi
else
  fail "$NOTES is missing"
fi

if (( FAILURES > 0 )); then
  echo "$FAILURES check(s) failed for $TAG" >&2
  exit 1
fi
echo "$TAG passes the release tag checks"
