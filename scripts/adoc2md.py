#!/usr/bin/env python3
"""Convert the workshop's Antora/AsciiDoc pages to GitHub-flavoured Markdown.

The .adoc files in content/modules/ROOT/pages remain the source of truth (Showroom renders
them). This script regenerates a browsable Markdown copy in docs/ so the workshop can be read
straight from the repository URL on GitHub.

    python3 scripts/adoc2md.py            # regenerate docs/*.md
    python3 scripts/adoc2md.py --check    # exit 1 if docs/ is out of date
    python3 scripts/adoc2md.py --check-fr # exit 1 if the French translation (docs/fr/) drifted

Behaviour:
  * Attributes come from content/antora.yml (e.g. {rhoai_version}, {project_name}); they are
    substituted in prose and in code blocks marked subs="attributes" — the same as Antora.
  * ifeval::[] blocks are evaluated against those attributes (so the docs show the version
    set by rhoai_version in antora.yml).
  * Page order and the index come from content/modules/ROOT/nav.adoc.
  * Images are referenced in place (content/modules/ROOT/assets/images), not copied.

Only the AsciiDoc subset used by this workshop is supported: headings, ordered/unordered lists
with `+` continuations, source/listing blocks, admonitions (paragraph and [X]==== block forms),
open blocks (--), tables (|===), callout lists, block titles, images, xref/link/URL macros and
<<section>> references.
"""
import argparse
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
MODULE = ROOT / "content" / "modules" / "ROOT"
PAGES = MODULE / "pages"
OUT = ROOT / "docs"
IMG_REL = "../content/modules/ROOT/assets/images"

ADMONITIONS = ("NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION")
LIST_RE = re.compile(r"^(\.{1,5}|\*{1,5}|-)\s+(.*)$")
CALLOUT_RE = re.compile(r"^<(\d+)>\s+(.*)$")
HEADING_RE = re.compile(r"^(={1,6})\s+(.*)$")
IFEVAL_RE = re.compile(r'^ifeval::\["?\{([\w-]+)\}"?\s*(==|!=)\s*"?([^"\]]*)"?\]\s*$')


def load_attributes():
    data = yaml.safe_load((ROOT / "content" / "antora.yml").read_text())
    attrs = (data.get("asciidoc") or {}).get("attributes") or {}
    return {k: str(v) for k, v in attrs.items()}


def slugify(text):
    """GitHub heading anchor."""
    s = text.strip().lower()
    s = re.sub(r"[^\w\- ]", "", s)
    return s.replace(" ", "-")


class Converter:
    def __init__(self, attrs, page_names):
        self.attrs = attrs
        self.page_names = page_names

    # ---------------------------------------------------------------- inline
    def subst_attrs(self, text):
        text = re.sub(r"(?<!\\)\{([\w-]+)\}",
                      lambda m: self.attrs.get(m.group(1), m.group(0)), text)
        return text.replace("\\{", "{")

    def inline(self, text):
        text = self.subst_attrs(text)
        # mask code spans so the other substitutions don't touch them, but bold/links can
        # still wrap around them (e.g. *see `foo`*)
        spans = []
        def mask(m):
            spans.append(m.group(0))
            return f"\x00{len(spans) - 1}\x00"
        text = re.sub(r"`[^`]*`", mask, text)
        text = self.inline_text(text)
        return re.sub(r"\x00(\d+)\x00", lambda m: spans[int(m.group(1))], text)

    def inline_text(self, t):
        # xref:page.adoc[Text] / xref:page.adoc#anchor[Text]
        def xref(m):
            target, anchor, label = m.group(1), m.group(2) or "", m.group(3)
            page = target[:-5] if target.endswith(".adoc") else target
            label = label or page
            return f"[{label}]({page}.md{anchor})"
        t = re.sub(r"xref:([\w./-]+?)(#[\w-]+)?\[([^\]]*)\]", xref, t)

        # link:URL[text] and bare URL[text]
        def link(m):
            url, label = m.group(1), m.group(2)
            label = re.sub(r",\s*(window|role|opts)=[^,\]]*", "", label).rstrip("^").strip()
            return f"[{label or url}]({url})"
        t = re.sub(r"(?:link:)?(https?://[^\s\[\]]+)\[([^\]]*)\]", link, t)

        # <<Section title>> / <<id,label>>
        def ref(m):
            inner = m.group(1)
            target, _, label = inner.partition(",")
            return f"[{(label or target).strip()}](#{slugify(target)})"
        t = re.sub(r"<<([^<>]+)>>", ref, t)

        # constrained bold *text* -> **text** (leave existing **text** alone)
        t = re.sub(r"(?<![\w*\\])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![\w*])", r"**\1**", t)
        # inline image:file.png[alt]
        t = re.sub(r"image:([^\s\[]+)\[([^\],]*)[^\]]*\]",
                   lambda m: f"![{m.group(2)}]({IMG_REL}/{m.group(1)})", t)
        return t

    # ---------------------------------------------------------------- blocks
    def convert(self, lines):
        out = []
        i = 0
        n = len(lines)
        list_stack = []      # adoc markers of open list levels, e.g. ['.', '*']
        indent = ""          # content indent of the current list item
        attach = False       # next block attaches to current list item (after '+')
        pending_attr = None  # last [attribute] line seen
        pending_title = None

        def emit(s=""):
            out.append((indent + s) if (s and (attach_now or in_item_text)) else s)

        def end_list():
            nonlocal list_stack, indent
            list_stack = []
            indent = ""

        def md_prefix(level_markers):
            """content indent for nested list items"""
            width = 0
            for mk in level_markers:
                width += 3 if mk.startswith(".") else 2
            return " " * width

        attach_now = False
        in_item_text = False
        prev_blank = True

        while i < n:
            line = lines[i]
            stripped = line.rstrip()

            # ---- blank line
            if not stripped.strip():
                in_item_text = False
                attach = False
                if out and out[-1] != "":
                    out.append("")
                prev_blank = True
                i += 1
                continue

            # ---- list continuation
            if stripped == "+":
                attach = True
                in_item_text = False
                if out and out[-1] != "":
                    out.append("")
                i += 1
                continue

            attach_now = attach and bool(list_stack)

            # ---- block attribute line [source,...] / [NOTE] / [cols=...]
            m = re.match(r"^\[([^\]]*)\]$", stripped)
            if m and not stripped.startswith("[["):
                pending_attr = m.group(1)
                i += 1
                continue

            # ---- block title .Title
            if re.match(r"^\.[A-Za-z0-9`*]", stripped) and not LIST_RE.match(stripped):
                pending_title = self.inline(stripped[1:])
                i += 1
                continue

            # ---- heading
            hm = HEADING_RE.match(stripped)
            if hm:
                end_list()
                level = len(hm.group(1))
                if out and out[-1] != "":
                    out.append("")
                out.append("#" * level + " " + self.inline(hm.group(2)))
                out.append("")
                pending_attr = pending_title = None
                attach = False
                i += 1
                continue

            # ---- listing / source block
            if stripped == "----":
                j = i + 1
                body = []
                while j < n and lines[j].rstrip() != "----":
                    body.append(lines[j].rstrip("\n"))
                    j += 1
                lang = ""
                subs = False
                if pending_attr and (pending_attr.startswith("source") or pending_attr.startswith("listing")):
                    parts = [p.strip() for p in pending_attr.split(",")]
                    if len(parts) > 1 and "=" not in parts[1]:
                        lang = parts[1]
                    subs = "subs=" in pending_attr and "attributes" in pending_attr
                if subs:
                    body = [self.subst_attrs(b) for b in body]
                ind = indent if attach_now else ("" if not list_stack or prev_blank else indent)
                if not attach_now and prev_blank:
                    end_list()
                    ind = ""
                block = []
                if pending_title:
                    block.append(f"**{pending_title}**")
                    block.append("")
                block.append(f"```{lang}")
                block.extend(body)
                block.append("```")
                for b in block:
                    out.append((ind + b) if b else "")
                pending_attr = pending_title = None
                attach = False
                prev_blank = False
                i = j + 1
                continue

            # ---- compound blocks: ==== (example/admonition) and -- (open)
            if stripped in ("====", "--"):
                delim = stripped
                j = i + 1
                depth = 0
                body = []
                while j < n:
                    s = lines[j].rstrip()
                    if s == delim and depth == 0:
                        break
                    body.append(lines[j].rstrip("\n"))
                    j += 1
                inner = self.convert(body)
                kind = (pending_attr or "").strip().upper()
                if kind in ADMONITIONS:
                    title = [f"> **{pending_title}**", ">"] if pending_title else []
                    rendered = [f"> [!{kind}]"] + title + [("> " + x) if x else ">" for x in inner]
                else:
                    rendered = inner
                    if pending_title:
                        rendered = [f"**{pending_title}**", ""] + rendered
                ind = indent if attach_now else ""
                if not attach_now:
                    end_list()
                if out and out[-1] != "":
                    out.append("")
                for r in rendered:
                    out.append((ind + r) if r else "")
                out.append("")
                pending_attr = pending_title = None
                attach = False
                prev_blank = False
                i = j + 1
                continue

            # ---- table
            if stripped == "|===":
                j = i + 1
                raw = []
                while j < n and lines[j].rstrip() != "|===":
                    raw.append(lines[j].rstrip("\n"))
                    j += 1
                ncols = None
                header = False
                if pending_attr:
                    cm = re.search(r'cols="([^"]+)"', pending_attr)
                    if cm:
                        ncols = len(cm.group(1).split(","))
                    header = "header" in pending_attr
                cells = []
                for r in raw:
                    if not r.strip():
                        continue
                    if r.lstrip().startswith("|"):
                        for c in r.split("|")[1:]:
                            cells.append(c.strip())
                    elif cells:
                        cells[-1] += " " + r.strip()
                if not ncols:
                    first = next((r for r in raw if r.strip()), "")
                    ncols = max(1, first.count("|"))
                    header = True
                rows = [cells[k:k + ncols] for k in range(0, len(cells), ncols)]
                ind = indent if attach_now else ""
                if not attach_now:
                    end_list()
                if out and out[-1] != "":
                    out.append("")
                if pending_title:
                    out.append(ind + f"**{pending_title}**")
                    out.append("")
                fmt = lambda row: "| " + " | ".join(self.inline(c).replace("|", "\\|") for c in row) + " |"
                if header and rows:
                    out.append(ind + fmt(rows[0]))
                    body_rows = rows[1:]
                else:
                    out.append(ind + "| " + " | ".join([" "] * ncols) + " |")
                    body_rows = rows
                out.append(ind + "|" + "|".join(["---"] * ncols) + "|")
                for row in body_rows:
                    row = row + [""] * (ncols - len(row))
                    out.append(ind + fmt(row))
                out.append("")
                pending_attr = pending_title = None
                attach = False
                prev_blank = False
                i = j + 1
                continue

            # ---- block image
            im = re.match(r"^image::([^\[]+)\[([^\]]*)\]$", stripped)
            if im:
                alt = im.group(2).split(",")[0].strip()
                ind = indent if (attach_now or (list_stack and not prev_blank)) else ""
                if not ind and list_stack and prev_blank and not attach_now:
                    end_list()
                out.append(ind + f"![{alt}]({IMG_REL}/{im.group(1).strip()})")
                pending_attr = pending_title = None
                attach = False
                prev_blank = False
                i += 1
                continue

            # ---- callout list <1> text
            cm = CALLOUT_RE.match(stripped)
            if cm:
                ind = indent if list_stack else ""
                text = cm.group(2)
                j = i + 1
                while j < n and lines[j].strip() and lines[j].startswith((" ", "\t")) \
                        and not CALLOUT_RE.match(lines[j].strip()):
                    text += " " + lines[j].strip()
                    j += 1
                out.append(ind + f"- `<{cm.group(1)}>` " + self.inline(text))
                pending_attr = pending_title = None
                prev_blank = False
                i = j
                continue

            # ---- list item
            lm = LIST_RE.match(stripped)
            if lm:
                marker, text = lm.group(1), lm.group(2)
                if marker in list_stack:
                    list_stack = list_stack[:list_stack.index(marker) + 1]
                else:
                    list_stack.append(marker)
                parent_indent = md_prefix(list_stack[:-1])
                bullet = "1. " if marker.startswith(".") else "- "
                if pending_title:
                    out.append(parent_indent + f"**{pending_title}**")
                    out.append("")
                    pending_title = None
                out.append(parent_indent + bullet + self.inline(text))
                indent = md_prefix(list_stack)
                in_item_text = True
                attach = False
                pending_attr = None
                prev_blank = False
                i += 1
                continue

            # ---- admonition paragraph NOTE: text
            am = re.match(r"^(NOTE|TIP|IMPORTANT|WARNING|CAUTION):\s+(.*)$", stripped)
            if am:
                kind, text = am.group(1), am.group(2)
                j = i + 1
                while j < n and lines[j].strip() and not lines[j].rstrip() in ("+", "----"):
                    text += " " + lines[j].strip()
                    j += 1
                ind = indent if (attach_now or (list_stack and not prev_blank)) else ""
                if not ind and list_stack:
                    end_list()
                if out and out[-1] != "":
                    out.append("")
                out.append(ind + f"> [!{kind}]")
                out.append(ind + "> " + self.inline(text))
                out.append("")
                attach = False
                pending_attr = pending_title = None
                prev_blank = False
                i = j
                continue

            # ---- plain paragraph line
            if list_stack and (attach_now or in_item_text):
                out.append(indent + self.inline(stripped.strip()))
            else:
                if list_stack and prev_blank:
                    end_list()
                if pending_title and prev_blank:
                    out.append(f"**{pending_title}**")
                    out.append("")
                    pending_title = None
                out.append(self.inline(stripped))
            # a paragraph attached with '+' continues until the blank line
            in_item_text = bool(list_stack) and (attach_now or in_item_text)
            pending_attr = None
            prev_blank = False
            i += 1

        # collapse multiple blank lines
        cleaned = []
        for l in out:
            if l == "" and cleaned and cleaned[-1] == "":
                continue
            cleaned.append(l.rstrip())
        return cleaned


def preprocess(text, attrs):
    """Evaluate ifeval/endif, drop page header attributes and toc macros."""
    # join <<cross references>> that wrap onto the next line
    text = re.sub(r"<<([^<>\n]*)\n([^<>\n]*>>)", r"<<\1 \2", text)
    out = []
    stack = []
    for line in text.splitlines():
        s = line.strip()
        m = IFEVAL_RE.match(s)
        if m:
            name, op, val = m.groups()
            cur = attrs.get(name, "")
            ok = (cur == val) if op == "==" else (cur != val)
            stack.append(ok)
            continue
        if s.startswith("endif::"):
            if stack:
                stack.pop()
            continue
        if s.startswith(("ifdef::", "ifndef::")):
            name = s.split("::")[1].split("[")[0]
            ok = (name in attrs) if s.startswith("ifdef") else (name not in attrs)
            stack.append(ok)
            continue
        if not all(stack):
            continue
        if re.match(r"^:[\w-]+:", s) or s.startswith("toc::") or s.startswith("//"):
            continue
        out.append(line)
    return out


def read_nav():
    entries = []
    for line in (MODULE / "nav.adoc").read_text().splitlines():
        m = re.match(r"^\*+\s+xref:([\w.-]+)\.adoc\[([^\]]*)\]", line.strip())
        if m:
            entries.append((m.group(1), m.group(2)))
    return entries


def build():
    attrs = load_attributes()
    nav = read_nav()
    names = [p for p, _ in nav]
    pages = sorted(PAGES.glob("*.adoc"))
    # pages not in nav go after the nav order
    ordered = [PAGES / f"{p}.adoc" for p in names if (PAGES / f"{p}.adoc").exists()]
    ordered += [p for p in pages if p not in ordered]
    conv = Converter(attrs, names)
    titles = dict(nav)
    files = {}
    for idx, path in enumerate(ordered):
        name = path.stem
        lines = preprocess(path.read_text(), attrs)
        body = conv.convert(lines)
        src = path.relative_to(ROOT).as_posix()
        header = [
            f"<!-- GENERATED from {src} by scripts/adoc2md.py — edit the .adoc, then regenerate. -->",
            "",
        ]
        prev_link = f"[← {titles.get(ordered[idx-1].stem, ordered[idx-1].stem)}]({ordered[idx-1].stem}.md)" if idx > 0 else ""
        next_link = f"[{titles.get(ordered[idx+1].stem, ordered[idx+1].stem)} →]({ordered[idx+1].stem}.md)" if idx + 1 < len(ordered) else ""
        navbar = " | ".join(x for x in (prev_link, "[Index](README.md)", next_link) if x)
        footer = ["", "---", "", navbar, ""]
        files[OUT / f"{name}.md"] = "\n".join(header + body + footer)

    version = attrs.get("rhoai_version", "")
    readme = [
        "<!-- GENERATED by scripts/adoc2md.py — edit content/modules/ROOT/nav.adoc or the pages, then regenerate. -->",
        "",
        f"# {attrs.get('title', '') or 'RHOAI Deploy & Configure Workshop'}",
        "",
        "**English** | [Français](fr/README.md)",
        "",
        f"Browsable Markdown version of the workshop (RHOAI {version} content). The Showroom/Antora source",
        "lives in [`content/modules/ROOT/pages`](../content/modules/ROOT/pages); this folder is generated from it",
        "with `python3 scripts/adoc2md.py`.",
        "",
        "Manifests referenced by the exercises are in [`manifests/`](../manifests).",
        "",
        "## Contents",
        "",
    ]
    for i, (p, title) in enumerate(nav, 1):
        readme.append(f"{i}. [{title}]({p}.md)")
    readme.append("")
    files[OUT / "README.md"] = "\n".join(readme)
    return files


FENCE_RE = re.compile(r"^\s*```")


def code_blocks(text):
    """Contents of fenced code blocks (dedented), in order."""
    blocks, cur, indent = [], None, 0
    for line in text.splitlines():
        if FENCE_RE.match(line):
            if cur is None:
                indent = len(line) - len(line.lstrip())
                cur = []
            else:
                blocks.append("\n".join(cur))
                cur = None
            continue
        if cur is not None:
            cur.append(line[indent:] if line[:indent].strip() == "" else line)
    return blocks


def check_translation(lang="fr"):
    """The French pages are translated by hand, so they can't be regenerated. Detect drift instead:
    every English page must have a translation, and its code blocks (commands, YAML) must be
    identical — a mismatch means the English page changed and the translation needs updating."""
    problems = []
    tdir = OUT / lang
    for en in sorted(OUT.glob("*.md")):
        tr = tdir / en.name
        if not tr.exists():
            problems.append(f"missing translation: {tr.relative_to(ROOT)}")
            continue
        if en.name == "README.md":   # the indexes are written per language; only require existence
            continue
        a, b = code_blocks(en.read_text()), code_blocks(tr.read_text())
        if a != b:
            diff = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
            problems.append(f"code blocks differ: {tr.relative_to(ROOT)} (en={len(a)} {lang}={len(b)}, first difference at block {diff + 1})")
    return problems


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="store_true", help="fail if docs/ is out of date")
    ap.add_argument("--check-fr", action="store_true",
                    help="fail if docs/fr/ is missing pages or its code blocks differ from the English pages")
    args = ap.parse_args()
    if args.check_fr:
        problems = check_translation("fr")
        for pr in problems:
            print(pr)
        print("French translation in sync" if not problems else f"{len(problems)} problem(s)")
        sys.exit(1 if problems else 0)
    files = build()
    stale = [p for p, c in files.items() if not p.exists() or p.read_text() != c]
    if args.check:
        for p in stale:
            print(f"out of date: {p.relative_to(ROOT)}")
        sys.exit(1 if stale else 0)
    OUT.mkdir(exist_ok=True)
    for p, c in files.items():
        p.write_text(c)
    print(f"wrote {len(files)} files to {OUT.relative_to(ROOT)}/ ({len(stale)} changed)")


if __name__ == "__main__":
    main()
