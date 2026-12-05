"""Build the Zulip section appended to the daily digest page.

Trusted first-party code: it turns Zulip snapshot data into escaped HTML via
digest_lib (which owns escaping, the href allowlist, and clamping). Each topic's
link is the deeplink that zulip_fetch built from the channel and topic — never
anything the model produced — so the model controls only the per-topic one-liners
and the per-channel overviews. render.py calls zulip_section_html() and injects
the result at the end of the newest day's page.
"""
from __future__ import annotations

import datetime as dt
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import digest_lib as dl  # noqa: E402
import zulip_lib as zl  # noqa: E402

# Added to the page's <style> so the Zulip channel headings and metadata read well.
EXTRA_CSS = ("\nh3 { font-size: .98rem; margin: 1.1rem 0 .3rem; }"
             "\n.intro { opacity: .85; margin: .2rem 0 .6rem; }"
             "\n.meta { opacity: .6; font-size: 12px; }")
_GIST_CLAMP = 400
_OVERVIEW_CLAMP = 600


def _stale_banner(zdate, today):
    """Warn when the newest Zulip snapshot is a day or more behind today (both UTC).

    Zulip is fetched by `dev news pull` on login, so a gap means that fetch has been
    failing while the rest of the page kept updating. Returns "" when current or the
    date cannot be parsed. render.py places this on the newest page only.
    """
    try:
        days = (dt.date.fromisoformat(today) - dt.date.fromisoformat(zdate)).days
    except (TypeError, ValueError):
        return ""
    if days < 1:
        return ""
    unit = "day" if days == 1 else "days"
    return ('<div style="background:#b00020;color:#fff;padding:.6rem 1rem;'
            'border-radius:.4rem;margin:.75rem 0;font-weight:600;">'
            f'⚠ Zulip is {days} {unit} old (fetched {dl.html_escape(zdate)}) — '
            'the daily fetch may be failing. Retry: <code>dev news pull</code>; '
            'what happened: <code>journalctl --user -u dev-digest</code>.</div>')


def _zulip_degraded_banner(date, log_dir):
    """Amber banner for a day whose Zulip AI summary is missing, naming why.

    The specific reason is recorded at summarize time as the first line of the
    day's .reason log file (proxy unreachable, no pi key, or a summarize error);
    when absent the banner stays generic. Mirrors render.py's GitHub _degraded_banner
    so the failure is never silent and the summary is retried on the next login.
    """
    reason = ""
    try:
        with open(os.path.join(log_dir or "", f"zulip-gist-{date}.reason"),
                  encoding="utf-8") as handle:
            reason = handle.readline().strip()
    except OSError:
        reason = ""
    detail = f" {dl.html_escape(reason)}" if reason else ""
    return ('<div style="background:#8a6d00;color:#fff;padding:.6rem 1rem;'
            'border-radius:.4rem;margin:.75rem 0;font-weight:600;">'
            f'⚠ Zulip AI summary unavailable for {dl.html_escape(date)}.{detail} '
            'It will be retried on the next <code>dev news pull</code>; what happened: '
            '<code>journalctl --user -u dev-digest</code>.</div>')


def zulip_section_html(zraw: dict, zgist: dict, config: dict) -> str:
    """Return the Zulip HTML block for one snapshot, or "" when there is nothing.

    The topic link host allowlist is the digest's allowed_hosts plus the Zulip
    site's own host (from the trusted snapshot), so deeplinks resolve while any
    other host still falls back to an inert href.
    """
    if not zraw or not zraw.get("channels"):
        return ""
    allowed = list(config.get("allowed_hosts", []))
    host = zl.host_of(zraw.get("site", ""))
    if host and host not in allowed:
        allowed.append(host)
    topic_gists = (zgist or {}).get("topic_gists", {}) or {}
    overviews = (zgist or {}).get("channel_overviews", {}) or {}
    esc = dl.html_escape

    out = ['<h2 id="zulip">Zulip</h2>']
    if zraw.get("dry_run"):
        marked = "dry run — nothing marked read"
    else:
        marked = f"{zraw.get('marked_read', 0)} marked read"
    bad = [name for name, src in (zraw.get("sources") or {}).items() if not src.get("ok")]
    status = "all channels ok" if not bad else "degraded: " + ", ".join(sorted(bad))
    out.append(f'<p class="meta">Zulip fetched {esc(zraw.get("generated_at"))} · '
               f'{esc(marked)} · {esc(status)}</p>')

    for channel in zraw.get("channels", []):
        badge = " 🔒" if channel.get("visibility") == "private" else ""
        out.append(f'<h3>{esc(channel.get("name"))}{badge}</h3>')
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
    return "\n".join(out)
