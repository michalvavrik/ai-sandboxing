#!/usr/bin/env python3
"""Render the local Zulip digest HTML from raw snapshots and (optional) model
gists. Trusted first-party code: runs on the host, reads no secret, executes no
untrusted code. It turns data into escaped HTML via digest_lib (which owns the
escaping, CSP, href allowlist, and id->trusted-URL pairing). Each topic's link is
the deeplink that zulip_fetch built from the channel and topic — never anything
the model produced — so the model controls only the per-topic one-liners and the
per-channel overviews.

    python3 -I zulip_render.py --raw-dir DIR --gist-dir DIR --out-dir DIR
"""
from __future__ import annotations

import argparse
import datetime as dt
import glob
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import digest_lib as dl  # noqa: E402
import zulip_lib as zl  # noqa: E402

_DATE_RE = re.compile(r"zulip-(\d{4}-\d{2}-\d{2})\.json$")
_EXTRA_CSS = "\n.intro { opacity: .85; margin: .2rem 0 .6rem; }\n.meta { opacity: .6; font-size: 12px; }"
_GIST_CLAMP = 400
_OVERVIEW_CLAMP = 600


def _load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (FileNotFoundError, ValueError, OSError):
        return None


def render_day(date: str, raw: dict, gist: dict, menu_dates: list) -> str:
    """Render one day's self-contained Zulip HTML."""
    site = raw.get("site", "")
    allowed = [host] if (host := zl.host_of(site)) else []
    topic_gists = (gist or {}).get("topic_gists", {}) or {}
    overviews = (gist or {}).get("channel_overviews", {}) or {}
    esc = dl.html_escape

    out = [
        "<!doctype html>", '<html lang="en">', "<head>", '<meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width, initial-scale=1">',
        '<meta http-equiv="Content-Security-Policy" '
        "content=\"default-src 'none'; style-src 'unsafe-inline'\">",
        f"<title>Zulip digest {esc(date)}</title>",
        f"<style>{dl._CSS}{_EXTRA_CSS}</style>",
        "</head>", "<body>", '<nav class="menu">',
    ]
    for day in menu_dates:
        current = ' class="current"' if day == date else ""
        out.append(f'<a href="zulip-{esc(day)}.html"{current}>{esc(day)}</a>')
    out.append("</nav>")
    out.append(f"<h1>Zulip digest — {esc(date)}</h1>")

    for channel in raw.get("channels", []):
        badge = " 🔒" if channel.get("visibility") == "private" else ""
        out.append(f"<h2>{esc(channel.get('name'))}{badge}</h2>")
        overview = overviews.get(channel.get("slug"))
        if overview:
            out.append(f'<p class="intro">{esc(dl.clamp(overview, _OVERVIEW_CLAMP))}</p>')
        topics = channel.get("topics", [])
        if not topics:
            out.append('<p class="empty">No unread in this window.</p>')
            continue
        out.append("<ul>")
        for topic in topics:
            url = dl.safe_url(topic.get("deeplink"), allowed)
            label = esc(topic.get("topic") or "(no topic)")
            participants = ", ".join(topic.get("participants", [])[:5])
            meta_text = f"{topic.get('message_count', 0)} msg"
            if participants:
                meta_text += f" · {participants}"
            meta = f'<span class="meta">({esc(meta_text)})</span>'
            gist_line = topic_gists.get(topic.get("id"))
            body = f"{esc(dl.clamp(gist_line, _GIST_CLAMP))} {meta}" if gist_line else meta
            out.append(
                f'<li><a href="{url}" target="_blank" rel="noopener noreferrer">'
                f"{label}</a> — {body}</li>")
        out.append("</ul>")

    out.append(_footer(raw))
    out.append("</body></html>")
    return "\n".join(out)


def _footer(raw: dict) -> str:
    bad = [name for name, src in (raw.get("sources") or {}).items() if not src.get("ok")]
    status = "all channels ok" if not bad else "degraded: " + ", ".join(sorted(bad))
    if raw.get("dry_run"):
        marked = "dry run — nothing marked read"
    else:
        marked = f"{raw.get('marked_read', 0)} marked read"
    return (f'<footer>Fetched {dl.html_escape(raw.get("generated_at"))} · '
            f'{dl.html_escape(marked)} · {dl.html_escape(status)}</footer>')


def main(argv=None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--raw-dir", required=True)
    parser.add_argument("--gist-dir", required=True)
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--retention", type=int, default=15)
    args = parser.parse_args(argv)

    dates = sorted(
        (m.group(1) for m in
         (_DATE_RE.search(p) for p in glob.glob(os.path.join(args.raw_dir, "zulip-*.json")))
         if m),
        reverse=True,
    )[:args.retention]
    if not dates:
        print("zulip_render: no snapshots found", file=sys.stderr)
        return 1

    os.makedirs(args.out_dir, exist_ok=True)
    for date in dates:
        raw = _load(os.path.join(args.raw_dir, f"zulip-{date}.json"))
        if not raw:
            continue
        gist = _load(os.path.join(args.gist_dir, f"zulip-gist-{date}.json"))
        body = render_day(date, raw, gist, dates)
        with open(os.path.join(args.out_dir, f"zulip-{date}.html"), "w", encoding="utf-8") as handle:
            handle.write(body)
        if date == dates[0]:
            with open(os.path.join(args.out_dir, "zulip-index.html"), "w", encoding="utf-8") as handle:
                handle.write(body)

    keep = {f"zulip-{d}.html" for d in dates} | {"zulip-index.html"}
    for path in glob.glob(os.path.join(args.out_dir, "zulip-*.html")):
        if os.path.basename(path) not in keep:
            os.remove(path)

    print(f"zulip_render: wrote {len(dates)} day(s), newest {dates[0]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
