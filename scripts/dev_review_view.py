#!/usr/bin/env python3
"""Live, scroll-stable terminal viewer for a (mirrored) review markdown file.

Reads a LOCAL file and re-renders it whenever it changes on disk, keeping the
viewport anchored to the finding you are reading so an agent rewriting the review
mid-discussion does not throw away your place. Every line is run through
``sanitize_text`` before it reaches the screen: control/escape bytes from the
untrusted, PR-derived review are neutralised, so a crafted document cannot drive
the terminal, and nothing in the document is ever executed.

Long lines are soft-wrapped for display (the file on disk is untouched). Review
links (``[label](url)`` and bare URLs) are shortened to ``label [n]`` so the line
stays readable and the full URL never has to fit on screen; pressing ``o`` and a
number opens that URL in the host browser. Opening goes through ``xdg-open`` with
an argument list (never a shell) and only for ``http``/``https`` URLs, and the
viewer still emits no terminal escape of its own — all output is plain curses
text, so the no-escape-injection guarantee is unchanged.

``scripts/dev-follow.sh`` keeps the mirror file fresh over SSH and launches this
on it. The pure helpers below are unit-tested in tests/dev_review_view_test.py;
the curses UI is exercised by hand.
"""
import curses
import os
import re
import subprocess
import sys
import time
from urllib.parse import urlsplit

_KEEP = ("\n", "\t")
_REPLACEMENT = "·"  # visible middle dot marking a stripped control character

_HEAD_RE = re.compile(r"^#{1,6}\s")
# A finding-card header, in the forms the review models actually emit: an ATX
# heading (``### [major · NEW] …``), an inline-code header (``` `[major …]` ```),
# or a bold header (``**[major …]**``), each optionally numbered right after that
# marker (``### 1. [major …]``, ``` `1. [major …]` ```) so the card can be cited by
# number. A numbered or bulleted summary line (``1. **[major]…``, ``- **[major]…``)
# is still excluded — its number or bullet comes *before* any card marker, so it
# starts with the list marker — and so the "## Findings" summary is not counted
# twice. The card's own number, by contrast, follows the marker.
_CARD_RE = re.compile(
    r"^(?:(?:#{1,6}[ \t]+|\*\*|`)(?:\d+\.[ \t]+)?)?\[(?:critical|major|minor|nit)\b",
    re.IGNORECASE)

# A markdown link ``[label](http…)`` or a bare http(s) URL. Only http/https are
# linkified; group 1/2 are a markdown link's label/url, group 3 a bare url.
_LINK_RE = re.compile(
    r"\[([^\]]*)\]\((https?://[^)\s]+)\)"
    r"|(?<![\w/])(https?://[^\s)\]<>]+)")

# build_rows styles.
_NORMAL, _SEP, _HEADER = 0, 1, 2

# Blank rows inserted above each finding card's separator rule, so consecutive
# cards read as distinct blocks instead of running together.
_CARD_GAP = 2


def sanitize_text(s):
    """Replace every control/non-printable character (except newline and tab) with a
    visible placeholder; pass printable text and URLs through unchanged. This
    neutralises ANSI/OSC escape sequences, BEL and the answerback/report class, C1
    controls, and bidirectional-override (Trojan Source) characters."""
    return "".join(c if (c in _KEEP or c.isprintable()) else _REPLACEMENT for c in s)


def heading_indices(lines):
    """Indices of section headings (``#``..``######``) and finding cards
    (``[severity ...]`` in any emitted form) — the points ``n``/``p`` jump between."""
    return [i for i, l in enumerate(lines) if _HEAD_RE.match(l) or _CARD_RE.match(l)]


def is_card_header(line):
    """True when the line is a finding-card header (see ``_CARD_RE``)."""
    return bool(_CARD_RE.match(line))


def count_findings(lines):
    """Number of finding cards in the document."""
    return sum(1 for l in lines if _CARD_RE.match(l))


def shorten_url(url, limit=58):
    """A compact display form of a URL: host, the last path segment and the
    fragment, capped at `limit`. The full URL is kept elsewhere for opening."""
    try:
        parts = urlsplit(url)
    except ValueError:
        return url[:limit]
    tail = parts.path.rsplit("/", 1)[-1]
    short = parts.netloc + (f"/…/{tail}" if tail else parts.path)
    if parts.fragment:
        short += "#" + parts.fragment
    return short if len(short) <= limit else short[: limit - 1] + "…"


def render_links(lines):
    """Replace each http(s) link with a short label plus a 1-based handle ``[n]``,
    returning ``(display_lines, urls)`` where ``urls[n-1]`` is the full URL to open.
    A markdown link keeps its label; a bare URL is shortened. Because the full URL
    is stored, not drawn, it can always be opened intact no matter how it wraps."""
    urls = []

    def repl(match):
        if match.group(2):  # [label](url)
            url = match.group(2).rstrip(".,;:")
            label = match.group(1) or shorten_url(url)
        else:               # bare url
            url = match.group(3).rstrip(".,;:")
            label = shorten_url(url)
        urls.append(url)
        return f"{label} [{len(urls)}]"

    display = [_LINK_RE.sub(repl, line) for line in lines]
    return display, urls


def is_openable_url(url):
    """True only for an http/https URL with a host — what we are willing to hand to
    the browser. Everything else (file:, mailto:, junk) is refused."""
    try:
        parts = urlsplit(url)
    except ValueError:
        return False
    return parts.scheme in ("http", "https") and bool(parts.netloc)


def wrap_segments(text, width):
    """Word-wrap one logical line to `width` columns, hard-splitting any single
    token longer than width, and keeping the line's leading indentation on the
    continuation rows (a hanging indent). A line already within width is returned
    unchanged, so short lines and blank lines are untouched."""
    if width <= 0 or len(text) <= width:
        return [text]
    indent = min(len(text) - len(text.lstrip(" ")), max(0, width - 2))
    pad = " " * indent
    avail = max(1, width - indent)
    out, cur = [], ""
    for word in text[indent:].split(" "):
        while len(word) > avail:
            if cur:
                out.append(pad + cur)
                cur = ""
            out.append(pad + word[:avail])
            word = word[avail:]
        if not cur:
            cur = word
        elif len(cur) + 1 + len(word) <= avail:
            cur += " " + word
        else:
            out.append(pad + cur)
            cur = word
    out.append(pad + cur)
    return out


def build_rows(display_lines, width):
    """Flatten display lines into ``(logical_index, text, style)`` screen rows:
    word-wrapped to `width`, with a blank ``_CARD_GAP`` gap and a separator rule
    inserted above every finding card and that card's rows marked ``_HEADER`` so
    the viewer can emphasise them. The gap is skipped for a card that is the very
    first line (no gap at the top of the document). The separator row carries the
    card's own logical index, so anchoring to the card lands the viewport on the
    rule just above its header; the gap rows carry the previous logical index, so
    they stay above that anchor and only separate the card when scrolling past."""
    rule = "─" * max(1, width)
    rows = []
    for i, line in enumerate(display_lines):
        card = is_card_header(line)
        if card:
            if rows:  # not the top of the document
                rows.extend((i - 1, "", _NORMAL) for _ in range(_CARD_GAP))
            rows.append((i, rule, _SEP))
        style = _HEADER if card else _NORMAL
        for seg in wrap_segments(line, width):
            rows.append((i, seg, style))
    return rows


def logical_to_row(rows, logical_index):
    """First screen-row index at or past `logical_index` (keeps the viewport on the
    same logical line across a reflow or reload)."""
    for r, (li, _, _) in enumerate(rows):
        if li >= logical_index:
            return r
    return max(0, len(rows) - 1)


def anchor_offset(old_lines, old_top, new_lines):
    """New top-of-viewport *logical* line that keeps the reader on the same heading
    after a reload, even when earlier content changed size. Falls back to the
    clamped old offset when that heading is gone."""
    if not new_lines:
        return 0
    if old_lines:
        old_top = max(0, min(old_top, len(old_lines) - 1))
        above = [i for i in heading_indices(old_lines) if i <= old_top]
        if above:
            h = above[-1]
            htext = old_lines[h]
            for j in heading_indices(new_lines):
                if new_lines[j] == htext:
                    return max(0, min(j + (old_top - h), len(new_lines) - 1))
    return max(0, min(old_top, len(new_lines) - 1))


def status_label(subject):
    """Leading status-bar segment naming the container/PR being followed, or '' when
    none is given. Sanitised like everything else the viewer draws."""
    s = sanitize_text(subject or "").strip()
    return f"{s} | " if s else ""


# ── curses UI (exercised by hand, not in the unit tests) ─────────────────────

def _load(path):
    """Return (lines, mtime, src) for path, or a placeholder when it is not there."""
    try:
        with open(path, "r", errors="replace") as f:
            raw = f.read()
        mtime = os.path.getmtime(path)
    except OSError:
        return (["(waiting for the review document…)"], 0.0, "")
    lines = [sanitize_text(l) for l in raw.split("\n")]
    src = ""
    try:
        with open(path + ".src", "r", errors="replace") as sf:
            src = sanitize_text(sf.read().strip())
    except OSError:
        pass
    return (lines, mtime, src)


def _next_heading(heads, top):
    for i in heads:
        if i > top:
            return i
    return top


def _prev_heading(heads, top):
    prev = top
    for i in heads:
        if i < top:
            prev = i
        elif i >= top:
            break
    return prev


def _finding_at(lines, top):
    """(1-based finding number at/above the viewport top, total findings)."""
    cards = [i for i, l in enumerate(lines) if _CARD_RE.match(l)]
    return (sum(1 for i in cards if i <= top), len(cards))


def _open_in_browser(url):
    """Open an http/https URL in the host browser, detached. Uses an argument list
    (never a shell), so document text cannot inject a command."""
    if not is_openable_url(url):
        return False
    opener = "open" if sys.platform == "darwin" else "xdg-open"
    try:
        subprocess.Popen([opener, url], stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL)
        return True
    except OSError:
        return False


def _search(stdscr, label):
    h, w = stdscr.getmaxyx()
    curses.echo()
    stdscr.nodelay(False)
    try:
        curses.curs_set(1)
    except curses.error:
        pass
    try:
        stdscr.addnstr(h - 1, 0, (label + " ").ljust(max(0, w - 1)), max(0, w - 1))
        stdscr.refresh()
        s = stdscr.getstr(h - 1, len(label) + 1, 200).decode("utf-8", "replace")
    except Exception:
        s = ""
    curses.noecho()
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    stdscr.nodelay(True)
    return s.strip()


def _run(stdscr, path, label=""):
    curses.use_default_colors()
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    stdscr.nodelay(True)
    stdscr.keypad(True)

    raw_lines, mtime, src = _load(path)
    disp, urls = render_links(raw_lines)
    rows, rows_w, top, flash = None, -1, 0, ""

    while True:
        try:
            m = os.path.getmtime(path)
        except OSError:
            m = mtime
        changed = m != mtime
        if rows:  # a move at the end of the previous iteration may have overshot either end
            top = max(0, min(top, len(rows) - 1))
        old_disp, old_logical = disp, (rows[top][0] if rows else 0)
        if changed:
            raw_lines, mtime, src = _load(path)
            disp, urls = render_links(raw_lines)

        h, w = stdscr.getmaxyx()
        body = max(1, h - 1)
        width = max(1, w - 1)
        if rows is None or width != rows_w or changed:
            rows = build_rows(disp, width)
            rows_w = width
            if changed:
                top = logical_to_row(rows, anchor_offset(old_disp, old_logical, disp))
            elif rows:  # a resize: keep the same logical line pinned at the top
                top = logical_to_row(rows, old_logical)
        maxtop = max(0, len(rows) - 1)
        top = max(0, min(top, maxtop))

        stdscr.erase()
        for sr in range(body):
            idx = top + sr
            if idx >= len(rows):
                break
            _, text, style = rows[idx]
            attr = curses.A_DIM if style == _SEP else (
                curses.A_BOLD if style == _HEADER else 0)
            try:
                stdscr.addnstr(sr, 0, text, width, attr)
            except curses.error:
                pass

        cur, total = _finding_at(disp, rows[top][0] if rows else 0)
        age = int(time.time() - mtime) if mtime else -1
        when = f"{age}s ago" if age >= 0 else "waiting"
        if flash:
            bar = flash
        else:
            bar = f" {status_label(label)}review | finding {cur}/{total} | {len(urls)} links | updated {when}"
            if src:
                bar += f" | {src}"
            bar += "  —  j/k ↑↓  space/b  n/p finding  o open  / search  g/G  q "
        try:
            stdscr.addnstr(h - 1, 0, bar.ljust(width)[:width], width, curses.A_REVERSE)
        except curses.error:
            pass
        stdscr.refresh()

        ch = stdscr.getch()
        if ch == -1:
            time.sleep(0.2)
            continue
        flash = ""
        heads = heading_indices(disp)
        cur_logical = rows[top][0] if rows else 0
        if ch in (ord("q"), 27):
            return
        elif ch in (ord("j"), curses.KEY_DOWN):
            top += 1
        elif ch in (ord("k"), curses.KEY_UP):
            top -= 1
        elif ch in (ord(" "), curses.KEY_NPAGE):
            top += body
        elif ch in (ord("b"), curses.KEY_PPAGE):
            top -= body
        elif ch == ord("g"):
            top = 0
        elif ch == ord("G"):
            top = maxtop
        elif ch == ord("n"):
            top = logical_to_row(rows, _next_heading(heads, cur_logical))
        elif ch == ord("p"):
            top = logical_to_row(rows, _prev_heading(heads, cur_logical))
        elif ch == ord("o"):
            if not urls:
                flash = " no links in this review "
            else:
                s = _search(stdscr, f"open link [1-{len(urls)}]:")
                if s.isdigit() and 1 <= int(s) <= len(urls):
                    ok = _open_in_browser(urls[int(s) - 1])
                    flash = f" opened link {s} " if ok else f" could not open link {s} "
                elif s:
                    flash = f" not a link number: {s} "
        elif ch == ord("/"):
            q = _search(stdscr, "/")
            if q:
                for i in range(cur_logical + 1, len(disp)):
                    if q.lower() in disp[i].lower():
                        top = logical_to_row(rows, i)
                        break


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: dev_review_view.py <markdown-file> [status-label]\n")
        return 2
    label = argv[2] if len(argv) > 2 else os.environ.get("DEV_FOLLOW_LABEL", "")
    try:
        curses.wrapper(_run, argv[1], label)
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
