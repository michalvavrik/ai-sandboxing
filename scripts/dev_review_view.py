#!/usr/bin/env python3
"""Live, scroll-stable terminal viewer for a (mirrored) review markdown file.

Reads a LOCAL file and re-renders it whenever it changes on disk, keeping the
viewport anchored to the finding you are reading so an agent rewriting the review
mid-discussion does not throw away your place. Every line is run through
``sanitize_text`` before it reaches the screen: control/escape bytes from the
untrusted, PR-derived review are neutralised, so a crafted document cannot drive
the terminal, and nothing in the document is ever executed. Raw URLs are left
intact so the terminal can make them clickable.

``scripts/dev-follow.sh`` keeps the mirror file fresh over SSH and launches this
on it. The pure helpers below are unit-tested in tests/dev_review_view_test.py;
the curses UI is exercised by hand.
"""
import curses
import os
import re
import sys
import time

_KEEP = ("\n", "\t")
_REPLACEMENT = "·"  # visible middle dot marking a stripped control character

_HEAD_RE = re.compile(r"^#{1,6}\s")
_CARD_RE = re.compile(r"^\[(critical|major|minor|nit)\b")


def sanitize_text(s):
    """Replace every control/non-printable character (except newline and tab) with a
    visible placeholder; pass printable text and URLs through unchanged. This
    neutralises ANSI/OSC escape sequences, BEL and the answerback/report class, C1
    controls, and bidirectional-override (Trojan Source) characters."""
    return "".join(c if (c in _KEEP or c.isprintable()) else _REPLACEMENT for c in s)


def heading_indices(lines):
    """Indices of section headings (``#``..``######``) and finding cards
    (``[severity ...]``) — the points ``n``/``p`` jump between."""
    return [i for i, l in enumerate(lines) if _HEAD_RE.match(l) or _CARD_RE.match(l)]


def count_findings(lines):
    """Number of finding cards in the document."""
    return sum(1 for l in lines if _CARD_RE.match(l))


def anchor_offset(old_lines, old_top, new_lines):
    """New top-of-viewport line that keeps the reader on the same heading after a
    reload, even when earlier content changed size. Falls back to the clamped old
    offset when that heading is gone."""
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


def _run(stdscr, path):
    curses.use_default_colors()
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    stdscr.nodelay(True)
    stdscr.keypad(True)

    lines, mtime, src = _load(path)
    top = 0

    while True:
        try:
            m = os.path.getmtime(path)
        except OSError:
            m = mtime
        if m != mtime:
            old_lines, old_top = lines, top
            lines, mtime, src = _load(path)
            top = anchor_offset(old_lines, old_top, lines)

        h, w = stdscr.getmaxyx()
        body = max(1, h - 1)
        maxtop = max(0, len(lines) - 1)
        top = max(0, min(top, maxtop))

        stdscr.erase()
        for row in range(body):
            li = top + row
            if li >= len(lines):
                break
            try:
                stdscr.addnstr(row, 0, lines[li], max(0, w - 1))
            except curses.error:
                pass

        cur, total = _finding_at(lines, top)
        age = int(time.time() - mtime) if mtime else -1
        when = f"{age}s ago" if age >= 0 else "waiting"
        bar = f" review | finding {cur}/{total} | updated {when}"
        if src:
            bar += f" | {src}"
        bar += "  —  j/k ↑↓  space/b  n/p finding  / search  g/G  q quit "
        try:
            stdscr.addnstr(h - 1, 0, bar.ljust(max(0, w - 1))[: max(0, w - 1)],
                           max(0, w - 1), curses.A_REVERSE)
        except curses.error:
            pass
        stdscr.refresh()

        ch = stdscr.getch()
        if ch == -1:
            time.sleep(0.2)
            continue
        heads = heading_indices(lines)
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
            top = _next_heading(heads, top)
        elif ch == ord("p"):
            top = _prev_heading(heads, top)
        elif ch == ord("/"):
            q = _search(stdscr, "/")
            if q:
                for i in range(top + 1, len(lines)):
                    if q.lower() in lines[i].lower():
                        top = i
                        break


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: dev_review_view.py <markdown-file>\n")
        return 2
    try:
        curses.wrapper(_run, argv[1])
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
