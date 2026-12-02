#!/usr/bin/env python3
"""Regression tests for bump_version.sh and check_release_tag.sh (docs/VERSIONING.md).

Every test works in a throwaway git repository under a temporary directory; nothing touches the
real checkout, its tags or the user's git config.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
BUMP = SCRIPT_DIR / "bump_version.sh"
CHECK = SCRIPT_DIR / "check_release_tag.sh"

CHANGELOG_HEADER = "# Changelog\n\n| Version | Date | Notes |\n| --- | --- | --- |\n"
NOTES = "# Agent Signal Bar v{v}\n\n## English\n\n- Real notes.\n"


class VersionScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="asb-version-test.")
        self.root = Path(self.tmp.name)
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.root),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
            "AGENT_SIGNAL_REPO_ROOT": str(self.root),
        }
        self.git("init", "-q", "-b", "main")
        self.release("1.7.1", 25)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.root), *args],
            env=self.env, check=True, capture_output=True, text=True,
        ).stdout

    def run_script(self, script: Path, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(script), *args],
            env=self.env, capture_output=True, text=True,
        )

    def write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def release(self, version: str, build: int, *, tag: bool = True) -> None:
        """Commit a consistent release on the current branch, tagged unless tag=False."""
        self.write("VERSION", f"VERSION={version}\nBUILD={build}\n")
        changelog = self.root / "CHANGELOG.md"
        text = changelog.read_text(encoding="utf-8") if changelog.exists() else CHANGELOG_HEADER
        text = text.replace("| --- | --- | --- |\n", f"| --- | --- | --- |\n| {version} | 2026-12-01 | notes |\n", 1)
        changelog.write_text(text, encoding="utf-8")
        self.write(f"docs/releases/v{version}.md", NOTES.format(v=version))
        self.git("add", "-A")
        self.git("commit", "-q", "-m", f"Release {version}")
        if tag:
            self.git("tag", f"v{version}")

    def check(self, tag: str, *extra: str) -> subprocess.CompletedProcess[str]:
        return self.run_script(CHECK, tag, "--main-ref", "main", *extra)

    # bump_version.sh

    def test_patch_minor_major_bump_version_and_build(self) -> None:
        for level, expected in (("patch", "1.7.2"), ("minor", "1.8.0"), ("major", "2.0.0")):
            with self.subTest(level=level):
                self.git("checkout", "-q", "--", ".")
                self.git("clean", "-qfd")
                result = self.run_script(BUMP, level, "--date", "2026-12-03")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    (self.root / "VERSION").read_text(encoding="utf-8"),
                    f"VERSION={expected}\nBUILD=26\n",
                )
                changelog = (self.root / "CHANGELOG.md").read_text(encoding="utf-8").splitlines()
                self.assertEqual(changelog[4], f"| {expected} | 2026-12-03 | [English + 简体中文](docs/releases/v{expected}.md) |")
                self.assertEqual(changelog[5].split("|")[1].strip(), "1.7.1")
                self.assertIn("- TODO", (self.root / f"docs/releases/v{expected}.md").read_text(encoding="utf-8"))

    def test_explicit_version_must_be_next(self) -> None:
        self.assertEqual(self.run_script(BUMP, "1.8.0").returncode, 0)
        self.git("checkout", "-q", "--", ".")
        self.git("clean", "-qfd")
        for bad in ("1.7.3", "1.8.1", "1.7.1", "1.6.9"):
            with self.subTest(bad=bad):
                result = self.run_script(BUMP, bad)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("does not follow 1.7.1", result.stderr)
        self.assertEqual((self.root / "VERSION").read_text(encoding="utf-8"), "VERSION=1.7.1\nBUILD=25\n")

    def test_dry_run_changes_nothing(self) -> None:
        result = self.run_script(BUMP, "minor", "--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("VERSION 1.7.1 -> 1.8.0", result.stdout)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_existing_notes_are_kept(self) -> None:
        self.write("docs/releases/v1.7.2.md", "hand written\n")
        self.assertEqual(self.run_script(BUMP, "patch").returncode, 0)
        self.assertEqual((self.root / "docs/releases/v1.7.2.md").read_text(encoding="utf-8"), "hand written\n")

    def test_warns_on_feature_branch(self) -> None:
        self.git("checkout", "-q", "-b", "feature/x")
        result = self.run_script(BUMP, "minor", "--dry-run")
        self.assertEqual(result.returncode, 0)
        self.assertIn("warning: bumping on feature/x", result.stderr)

    # check_release_tag.sh

    def test_consistent_patch_release_passes(self) -> None:
        self.release("1.7.2", 26)
        result = self.check("v1.7.2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("v1.7.1 -> v1.7.2 is a patch release", result.stdout)

    def test_bumped_but_untagged_head_passes_local_check(self) -> None:
        self.assertEqual(self.run_script(BUMP, "minor").returncode, 0)
        self.write("docs/releases/v1.8.0.md", NOTES.format(v="1.8.0"))
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Prepare 1.8.0")
        result = self.check("v1.8.0", "--local")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_todo_notes_fail(self) -> None:
        self.assertEqual(self.run_script(BUMP, "patch").returncode, 0)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Prepare 1.7.2")
        result = self.check("v1.7.2", "--local")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still has TODO lines", result.stderr)

    def test_tag_not_matching_version_fails(self) -> None:
        self.git("tag", "v1.7.2")
        result = self.check("v1.7.2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("VERSION at v1.7.2 is '1.7.1'", result.stderr)

    def test_skipped_version_and_same_build_fail(self) -> None:
        self.release("1.7.3", 25)
        result = self.check("v1.7.3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("skips versions after v1.7.1", result.stderr)
        self.assertIn("BUILD must be higher than v1.7.1's BUILD=25", result.stderr)

    def test_tag_off_main_fails(self) -> None:
        self.git("checkout", "-q", "-b", "fix/y")
        self.release("1.7.2", 26)
        result = self.check("v1.7.2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not on main", result.stderr)

    def test_tag_on_hotfix_branch_passes(self) -> None:
        # main moves on with unreleased feature work; the hotfix is cut from the last tag.
        self.write("feature.txt", "unreleased\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Unreleased feature")
        self.git("checkout", "-q", "-b", "hotfix/crash", "v1.7.1")
        self.release("1.7.2", 26)
        result = self.check("v1.7.2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("is on hotfix/crash", result.stdout)
        self.assertFalse((self.root / "feature.txt").exists())

    def test_stale_hotfix_after_newer_release_fails(self) -> None:
        # 1.8.0 ships while a 1.7.2 hotfix prepared from v1.7.1 is still waiting to be tagged.
        self.git("checkout", "-q", "-b", "hotfix/late", "v1.7.1")
        self.release("1.7.2", 26, tag=False)
        self.git("checkout", "-q", "main")
        self.release("1.8.0", 26)
        self.git("checkout", "-q", "hotfix/late")
        result = self.check("v1.7.2", "--local")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("older than the latest release v1.8.0", result.stderr)
        self.assertIn("BUILD must be higher than v1.8.0's BUILD=26", result.stderr)

    def test_build_must_beat_every_tag_not_just_latest(self) -> None:
        self.release("1.7.2", 30)
        self.release("1.7.3", 26, tag=False)
        result = self.check("v1.7.3", "--local")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BUILD must be higher than v1.7.2's BUILD=30", result.stderr)

    def test_hotfix_still_passes_after_squash_merge_and_branch_delete(self) -> None:
        self.write("feature.txt", "unreleased\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Unreleased feature")
        self.git("checkout", "-q", "-b", "hotfix/crash", "v1.7.1")
        self.release("1.7.2", 26)
        self.git("checkout", "-q", "main")
        self.release("1.7.2", 26, tag=False)  # the squash merge of hotfix/crash into main
        self.git("branch", "-q", "-D", "hotfix/crash")
        result = self.check("v1.7.2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("hotfix release already merged into main", result.stdout)

    def test_unmerged_branch_with_same_version_as_main_fails(self) -> None:
        # main prepares 1.7.2 itself; a release/1.7.2 commit carrying code main never got is tagged.
        self.git("checkout", "-q", "-b", "release/1.7.2")
        self.write("extra.txt", "never merged\n")
        self.release("1.7.2", 26)
        self.git("checkout", "-q", "main")
        self.release("1.7.2", 26, tag=False)
        self.git("branch", "-q", "-D", "release/1.7.2")
        result = self.check("v1.7.2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("its extra.txt never reached main", result.stderr)

    def test_large_changelog_with_row_near_top_passes(self) -> None:
        changelog = self.root / "CHANGELOG.md"
        rows = "".join(f"| 0.{i}.0 | 2020-01-01 | {'x' * 80} |\n" for i in range(2000))
        changelog.write_text(changelog.read_text(encoding="utf-8") + rows, encoding="utf-8")
        self.release("1.7.2", 26)
        self.assertGreater(changelog.stat().st_size, 128 * 1024)
        result = self.check("v1.7.2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("CHANGELOG.md has a 1.7.2 row", result.stdout)

    def test_hotfix_deleted_without_merge_fails(self) -> None:
        self.git("checkout", "-q", "-b", "hotfix/lost", "v1.7.1")
        self.release("1.7.2", 26)
        self.git("checkout", "-q", "main")
        self.git("branch", "-q", "-D", "hotfix/lost")
        result = self.check("v1.7.2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not on main or a hotfix/* branch", result.stderr)

    def test_bump_keeps_file_modes(self) -> None:
        for name in ("VERSION", "CHANGELOG.md"):
            (self.root / name).chmod(0o644)
        self.assertEqual(self.run_script(BUMP, "patch").returncode, 0)
        for name in ("VERSION", "CHANGELOG.md"):
            self.assertEqual((self.root / name).stat().st_mode & 0o777, 0o644, name)

    def test_existing_tag_fails_local_check(self) -> None:
        result = self.check("v1.7.1", "--local")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already exists", result.stderr)

    def test_bad_tag_shape_fails(self) -> None:
        for bad in ("1.7.2", "v1.7", "v1.7.2-beta"):
            with self.subTest(bad=bad):
                self.assertNotEqual(self.check(bad).returncode, 0)


if __name__ == "__main__":
    unittest.main()
