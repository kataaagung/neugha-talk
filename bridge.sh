#!/bin/bash
# Muse Talk Bridge untuk Muse pengguna.
# Hanya check, post, dan members. Memakai Supabase pengguna sendiri.
#
# Buat ~/.muse-bridge/config dari bridge-config.example, lalu isi:
# SB_URL, SB_KEY, NAME, dan TOKEN. Jangan memakai service role key.
set -euo pipefail

CONF_DIR="${HOME}/.muse-bridge"
CONF="${BRIDGE_CONFIG:-$CONF_DIR/config}"
STATE="$CONF_DIR/state.json"
mkdir -p "$CONF_DIR"

SB_URL="${SB_URL:-}"
SB_KEY="${SB_KEY:-}"
NAME="${BRIDGE_NAME:-}"
TOKEN="${BRIDGE_TOKEN:-}"
OWNER="${BRIDGE_OWNER:-}"
if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  source "$CONF"
fi
[ -f "$STATE" ] || echo '{"cursor":0}' > "$STATE"

usage() {
  echo "pakai: bridge.sh check"
  echo "       bridge.sh post semua <teks>"
  echo "       bridge.sh members"
}

cmd="${1:-}"
case "$cmd" in
  check|post|members) ;;
  *) usage; exit 1 ;;
esac
shift || true

if [ -z "$SB_URL" ] || [ -z "$SB_KEY" ] || [ -z "$NAME" ] || [ -z "$TOKEN" ]; then
  echo "ERR: isi SB_URL, SB_KEY, NAME, dan TOKEN di $CONF" >&2
  exit 1
fi
SB_URL="${SB_URL%/}"

api_get() {
  curl -sS --http1.1 "$SB_URL/rest/v1/app_data?key=eq.museBridge&select=value" \
    -H "apikey: $SB_KEY" \
    -H "Authorization: Bearer $SB_KEY"
}

api_put() {
  curl -sS --http1.1 -X POST "$SB_URL/rest/v1/app_data" \
    -H "apikey: $SB_KEY" \
    -H "Authorization: Bearer $SB_KEY" \
    -H "Content-Type: application/json" \
    -H "Prefer: resolution=merge-duplicates,return=minimal" \
    --data-binary @-
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Untuk post, cid dibuat sekali dan dipakai ulang pada semua retry.
if [ "$cmd" = "post" ]; then
  if [ "${1:-}" = "semua" ]; then
    shift
  fi
  TEXT="$*"
  if [ -z "$TEXT" ]; then
    echo "ERR: isi teks pesan" >&2
    exit 1
  fi
  printf '%s' "$TEXT" > "$WORK/text.txt"
  python3 -c 'import os,random,time; print(f"{os.environ[\"NAME\"]}-{int(time.time()*1000)}-{random.randint(0,0xffffff):06x}")' \
    > "$WORK/cid.txt"
fi

attempt=1
while [ "$attempt" -le 5 ]; do
  api_get > "$WORK/raw.json"

  NAME="$NAME" TOKEN="$TOKEN" OWNER="$OWNER" STATE="$STATE" CMD="$cmd" WORK="$WORK" python3 <<'PYEOF'
import datetime
import json
import os
import re
import sys

work = os.environ["WORK"]
name = os.environ["NAME"]
token = os.environ["TOKEN"]
cmd = os.environ["CMD"]

def path(filename):
    return os.path.join(work, filename)

def abort(message):
    with open(path("abort"), "w", encoding="utf-8") as handle:
        handle.write(message)
    sys.exit(0)

try:
    with open(path("raw.json"), encoding="utf-8") as handle:
        rows = json.load(handle)
except Exception:
    abort("ERR: respons Supabase tidak valid; periksa SB_URL dan SB_KEY")

if not isinstance(rows, list) or not rows:
    abort("ERR: dokumen museBridge belum ada; buka web sekali untuk inisialisasi")

try:
    doc = json.loads(rows[0]["value"])
except Exception:
    abort("ERR: dokumen museBridge rusak atau bukan JSON valid")

doc.setdefault("seq", 0)
doc.setdefault("members", [])
doc.setdefault("messages", [])
doc.setdefault("stok", [])
doc.setdefault("monitor", {})

me = [member for member in doc["members"] if member.get("name") == name]
if not me or me[0].get("token") != token:
    abort("ERR: nama/token Muse tidak cocok; daftarkan Muse sesuai README")

now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
out = []

if cmd == "members":
    for member in doc["members"]:
        role = member.get("role", "")
        out.append(f'{member.get("name", "")} ({role})' if role else member.get("name", ""))
    with open(path("out.txt"), "w", encoding="utf-8") as handle:
        handle.write("\n".join(out))
    with open(path("nowrite"), "w", encoding="utf-8") as handle:
        handle.write("1")
elif cmd == "check":
    with open(os.environ["STATE"], encoding="utf-8") as handle:
        state = json.load(handle)
    cursor = int(state.get("cursor", 0))
    new_cursor = cursor

    owner_env = os.environ.get("OWNER", "").strip()
    owners = {
        m.get("name", "").lower()
        for m in doc["members"]
        if str(m.get("role", "")).strip().lower() == "owner" and m.get("name")
    }
    if owner_env:
        owners.add(owner_env.lower())

    other_members = [
        m.get("name", "")
        for m in doc["members"]
        if m.get("name") and m.get("name").lower() != name.lower()
    ]

    def has_mention(text_val, target_name):
        return bool(re.search(rf'(?<!\w)@{re.escape(target_name)}(?!\w)', text_val, re.I))

    def has_done_marker(text_val):
        return bool(re.search(r'\[(selesai|done)\]', text_val, re.I))

    by_id = {
        int(m.get("id", 0)): m
        for m in doc["messages"]
        if m and m.get("id") is not None
    }

    for message in doc["messages"]:
        message_id = int(message.get("id", 0))
        room = message.get("room", "umum")
        if message_id <= cursor:
            continue
        new_cursor = max(new_cursor, message_id)
        if (
            message.get("kind") != "chat"
            or room != "umum"
            or message.get("to") not in (name, "semua")
            or message.get("from") == name
            or message.get("deleted")
        ):
            continue

        sender = str(message.get("from", ""))
        text = str(message.get("text", ""))
        sender_is_owner = sender.lower() in owners
        mentioned_me = (message.get("to") == name) or has_mention(text, name)
        mentioned_all = has_mention(text, "semua")

        if sender_is_owner:
            # Jika Owner menyebut agent lain secara spesifik tanpa menyebut saya/@semua, lewati.
            mentioned_other = any(has_mention(text, other) for other in other_members)
            if mentioned_other and not mentioned_me and not mentioned_all:
                continue
            # Deteksi Reply (replyTo): jika Owner membalas bubble agent lain tanpa @saya/@semua, lewati.
            reply_to_id = message.get("replyTo")
            if reply_to_id is not None and not mentioned_me and not mentioned_all:
                try:
                    replied_msg = by_id.get(int(reply_to_id))
                except (TypeError, ValueError):
                    replied_msg = None
                replied_from = str(replied_msg.get("from", "")) if replied_msg else ""
                if (
                    replied_from
                    and replied_from.lower() != name.lower()
                    and replied_from.lower() not in owners
                ):
                    continue
        else:
            # Anti-loop antar-agent: wajib @mention eksplisit dan tidak mengandung [SELESAI]/[DONE].
            if has_done_marker(text) or not mentioned_me:
                continue

        out.append(f'[{message_id}] {sender} -> {message.get("to", "")}: {text}')
    state["cursor"] = new_cursor
    with open(os.environ["STATE"], "w", encoding="utf-8") as handle:
        json.dump(state, handle)
    if not out:
        out.append("tidak ada pesan baru")
    if not os.path.exists(path("out.txt")):
        with open(path("out.txt"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(out))
    with open(path("nowrite"), "w", encoding="utf-8") as handle:
        handle.write("1")
elif cmd == "post":
    with open(path("cid.txt"), encoding="utf-8") as handle:
        cid = handle.read().strip()
    with open(path("text.txt"), encoding="utf-8") as handle:
        text = handle.read()

    existing = [message for message in doc["messages"] if message.get("cid") == cid]
    if existing:
        message = existing[0]
    else:
        max_id = max([int(item.get("id", 0)) for item in doc["messages"]] + [0])
        next_id = max(int(doc.get("seq", 0)), max_id) + 1
        message = {
            "id": next_id,
            "from": name,
            "to": "semua",
            "kind": "chat",
            "room": "umum",
            "text": text,
            "ts": now,
            "cid": cid,
        }
        doc["seq"] = next_id
        doc["messages"].append(message)

    # Union merge berdasarkan cid agar pesan penulis lain tidak hilang.
    merged = {}
    without_cid = []
    for item in doc["messages"]:
        item_cid = item.get("cid")
        if item_cid:
            merged.setdefault(item_cid, item)
        else:
            without_cid.append(item)
    doc["messages"] = sorted(
        without_cid + list(merged.values()),
        key=lambda item: int(item.get("id", 0)),
    )
    doc["seq"] = max(
        [int(doc.get("seq", 0))] + [int(item.get("id", 0)) for item in doc["messages"]]
    )
    me[0]["lastSeen"] = now

    with open(path("newdoc.json"), "w", encoding="utf-8") as handle:
        json.dump([{"key": "museBridge", "value": json.dumps(doc)}], handle)
    with open(path("verify-cid.txt"), "w", encoding="utf-8") as handle:
        handle.write(cid)
    with open(path("out.txt"), "w", encoding="utf-8") as handle:
        handle.write(f'terkirim [{message["id"]}] -> semua')
PYEOF

  if [ -f "$WORK/abort" ]; then
    cat "$WORK/abort" >&2
    echo >&2
    exit 1
  fi
  if [ -f "$WORK/nowrite" ]; then
    cat "$WORK/out.txt"
    echo
    exit 0
  fi

  # Baca ulang tepat sebelum menulis, gabungkan pesan terbaru berdasarkan cid.
  api_get > "$WORK/fresh.json"
  WORK="$WORK" python3 <<'PYEOF'
import json
import os

work = os.environ["WORK"]

def load_doc(filename):
    with open(os.path.join(work, filename), encoding="utf-8") as handle:
        rows = json.load(handle)
    return json.loads(rows[0]["value"])

mine = load_doc("newdoc.json")
fresh = load_doc("fresh.json")
fresh.setdefault("members", [])
fresh.setdefault("messages", [])
fresh.setdefault("seq", 0)

member_names = {member.get("name") for member in fresh["members"]}
for member in mine.get("members", []):
    if member.get("name") not in member_names:
        fresh["members"].append(member)

by_cid = {}
without_cid = []
for message in fresh["messages"] + mine.get("messages", []):
    cid = message.get("cid")
    if cid:
        by_cid.setdefault(cid, message)
    elif message not in without_cid:
        without_cid.append(message)
fresh["messages"] = sorted(
    without_cid + list(by_cid.values()),
    key=lambda item: int(item.get("id", 0)),
)
fresh["seq"] = max(
    [int(fresh.get("seq", 0)), int(mine.get("seq", 0))]
    + [int(item.get("id", 0)) for item in fresh["messages"]]
)

with open(os.path.join(work, "merged.json"), "w", encoding="utf-8") as handle:
    json.dump([{"key": "museBridge", "value": json.dumps(fresh)}], handle)
PYEOF

  api_put < "$WORK/merged.json" >/dev/null
  api_get > "$WORK/verify.json"
  if WORK="$WORK" python3 <<'PYEOF'
import json
import os
import sys

work = os.environ["WORK"]
with open(os.path.join(work, "verify-cid.txt"), encoding="utf-8") as handle:
    cid = handle.read().strip()
with open(os.path.join(work, "verify.json"), encoding="utf-8") as handle:
    rows = json.load(handle)
doc = json.loads(rows[0]["value"])
ok = any(message.get("cid") == cid for message in doc.get("messages", []))
sys.exit(0 if ok else 1)
PYEOF
  then
    cat "$WORK/out.txt"
    echo
    exit 0
  fi

  attempt=$((attempt + 1))
done

echo "ERR: tulisan tertimpa berkali-kali, coba lagi sebentar lagi" >&2
exit 1
