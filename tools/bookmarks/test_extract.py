import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


HEADER = "Windows Registry Editor Version 5.00\n"
PROFILE = r'''
[Example\BMItem_2]
"0"="250*Scene \"A\"*thumbnail"
"1"="0*始まり*"
"2"="250*Other*thumbnail"
"3"=""

[Example\BMList]
"2"="D:\\Library\\Shows\\冬\\Clip.mkv"
"2_title"="Ignored"
"3"=""

[Unrelated]
"0"="1*ignored*thumbnail"
'''


class ExtractTest(unittest.TestCase):
    def run_tool(self, *profiles, header=HEADER):
        with tempfile.TemporaryDirectory() as folder:
            files = []
            for i, profile in enumerate(profiles):
                path = Path(folder) / f"private-{i}.reg"
                if profile is not None:
                    path.write_text(header + profile, encoding="utf-16")
                files.append(path)
            return subprocess.run(
                [sys.executable, Path(__file__).with_name("extract.py"),
                 "--map", "D:/Library", "all",
                 "--map", "d:/library/shows", "shows", *files],
                capture_output=True, text=True,
            )

    def test_exact_duplicates_and_longest_prefix(self):
        other = PROFILE.replace("thumbnail", "different").replace("Other", "New")
        result = self.run_tool(PROFILE, other)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.run_tool(other, PROFILE, header="REGEDIT4\n").stdout)
        self.assertEqual(json.loads(result.stdout), [
            dict(rootId="shows", path="冬/Clip.mkv", positionMs=ms, name=name)
            for ms, name in [(0, "始まり"), (250, "New"), (250, "Other"), (250, 'Scene "A"')]
        ])
        self.assertEqual(json.loads(result.stderr),
                         dict(exported=4, duplicates=2, malformed=0, unmapped=0, urls=0))

    def test_errors_are_counts_only(self):
        result = self.run_tool(r'''
[Example\BMList]
"0"="D:\\Library2\\private.mkv"
"1"="https://private.invalid/video"
"2"="D:\\Library\\..\\private.mkv"
[Example\BMItem_0]
"0"="1*private*image"
[Example\BMItem_1]
"0"="1*private*image"
[Example\BMItem_2]
"0"="1*private*image"
[Other\BMItem_0]
"0"="1*private*image"
"1"="-1*private*image"
"2"="private"
"3"=broken
''')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout), [])
        self.assertEqual(json.loads(result.stderr),
                         dict(exported=0, duplicates=0, malformed=5, unmapped=2, urls=1))

    def test_invalid_backup_fails_without_partial_output(self):
        result = self.run_tool(PROFILE, None)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertNotIn("private", result.stderr)
