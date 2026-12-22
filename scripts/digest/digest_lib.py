"""Pure, testable helpers for the daily digest pipeline.

Fetched GitHub and feed data is untrusted: PR and issue text can carry prompt
injection or HTML. This module normalizes and classifies that data, and it holds
the report's injection defenses — HTML escaping, a URL host allowlist, length
clamping, and pairing each summarized bullet with a trusted canonical URL by item
id (so neither the model nor the source text ever controls a link or emits HTML).

The functions here do no network or file I/O, so they are unit-tested directly.
The I/O wrappers (fetch.sh, render.py) call into them.
"""
from __future__ import annotations

import html
import re
from urllib.parse import urlsplit

# A bullet or section whose link cannot be trusted renders with this inert href.
SAFE_HREF_FALLBACK = "#"

_CSS = """
:root { color-scheme: light dark; }
* { box-sizing: border-box; }
body { margin: 0 auto; max-width: 56rem; padding: 1.5rem 1.25rem 4rem;
  font: 15px/1.6 system-ui, -apple-system, Segoe UI, Roboto, sans-serif; }
.menu { display: flex; flex-wrap: wrap; gap: .4rem; position: sticky; top: 0;
  padding: .6rem 0; margin-bottom: 1rem; background: Canvas;
  border-bottom: 1px solid color-mix(in srgb, CanvasText 18%, transparent); }
.menu a { padding: .15rem .5rem; border-radius: .4rem; text-decoration: none;
  font-size: 13px; color: color-mix(in srgb, CanvasText 70%, transparent); }
.menu a.current { background: color-mix(in srgb, CanvasText 12%, transparent);
  color: CanvasText; font-weight: 600; }
.menu .latest { font-size: 11px; padding: 0 .3rem; border-radius: .3rem;
  background: color-mix(in srgb, LinkText 20%, transparent); color: CanvasText; }
h1 { font-size: 1.5rem; margin: .5rem 0 1.5rem; }
h2 { font-size: 1.05rem; margin: 2rem 0 .5rem;
  padding-bottom: .3rem; border-bottom: 1px solid color-mix(in srgb, CanvasText 15%, transparent); }
ul { list-style: none; padding: 0; margin: 0; }
li { padding: .35rem 0; }
li a { font-weight: 600; text-decoration: none; }
li a:hover { text-decoration: underline; }
.empty { opacity: .6; font-style: italic; }
footer { margin-top: 3rem; font-size: 12px; opacity: .6; }
.draft { display: inline-block; background: #8a6d00; color: #fff; font-size: 11px;
  font-weight: 700; letter-spacing: .03em; padding: 0 .3rem; border-radius: .3rem;
  vertical-align: middle; margin-right: .2rem; }
.branch { display: inline-block; font: 12px ui-monospace, SFMono-Regular, Menlo, monospace;
  background: color-mix(in srgb, #6366f1 28%, transparent); padding: 0 .3rem;
  border-radius: .3rem; vertical-align: middle; margin-right: .2rem; }
.by { color: color-mix(in srgb, CanvasText 55%, transparent); font-size: 12px; }
""".strip()


def make_id(project: str, kind: str, number: int) -> str:
    """Stable item id, e.g. ("quarkus", "pr", 58917) -> "quarkus-pr-58917"."""
    return f"{project}-{kind}-{number}"


def canonical_url(repo_slug: str, kind: str, number: int) -> str:
    """Canonical github.com URL we build ourselves (never taken from the data).

    kind "pr" -> /pull/<n>, kind "issue" -> /issues/<n>.
    """
    path = "pull" if kind == "pr" else "issues"
    return f"https://github.com/{repo_slug}/{path}/{number}"


_MIGRATION_GUIDE_RE = re.compile(r"Migration-Guide-(\d+)\.(\d+)")


def latest_migration_guides(index_html: str, repo_slug: str, count: int) -> list[dict]:
    """Newest migration guides parsed from the GitHub wiki "Migration-Guides"
    index page HTML.

    Scans for Migration-Guide-<major>.<minor> wiki links, dedupes by (major,
    minor), and orders them by numeric version, so 4.10 is newer than 4.9 (a
    lexical sort of the page, which is how GitHub serves the list, gets that
    wrong). Returns up to `count` of the newest as
    [{"version": "4.1", "url": ".../wiki/Migration-Guide-4.1"}, ...], newest first.

    The URL is built from repo_slug, never read from the page, so a crafted href
    cannot inject a link. Sub-guides (Migration-Guide-X.Y:-...) collapse into
    their minor's plain guide. Returns [] when count <= 0 or nothing parses."""
    if count <= 0 or not index_html:
        return []
    minors = {(int(m.group(1)), int(m.group(2)))
              for m in _MIGRATION_GUIDE_RE.finditer(index_html)}
    newest = sorted(minors, reverse=True)[:count]
    return [
        {"version": f"{major}.{minor}",
         "url": f"https://github.com/{repo_slug}/wiki/Migration-Guide-{major}.{minor}"}
        for major, minor in newest
    ]


def top_area_label(labels: list[str]) -> str:
    """First `area/*` label in order, else "other" (used to group the bulk bucket)."""
    for label in labels:
        if label.startswith("area/"):
            return label
    return "other"


def keyword_hits(text: str, keywords: list[str]) -> list[str]:
    """Keywords that appear in text as whole words, case-insensitive, in the
    order given. Whole-word so "author" does not match the keyword "auth"."""
    haystack = text or ""
    hits = []
    for kw in keywords:
        if re.search(r"\b" + re.escape(kw) + r"\b", haystack, re.IGNORECASE):
            hits.append(kw)
    return hits


def awaiting_you(review_authors: list[str], comment_authors: list[str],
                 author: str, me: str) -> bool:
    """True when a PR still needs your attention: `me` did not open it and has
    neither reviewed nor commented (login compare is case-insensitive). Used to
    flag Keycloak cloud-native PRs. Your own PRs and any you have already touched
    are excluded, since you are already subscribed to those."""
    me_lower = (me or "").lower()
    if me_lower and me_lower == (author or "").lower():
        return False
    touched = {a.lower() for a in review_authors} | {a.lower() for a in comment_authors}
    return me_lower not in touched


def html_escape(s) -> str:
    """HTML-escape text (incl. quotes); None -> ""."""
    if s is None:
        return ""
    return html.escape(str(s), quote=True)


def safe_url(url, allowed_hosts) -> str:
    """Return url when it is https and its host is in allowed_hosts (exact match),
    else SAFE_HREF_FALLBACK. Rejects javascript:/data:/http: and unknown hosts."""
    if not url or not isinstance(url, str):
        return SAFE_HREF_FALLBACK
    try:
        parts = urlsplit(url)
    except ValueError:
        return SAFE_HREF_FALLBACK
    if parts.scheme != "https":
        return SAFE_HREF_FALLBACK
    host = parts.hostname
    if not host or host.lower() not in allowed_hosts:
        return SAFE_HREF_FALLBACK
    return url


def clamp(text, limit: int) -> str:
    """Trim text to at most `limit` characters, appending "…" when trimmed."""
    s = "" if text is None else str(text)
    if len(s) <= limit:
        return s
    return s[: limit - 1] + "…"


def classify_pr(raw: dict, project: str, config: dict) -> dict:
    """Normalize a gh PR object into a digest item and assign its section.

    section is "security" when any label is in config["security_labels"] or the
    title has a config["keywords"] hit, else "bulk". The url is built with
    canonical_url (not read from `raw`)."""
    number = raw["number"]
    title = raw.get("title") or ""
    labels = [label["name"] for label in (raw.get("labels") or [])]
    author = (raw.get("author") or {}).get("login")
    repo_slug = config["repos"][project]
    hits = keyword_hits(title, config["keywords"])
    is_security = bool(set(labels) & set(config["security_labels"])) or bool(hits)
    return {
        "id": make_id(project, "pr", number),
        "project": project,
        "kind": "pr",
        "number": number,
        "title": title,
        "url": canonical_url(repo_slug, "pr", number),
        "labels": labels,
        "author": author,
        "created_at": raw.get("createdAt"),
        "base_ref": raw.get("baseRefName"),
        "is_draft": bool(raw.get("isDraft")),
        "section": "security" if is_security else "bulk",
        "keyword_hits": hits,
        "top_area": top_area_label(labels),
    }


def branch_badge(base_ref, default_branch: str) -> str:
    """The target branch to show on a PR, or "" when it targets the default branch
    (or the base is unknown). Any other branch is surfaced as-is: a release backport,
    an integration branch like quarkus-next, or a direct change to a release branch.

    It is deliberately not called a "backport". Keycloak has no reliable backport
    marker (the backport/* labels live on the source PR that requests the backport,
    and real backport PRs mark themselves inconsistently or not at all), so the
    honest, recognizable signal is the branch name itself. Example:
    ("release/26.8", "main") -> "release/26.8"; ("main", "main") -> ""."""
    if base_ref and base_ref != default_branch:
        return base_ref
    return ""


def render_day_html(day: str, gist: dict, items_by_id: dict,
                    menu_days: list[str], config: dict) -> str:
    """Render one day's self-contained HTML.

    gist is the model output: {"sections":[{"title","bullets":[{"id","text"}]}]}.
    Each bullet's link is items_by_id[id]["url"] (trusted); a bullet whose id is
    unknown is skipped. All text is html_escape'd and clamp'd; a strict CSP meta
    and target/rel are set on links."""
    allowed = config["allowed_hosts"]
    limit = config.get("clamp", 280)
    default_branch = config.get("default_branch", "main")
    out = [
        "<!doctype html>",
        '<html lang="en">',
        "<head>",
        '<meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width, initial-scale=1">',
        '<meta http-equiv="Content-Security-Policy" '
        "content=\"default-src 'none'; style-src 'unsafe-inline'\">",
        f"<title>Digest {html_escape(day)}</title>",
        f"<style>{_CSS}</style>",
        "</head>",
        "<body>",
        '<nav class="menu">',
    ]
    for i, d in enumerate(menu_days):
        current = ' class="current"' if d == day else ""
        # The newest day links index.html, so following it always lands on whatever
        # day is newest at that moment rather than a fixed day.
        if i == 0:
            out.append(f'<a href="index.html"{current}>{html_escape(d)}'
                       ' <span class="latest">latest</span></a>')
        else:
            out.append(f'<a href="day-{html_escape(d)}.html"{current}>{html_escape(d)}</a>')
    out.append("</nav>")
    out.append(f"<h1>Digest — {html_escape(day)}</h1>")

    intro_limit = config.get("intro_clamp", 600)
    for section in gist.get("sections", []):
        out.append(f"<h2>{html_escape(section.get('title'))}</h2>")
        intro = section.get("intro")
        if intro:
            out.append(f"<p class=\"intro\">{html_escape(clamp(intro, intro_limit))}</p>")
        rendered = []
        for bullet in (section.get("bullets") or []):
            item = items_by_id.get(bullet.get("id"))
            if not item:
                continue
            url = safe_url(item.get("url"), allowed)
            label = html_escape(item.get("title") or bullet.get("id"))
            text = html_escape(clamp(bullet.get("text"), limit))
            sep = " — " if text else ""
            # Trusted, escaped metadata taken from the item (never the model gist): a
            # DRAFT badge, the target branch for any non-default-branch PR, and the
            # author. Absent fields (e.g. heads-up items) render nothing.
            draft = '<span class="draft">DRAFT</span> ' if item.get("is_draft") else ""
            branch = branch_badge(item.get("base_ref"), default_branch)
            branch_html = (f'<span class="branch">{html_escape(branch)}</span> '
                           if branch else "")
            author = item.get("author")
            by = f' <span class="by">by @{html_escape(author)}</span>' if author else ""
            rendered.append(
                f'<li>{draft}{branch_html}'
                f'<a href="{url}" target="_blank" rel="noopener noreferrer">'
                f"{label}</a>{by}{sep}{text}</li>"
            )
        if rendered:
            out.append("<ul>")
            out.extend(rendered)
            out.append("</ul>")
        elif not intro:
            out.append('<p class="empty">Nothing in this window.</p>')

    out.append("</body></html>")
    return "\n".join(out)
