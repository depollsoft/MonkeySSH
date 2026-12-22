#!/usr/bin/env python3
"""Prepare MonkeySSH review evidence locally, then publish the reviewed files."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = "depollsoft/MonkeySSH"
NAME = "MonkeySSH verification"
MEDIA = re.compile(r"(?:view-[0-9]+-(?:before|after|changes)\.png|demo-[0-9]+\.mp4)")


def commit(value: str) -> str:
    if not re.fullmatch("[a-f0-9]{40}", value):
        raise ValueError(
            "Use the full 40-character commit SHA from the tested checkout"
        )
    return value


def digest(path: Path, head: str) -> str:
    # Bind the files to the tested commit, including on local manifest edits.
    sha = hashlib.sha256(head.encode("ascii"))
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def comparison(out: Path, index: int, before: str, after: str) -> tuple[list[str], str]:
    try:
        from PIL import Image, ImageChops
    except ImportError:
        raise ValueError("Screenshot comparisons require Pillow") from None

    # Keep the same geometry and strip source metadata from the published PNGs.
    images = []
    for path in (before, after):
        with Image.open(path, formats=["PNG"]) as source:
            image = source.convert("RGBA")
            image.info.clear()
            images.append(image)
    first, second = images
    if first.size != second.size:
        raise ValueError("Recapture both screenshots at the same pixel dimensions")

    # A change in any channel counts once, including an alpha-only change.
    red, green, blue, alpha = ImageChops.difference(first, second).split()
    mask = ImageChops.lighter(
        ImageChops.lighter(red, green), ImageChops.lighter(blue, alpha)
    ).point(lambda value: 255 if value else 0)
    changed = mask.histogram()[255]
    total = first.width * first.height
    overlay = second.convert("L").convert("RGB")
    overlay.paste("#ff2370", mask=mask)
    labels = ["Before", "After", "Changes"]
    files = [f"view-{index}-{label.lower()}.png" for label in labels]
    for image, name in zip([first, second, overlay], files):
        image.save(out / name)
        if (out / name).stat().st_size > 10_000_000:
            raise ValueError(
                "PNG exceeds 10 MB. Capture a smaller region on both builds."
            )
    row = " | ".join(f"![{label}](./{name})" for label, name in zip(labels, files))
    return files, (
        f"Before | After | Changes\n--- | --- | ---\n{row}\n\n"
        f"Pink marks {changed:,} of {total:,} pixels that differ ({changed / total:.2%})."
    )


def prepare(args: argparse.Namespace) -> None:
    if not (args.compare or args.demo or args.regression):
        raise ValueError("Supply a comparison, demo or regression result")
    if 3 * len(args.compare) + len(args.demo) > 50:
        raise ValueError("Reduce the report to at most 50 attachments")

    target = args.directory
    if target.exists():
        raise ValueError("Choose a new directory for each report")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as scratch:
        out = Path(scratch) / "evidence"
        out.mkdir()
        write_report(args, out)
        out.rename(target)
    print(target / "report.md")


def write_report(args: argparse.Namespace, out: Path) -> None:
    parts = [
        f"# {args.summary}",
        f"**Tested on** {args.environment}",
        f"**Baseline** `{args.base}`  \n**PR head** `{args.head}`",
    ]
    files = ["report.md"]
    for i, (label, before, after) in enumerate(args.compare, 1):
        names, table = comparison(out, i, before, after)
        files.extend(names)
        parts.extend([f"## {label}", table])

    for i, (label, path) in enumerate(args.demo, 1):
        source = Path(path)
        with source.open("rb") as clip:
            if source.suffix.lower() != ".mp4" or clip.read(8)[4:] != b"ftyp":
                raise ValueError("Supply an MP4 recording")
        if source.stat().st_size > 100_000_000:
            raise ValueError("MP4 exceeds 100 MB. Trim the recording.")
        name = f"demo-{i}.mp4"
        shutil.copyfile(source, out / name)
        files.append(name)
        # The extension turns a standalone video embed into an inline player.
        parts.extend([f"## {label}", f"![Recording {i}](./{name})"])

    for repro, before, after, check in args.regression:
        parts.extend(
            [
                f"## {repro}",
                f"- **Baseline** {before}\n- **PR head** {after}\n- **Check** {check}",
            ]
        )
    parts.append(f"**Not tested** {args.untested}")
    (out / "report.md").write_text("\n\n".join(parts) + "\n", encoding="utf-8")
    # Only these generated files can be sent, even if other files appear later.
    manifest = {
        "head": args.head,
        "files": {name: digest(out / name, args.head) for name in files},
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")


def publish(args: argparse.Namespace) -> None:
    out = args.directory
    if not re.fullmatch("[1-9][0-9]*", args.pr):
        raise ValueError("Supply a MonkeySSH PR number")
    manifest = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
    head = commit(manifest["head"])
    files = manifest["files"]
    if "report.md" not in files:
        raise ValueError("Missing report")
    attachments = []
    for name, expected in files.items():
        if name != "report.md":
            if not MEDIA.fullmatch(name):
                raise ValueError("Unexpected attachment name")
            attachments.extend(["--attach", name])
        path = out / name
        if path.is_symlink() or not path.is_file() or digest(path, head) != expected:
            raise ValueError("Evidence changed. Prepare and review a fresh report.")

    url = f"https://github.com/{REPO}/pull/{args.pr}"
    pr = json.loads(
        subprocess.check_output(["gh", "pr", "view", url, "--json", "headRefOid,state"])
    )
    if pr["state"] != "OPEN" or pr["headRefOid"] != head:
        raise ValueError(
            "Expected an open PR at the tested SHA. Check the target and recapture."
        )
    subprocess.run(
        [
            "gh",
            "pr-artifact",
            "publish",
            url,
            "--name",
            NAME,
            "--commit",
            head,
            "--body-file",
            "report.md",
            *attachments,
        ],
        cwd=out,
        check=True,
    )


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    build = commands.add_parser("prepare", help="Create a new local evidence directory")
    build.add_argument("directory", type=Path)
    build.add_argument("--base", type=commit, required=True)
    build.add_argument("--head", type=commit, required=True)
    for field in ("summary", "environment", "untested"):
        build.add_argument(f"--{field}", required=True)
    for flag, fields in [
        ("compare", ("LABEL", "BEFORE_PNG", "AFTER_PNG")),
        ("demo", ("LABEL", "MP4")),
        ("regression", ("REPRODUCE", "BEFORE", "AFTER", "TEST")),
    ]:
        build.add_argument(
            f"--{flag}", action="append", nargs=len(fields), metavar=fields, default=[]
        )
    build.set_defaults(run=prepare)
    send = commands.add_parser(
        "publish", help="Publish a reviewed directory to an open PR"
    )
    send.add_argument("directory", type=Path)
    send.add_argument("pr")
    send.set_defaults(run=publish)
    args = parser.parse_args(argv)
    try:
        args.run(args)
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
    except (ValueError, OSError, KeyError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
