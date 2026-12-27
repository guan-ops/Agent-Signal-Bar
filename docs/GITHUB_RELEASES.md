# GitHub Release Management

This repository uses GitHub Actions for continuous integration and tag-based releases.

## Daily Checks

Every push and pull request to `main` runs:

- shell script syntax checks
- Python script regression tests
- `swift test`
- builds of every product, including the Intel (`x86_64`) slices
- `./script/verify_local_integrations.sh`

CI does not build the Windows version (`Integrations/Windows`). It is built and tested only by the
release workflow.

Workflow file:

```text
.github/workflows/ci.yml
```

## Release Flow

Releases are created from `vX.Y.Z` tags on `main`. Branch names, which version number to pick
(patch / minor / major), the `BUILD` rule and hotfixes are defined in
[VERSIONING.md](VERSIONING.md). In short:

```bash
git switch main && git pull --ff-only
git switch -c release/<next-version>
./script/bump_version.sh patch            # or minor / major; updates VERSION, BUILD, CHANGELOG, notes template
# Fill in docs/releases/v<next-version>.md, open a PR to main and merge it.
git switch main && git pull --ff-only
./script/check_release_tag.sh v<next-version> --local
git tag v<next-version>
git push origin v<next-version>
```

Right after checkout, the release workflow runs `./script/check_release_tag.sh` on the tag and
stops before building if the tag, `VERSION`, `BUILD`, CHANGELOG or release notes disagree.

Pushing the tag starts:

```text
.github/workflows/release.yml
```

Once the release checks pass, the workflow builds and tests macOS and Windows
in parallel. Each job stages its own artifacts. Only the draft job can
write to Releases. It checks both sets of checksums and all 12 expected files,
then creates a **draft** and verifies its uploaded filenames.

The macOS ZIP copies source files listed in [the source manifest](../script/release_sources.txt).
Add new Swift sources, resources, tests, scripts and release notes to that list
when they belong in the ZIP. Run `python3 -B script/release_sources.py "$staging"`
with an empty temporary staging directory. Repeat with `--verify` to check for missing
or unexpected files. CI checks the build inputs before Swift tests.

macOS files

- `AgentSignalBar.zip`
- `AgentSignalBar.dmg`
- `appcast.xml`
- `AgentSignalBar-v<version>-macos-universal.zip`
- `AgentSignalBar-v<version>-macos-universal.dmg`
- `AgentSignalBar-macos-universal-appcast.xml`
- `AgentSignalBar-release-manifest.json`
- `AgentSignalBar-SHA256SUMS.txt`

Windows files

- `AgentSignalBar-v<version>-windows-x64-setup.exe`
- `AgentSignalBar-v<version>-windows-x64.zip`
- `AgentSignalBar-windows-x64-appcast.xml`
- `AgentSignalBar-windows-SHA256SUMS.txt`

Nothing is public until a maintainer publishes the draft (see below).

## Publishing the Draft

Immutable releases are enabled for this repository. Once a release is published, its assets can't
be added, replaced or deleted, and its tag is locked. If the release is deleted later, the same tag
name still can't be used again. That is why the workflow stops at a draft: both platforms' files
have to be on the release before it is published.

After the draft job succeeds, check the draft before publishing.

```bash
TAG=v<version>
gh release view "$TAG" --json isDraft,assets --jq '{isDraft, assets: [.assets[].name]}'
CHECK_DIR="$(mktemp -d /private/tmp/asb-release-check.XXXXXX)"
gh release download "$TAG" --dir "$CHECK_DIR/dist"
# The macOS checksum file lists dist/<file>; the Windows one lists bare file names.
(cd "$CHECK_DIR" && shasum -a 256 -c dist/AgentSignalBar-SHA256SUMS.txt)
(cd "$CHECK_DIR/dist" && shasum -a 256 -c AgentSignalBar-windows-SHA256SUMS.txt)
grep -h "shortVersionString" "$CHECK_DIR"/dist/*appcast*.xml
```

Expect `isDraft: true`, the 8 macOS files and the 4 Windows files, both checksum files passing, and
the new version in all three appcasts. Then publish:

```bash
gh release edit "$TAG" --draft=false --latest
```

This step can't be undone. Both update feeds are read from `releases/latest/download/`, so installed
apps see the new version only after this.

If a build fails before the draft job starts, retry the failed job. An interrupted
upload can leave a partial draft. Inspect it first and remove only the incomplete
draft for this run before retrying the draft job. Keep the tag for a retry from
the same commit. If the fix needs a
code change, delete the draft and the tag (neither is locked before publishing), merge the fix and
push the tag again. After publishing, fix problems with a new patch version instead.
 macOS binaries by default (`arm64 x86_64`),
so the app, bundled CLI, release CLI, and icon preview CLI are verified for both
Apple Silicon and Intel Mac.

`appcast.xml` is the legacy Sparkle update feed used by existing installed apps.
New builds point to the platform-named universal feed:

```text
https://github.com/guan-ops/Agent-Signal-Bar/releases/latest/download/AgentSignalBar-macos-universal-appcast.xml
```

Keep publishing both feeds during the migration so older installs can still
update through `appcast.xml`.

Before publishing Sparkle-enabled releases from GitHub Actions, configure the repository secret:

```text
SPARKLE_PRIVATE_KEY
```

Export the private key locally with:

```bash
.build/artifacts/sparkle/Sparkle/bin/generate_keys \
  --account com.agentsignallight.AgentSignalLight \
  -x /tmp/AgentSignalBar-sparkle-private-key.txt
```

Paste that file's contents into the GitHub Actions secret, then delete the exported file. Do not commit Sparkle private keys.

The release body is read from:

```text
docs/releases/<tag>.md
```

For example, tag `v1.0.4` uses:

```text
docs/releases/v1.0.4.md
```

Every release note should be bilingual and use this structure:

- English
  - Highlights
  - Changes
  - Fixes, when applicable
  - Release verification
  - Downloads
- 简体中文
  - 亮点
  - 改进
  - 修复，如适用
  - 发布验证
  - 下载

This keeps GitHub Releases readable instead of publishing only an automatic commit list.

## Version Checklist

Before tagging a new version, confirm:

- `./script/check_release_tag.sh v<next-version> --local` passes on `main` (version, `BUILD`, CHANGELOG row and release notes; see [VERSIONING.md](VERSIONING.md)).
- `docs/releases/<tag>.md` exists and includes clear Chinese and English release notes.
- `README.md` and `README.zh-CN.md` describe the current behavior.
- `SPARKLE_PRIVATE_KEY` is available to both build jobs through the `release` environment or the repository before pushing a tag. Both the macOS and the Windows appcasts are signed with it.
- `./script/verify_release_all.sh --skip-package` passes if artifacts already exist, including universal architecture checks.
- `./script/verify_release_all.sh` passes for a full local release gate and confirms the app/CLI contain `arm64 x86_64` slices.

## Commit Identity

Use the GitHub noreply identity so commits are attributed to the `guan-ops` account while keeping the real email private:

```bash
git config --global user.name "XiongYang Guan"
git config --global user.email "202207961+guan-ops@users.noreply.github.com"
```

## Notes

The generated DMG is a local/self-use build unless Developer ID signing and notarization credentials are configured. See `docs/RELEASE_CHECKLIST.md` for distribution readiness.
