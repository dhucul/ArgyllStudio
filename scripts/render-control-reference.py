#!/usr/bin/env python3
"""Render the repository's control reference as a bundled, offline help page."""
import html
from pathlib import Path
import re
import sys


def inline(text):
    text = html.escape(text)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", text)
    return re.sub(r"\[([^]]+)\]\((https://[^)]+)\)", r'<a href="\2">\1</a>', text)


lines = Path(sys.argv[1]).read_text().splitlines()
parts = ["<!doctype html><html><head><meta charset='utf-8'><style>", """
:root { color-scheme: dark; } body { background:#12161a; color:#e5e7ea; font:14px -apple-system,Helvetica,sans-serif; line-height:1.6; max-width:1100px; margin:28px auto; padding:0 25px 40px; }
h1 { font-size:27px; } h2 { margin-top:32px; font-size:20px; color:#efad64; } p { color:#c1c7cf; }
table { width:100%; border-collapse:collapse; margin:16px 0 24px; font-size:12px; } th { text-align:left; background:#242a31; color:#efad64; } td,th { border:1px solid #39414a; padding:10px 12px; vertical-align:top; } td:first-child { min-width:170px; }
code { font:12px Menlo,monospace; background:#252c34; border-radius:3px; padding:2px 4px; } a { color:#efad64; }
""", "</style></head><body>"]
index = 0
while index < len(lines):
    line = lines[index].strip()
    if not line:
        index += 1
        continue
    if line.startswith("|"):
        rows = []
        while index < len(lines) and lines[index].strip().startswith("|"):
            row = [cell.strip() for cell in lines[index].strip().strip("|").split("|")]
            if not all(re.fullmatch(r"[:\- ]+", cell) for cell in row):
                rows.append(row)
            index += 1
        parts.append("<table>")
        for number, row in enumerate(rows):
            tag = "th" if number == 0 else "td"
            parts.append("<tr>" + "".join("<" + tag + ">" + inline(cell) + "</" + tag + ">" for cell in row) + "</tr>")
        parts.append("</table>")
        continue
    if line.startswith("## "):
        parts.append("<h2>" + inline(line[3:]) + "</h2>")
    elif line.startswith("# "):
        parts.append("<h1>" + inline(line[2:]) + "</h1>")
    else:
        parts.append("<p>" + inline(line) + "</p>")
    index += 1
parts.append("</body></html>")
Path(sys.argv[2]).write_text("\n".join(parts))
