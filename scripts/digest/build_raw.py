#!/usr/bin/env python3
"""Assemble a normalized daily snapshot (raw-DATE.json) from the intermediate
gh/curl outputs that fetch.sh writes into a work directory.

All heavy classification (security vs bulk, ids, canonical URLs, the Keycloak
"awaiting you" flag) is done with digest_lib, which is unit-tested. This file is
glue + graceful degradation: a missing or unparsable input is skipped and noted
in the snapshot's "sources" map, never fatal.

Run isolated (untrusted data in the work dir):
    python3 -I build_raw.py --work DIR --date YYYY-MM-DD --since YYYY-MM-DD \
        --config sources.json --out raw-YYYY-MM-DD.json
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
import xml.etree.ElementTree as ET

# Import the sibling library by its own directory, not the cwd or the (untrusted)
# work dir: isolated mode (-I) drops the script dir from sys.path, and we must
# never import from the data directory.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import digest_lib as dl  # noqa: E402


def _load_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return None
    except (ValueError, OSError) as exc:
        print(f"build_raw: {path}: {exc}", file=sys.stderr)
        return None


def _read_text(path):
    """Read a text file, or None when it is missing (a dropped best-effort fetch)."""
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return None


def _logins(entries):
    out = []
    for entry in entries or []:
        login = (entry.get("author") or {}).get("login")
        if login:
            out.append(login)
    return out


def _issue_item(raw, project, cfg):
    number = raw["number"]
    labels = [label["name"] for label in (raw.get("labels") or [])]
    return {
        "id": dl.make_id(project, "issue", number),
        "project": project,
        "kind": "issue",
        "number": number,
        "title": raw.get("title") or "",
        "url": dl.canonical_url(cfg["repos"][project], "issue", number),
        "labels": labels,
        "author": (raw.get("author") or {}).get("login"),
        "created_at": raw.get("createdAt"),
        "top_area": dl.top_area_label(labels),
    }


def _parse_feed(path, since):
    """Best-effort RSS/Atom parse -> [{title,url,published}], newest first, only
    entries at/after `since` when a date is readable (else the latest few)."""
    try:
        root = ET.parse(path).getroot()
    except (ET.ParseError, FileNotFoundError, OSError):
        return None
    out = []
    # RSS <item> and Atom <entry>; tags may be namespaced, so match on local name.
    for node in root.iter():
        tag = node.tag.rsplit("}", 1)[-1]
        if tag not in ("item", "entry"):
            continue
        title = link = published = ""
        for child in node:
            ctag = child.tag.rsplit("}", 1)[-1]
            if ctag == "title":
                title = (child.text or "").strip()
            elif ctag == "link":
                link = (child.get("href") or child.text or "").strip()
            elif ctag in ("pubDate", "published", "updated"):
                published = (child.text or "").strip()
        if title:
            out.append({"title": title, "url": link, "published": published})
    out = out[:10]
    kept = [e for e in out if e["published"] >= since] if since else out
    return kept or out[:5]


def _collect_prs(path, project, cfg):
    prs = _load_json(path) or []
    return [dl.classify_pr(pr, project, cfg) for pr in prs]


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--work", required=True)
    parser.add_argument("--date", required=True)
    parser.add_argument("--since", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)

    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)
    me = cfg["me"]
    cn_label = cfg.get("keycloak_cloud_native_label", "team/cloud-native")
    default_branch = cfg.get("default_branch", "main")

    def wp(name):
        return os.path.join(args.work, name)

    items = {}
    sources = {}

    def record(item):
        items[item["id"]] = item
        return item["id"]

    def note(name, ok, detail=""):
        sources[name] = {"ok": bool(ok), "detail": detail}

    # ── Quarkus ───────────────────────────────────────────────────────────
    q_merged = _collect_prs(wp("quarkus.merged.json"), "quarkus", cfg)
    note("quarkus.merged", os.path.exists(wp("quarkus.merged.json")),
         f"{len(q_merged)} merged PRs")
    q_security = [record(i) for i in q_merged if i["section"] == "security"]
    q_bulk_by_area = {}
    for item in q_merged:
        if item["section"] == "security":
            continue
        q_bulk_by_area.setdefault(item["top_area"], []).append(record(item))

    q_issues_raw = _load_json(wp("quarkus.issues.json")) or []
    q_issues = [record(_issue_item(r, "quarkus", cfg)) for r in q_issues_raw]

    q_blog = _parse_feed(wp("quarkus.blog.xml"), args.since)
    note("quarkus.blog", q_blog is not None,
         f"{len(q_blog)} posts" if q_blog is not None else "unavailable")
    q_releases = _load_json(wp("quarkus.releases.json")) or []

    # The latest migration guides, scraped from the wiki index. The wiki runs ahead
    # of releases, so this also surfaces the guide for the next, unreleased version.
    q_migration_html = _read_text(wp("quarkus.migration.html"))
    q_migration = dl.latest_migration_guides(
        q_migration_html or "", cfg["repos"]["quarkus"],
        cfg.get("migration_guides_shown", 2))
    note("quarkus.migration", q_migration_html is not None,
         f"{len(q_migration)} guides" if q_migration_html is not None else "unavailable")

    # ── Keycloak ──────────────────────────────────────────────────────────
    k_merged = _collect_prs(wp("keycloak.merged.json"), "keycloak", cfg)
    note("keycloak.merged", os.path.exists(wp("keycloak.merged.json")),
         f"{len(k_merged)} merged PRs")
    k_cn_merged, k_other_merged = [], []
    for item in k_merged:
        target = k_cn_merged if cn_label in item["labels"] else k_other_merged
        target.append(record(item))

    k_cn_open = _load_json(wp("keycloak.cloudnative_open.json")) or []
    k_awaiting = []
    for pr in k_cn_open:
        pr_author = (pr.get("author") or {}).get("login")
        if dl.awaiting_you(_logins(pr.get("reviews")), _logins(pr.get("comments")),
                           pr_author, me):
            item = dl.classify_pr(pr, "keycloak", cfg)
            # Backports (PRs not targeting the default branch) are easy to start
            # reviewing before noticing the branch, so lead the title with it.
            item["title"] = dl.backport_title(
                item["title"], pr.get("baseRefName"), default_branch)
            k_awaiting.append(record(item))
    note("keycloak.cloud_native_open", os.path.exists(wp("keycloak.cloudnative_open.json")),
         f"{len(k_awaiting)} awaiting you of {len(k_cn_open)} open")

    k_issues_raw = _load_json(wp("keycloak.issues.json")) or []
    k_issues = [record(_issue_item(r, "keycloak", cfg)) for r in k_issues_raw]

    k_blog = _parse_feed(wp("keycloak.blog.xml"), args.since)
    note("keycloak.blog", k_blog is not None,
         f"{len(k_blog)} posts" if k_blog is not None else "unavailable")
    k_releases = _load_json(wp("keycloak.releases.json")) or []
    k_milestones = _load_json(wp("keycloak.milestones.json")) or []

    snapshot = {
        "schema": 1,
        "date": args.date,
        "generated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "window": {"since": args.since, "until": args.date},
        "me": me,
        "repos": cfg["repos"],
        "items": items,
        "projects": {
            "quarkus": {
                "security_merged": q_security,
                "bulk_merged_by_area": q_bulk_by_area,
                "issues": q_issues,
                "headsup": {
                    "migration": [
                        {"title": f"Quarkus {g['version']} migration guide",
                         "url": g["url"]}
                        for g in q_migration
                    ],
                    "blog": q_blog or [],
                    "releases": [
                        {"name": r.get("name") or r.get("tag_name"),
                         "url": r.get("html_url"), "published": r.get("published_at")}
                        for r in q_releases[:5]
                    ],
                },
            },
            "keycloak": {
                "awaiting_prs": k_awaiting,
                "cloud_native_merged": k_cn_merged,
                "other_merged": k_other_merged,
                "issues": k_issues,
                "headsup": {
                    "blog": k_blog or [],
                    "releases": [
                        {"name": r.get("name") or r.get("tag_name"),
                         "url": r.get("html_url"), "published": r.get("published_at")}
                        for r in k_releases[:5]
                    ],
                    "milestones": [
                        {"title": m.get("title"), "url": m.get("html_url"),
                         "due_on": m.get("due_on"), "open_issues": m.get("open_issues")}
                        for m in k_milestones[:8]
                    ],
                },
            },
        },
        "sources": sources,
    }

    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(snapshot, handle, indent=2, ensure_ascii=False)
    print(f"build_raw: wrote {args.out} "
          f"(quarkus: {len(q_security)} sec / {len(q_merged) - len(q_security)} bulk; "
          f"keycloak: {len(k_awaiting)} awaiting / {len(k_merged)} merged)")


if __name__ == "__main__":
    main()
