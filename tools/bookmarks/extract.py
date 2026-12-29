"""Extract PotPlayer bookmarks from offline Registry exports."""

import argparse
from collections import Counter
import json
from pathlib import Path, PureWindowsPath
import re
import sys
from typing import NamedTuple


class Bookmark(NamedTuple):
    rootId: str
    path: str
    positionMs: int
    name: str


SECTION = re.compile(r"\[(.+)\\(BMList|BMItem_([0-9]+))\]", re.I)
VALUE = re.compile(r'"([0-9]+)"="(.*)"')


def registry_rows(lines, counts):
    section = None
    for line in lines:
        line = line.strip()
        if line.startswith("["):
            section = SECTION.fullmatch(line)
        elif section and line and not line.startswith(";"):
            # BMList also contains display titles. Empty strings end each list.
            if re.match(r'"[0-9]+_title"=', line, re.I):
                continue
            match = VALUE.fullmatch(line)
            if not match:
                counts["malformed"] += 1
                continue
            index, value = match.groups()
            if value:
                parent, _, item = section.groups()
                yield parent.lower(), item, index, re.sub(r'\\(["\\])', r'\1', value)


def extract(lines, roots, counts):
    # BMItem sections can precede BMList. Keep only the timestamp and name.
    paths = {}
    items = []
    for parent, item, index, value in registry_rows(lines, counts):
        if item is None:
            paths[parent, index] = value
            continue
        fields = value.split("*", 2)
        if len(fields) != 3 or not re.fullmatch("[0-9]{1,19}", fields[0]):
            counts["malformed"] += 1
            continue
        items.append((parent, item, int(fields[0]), fields[1]))

    for parent, item, position, name in items:
        source = paths.get((parent, item))
        if source and "://" in source:
            counts["urls"] += 1
            counts["unmapped"] += 1
            continue
        path = PureWindowsPath(source or "")
        if not source or ".." in path.parts:
            counts["malformed"] += 1
            continue
        for prefix, root_id in roots:
            if path == prefix:
                counts["malformed"] += 1
                break
            if path.is_relative_to(prefix):
                yield Bookmark(root_id, path.relative_to(prefix).as_posix(), position, name)
                break
        else:
            counts["unmapped"] += 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--map", nargs=2, metavar=("PREFIX", "ROOT_ID"),
                        action="append", required=True)
    parser.add_argument("backups", type=Path, nargs="+")
    args = parser.parse_args()
    mapping = {}
    for prefix, root_id in args.map:
        path = PureWindowsPath(prefix)
        if not path.is_absolute() or ".." in path.parts or not root_id.strip():
            parser.error("expected an absolute Windows prefix and a nonempty root ID")
        if path in mapping:
            parser.error("duplicate Windows prefix")
        mapping[path] = root_id
    roots = sorted(mapping.items(), key=lambda pair: len(pair[0].parts), reverse=True)

    counts = Counter(malformed=0, unmapped=0, urls=0, duplicates=0)
    bookmarks = set()
    for number, backup in enumerate(args.backups, 1):
        try:
            with backup.open(encoding="utf-16") as lines:
                if next(lines, "").strip() not in ("REGEDIT4", "Windows Registry Editor Version 5.00"):
                    parser.error(f"invalid registry header in backup {number}")
                for bookmark in extract(lines, roots, counts):
                    if bookmark in bookmarks:
                        counts["duplicates"] += 1
                    bookmarks.add(bookmark)
        except (OSError, UnicodeError):
            parser.error(f"cannot read backup {number} as a UTF-16 registry export")

    counts["exported"] = len(bookmarks)
    print(json.dumps([b._asdict() for b in sorted(bookmarks)], indent=2))
    print(json.dumps(counts), file=sys.stderr)


if __name__ == "__main__":
    main()
