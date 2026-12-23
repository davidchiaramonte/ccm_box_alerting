#!/usr/bin/env python3
"""Regenerate the Claude Code pointer skills in .claude/skills/ from .agents/skills/.

Each .agents/skills/<name>/SKILL.md is the source of truth. Claude Code looks for
skills in .claude/skills/, so this writes .claude/skills/<name>/SKILL.md with the
same name and description and a body that points to the full skill. Pointers for
skills that no longer exist are removed.

Usage (from the repository root):
  python3 tools/sync_skill_pointers.py           # write
  python3 tools/sync_skill_pointers.py --check   # exit 1 if pointers are out of date
"""

import argparse
import glob
import os
import re
import shutil
import sys

POINTER = """---
name: {name}
description: {description}
---

This is a pointer so Claude Code can find the skill. Read `.agents/skills/{name}/SKILL.md` and follow it; that file and its `scripts/`, `references/` and `assets/` folders are the source of truth.
"""


def frontmatter(path):
  with open(path, encoding="utf-8") as f:
    text = f.read()
  m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
  if not m:
    raise ValueError(f"{path}: no YAML frontmatter")
  fields = {}
  for line in m.group(1).splitlines():
    if ":" in line and not line.startswith(" "):
      key, value = line.split(":", 1)
      fields[key.strip()] = value.strip()
  if not fields.get("name") or not fields.get("description"):
    raise ValueError(f"{path}: frontmatter needs name and description")
  return fields


def main():
  parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
  parser.add_argument("--check", action="store_true", help="don't write; exit 1 if out of date")
  args = parser.parse_args()

  expected = {}
  for skill in sorted(glob.glob(os.path.join(".agents", "skills", "*", "SKILL.md"))):
    fm = frontmatter(skill)
    folder = os.path.basename(os.path.dirname(skill))
    if fm["name"] != folder:
      sys.exit(f"{skill}: name {fm['name']!r} must match its folder {folder!r}")
    expected[os.path.join(".claude", "skills", folder, "SKILL.md")] = POINTER.format(**fm)

  stale = []
  for path, content in expected.items():
    current = open(path, encoding="utf-8").read() if os.path.exists(path) else None
    if current != content:
      stale.append(path)
      if not args.check:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
          f.write(content)
  extra = [d for d in glob.glob(os.path.join(".claude", "skills", "*"))
           if os.path.join(d, "SKILL.md") not in expected]
  if args.check:
    if stale or extra:
      print("OUT OF DATE: " + ", ".join(stale + extra) + ". Run: python3 tools/sync_skill_pointers.py")
      return 1
    print(f"OK: {len(expected)} pointer skills are up to date.")
    return 0
  for d in extra:
    shutil.rmtree(d)
  print(f"Wrote {len(stale)} pointer(s); removed {len(extra)}; {len(expected)} total.")
  return 0


if __name__ == "__main__":
  sys.exit(main())
