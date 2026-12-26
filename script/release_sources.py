"""Copy and verify the source portion of the macOS release ZIP."""

import argparse
import shutil
from pathlib import Path


def check_build_inputs(root: Path, paths: set[str]) -> None:
    # SwiftPM discovers source files and processes the app's entire Resources directory.
    for file in (root / "Sources").rglob("*"):
        rel = file.relative_to(root)
        if file.name == ".DS_Store" or not file.is_file():
            continue
        if (file.suffix == ".swift" or "Resources" in rel.parts) and str(rel) not in paths:
            raise ValueError(f"Build input missing from release manifest: {rel}")


def release_sources(root: Path, payload: Path, verify: bool = False) -> None:
    manifest = root / "script/release_sources.txt"
    paths = set(manifest.read_text(encoding="utf-8").splitlines())
    if not verify:
        check_build_inputs(root, paths)
    for name in sorted(paths):
        relative = Path(name)
        if not relative.parts or relative.is_absolute() or ".." in relative.parts or relative.parts[0] == "dist":
            raise ValueError(f"Invalid source path in {manifest}: {name}")
        source = (payload if verify else root) / relative
        if not source.is_file() or source.resolve() != source:
            raise ValueError(f"Missing or linked release source: {name}")
        if not verify:
            destination = payload / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, destination)
    if verify:
        for path in payload.iterdir():
            if path.name == "dist":
                continue
            files = path.rglob("*") if path.is_dir() and not path.is_symlink() else (path,)
            for entry in files:
                if (entry.is_symlink() or not entry.is_dir()) and str(entry.relative_to(payload)) not in paths:
                    raise ValueError(f"Unexpected release source: {entry.relative_to(payload)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("payload", type=Path)
    parser.add_argument("--verify", action="store_true")
    args = parser.parse_args()
    release_sources(Path(__file__).resolve().parent.parent, args.payload.resolve(), args.verify)
