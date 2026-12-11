# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Slack delivery for cost alerts (standard library only).

Two integrations, used independently:
  * Owner direct messages through a Slack app's bot token (xoxb-...). Needs the bot scopes
    chat:write, im:write, users:read and users:read.email, and the app's Messages tab turned on.
    The owner is found by email (users.lookupByEmail).
  * A channel post through an incoming webhook (FinOps awareness).

A copy of these helpers lives in realtime_cost/collector/main.py, because that job is a single-file,
standard-library-only image.
"""

import html
import json
import logging
import re
import time
import urllib.error
import urllib.parse
import urllib.request

SLACK_API = "https://slack.com/api/"
VALID_CHANNELS = ("email", "slack_dm", "slack_channel")
MAX_TEXT = 3500  # stay well under Slack's ~4,000-character guidance per message


def parse_channels(value: str) -> list:
  """'email, slack_dm' -> ['email', 'slack_dm'] (unknown values are ignored and logged)."""
  out = []
  for item in (value or "").replace(";", ",").split(","):
    item = item.strip().lower()
    if not item:
      continue
    if item not in VALID_CHANNELS:
      logging.warning(f"Unknown alert channel '{item}' ignored (valid: {', '.join(VALID_CHANNELS)})")
      continue
    if item not in out:
      out.append(item)
  return out


def html_to_mrkdwn(text: str) -> str:
  """Converts the simple HTML used in alert texts to Slack mrkdwn."""
  if not text:
    return ""
  t = re.sub(r"(?i)<br\s*/?>", "\n", text)
  t = re.sub(r"(?i)</?(b|strong)>", "*", t)
  t = re.sub(r"(?i)</?(i|em)>", "_", t)
  t = re.sub(r"(?i)<li[^>]*>", "\n- ", t)
  t = re.sub(r"<[^>]+>", "", t)
  t = html.unescape(t)
  return re.sub(r"\n{3,}", "\n\n", t).strip()


def chunk_messages(header: str, items: list, limit: int = MAX_TEXT) -> list:
  """Combines items into as few messages as possible (split only when a message would get too long)."""
  chunks, current, size = [], [], len(header)
  for item in items:
    if current and size + len(item) + 2 > limit:
      chunks.append(current)
      current, size = [], len(header)
    current.append(item)
    size += len(item) + 2
  if current:
    chunks.append(current)
  texts = []
  for i, chunk in enumerate(chunks):
    part = f" (part {i + 1}/{len(chunks)})" if len(chunks) > 1 else ""
    texts.append(header + part + "\n\n" + "\n\n".join(chunk))
  return texts


def _request(req, timeout=20):
  for attempt in range(3):
    try:
      with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
      if e.code == 429 and attempt < 2:  # rate limited: honor Retry-After
        time.sleep(min(int(e.headers.get("Retry-After", "2")), 30))
        continue
      return e.code, e.read().decode("utf-8", "replace")[:200]
    except urllib.error.URLError as e:
      return 0, str(e.reason)
  return 429, "rate limited"


def post_webhook(url: str, text: str) -> str:
  """Posts to an incoming webhook. Returns SENT or ERROR: ..."""
  req = urllib.request.Request(url, data=json.dumps({"text": text}).encode(),
                               headers={"Content-Type": "application/json"}, method="POST")
  status, body = _request(req)
  return "SENT" if status == 200 else f"ERROR: HTTP {status} {body[:80]}"


class SlackBot:
  """Minimal Slack Web API client for owner direct messages."""

  def __init__(self, token: str):
    self.token = token
    self._user_ids = {}
    self._errors = {}

  def _api(self, method: str, payload: dict = None, query: dict = None) -> dict:
    url = SLACK_API + method + ("?" + urllib.parse.urlencode(query) if query else "")
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if data else "GET",
                                 headers={"Authorization": f"Bearer {self.token}",
                                          "Content-Type": "application/json; charset=utf-8"})
    status, body = _request(req)
    try:
      return json.loads(body)
    except ValueError:
      return {"ok": False, "error": f"HTTP {status}"}

  def user_id(self, email: str):
    email = (email or "").strip().lower()
    if email not in self._user_ids:
      res = self._api("users.lookupByEmail", query={"email": email})
      self._user_ids[email] = res["user"]["id"] if res.get("ok") else None
      if not res.get("ok") and res.get("error") != "users_not_found":
        # e.g. missing_scope (bot needs users:read.email), invalid_auth: a setup problem, not a missing user
        self._errors[email] = res.get("error")
        logging.warning(f"Slack users.lookupByEmail failed for {email}: {res.get('error')}")
    return self._user_ids[email]

  def dm(self, email: str, text: str) -> str:
    """Sends a direct message to the Slack user with this email. Returns SENT, NO_SLACK_USER or ERROR: ..."""
    uid = self.user_id(email)
    if not uid:
      err = self._errors.get((email or "").strip().lower())
      return f"ERROR: users.lookupByEmail {err}" if err else "NO_SLACK_USER"
    opened = self._api("conversations.open", {"users": uid})
    if not opened.get("ok"):
      return f"ERROR: conversations.open {opened.get('error')}"
    sent = self._api("chat.postMessage", {"channel": opened["channel"]["id"], "text": text,
                                          "unfurl_links": False, "unfurl_media": False})
    return "SENT" if sent.get("ok") else f"ERROR: chat.postMessage {sent.get('error')}"
