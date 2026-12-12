#!/usr/bin/env bash
# Bump the app version for a release (docs/VERSIONING.md).
#
#   ./script/bump_version.sh patch            # 1.7.1 -> 1.7.2  (only fix/* or hotfix/* merged)
#   ./script/bump_version.sh minor            # 1.7.1 -> 1.8.0  (at least one feature/* merged)
#   ./script/bump_version.sh major            # 1.7.1 -> 2.0.0  (breaking change)
#   ./script/bump_version.sh 1.8.0            # explicit version, must be the next patch/minor/major
#   ./script/bump_version.sh minor --dry-run  # print the result, change nothing
#
# It updates VERSION (VERSION=x.y.z and BUILD=n+1), adds a CHANGELOG.md row and creates
# docs/releases/vX.Y.Z.md from a bilingual template when that file does not exist yet.
# It never commits, tags or pushes.
set -euo pipefail

ROOT_DIR="${AGENT_SIGNAL_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
VERSION_FILE="$ROOT_DIR/VERSION"
CHANGELOG_FILE="$ROOT_DIR/CHANGELOG.md"
NOTES_DIR="$ROOT_DIR/docs/releases"

usage() {
  sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {
  echo "bump_version: $*" >&2
  exit 1
}

LEVEL=""
DRY_RUN=0
RELEASE_DATE="$(date +%F)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    major|minor|patch) LEVEL="$1" ;;
    [0-9]*.[0-9]*.[0-9]*) LEVEL="$1" ;;
    --dry-run) DRY_RUN=1 ;;
    --date)
      [[ $# -ge 2 ]] || die "--date needs YYYY-MM-DD"
      RELEASE_DATE="$2"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

[[ -n "$LEVEL" ]] || { usage >&2; die "missing major, minor, patch or X.Y.Z"; }
[[ "$RELEASE_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "invalid --date: $RELEASE_DATE"
[[ -f "$VERSION_FILE" ]] || die "missing $VERSION_FILE"

read_value() {
  awk -F= -v key="$1" '$1 == key { print $2; exit }' "$VERSION_FILE"
}

CURRENT="$(read_value VERSION)"
BUILD="$(read_value BUILD)"
[[ "$CURRENT" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "invalid VERSION in $VERSION_FILE: $CURRENT"
MAJOR="${BASH_REMATCH[1]}"
MINOR="${BASH_REMATCH[2]}"
PATCH="${BASH_REMATCH[3]}"
[[ "$BUILD" =~ ^[0-9]+$ ]] || die "invalid BUILD in $VERSION_FILE: $BUILD"

NEXT_PATCH="$MAJOR.$MINOR.$((PATCH + 1))"
NEXT_MINOR="$MAJOR.$((MINOR + 1)).0"
NEXT_MAJOR="$((MAJOR + 1)).0.0"

case "$LEVEL" in
  patch) NEXT="$NEXT_PATCH" ;;
  minor) NEXT="$NEXT_MINOR" ;;
  major) NEXT="$NEXT_MAJOR" ;;
  *)
    [[ "$LEVEL" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid version: $LEVEL"
    if [[ "$LEVEL" != "$NEXT_PATCH" && "$LEVEL" != "$NEXT_MINOR" && "$LEVEL" != "$NEXT_MAJOR" ]]; then
      die "$LEVEL does not follow $CURRENT; use $NEXT_PATCH, $NEXT_MINOR or $NEXT_MAJOR"
    fi
    NEXT="$LEVEL"
    ;;
esac

NEXT_BUILD="$((BUILD + 1))"
TAG="v$NEXT"
NOTES_FILE="$NOTES_DIR/$TAG.md"

BRANCH="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
case "$BRANCH" in
  feature/*|fix/*)
    echo "warning: bumping on $BRANCH. Version bumps belong on release/*, hotfix/* or main (docs/VERSIONING.md)." >&2
    ;;
esac

echo "VERSION $CURRENT -> $NEXT"
echo "BUILD   $BUILD -> $NEXT_BUILD"
echo "tag     $TAG"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "dry run: nothing changed"
  exit 0
fi

# VERSION: rewrite only the two keys, keep anything else in the file.
TMP_VERSION="$(mktemp "${VERSION_FILE}.XXXXXX")"
awk -F= -v v="$NEXT" -v b="$NEXT_BUILD" '
  $1 == "VERSION" { print "VERSION=" v; next }
  $1 == "BUILD" { print "BUILD=" b; next }
  { print }
' "$VERSION_FILE" > "$TMP_VERSION"
cat "$TMP_VERSION" > "$VERSION_FILE"  # write through: keeps the file mode
rm -f "$TMP_VERSION"

# CHANGELOG: newest row goes right under the table header.
if [[ -f "$CHANGELOG_FILE" ]]; then
  if grep -q "^| $NEXT |" "$CHANGELOG_FILE"; then
    echo "CHANGELOG.md already has a $NEXT row"
  elif grep -q '^| --- | --- | --- |$' "$CHANGELOG_FILE"; then
    TMP_CHANGELOG="$(mktemp "${CHANGELOG_FILE}.XXXXXX")"
    awk -v row="| $NEXT | $RELEASE_DATE | [English + 简体中文](docs/releases/$TAG.md) |" '
      { print }
      !done && $0 == "| --- | --- | --- |" { print row; done = 1 }
    ' "$CHANGELOG_FILE" > "$TMP_CHANGELOG"
    cat "$TMP_CHANGELOG" > "$CHANGELOG_FILE"
    rm -f "$TMP_CHANGELOG"
    echo "added CHANGELOG.md row for $NEXT"
  else
    echo "warning: CHANGELOG.md has no version table; add the $NEXT row by hand" >&2
  fi
fi

# Release notes: create a template only when none exists, never overwrite.
mkdir -p "$NOTES_DIR"
if [[ -f "$NOTES_FILE" ]]; then
  echo "kept existing ${NOTES_FILE#"$ROOT_DIR"/}"
else
  cat > "$NOTES_FILE" <<EOF
# Agent Signal Bar $TAG

## English

### Highlights

- TODO

### Changes

- TODO

### Fixes

- TODO

### Release verification

- TODO

### Downloads

- TODO

## 简体中文

### 亮点

- TODO

### 改进

- TODO

### 修复

- TODO

### 发布验证

- TODO

### 下载

- TODO
EOF
  echo "created ${NOTES_FILE#"$ROOT_DIR"/} (fill in the TODOs before tagging)"
fi

cat <<EOF

Next:
  1. Fill in docs/releases/$TAG.md, commit, open a PR to main and merge it.
  2. On main: git pull --ff-only && ./script/check_release_tag.sh $TAG --local
  3. git tag $TAG && git push origin $TAG
EOF
