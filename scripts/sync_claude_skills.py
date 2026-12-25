#!/usr/bin/env python3
"""Make the skills in .agents/skills visible to Claude Code, which reads only .claude/skills.

A symlink did this before, but Git for Windows checks a symlink out as a text
file, so Claude Code found no skills there. Each skill now has a short file that
points to the real one. Run this after adding, renaming or describing a skill;
`--check` only reports what is out of date.
"""

from __future__ import annotations

from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[1]


def pointer(name: str, source: str) -> str:
    """The skill's own front matter, which is all Claude Code lists, and where to find the rest."""
    front = source.replace('\r\n', '\n').split('---\n', 2)[1]
    return (f'---\n{front}---\n\nRead `.agents/skills/{name}/SKILL.md` in the repository root and follow it. '
            f'Paths in it are relative to `.agents/skills/{name}/`.\n')


def expected(root: Path) -> dict[str, str]:
    return {
        file.parent.name: pointer(file.parent.name, file.read_text(encoding='utf-8'))
        for file in sorted((root / '.agents' / 'skills').glob('*/SKILL.md'))
    }


def outdated(root: Path) -> list[str]:
    target, wanted = root / '.claude' / 'skills', expected(root)
    present = {file.parent.name for file in target.glob('*/SKILL.md')} if target.is_dir() else set()
    return sorted((present - wanted.keys()) | {
        name for name, text in wanted.items()
        if name not in present or (target / name / 'SKILL.md').read_text(encoding='utf-8') != text
    })


def main() -> int:
    names = outdated(ROOT)
    if '--check' in sys.argv[1:]:
        if names:
            print(f'Out of date in .claude/skills: {", ".join(names)}. Run python3 scripts/sync_claude_skills.py')
        return 1 if names else 0
    target, wanted = ROOT / '.claude' / 'skills', expected(ROOT)
    if target.is_symlink() or target.is_file():
        target.unlink()
    for name in names:
        if name in wanted:
            (target / name).mkdir(parents=True, exist_ok=True)
            (target / name / 'SKILL.md').write_text(wanted[name], encoding='utf-8', newline='\n')
        else:
            shutil.rmtree(target / name)
    print(f'Updated: {", ".join(names) or "nothing"}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
