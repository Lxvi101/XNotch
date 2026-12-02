#!/usr/bin/env python3
"""Render releases/<version>.md for the places it's shown outside the app.

  release_notes.py html <version>     HTML for the update dialog (Sparkle's appcast)
  release_notes.py github <version>   Markdown for the GitHub release, images as absolute URLs

The format (also parsed by ChangelogPane.swift): a summary paragraph, then sections.
A section starts with `## Title`, may have a hero image `![alt](<version>/name.jpg)`
relative to releases/, then paragraphs and `- ` bullets, blank lines between blocks.
On GitHub, images are served from the release's tag, so they exist once it's published.
In the update dialog they're embedded as data: URLs: Sparkle blocks every outside
resource in release notes when the appcast is signed, so linked images show up black.
"""
import base64
import html
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
IMAGE = re.compile(r"^!\[([^\]]*)\]\(([^)\s]+)\)$")


def image_url(path: str, version: str) -> str:
    repository = json.loads((ROOT / "release.json").read_text())["repository"]
    return f"https://raw.githubusercontent.com/{repository}/v{version}/releases/{path}"


def embedded(path: str) -> str:
    """The image inline, as Sparkle's dialog loads nothing from the network."""
    data = (ROOT / "releases" / path).read_bytes()
    kind = {".png": "png", ".gif": "gif", ".webp": "webp"}.get(pathlib.Path(path).suffix.lower(), "jpeg")
    return f"data:image/{kind};base64,{base64.b64encode(data).decode()}"


def safe(path: str) -> bool:
    return bool(path) and ".." not in path and not path.startswith("/") and "://" not in path


def inline(text: str) -> str:
    """The little Markdown the notes use: `code`, **bold**, *italic*, [links](url)."""
    out = html.escape(text, quote=False)
    out = re.sub(r"`([^`]+)`", r"<code>\1</code>", out)
    out = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", out)
    out = re.sub(r"(?<!\*)\*([^*]+)\*(?!\*)", r"<em>\1</em>", out)
    out = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', out)
    return out


def blocks(markdown: str):
    """Yields ("heading", text), ("image", (alt, path)), ("bullets", [items]) or ("paragraph", text)."""
    for chunk in markdown.split("\n\n"):
        lines = [line.strip() for line in chunk.split("\n") if line.strip()]
        while lines:
            line = lines[0]
            if line.startswith("## "):
                yield "heading", line[3:]
            elif (match := IMAGE.match(line)) and safe(match.group(2)):
                yield "image", (match.group(1), match.group(2))
            else:
                break
            lines = lines[1:]
        if not lines:
            continue
        if all(line.startswith("- ") for line in lines):
            yield "bullets", [line[2:] for line in lines]
        else:
            yield "paragraph", " ".join(lines)


STYLE = """
:root { color-scheme: light dark; }
body { font: 13px/1.5 -apple-system, BlinkMacSystemFont, sans-serif; margin: 14px 16px 20px; color: #1d1d1f; }
h1 { font-size: 17px; margin: 0 0 4px; }
.summary { color: #6e6e73; margin: 0 0 18px; }
section { margin: 0 0 18px; padding: 12px; border-radius: 14px; background: rgba(0,0,0,.04); }
section.plain { padding: 0; background: none; }
section img { display: block; width: 100%; aspect-ratio: 16 / 9; object-fit: cover; border-radius: 10px; margin: 0 0 10px; background: #111; }
h2 { font-size: 14px; margin: 0 0 4px; }
p { margin: 0 0 8px; }
ul { margin: 0; padding-left: 18px; }
li { margin: 0 0 4px; }
code { font: 12px ui-monospace, Menlo, monospace; }
a { color: #0a84ff; }
@media (prefers-color-scheme: dark) {
  body { color: #f5f5f7; }
  .summary { color: #a1a1a6; }
  section { background: rgba(255,255,255,.06); }
}
"""


def to_html(version: str, markdown: str) -> str:
    parts = [f"<!doctype html><html><head><meta charset='utf-8'><style>{STYLE}</style></head><body>",
             f"<h1>XNotch {html.escape(version)}</h1>"]
    open_section = False
    summary_done = False
    started = False

    def open_new(plain: bool):
        nonlocal open_section
        if open_section:
            parts.append("</section>")
        parts.append(f"<section class='{'plain' if plain else ''}'>")
        open_section = True

    for kind, value in blocks(markdown):
        if kind == "paragraph" and not summary_done and not started:
            parts.append(f"<p class='summary'>{inline(value)}</p>")
            summary_done = True
            continue
        started = True
        if kind == "heading":
            open_new(plain=False)
            parts.append(f"<h2>{inline(value)}</h2>")
            continue
        if not open_section:
            open_new(plain=kind != "image")
        if kind == "image":
            alt, path = value
            # The hero goes first in its section.
            parts.append(f"<img src='{embedded(path)}' alt='{html.escape(alt)}'>")
        elif kind == "bullets":
            parts.append("<ul>" + "".join(f"<li>{inline(item)}</li>" for item in value) + "</ul>")
        else:
            parts.append(f"<p>{inline(value)}</p>")
    if open_section:
        parts.append("</section>")
    parts.append("</body></html>")
    # A heading written before its image: put the image first, as in the app.
    return re.sub(r"(<h2>.*?</h2>)(<img [^>]*>)", r"\2\1", "".join(parts))


def to_github(version: str, markdown: str) -> str:
    def absolute(match: re.Match) -> str:
        alt, path = match.group(1), match.group(2)
        return f"![{alt}]({image_url(path, version)})" if safe(path) else match.group(0)
    return re.sub(r"^!\[([^\]]*)\]\(([^)\s]+)\)$", absolute, markdown, flags=re.M)


def main() -> None:
    mode, version = sys.argv[1], sys.argv[2]
    markdown = (ROOT / "releases" / f"{version}.md").read_text()
    if mode == "html":
        sys.stdout.write(to_html(version, markdown))
    elif mode == "github":
        sys.stdout.write(to_github(version, markdown))
    else:
        sys.exit(f"unknown mode {mode}")


if __name__ == "__main__":
    main()
