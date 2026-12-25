"""Classes and freshness of the grapheme table shared by MonkeyMux and the client.

The UCD files are not in the repository: set UCD_DIR to a directory holding
them (see scripts/generate_unicode_grapheme_tables.py) to run these tests.
"""

import os
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import generate_unicode_grapheme_tables as generator

UCD_DIR = os.environ.get('UCD_DIR')
C = generator.CLASS


@unittest.skipUnless(UCD_DIR, 'set UCD_DIR to the Unicode data files')
class GraphemeTableTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.table = generator.property_table(Path(UCD_DIR))

    def test_classes(self):
        classes = {
            0x41: 'other', 0x0301: 'incb_extend', 0x200D: 'zwj', 0x200C: 'zwnj',
            0x1F1FA: 'regional_indicator', 0x1F468: 'emoji_modifier_base',
            0x1F3FB: 'emoji_modifier', 0x2665: 'extended_pictographic',
            0x0915: 'incb_consonant', 0x094D: 'incb_linker_extend', 0x093F: 'spacing_mark',
            0x1100: 'l', 0x1161: 'v', 0x11A8: 't', 0xAC00: 'lv', 0xAC01: 'lvt',
            0x0600: 'prepend', 0x0D: 'other', 0xFE0F: 'incb_extend',
        }
        for code_point, name in classes.items():
            with self.subTest(code_point=hex(code_point)):
                self.assertEqual(self.table[code_point] & ~generator.VS_BASE, C[name])
        for base in (0x23, 0x31, 0x2665, 0x231A):
            self.assertTrue(self.table[base] & generator.VS_BASE, hex(base))
        for other in (0x41, 0x1F468):
            self.assertFalse(self.table[other] & generator.VS_BASE, hex(other))

    def test_checked_in_tables_are_current(self):
        self.assertEqual(generator.main(['--check', '--ucd', UCD_DIR]), 0)


if __name__ == '__main__':
    unittest.main()
