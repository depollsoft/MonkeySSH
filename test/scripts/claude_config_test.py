"""Keeps what Claude Code reads in .claude in step with the repository."""

import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import sync_claude_skills as sync  # noqa: E402


class ClaudeConfigTest(unittest.TestCase):
    def test_every_skill_is_visible(self):
        self.assertEqual(sync.outdated(ROOT), [], 'Run python3 scripts/sync_claude_skills.py')
        self.assertIn('prepare-release', sync.expected(ROOT))

    def test_a_pointer_keeps_the_front_matter_and_names_the_skill(self):
        text = sync.pointer('demo', '---\r\nname: demo\r\ndescription: a --- b\r\n---\r\n\r\n# Long text\r\n')
        self.assertTrue(text.startswith('---\nname: demo\ndescription: a --- b\n---\n'), text)
        self.assertIn('.agents/skills/demo/SKILL.md', text)
        self.assertNotIn('Long text', text)

    def test_settings_hold_only_environment_variables(self):
        # Permissions and hooks in here would apply to everyone who opens the repository.
        settings = json.loads((ROOT / '.claude' / 'settings.json').read_text(encoding='utf-8'))
        self.assertEqual(list(settings), ['env'])

    def test_skills_teach_the_imports_that_ci_accepts(self):
        for skill in (ROOT / '.agents' / 'skills').glob('flutter-*/SKILL.md'):
            text = skill.read_text(encoding='utf-8')
            for library in ('material', 'cupertino'):
                self.assertNotIn(f'package:flutter/{library}.dart', text, skill.parent.name)


if __name__ == '__main__':
    unittest.main()
