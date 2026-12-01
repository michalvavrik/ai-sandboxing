#!/usr/bin/env python3
"""Fetch unread Zulip messages for the configured channels, write a local
snapshot, and mark exactly those messages read. Deterministic and stdlib-only:
no model or agent is involved, and the API token never leaves this process.

WHY THIS FILE CAN BE TRUSTED (audit points)
  * It is the only code in the project that reads the zuliprc token or contacts
    Zulip.
  * Every request goes through `_Zulip._api()` — the single place the token and
    the Zulip host are used. Read that one method to see every network effect.
  * It calls exactly two Zulip endpoints, both under the configured site:
        GET  /api/v1/messages        read unread   (a GET never changes flags)
        POST /api/v1/messages/flags  op=add, flag=read  — the ONLY write, and it
                                     can only ADD the "read" flag.
    There is no code path that posts a message, edits, deletes, reacts,
    subscribes, sends a DM, or changes any setting.
  * It only ever touches channel ids listed in --config (a hard allowlist).
  * --dry-run does everything except the POST, so nothing is marked read.
  * Messages are marked read only AFTER the snapshot is written to disk, and only
    the exact ids captured in it. A channel whose fetch fails is skipped and is
    not marked read, so nothing is ever lost; re-running simply picks it up again.
  * Redirects are refused, so the Authorization header can never be re-sent to
    another host. The site must be https. The token is never logged, printed, or
    written to any output file.

Usage (run isolated; fetched message data is untrusted):
    python3 -I zulip_fetch.py --zuliprc PATH --config PATH --date YYYY-MM-DD \
        --raw-out RAW.json --model-out MODEL.json [--dry-run]
"""
from __future__ import annotations

import argparse
import base64
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import zulip_lib as zl  # noqa: E402

# Zulip caps num_after per request; 1000 keeps responses modest while paginating.
_PAGE = 1000
# Messages per mark-read request.
_MARK_CHUNK = 1000


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuse every redirect so the Authorization header is never resent to a
    different host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(
            req.full_url, code, f"refused redirect to {newurl!r}", headers, fp)


class _Zulip:
    """Minimal Zulip REST client. `_api` is the only place the token and host are
    used; `main` enforces that the site is https before constructing this."""

    def __init__(self, email: str, key: str, site: str, timeout: int = 30):
        self._auth = "Basic " + base64.b64encode(
            f"{email}:{key}".encode("utf-8")).decode("ascii")
        self._base = site.rstrip("/") + "/api/v1/"
        self._timeout = timeout
        self._opener = urllib.request.build_opener(_NoRedirect())

    def _api(self, method: str, path: str, params: dict = None, form: dict = None):
        """The ONLY method that uses the token or contacts Zulip. GET for reads;
        POST is used solely for messages/flags (mark-read)."""
        url = self._base + path
        if params:
            url += "?" + urllib.parse.urlencode(params, doseq=True)
        body = None
        if form is not None:
            body = urllib.parse.urlencode(form, doseq=True).encode("utf-8")
        request = urllib.request.Request(url, data=body, method=method)
        request.add_header("Authorization", self._auth)
        request.add_header("User-Agent", "zulip-digest-fetch")
        if body is not None:
            request.add_header("Content-Type", "application/x-www-form-urlencoded")
        with self._opener.open(request, timeout=self._timeout) as response:
            if response.status != 200:
                raise RuntimeError(f"Zulip {method} {path}: HTTP {response.status}")
            payload = json.load(response)
        if isinstance(payload, dict) and payload.get("result") == "error":
            raise RuntimeError(f"Zulip {method} {path}: {payload.get('msg', 'error')}")
        return payload


def _fetch_unread(client: _Zulip, channel_id: int, cap: int) -> list:
    """Return a channel's unread messages, oldest first, up to `cap`. Uses only
    GET /messages with an `is:unread` narrow, which never changes read state."""
    narrow = json.dumps([
        {"operator": "channel", "operand": channel_id},
        {"operator": "is", "operand": "unread"},
    ])
    out: list = []
    seen: set = set()
    anchor = "oldest"
    while len(out) < cap:
        data = client._api("GET", "messages", params={
            "narrow": narrow,
            "anchor": anchor,
            "num_before": 0,
            "num_after": _PAGE,
            "apply_markdown": "false",
            "client_gravatar": "true",
        })
        batch = data.get("messages") or []
        fresh = [m for m in batch if m.get("id") not in seen]
        for message in fresh:
            seen.add(message["id"])
        out.extend(fresh)
        if data.get("found_newest") or not batch or not fresh:
            break
        anchor = batch[-1]["id"]
    return out[:cap]


def _mark_read(client: _Zulip, ids: list) -> int:
    """Mark messages read via POST /messages/flags (op=add, flag=read), in
    chunks. Returns the count actually marked; on the first failure it reports
    how many remain unread and stops (idempotent, so a re-run is safe)."""
    marked = 0
    for batch in zl.chunk(ids, _MARK_CHUNK):
        try:
            client._api("POST", "messages/flags", form={
                "messages": json.dumps(batch),
                "op": "add",
                "flag": "read",
            })
        except (urllib.error.URLError, RuntimeError, OSError) as exc:
            remaining = len(ids) - marked
            print(f"zulip_fetch: WARNING: mark-read failed ({exc.__class__.__name__}); "
                  f"{marked} marked, {remaining} left unread", file=sys.stderr)
            break
        marked += len(batch)
    return marked


def _load_config(path: str):
    """Load the (trusted, local) channel config. Returns (channels, max_messages).
    Each channel must have an id and a slug; mode defaults to "summary"."""
    with open(path, encoding="utf-8") as handle:
        config = json.load(handle)
    channels = []
    for channel in config.get("channels") or []:
        if "id" not in channel or "slug" not in channel:
            raise ValueError(f"zulip config: channel missing id/slug: {channel!r}")
        channel.setdefault("mode", "summary")
        channels.append(channel)
    if not channels:
        raise ValueError("zulip config: no channels configured")
    return channels, int(config.get("max_messages_per_channel", 2000))


def _utcnow() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _write_json(path: str, obj) -> None:
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(obj, handle, indent=2, ensure_ascii=False)


def run(client: _Zulip, channels: list, max_messages: int, site: str, date: str,
        raw_out: str, model_out: str, dry_run: bool) -> dict:
    """Fetch every allowlisted channel, write the raw and model snapshots, then
    (unless dry_run) mark the captured messages read. Returns the snapshot."""
    fetched = []
    sources = {}
    all_ids = []
    for channel in channels:
        try:
            messages = _fetch_unread(client, channel["id"], max_messages)
        except (urllib.error.URLError, RuntimeError, OSError, KeyError) as exc:
            # Fail closed: skip this channel and do not mark it read.
            sources[channel["slug"]] = {"ok": False, "detail": f"fetch failed: {exc.__class__.__name__}"}
            print(f"zulip_fetch: {channel['slug']}: fetch failed "
                  f"({exc.__class__.__name__}), skipping", file=sys.stderr)
            continue
        fetched.append((channel, messages))
        sources[channel["slug"]] = {"ok": True, "detail": f"{len(messages)} unread"}
        all_ids.extend(m["id"] for m in messages if m.get("id") is not None)

    snapshot = {
        "schema": 1,
        "date": date,
        "generated_at": _utcnow(),
        "site": site,
        "channels": [zl.build_channel_snapshot(ch, msgs, site) for ch, msgs in fetched],
        "marked_read": 0,
        "dry_run": bool(dry_run),
        "sources": sources,
    }

    # Persist content BEFORE changing any read state, so nothing is lost if the
    # mark-read step fails.
    _write_json(raw_out, snapshot)
    _write_json(model_out, zl.select_model_input(snapshot))

    if dry_run:
        print(f"zulip_fetch: DRY-RUN — would mark {len(all_ids)} message(s) read")
    elif all_ids:
        marked = _mark_read(client, all_ids)
        snapshot["marked_read"] = marked
        _write_json(raw_out, snapshot)
        print(f"zulip_fetch: marked {marked} message(s) read")

    for channel, messages in fetched:
        print(f"zulip_fetch: {channel['slug']}: {len(messages)} unread")
    return snapshot


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Fetch and summarize-prep unread Zulip messages.")
    parser.add_argument("--zuliprc", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--date", required=True)
    parser.add_argument("--raw-out", required=True)
    parser.add_argument("--model-out", required=True)
    parser.add_argument("--dry-run", action="store_true",
                        help="fetch and write snapshots but do not mark anything read")
    args = parser.parse_args(argv)

    with open(args.zuliprc, encoding="utf-8") as handle:
        creds = zl.parse_zuliprc(handle.read())
    if not creds["site"].startswith("https://"):
        print("zulip_fetch: refusing to send the token over a non-https site", file=sys.stderr)
        return 2
    channels, max_messages = _load_config(args.config)

    client = _Zulip(creds["email"], creds["key"], creds["site"])
    run(client, channels, max_messages, creds["site"], args.date,
        args.raw_out, args.model_out, args.dry_run)
    return 0


if __name__ == "__main__":
    sys.exit(main())
