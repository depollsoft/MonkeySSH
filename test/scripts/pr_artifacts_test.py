"""Local PR evidence generation and the boundary with GitHub."""

import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from PIL import Image, PngImagePlugin

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import pr_artifacts as artifacts

BASE = "b" * 40
HEAD = "a" * 40
REGRESSION = ["--regression", "Restore chat", "Two shells", "One chat", "test_restore"]


class ArtifactsTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.out = root / "review evidence"
        self.report = self.out / "report.md"
        self.before = root / "private source name.png"
        self.after = root / "after.png"
        self.clip = root / "capture.mp4"
        self.compare = ["--compare", "Dark mode", str(self.before), str(self.after)]
        self.demo = ["--demo", "Switch window", str(self.clip)]
        self.send = ["publish", str(self.out), "123"]

    def prepare(self, *evidence):
        with contextlib.redirect_stdout(io.StringIO()):
            artifacts.main(
                [
                    "prepare",
                    str(self.out),
                    "--head",
                    HEAD,
                    "--base",
                    BASE,
                    "--summary",
                    "Restore chat",
                    "--environment",
                    "Simulated",
                    "--untested",
                    "Devices",
                    *evidence,
                ]
            )

    def rejected(self, function, *args):
        with (
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaises(SystemExit) as error,
        ):
            function(*args)
        self.assertNotEqual(error.exception.code, 0)

    def test_comparison_counts_pixels_once_and_strips_source_metadata(self):
        image = Image.new("RGBA", (2, 2), "black")
        meta = PngImagePlugin.PngInfo()
        meta.add_text("Comment", "private")
        image.save(self.before, pnginfo=meta)
        image.putpixel((1, 0), (1, 2, 3, 255))
        image.putpixel((0, 1), (0, 0, 0, 254))
        image.save(self.after)
        self.prepare(
            *self.compare, "--compare", "Control", str(self.after), str(self.after)
        )
        body = self.report.read_text(encoding="utf-8")
        self.assertIn("50.00%", body)
        self.assertIn("0.00%", body)
        self.assertNotIn("private", body)
        with Image.open(self.out / "view-1-before.png") as before:
            self.assertNotIn("Comment", before.info)
        with Image.open(self.out / "view-1-changes.png") as diff:
            self.assertEqual(diff.getpixel((1, 0)), (255, 35, 112))
            self.assertEqual(diff.getpixel((0, 1)), (255, 35, 112))
            self.assertEqual(diff.getpixel((0, 0)), (0, 0, 0))

    def test_mismatched_dimensions_cannot_silently_crop_the_diff(self):
        Image.new("RGB", (2, 3)).save(self.before)
        Image.new("RGB", (3, 2)).save(self.after)
        self.rejected(self.prepare, *self.compare)
        self.assertFalse(self.out.exists())

    def test_rejects_empty_reports_and_invalid_media(self):
        self.rejected(self.prepare)
        self.clip.write_bytes(b"ordinary text")
        self.rejected(self.prepare, *self.demo)

    @mock.patch.object(artifacts.subprocess, "run")
    @mock.patch.object(artifacts.subprocess, "check_output")
    def test_only_explicit_publication_sends_reviewed_files_for_the_tested_head(
        self, view, run
    ):
        Image.new("RGB", (2, 2)).save(self.before)
        Image.new("RGB", (2, 2), "white").save(self.after)
        self.clip.write_bytes(b"\x00\x00\x00\x18ftypmp42")
        self.prepare(*self.compare, *self.demo, *REGRESSION)
        view.assert_not_called()
        run.assert_not_called()
        body = self.report.read_text(encoding="utf-8")
        for value in [BASE, HEAD, "Devices", "Simulated", *REGRESSION[1:]]:
            self.assertIn(value, body)
        self.assertIn("\n\n![Recording 1](./demo-1.mp4)\n\n", body)
        (self.out / "demo-2.mp4").write_bytes(b"unrelated")
        view.return_value = json.dumps({"state": "OPEN", "headRefOid": HEAD})
        artifacts.main(self.send)
        url = "https://github.com/depollsoft/MonkeySSH/pull/123"
        view.assert_called_once_with(
            ["gh", "pr", "view", url, "--json", "headRefOid,state"]
        )
        run.assert_called_once_with(
            [
                "gh",
                "pr-artifact",
                "publish",
                url,
                "--name",
                "MonkeySSH verification",
                "--commit",
                HEAD,
                "--body-file",
                "report.md",
                "--attach",
                "view-1-before.png",
                "--attach",
                "view-1-after.png",
                "--attach",
                "view-1-changes.png",
                "--attach",
                "demo-1.mp4",
            ],
            cwd=self.out,
            check=True,
        )

    @mock.patch.object(artifacts.subprocess, "run")
    @mock.patch.object(artifacts.subprocess, "check_output")
    def test_stale_or_closed_pr_stops_before_publication(self, view, run):
        self.prepare(*REGRESSION)
        for state, oid in [("OPEN", BASE), ("CLOSED", HEAD), ("MERGED", HEAD)]:
            view.return_value = json.dumps({"state": state, "headRefOid": oid})
            self.rejected(artifacts.main, self.send)
        run.assert_not_called()

    @mock.patch.object(artifacts.subprocess, "check_output")
    def test_cannot_relabel_evidence_for_a_new_commit_or_reuse_the_directory(
        self, view
    ):
        self.prepare(*REGRESSION)
        self.rejected(self.prepare, *REGRESSION)
        manifest = self.out / "manifest.json"
        data = json.loads(manifest.read_text(encoding="utf-8"))
        data["head"] = BASE
        manifest.write_text(json.dumps(data), encoding="utf-8")
        self.rejected(artifacts.main, self.send)
        view.assert_not_called()

    @mock.patch.object(artifacts.subprocess, "check_output")
    def test_changed_files_or_paths_outside_the_report_stop_before_network(self, view):
        self.prepare(*REGRESSION)
        self.report.write_text("new content", encoding="utf-8")
        self.rejected(artifacts.main, self.send)
        manifest = self.out / "manifest.json"
        data = json.loads(manifest.read_text(encoding="utf-8"))
        self.before.write_bytes(b"private")
        data["files"] = {
            "report.md": artifacts.digest(self.report, HEAD),
            "../private source name.png": artifacts.digest(self.before, HEAD),
        }
        manifest.write_text(json.dumps(data), encoding="utf-8")
        self.rejected(artifacts.main, self.send)
        view.assert_not_called()

    @mock.patch.object(artifacts.subprocess, "run")
    @mock.patch.object(artifacts.subprocess, "check_output")
    def test_text_only_publish_propagates_extension_failure(self, view, run):
        self.prepare(*REGRESSION)
        view.return_value = json.dumps({"state": "OPEN", "headRefOid": HEAD})
        run.side_effect = subprocess.CalledProcessError(1, "gh")
        self.rejected(artifacts.main, self.send)
        self.assertNotIn("--attach", run.call_args.args[0])
        run.assert_called_once()


if __name__ == "__main__":
    unittest.main()
