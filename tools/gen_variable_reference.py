#!/usr/bin/env python3
"""Generate the Terraform variable reference used by the agent skills.

Reads terraform/variables.tf and writes a Markdown table of every variable
(type, default, description, notes) to the deploy skill's
references/variables.md, so the reference can't drift from the code.

Usage (from the repository root):
  python3 tools/gen_variable_reference.py            # write the reference
  python3 tools/gen_variable_reference.py --check    # exit 1 if it is out of date
  python3 tools/gen_variable_reference.py --variables terraform/variables.tf \
      --out .agents/skills/<name>-deploy/references/variables.md

Standard library only (Python 3.8+). The parser understands the subset of HCL
used in variables.tf: variable blocks, string literals, heredocs, comments and
nested blocks such as validation { ... }.
"""

import argparse
import difflib
import glob
import os
import re
import sys

BANNER_BORDER = re.compile(r"^\s*#\s*[#=]{3,}\s*$|^\s*#{3,}\s*$")
BANNER_TITLE = re.compile(r"^\s*#\s*(.*?)\s*#*\s*$")
VARIABLE_START = re.compile(r'^variable\s+"([^"]+)"\s*\{', re.M)
HEREDOC_START = re.compile(r"<<-?\s*([A-Za-z_][A-Za-z0-9_]*)")
ATTRIBUTE_START = re.compile(r"[ \t]*([A-Za-z_][A-Za-z0-9_]*)[ \t]*(=|\{)")


def _skip_string(text, j):
  """Returns the index just after the closing quote of the string starting at text[j]."""
  j += 1
  while j < len(text):
    c = text[j]
    if c == "\\":
      j += 2
      continue
    if c == '"':
      return j + 1
    j += 1
  return j


def _skip_heredoc(text, j):
  m = HEREDOC_START.match(text, j)
  if not m:
    return None
  end = re.compile(r"^\s*" + re.escape(m.group(1)) + r"\s*$", re.M).search(text, m.end())
  return end.end() if end else len(text)


def _block_end(text, start):
  """Given the index just after an opening brace, returns the index of its matching '}'."""
  depth = 1
  j = start
  while j < len(text):
    c = text[j]
    if c == '"':
      j = _skip_string(text, j)
      continue
    if c == "#" or text.startswith("//", j):
      nl = text.find("\n", j)
      j = len(text) if nl == -1 else nl
      continue
    if text.startswith("/*", j):
      end = text.find("*/", j + 2)
      j = len(text) if end == -1 else end + 2
      continue
    if text.startswith("<<", j):
      k = _skip_heredoc(text, j)
      if k is not None:
        j = k
        continue
    if c in "{[(":
      depth += 1
    elif c in "}])":
      depth -= 1
      if depth == 0:
        return j
    j += 1
  return len(text)


def _top_level_attributes(body):
  """Returns ({name: raw_value}, [nested block names]) for depth 0 of a block body."""
  attrs = {}
  nested = []
  j = 0
  while j < len(body):
    line_end = body.find("\n", j)
    line_end = len(body) if line_end == -1 else line_end
    m = ATTRIBUTE_START.match(body, j)
    if not m:
      j = line_end + 1
      continue
    name, kind = m.group(1), m.group(2)
    if kind == "{":
      nested.append(name)
      j = _block_end(body, m.end()) + 1
      continue
    # Attribute value: read to the end of the line, extended while brackets are open.
    k = m.end()
    depth = 0
    value_end = None
    while k < len(body):
      c = body[k]
      if c == '"':
        k = _skip_string(body, k)
        continue
      if body.startswith("<<", k):
        h = _skip_heredoc(body, k)
        if h is not None:
          k = h
          continue
      if c == "#" or body.startswith("//", k):
        if depth == 0 and value_end is None:
          value_end = k
        nl = body.find("\n", k)
        k = len(body) if nl == -1 else nl
        continue
      if c in "{[(":
        depth += 1
      elif c in "}])":
        depth -= 1
      elif c == "\n" and depth == 0:
        break
      k += 1
    attrs[name] = body[m.end():value_end if value_end is not None else k].strip()
    j = k + 1
  return attrs, nested


def _string_value(raw):
  raw = raw.strip()
  if raw.startswith('"') and raw.endswith('"') and len(raw) >= 2:
    inner = raw[1:-1]
    return re.sub(r'\\(["\\nt])', lambda m: {"n": " ", "t": " "}.get(m.group(1), m.group(1)), inner)
  m = HEREDOC_START.match(raw)
  if m:
    lines = raw.splitlines()[1:-1]
    return " ".join(line.strip() for line in lines)
  return raw


def _compact(raw, limit=90):
  value = re.sub(r"\s+", " ", raw.strip())
  value = re.sub(r"([\[{])\s+", r"\1", value)
  value = re.sub(r"\s+([\]}])", r"\1", value)
  value = re.sub(r",\s*([\]}])", r"\1", value)
  if len(value) > limit:
    value = value[: limit - 1].rstrip() + "…"
  return value


def _md(text):
  return text.replace("|", "\\|").replace("\n", " ").strip()


def _banners(text):
  """Returns [(offset, title, intro)] for section banners (a title line between two border lines)."""
  lines = text.splitlines(keepends=True)
  offsets = []
  pos = 0
  for line in lines:
    offsets.append(pos)
    pos += len(line)
  result = []
  i = 0
  while i < len(lines) - 2:
    if (BANNER_BORDER.match(lines[i]) and BANNER_BORDER.match(lines[i + 2])
        and not BANNER_BORDER.match(lines[i + 1])):
      title_match = BANNER_TITLE.match(lines[i + 1])
      title = title_match.group(1).strip() if title_match else ""
      if title:
        intro = []
        k = i + 3
        while k < len(lines) and lines[k].lstrip().startswith("#") and not BANNER_BORDER.match(lines[k]):
          intro.append(lines[k].strip().lstrip("#").strip())
          k += 1
        result.append((offsets[i], title, " ".join(t for t in intro if t)))
        i = k
        continue
    i += 1
  return result


def parse_variables(text):
  variables = []
  for m in VARIABLE_START.finditer(text):
    end = _block_end(text, m.end())
    attrs, nested = _top_level_attributes(text[m.end():end])
    variables.append({
        "name": m.group(1),
        "offset": m.start(),
        "type": _compact(attrs.get("type", "any"), 60),
        "default": attrs.get("default"),
        "description": _string_value(attrs.get("description", "")),
        "sensitive": attrs.get("sensitive", "").strip() == "true",
        "nullable": attrs.get("nullable", "").strip() == "true",
        "validations": nested.count("validation"),
    })
  return variables


def render(variables, banners, source_rel, generator_rel):
  required = [v["name"] for v in variables if v["default"] is None]
  out = [
      "# Terraform variables (generated)",
      "",
      f"Generated from `{source_rel}` by `{generator_rel}`. Don't edit this file by hand:"
      f" after changing variables, run `python3 {generator_rel}` from the repository root"
      " (`--check` reports drift).",
      "",
      "Defaults are the Terraform defaults; an environment `.tfvars` file may override them."
      " A variable marked **required** has no default and must be set in the `.tfvars` file.",
      "",
      f"**{len(variables)} variables.** Required: "
      + (", ".join(f"`{n}`" for n in required) if required else "none") + ".",
      "",
  ]
  sections = []
  for v in variables:
    title, intro = "Variables", ""
    for offset, banner_title, banner_intro in banners:
      if offset < v["offset"]:
        title, intro = banner_title, banner_intro
    if not sections or sections[-1][0] != title:
      sections.append((title, intro, []))
    sections[-1][2].append(v)
  for title, intro, items in sections:
    out.append(f"## {title}")
    out.append("")
    if intro:
      out.append(_md(intro))
      out.append("")
    out.append("| Variable | Type | Default | Description | Notes |")
    out.append("| :--- | :--- | :--- | :--- | :--- |")
    for v in items:
      default = "**required**" if v["default"] is None else f"`{_md(_compact(v['default']))}`"
      notes = [flag for flag, on in (("sensitive", v["sensitive"]), ("nullable", v["nullable"]),
                                     ("validated", v["validations"])) if on]
      out.append(f"| `{v['name']}` | `{_md(v['type'])}` | {default} | {_md(v['description'])} | {', '.join(notes)} |")
    out.append("")
  return "\n".join(out).rstrip() + "\n"


def main():
  parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
  parser.add_argument("--variables", default="terraform/variables.tf", help="path to variables.tf")
  parser.add_argument("--out", help="output Markdown path (default: the single .agents/skills/*-deploy/references/variables.md)")
  parser.add_argument("--check", action="store_true", help="don't write; exit 1 if the reference is out of date")
  args = parser.parse_args()

  root = os.getcwd()
  out = args.out
  if not out:
    candidates = sorted(glob.glob(os.path.join(root, ".agents", "skills", "*-deploy")))
    if len(candidates) != 1:
      sys.exit("Found %d deploy skills under .agents/skills; pass --out." % len(candidates))
    out = os.path.join(candidates[0], "references", "variables.md")

  with open(args.variables, encoding="utf-8") as f:
    text = f.read()
  content = render(parse_variables(text), _banners(text),
                   os.path.relpath(args.variables, root).replace(os.sep, "/"),
                   os.path.relpath(os.path.abspath(__file__), root).replace(os.sep, "/"))

  existing = None
  if os.path.exists(out):
    with open(out, encoding="utf-8") as f:
      existing = f.read()
  rel_out = os.path.relpath(out, root).replace(os.sep, "/")
  if args.check:
    if existing == content:
      print(f"OK: {rel_out} is up to date.")
      return 0
    print(f"OUT OF DATE: {rel_out}. Run: python3 tools/gen_variable_reference.py")
    for line in difflib.unified_diff((existing or "").splitlines(), content.splitlines(),
                                     "current", "generated", lineterm="", n=0):
      print(line)
    return 1
  os.makedirs(os.path.dirname(out), exist_ok=True)
  with open(out, "w", encoding="utf-8", newline="\n") as f:
    f.write(content)
  print(f"Wrote {rel_out} ({content.count(chr(10))} lines).")
  return 0


if __name__ == "__main__":
  sys.exit(main())
