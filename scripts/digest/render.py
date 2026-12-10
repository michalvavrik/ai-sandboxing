#!/usr/bin/env python3
"""Render the local digest HTML from raw snapshots and (optional) model gists.

Trusted first-party code: it runs on the host, reads no secret, and executes no
untrusted code — it only turns data into escaped HTML via digest_lib, whose
render_day_html owns the injection defenses (escaping, CSP, href allowlist,
id->trusted-URL pairing). The section skeleton is built here deterministically;
the model's gist supplies only per-item one-liners and the two bulk overviews, so
the model never controls page structure, links, or markup.

Renders ALL retained days each run so every file's top menu stays current.

    python3 -I render.py --raw-dir DIR --gist-dir DIR --out-dir DIR --config sources.json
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
import zulip_render as zr  # noqa: E402

_DATE_RE = re.compile(r"raw-(\d{4}-\d{2}-\d{2})\.json$")
_ZULIP_DATE_RE = re.compile(r"zulip-(\d{4}-\d{2}-\d{2})\.json$")


def _dates_in(dir_path, pattern, regex):
    """All YYYY-MM-DD dates captured by `regex` among files matching `pattern`."""
    if not dir_path:
        return set()
    return {m.group(1) for m in
            (regex.search(p) for p in glob.glob(os.path.join(dir_path, pattern)))
            if m}


def _load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (FileNotFoundError, ValueError, OSError):
        return None


def _age(iso):
    try:
        then = dt.datetime.strptime(iso, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=dt.timezone.utc)
    except (TypeError, ValueError):
        return ""
    days = (dt.datetime.now(dt.timezone.utc) - then).days
    if days <= 0:
        return "today"
    return f"{days}d old"


def _synth_headsup(items, project, headsup):
    """Add migration/blog/release/milestone entries to the items map under synthetic
    ids so they render through the same safe id->URL path. Returns the ids in order."""
    ids = []
    for kind in ("migration", "blog", "releases", "milestones"):
        for n, entry in enumerate(headsup.get(kind, [])):
            iid = f"{project}-{kind}-{n}"
            items[iid] = {
                "id": iid,
                "url": entry.get("url"),
                "title": entry.get("title") or entry.get("name") or "(untitled)",
            }
            meta = entry.get("published") or entry.get("due_on") or ""
            ids.append((iid, meta))
    return ids


def build_sections(raw, gist, cfg):
    items = dict(raw.get("items", {}))
    item_gists = (gist or {}).get("item_gists", {}) or {}
    projects = raw.get("projects", {})
    bulk_cap = cfg.get("bulk_cap", 60)

    def text_for(iid, prefix="", suffix=""):
        body = item_gists.get(iid) or items.get(iid, {}).get("title") or ""
        return f"{prefix}{body}{suffix}"

    def bullets(ids, **kw):
        return [{"id": i, "text": text_for(i, **kw)} for i in ids]

    sections = []

    # ── Quarkus ───────────────────────────────────────────────────────────
    q = projects.get("quarkus", {})
    sections.append({
        "title": "Quarkus — Security / OIDC / Keycloak (merged)",
        "bullets": bullets(q.get("security_merged", [])),
    })
    bulk_flat = []
    for area, ids in (q.get("bulk_merged_by_area", {}) or {}).items():
        for iid in ids:
            bulk_flat.append({"id": iid, "text": text_for(iid, prefix=f"[{area}] ")})
    sections.append({
        "title": f"Quarkus — Other merged ({len(bulk_flat)})",
        "intro": (gist or {}).get("quarkus_overview", ""),
        "bullets": bulk_flat[:bulk_cap],
    })
    sections.append({
        "title": "Quarkus — Open security/OIDC/Keycloak issues",
        "bullets": bullets(q.get("issues", [])),
    })
    q_news = _synth_headsup(items, "quarkus", q.get("headsup", {}))
    sections.append({
        "title": "Quarkus — Heads-up (migration, blog, releases)",
        "bullets": [{"id": i, "text": meta} for i, meta in q_news],
    })

    # ── Keycloak ──────────────────────────────────────────────────────────
    k = projects.get("keycloak", {})
    awaiting = k.get("awaiting_prs", [])
    sections.append({
        "title": f"Keycloak — Cloud-native PRs awaiting your review ({len(awaiting)})",
        "bullets": [
            {"id": i, "text": text_for(
                i, suffix=f" ({_age(items.get(i, {}).get('created_at'))})")}
            for i in awaiting
        ],
    })
    sections.append({
        "title": "Keycloak — Cloud-native merged",
        "bullets": bullets(k.get("cloud_native_merged", [])),
    })
    other = k.get("other_merged", [])
    sections.append({
        "title": f"Keycloak — Other merged ({len(other)})",
        "intro": (gist or {}).get("keycloak_overview", ""),
        "bullets": bullets(other)[:bulk_cap],
    })
    sections.append({
        "title": "Keycloak — Open cloud-native issues",
        "bullets": bullets(k.get("issues", [])),
    })
    k_news = _synth_headsup(items, "keycloak", k.get("headsup", {}))
    sections.append({
        "title": "Keycloak — Heads-up (blog, releases, milestones)",
        "bullets": [{"id": i, "text": meta} for i, meta in k_news],
    })

    return {"sections": sections}, items


def _footer(raw, has_gist):
    srcs = raw.get("sources", {})
    bad = [name for name, s in srcs.items() if not s.get("ok")]
    status = "all sources ok" if not bad else "degraded: " + ", ".join(sorted(bad))
    summary = "AI summary ok" if has_gist else "AI summary unavailable (titles only)"
    gen = raw.get("generated_at", "")
    win = raw.get("window", {})
    return (f'<footer>Fetched {dl.html_escape(gen)} · window '
            f'{dl.html_escape(win.get("since"))} → {dl.html_escape(win.get("until"))}'
            f' · {dl.html_escape(status)} · {dl.html_escape(summary)}</footer>')


def _stale_banner(date, today):
    """A warning for the newest page when the feed has stopped updating.

    Both dates are UTC (snapshots are dated with `date -u`). With the daily run at
    01:17 UTC, today's snapshot should exist before a CET morning, so warn as soon
    as the newest snapshot is not today's — a 1-day gap already means a run was
    missed (GitHub drops scheduled runs) rather than being normal for the hour.
    """
    try:
        days = (dt.date.fromisoformat(today) - dt.date.fromisoformat(date)).days
    except ValueError:
        return ""
    if days < 1:
        return ""
    unit = "day" if days == 1 else "days"
    return ('<div style="background:#b00020;color:#fff;padding:.6rem 1rem;'
            'border-radius:.4rem;margin:.75rem 0;font-weight:600;">'
            f'⚠ Latest data is from {dl.html_escape(date)} ({days} {unit} old). '
            'The daily fetch may be failing. Retry: <code>dev news pull</code>; if '
            'still stale, the daily workflow may have been dropped — check '
            '<code>gh run list --workflow digest.yml</code>.</div>')


def _degraded_banner(date, log_dir):
    """A per-day warning that the day rendered from titles only because the sandbox
    could not reach the host proxy (passt not ready in the just-booted login
    window). Says how to retry and where to look, so the failure is never silent."""
    err = os.path.join(log_dir or "", f"gist-{date}.err")
    return ('<div style="background:#8a6d00;color:#fff;padding:.6rem 1rem;'
            'border-radius:.4rem;margin:.75rem 0;font-weight:600;">'
            f'⚠ AI summary unavailable for {dl.html_escape(date)} — the sandbox '
            'could not reach the proxy (passt may not have been ready). '
            'Retry now: <code>dev news pull</code>. What happened: '
            f'<code>{dl.html_escape(err)}</code> and '
            '<code>journalctl --user -u dev-digest</code>.</div>')


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--raw-dir", required=True)
    parser.add_argument("--gist-dir", required=True)
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--zulip-raw-dir", default="")
    parser.add_argument("--zulip-gist-dir", default="")
    parser.add_argument("--log-dir", default="")
    args = parser.parse_args(argv)

    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)
    retention = cfg.get("retention", 15)

    github_dates = _dates_in(args.raw_dir, "raw-*.json", _DATE_RE)
    zulip_dates = _dates_in(args.zulip_raw_dir, "zulip-*.json", _ZULIP_DATE_RE)

    # One page per day, newest first. A day may have a GitHub snapshot, a Zulip
    # snapshot, or both; each half is capped to the same retention window.
    pages = sorted(github_dates | zulip_dates, reverse=True)[:retention]
    if not pages:
        print("render: no snapshots found", file=sys.stderr)
        return 1
    newest = pages[0]
    # The newest *GitHub* date, which may be older than the newest page: on a day the
    # scheduled fetch was dropped, the newest page exists only because Zulip was
    # fetched locally, and has no GitHub raw of its own.
    newest_github = max(github_dates) if github_dates else None
    newest_zulip = max(zulip_dates) if zulip_dates else None

    os.makedirs(args.out_dir, exist_ok=True)
    today = dt.datetime.now(dt.timezone.utc).date().isoformat()
    for date in pages:
        raw = _load(os.path.join(args.raw_dir, f"raw-{date}.json"))
        gist = _load(os.path.join(args.gist_dir, f"gist-{date}.json")) if raw else None
        tree, items = build_sections(raw, gist, cfg) if raw else ({"sections": []}, {})
        body = dl.render_day_html(date, tree, items, pages, cfg)
        body = body.replace("</style>", zr.EXTRA_CSS + "</style>", 1)

        # Each day carries its own Zulip snapshot (mirrors the GitHub half). A day
        # with summary-mode content but no gist yet shows the degraded banner.
        tail = ""
        zraw = (_load(os.path.join(args.zulip_raw_dir, f"zulip-{date}.json"))
                if args.zulip_raw_dir else None)
        if zraw:
            zgist = (_load(os.path.join(args.zulip_gist_dir, f"zulip-gist-{date}.json"))
                     if args.zulip_gist_dir else None)
            if zl.has_summary_content(zraw) and zgist is None:
                tail += zr._zulip_degraded_banner(date, args.log_dir)
            tail += zr.zulip_section_html(zraw, zgist, cfg)
        if raw:
            tail += _footer(raw, gist is not None)
        body = body.replace("</body></html>", tail + "\n</body></html>")

        if raw and gist is None:
            body = body.replace(
                "<body>", "<body>\n" + _degraded_banner(date, args.log_dir), 1)
        banners = ""
        # Warn on the newest page whenever GitHub data is stale — keyed off the newest
        # GitHub date, not this page's own raw, so a dropped-run day (newest page has
        # no GitHub raw) still warns instead of silently hiding the GitHub half.
        if date == newest and newest_github:
            banners += _stale_banner(newest_github, today)
        if date == newest and newest_zulip:
            banners += zr._stale_banner(newest_zulip, today)
        if banners:
            body = body.replace("<body>", "<body>\n" + banners, 1)

        with open(os.path.join(args.out_dir, f"day-{date}.html"), "w",
                  encoding="utf-8") as handle:
            handle.write(body)
        if date == newest:
            with open(os.path.join(args.out_dir, "index.html"), "w",
                      encoding="utf-8") as handle:
                handle.write(body)

    # Prune day files no longer in the retained window.
    keep = {f"day-{d}.html" for d in pages} | {"index.html"}
    for path in glob.glob(os.path.join(args.out_dir, "day-*.html")):
        if os.path.basename(path) not in keep:
            os.remove(path)

    print(f"render: wrote {len(pages)} day(s), newest {newest}"
          + (" (+zulip)" if zulip_dates else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
