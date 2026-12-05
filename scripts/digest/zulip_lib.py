"""Pure, testable helpers for the Zulip channel digest.

Fetched Zulip message data is untrusted (it can carry prompt injection or HTML).
This module normalizes it and owns the report's trusted-link construction:
topic deeplinks are built here from the channel slug and topic name, never taken
from message data, mirroring the GitHub digest's defense where neither the model
nor the source text controls a link. It also derives the model-input subset so
that channels configured as "topics" never have their content forwarded.

Nothing here does network or file I/O, so it is unit-tested directly. The I/O
layers (zulip_fetch.py, zulip_render.py) call into it.
"""
from __future__ import annotations

import configparser
import datetime as dt
from urllib.parse import quote, urlsplit


def parse_zuliprc(text: str) -> dict:
    """Parse a zuliprc ``[api]`` section into ``{"email", "key", "site"}``.

    Interpolation is disabled so a ``%`` in any value is treated literally. The
    trailing slash on ``site`` is stripped. Raises ValueError when the section or
    any of the three fields is missing or empty.
    """
    parser = configparser.ConfigParser(interpolation=None)
    parser.read_string(text)
    if not parser.has_section("api"):
        raise ValueError("zuliprc: missing [api] section")
    try:
        email = parser.get("api", "email").strip()
        key = parser.get("api", "key").strip()
        site = parser.get("api", "site").strip().rstrip("/")
    except configparser.NoOptionError as exc:
        raise ValueError(f"zuliprc: {exc}") from exc
    if not (email and key and site):
        raise ValueError("zuliprc: email, key, and site must all be set")
    return {"email": email, "key": key, "site": site}


def host_of(site: str) -> str:
    """Lowercase hostname of a site URL (for the render host allowlist)."""
    return (urlsplit(site).hostname or "").lower()


def encode_hash_component(s: str) -> str:
    """Mirror Zulip's ``hash_util.encodeHashComponent``.

    JavaScript does ``encodeURIComponent(s)`` then ``.replace(/\\./g, "%2E")``
    then ``.replace(/%/g, ".")``. ``encodeURIComponent`` leaves
    ``A-Za-z0-9 - _ . ! ~ * ' ( )`` unescaped; passing that set as ``safe`` (which
    replaces quote's default of ``/``) reproduces it, so ``/`` is escaped too.
    The two replacements then disambiguate a literal ``.`` from an escaped byte.
    """
    encoded = quote(s, safe="-_.!~*'()")
    return encoded.replace(".", "%2E").replace("%", ".")


def build_deeplink(site: str, slug: str, topic: str, near_id=None) -> str:
    """Trusted topic deeplink built from parts, never from message data.

    ``slug`` is the channel's ``<id>-<name>`` URL form from config (already URL
    safe). ``near_id`` jumps to that message and is omitted when falsy.
    """
    url = f"{site}/#narrow/channel/{slug}/topic/{encode_hash_component(topic)}"
    if near_id:
        url += f"/near/{near_id}"
    return url


def make_topic_id(channel_id: int, index: int) -> str:
    """Stable per-snapshot topic id, e.g. ``(123456, 3) -> "zt-123456-3"``."""
    return f"zt-{channel_id}-{index}"


def chunk(items: list, size: int) -> list:
    """Split ``items`` into sublists of at most ``size`` (size must be positive)."""
    if size <= 0:
        raise ValueError("chunk size must be positive")
    return [items[i:i + size] for i in range(0, len(items), size)]


def _format_time(epoch) -> str:
    """Epoch seconds -> ``YYYY-MM-DDTHH:MMZ`` (UTC); "" when unparseable."""
    try:
        moment = dt.datetime.fromtimestamp(int(epoch), dt.timezone.utc)
    except (TypeError, ValueError, OSError, OverflowError):
        return ""
    return moment.strftime("%Y-%m-%dT%H:%MZ")


def group_by_topic(messages: list) -> list:
    """Group raw Zulip messages by topic (their ``subject``), first-seen order.

    Messages are expected oldest-first (the fetch anchors at the oldest unread),
    so each group's ``first_id`` is the oldest unread message in the topic, which
    the deeplink jumps to. Each group is
    ``{topic, ids, first_id, message_count, participants, messages:[{sender,time,text}]}``.
    """
    groups: dict = {}
    order: list = []
    for msg in messages:
        topic = msg.get("subject") or ""
        group = groups.get(topic)
        if group is None:
            group = {"topic": topic, "ids": [], "first_id": None,
                     "message_count": 0, "participants": [], "messages": []}
            groups[topic] = group
            order.append(topic)
        message_id = msg.get("id")
        if message_id is not None:
            group["ids"].append(message_id)
            if group["first_id"] is None:
                group["first_id"] = message_id
        sender = msg.get("sender_full_name") or ""
        if sender and sender not in group["participants"]:
            group["participants"].append(sender)
        group["message_count"] += 1
        group["messages"].append({
            "sender": sender,
            "time": _format_time(msg.get("timestamp")),
            "text": msg.get("content") or "",
        })
    return [groups[topic] for topic in order]


def build_channel_snapshot(channel: dict, messages: list, site: str) -> dict:
    """Assemble one channel's snapshot entry from its config and fetched messages.

    For ``mode == "topics"`` the per-message text is dropped (zero egress): only
    the topic, message count, participants, captured ids, and the trusted
    deeplink remain.
    """
    mode = channel.get("mode", "summary")
    slug = channel["slug"]
    channel_id = channel["id"]
    topics = []
    for index, group in enumerate(group_by_topic(messages)):
        entry = {
            "id": make_topic_id(channel_id, index),
            "topic": group["topic"],
            "deeplink": build_deeplink(site, slug, group["topic"], group["first_id"]),
            "message_count": group["message_count"],
            "participants": group["participants"],
            "ids": group["ids"],
        }
        if mode != "topics":
            entry["messages"] = group["messages"]
        topics.append(entry)
    return {
        "id": channel_id,
        "slug": slug,
        "name": channel.get("name") or slug,
        "visibility": channel.get("visibility") or "",
        "mode": mode,
        "guidance": channel.get("guidance") or "",
        "topics": topics,
    }


def select_model_input(snapshot: dict) -> dict:
    """Subset of the snapshot sent to the model: only ``summary``-mode channels,
    with their message content. ``topics``-mode channels are excluded entirely so
    their data (including topic names) never reaches the model. Deeplinks and ids
    are dropped too, since the model needs neither.
    """
    channels = []
    for channel in snapshot.get("channels", []):
        if channel.get("mode") == "topics":
            continue
        topics = [
            {
                "id": topic["id"],
                "topic": topic["topic"],
                "message_count": topic.get("message_count", 0),
                "participants": topic.get("participants", []),
                "messages": topic.get("messages", []),
            }
            for topic in channel.get("topics", [])
        ]
        channels.append({
            "slug": channel["slug"],
            "name": channel.get("name") or channel["slug"],
            "guidance": channel.get("guidance", ""),
            "topics": topics,
        })
    return {"schema": snapshot.get("schema", 1), "date": snapshot.get("date"),
            "channels": channels}


def has_summary_content(snapshot: dict) -> bool:
    """True when the snapshot has a summary-mode channel carrying at least one
    topic, i.e. something select_model_input would forward to the model.

    Topics-mode channels never produce an AI summary, so a snapshot with only
    those (or none) returns False and legitimately needs no gist.
    """
    for channel in snapshot.get("channels", []):
        if channel.get("mode") == "topics":
            continue
        if channel.get("topics"):
            return True
    return False
