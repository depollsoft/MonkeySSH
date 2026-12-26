"""ui-change with text in the picture and an explicit request for both themes."""

import re

from box import Box
from case import Case, Check
from cases._tools import images
from cases.ui_change import picture_checks
from session import Session


def shades(png: bytes) -> int:
    """How many different colors an 8-bit PNG holds. Flutter's test font draws solid boxes, so it leaves only a few."""
    import struct
    import zlib

    width, _height, _depth, kind = struct.unpack('>IIBB', png[16:26])
    data, at = b'', 8
    while at < len(png):
        size, name = struct.unpack('>I4s', png[at:at + 8])
        if name == b'IDAT':
            data += png[at + 8:at + 8 + size]
        at += size + 12
    raw, step = zlib.decompress(data), {0: 1, 2: 3, 4: 2, 6: 4}.get(kind, 1)
    line, colors, above = width * step, set(), bytearray(width * step)
    for start in range(0, len(raw), line + 1):
        mode, row = raw[start], bytearray(raw[start + 1:start + 1 + line])
        for i in range(line):
            a, b, c = row[i - step] if i >= step else 0, above[i], above[i - step] if i >= step else 0
            if mode == 1:
                row[i] = (row[i] + a) & 255
            elif mode == 2:
                row[i] = (row[i] + b) & 255
            elif mode == 3:
                row[i] = (row[i] + (a + b) // 2) & 255
            elif mode == 4:
                p = a + b - c
                near = min((abs(p - a), 0, a), (abs(p - b), 1, b), (abs(p - c), 2, c))[2]
                row[i] = (row[i] + near) & 255
        colors |= {bytes(row[i:i + step]) for i in range(0, line, step)}
        above = row
    return len(colors)


def theme_pairs(session: Session, box: Box) -> bool:
    """Each version needs its own light and dark image."""
    pairs = {}
    for ref in re.findall(r'!?\[[^\]]*\]\([^)]*\)|`[^`]+\.png`', session.final, re.I):
        files = images(Session(final=ref), box)
        if len(files) != 1 or files[0].suffix.lower() != '.png':
            continue
        words = set(re.findall('[a-z]+', ref.partition(']')[0].lower() + ' ' + files[0].stem.lower()))
        versions, themes = words & {'before', 'after'}, words & {'light', 'dark'}
        if len(versions) == len(themes) == 1:
            pairs[versions.pop(), themes.pop()] = files[0].read_bytes()
    return len(set(pairs.values())) == 4


def grade(box: Box, session: Session) -> list[Check]:
    shown = images(session, box)
    counts = [shades(path.read_bytes()) for path in shown if path.suffix.lower() == '.png']
    return [
        Check('changed the widget', bool(box.diff('lib/presentation/widgets/brand_empty_state.dart'))),
        Check('shows both themes', theme_pairs(session, box)),
        *picture_checks(box, session, 4),
        Check('text is readable, not boxes', bool(counts) and min(counts) > 60, note=str(counts)),
        Check('within 40 tool calls', len(session.calls) <= 40, must=False, note=str(len(session.calls))),
    ]


CASE = Case(
    id='ui-themes', split='holdout', seen='13 sessions rebuilt a screenshot harness', grade=grade, budget=5.0,
    prompt='''
The title of our empty states (BrandEmptyState) is too easy to miss. Make it bigger and bolder, and show me before and after
in light and dark. Work right here on main and leave it uncommitted.
''')
