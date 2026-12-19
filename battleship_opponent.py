#!/usr/bin/env python3
"""
battleship_opponent.py — Command-line Battleship Radar opponent over shortMessage.

Uses its own persistent shortMessage identity (default: ~/.battleship-radar-opponent),
separate from Battleship Radar's identity and any existing ~/.smg* accounts.

Protocol (matching BattleshipRadarApp.swift):
  game_id = "<smaller-md5>-<larger-md5>" (lowercased, sorted alphabetically)
  Outgoing: "<game_id> SHOT C4", "<game_id> HIT C4", "<game_id> MISS A9"
  Alphabetically first md5 shoots first.
  Receiving a SHOT scores hit/miss, replies HIT/MISS, and grants the receiver the next turn.
"""

import argparse
import base64
import hashlib
import json
import os
import random
import re
import select
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

BASE_URL = "http://74.208.198.201"
DEFAULT_DIR = os.path.expanduser("~/.battleship-radar-opponent")
DEFAULT_APP_IDENTITY = os.path.expanduser(
    "~/Library/Application Support/BattleshipRadar/shortmessage/identity.json"
)
DEFAULT_NAME = "CLI Opponent"

OAEP = padding.OAEP(
    mgf=padding.MGF1(algorithm=hashes.SHA256()),
    algorithm=hashes.SHA256(),
    label=None,
)

SHIPS = [
    ("carrier", "Carrier", 5),
    ("battleship", "Battleship", 4),
    ("cruiser", "Cruiser", 3),
    ("submarine", "Submarine", 3),
    ("destroyer", "Destroyer", 2),
]

CELL_RE = re.compile(r"^([A-Ja-j])(10|[1-9])$")


def b64e(b: bytes) -> str:
    return base64.b64encode(b).decode()


def b64d(s: str) -> bytes:
    return base64.b64decode(s)


def load_json(path: Path, default):
    try:
        return json.loads(path.read_text())
    except Exception:
        return default


def save_json(path: Path, obj, mode=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(obj, indent=2) + "\n")
    if mode is not None:
        os.chmod(tmp, mode)
    os.replace(tmp, path)


def md5_matches(pub_b64: str, md5: str) -> bool:
    try:
        return hashlib.md5(b64d(pub_b64)).hexdigest().lower() == md5.lower()
    except Exception:
        return False


def compute_game_id(id_a: str, id_b: str) -> str:
    pair = sorted([id_a.strip().lower(), id_b.strip().lower()])
    return f"{pair[0]}-{pair[1]}"


def parse_cell(text: str):
    m = CELL_RE.match(text.strip())
    if not m:
        return None
    row = ord(m.group(1).upper()) - ord("A")
    col = int(m.group(2)) - 1
    return row, col


def cell_name(row: int, col: int) -> str:
    return f"{chr(ord('A') + row)}{col + 1}"


# ---------- shortMessage wire helpers ----------
def mailbox_path(md5: str) -> str:
    h = hashlib.sha256(("mb:" + md5).encode()).hexdigest()
    return f"/d/{h[0:16]}/{h[16:28]}.bin"


def random_blob_path() -> str:
    h1 = hashlib.sha256(os.urandom(16)).hexdigest()[:16]
    h2 = uuid.uuid4().hex[:12]
    return f"/d/{h1}/{h2}.bin"


def encrypt_payload(payload: dict, recipient_pub_b64: str) -> bytes:
    pub = serialization.load_der_public_key(b64d(recipient_pub_b64))
    aes_key = os.urandom(32)
    nonce = os.urandom(12)
    pt = json.dumps(payload).encode()
    ct = AESGCM(aes_key).encrypt(nonce, pt, None)
    ek = pub.encrypt(aes_key, OAEP)
    blob = {"v": 1, "ek": b64e(ek), "iv": b64e(nonce), "ct": b64e(ct)}
    return json.dumps(blob).encode()


def decrypt_blob(blob_bytes: bytes, priv):
    try:
        obj = json.loads(blob_bytes)
        ek, iv, ct = b64d(obj["ek"]), b64d(obj["iv"]), b64d(obj["ct"])
        aes_key = priv.decrypt(ek, OAEP)
        pt = AESGCM(aes_key).decrypt(iv, ct, None)
        return json.loads(pt)
    except Exception as e:
        print(f"  (decrypt failed: {e})", file=sys.stderr)
        return None


def relay_get(path: str, timeout: float = 20.0) -> bytes:
    with urllib.request.urlopen(BASE_URL + path, timeout=timeout) as r:
        return r.read()


def relay_mailbox(md5: str, wait: float = 0.0) -> list:
    wait = max(0.0, float(wait))
    url = BASE_URL + mailbox_path(md5)
    if wait > 0:
        url += f"?wait={int(round(wait))}"
    try:
        with urllib.request.urlopen(url, timeout=wait + 20) as r:
            return json.loads(r.read())
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return []
        raise


def relay_delete(path: str) -> bool:
    req = urllib.request.Request(BASE_URL + path, method="DELETE")
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status == 200
    except urllib.error.HTTPError:
        return False


def relay_send(to_md5: str, blob: bytes, timeout: float = 30.0) -> bool:
    boundary = "----battleshipcli" + uuid.uuid4().hex
    parts = [
        f'--{boundary}\r\nContent-Disposition: form-data; name="to"\r\n\r\n{to_md5}\r\n'.encode(),
        f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="m.bin"\r\n'.encode(),
        b"Content-Type: application/octet-stream\r\n\r\n",
        blob,
        f"\r\n--{boundary}--\r\n".encode(),
    ]
    body = b"".join(parts)
    req = urllib.request.Request(
        BASE_URL + random_blob_path(),
        data=body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status == 200


# ---------- Fleet & Game State ----------
def ship_cells(ship: dict) -> list:
    r, c, n, horiz = ship["row"], ship["col"], ship["length"], ship["horizontal"]
    return [(r, c + i) if horiz else (r + i, c) for i in range(n)]


def random_fleet() -> list:
    for _ in range(500):
        occupied = set()
        placed = []
        ok = True
        for kind, title, length in SHIPS:
            for _ in range(100):
                horiz = random.choice([True, False])
                r = random.randint(0, 9 if horiz else 10 - length)
                c = random.randint(0, 10 - length if horiz else 9)
                cells = [(r, c + i) if horiz else (r + i, c) for i in range(length)]
                if any(cell in occupied for cell in cells):
                    continue
                occupied.update(cells)
                placed.append(
                    {
                        "kind": kind,
                        "title": title,
                        "length": length,
                        "row": r,
                        "col": c,
                        "horizontal": horiz,
                    }
                )
                break
            else:
                ok = False
                break
        if ok:
            return placed
    raise RuntimeError("Could not place random fleet")


class OpponentClient:
    def __init__(self, home: Path):
        self.home = home
        self.id_path = home / "identity.json"
        self.state_path = home / "state.json"
        self.game_path = home / "game.json"

    def ensure_identity(self, name: str = DEFAULT_NAME):
        if self.id_path.exists():
            ident = load_json(self.id_path, None)
            if not ident or "priv_pem" not in ident:
                raise RuntimeError(f"Unreadable identity file at {self.id_path}; refusing to overwrite")
            priv = serialization.load_pem_private_key(ident["priv_pem"].encode(), password=None)
            return ident, priv, False
        priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        pub = priv.public_key()
        spki = pub.public_bytes(
            serialization.Encoding.DER,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
        md5 = hashlib.md5(spki).hexdigest()
        priv_pem = priv.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        ).decode()
        ident = {"name": name, "md5": md5, "pub": b64e(spki), "priv_pem": priv_pem}
        save_json(self.id_path, ident, mode=0o600)
        return ident, priv, True

    def load_state(self) -> dict:
        return load_json(self.state_path, {"groups": {}, "contacts": {}, "seen": []})

    def save_state(self, state: dict):
        save_json(self.state_path, state)

    def load_game(self, my_md5: str) -> dict:
        game = load_json(self.game_path, None)
        if not game:
            game = {
                "opponent_md5": None,
                "opponent_name": None,
                "ships": random_fleet(),
                "my_marks": {},
                "their_marks": {},
                "pending_shot": None,
                "turn_id": None,
            }
            self.save_game(game)
        if game.get("opponent_md5") and not game.get("turn_id"):
            gid = compute_game_id(my_md5, game["opponent_md5"])
            game["turn_id"] = gid.split("-")[0]
            self.save_game(game)
        return game

    def save_game(self, game: dict):
        save_json(self.game_path, game)

    def qr_payload(self, ident: dict) -> str:
        env = {
            "share": "contact",
            "v": 1,
            "contact": {
                "name": ident["name"],
                "md5": ident["md5"],
                "pub": ident["pub"],
            },
        }
        return json.dumps(env, separators=(",", ":"))

    def write_qr_png(self, ident: dict, out_path: Path) -> Path:
        import qrcode

        payload = self.qr_payload(ident)
        qr = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L, border=2)
        qr.add_data(payload)
        qr.make(fit=True)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        qr.make_image(fill_color="black", back_color="white").save(str(out_path))
        return out_path

    def add_opponent_contact(self, my_md5: str, md5: str, name: str, pub: str):
        md5 = md5.strip().lower()
        if not md5_matches(pub, md5):
            raise ValueError(f"Public key does not match md5 {md5}")
        state = self.load_state()
        state.setdefault("contacts", {})[md5] = {"name": name, "pub": pub}
        self.save_state(state)

        game = self.load_game(my_md5)
        game["opponent_md5"] = md5
        game["opponent_name"] = name
        gid = compute_game_id(my_md5, md5)
        if not game.get("turn_id"):
            game["turn_id"] = gid.split("-")[0]
        self.save_game(game)
        return gid

    def send_game_message(self, ident: dict, game: dict, text: str) -> str:
        opp = game.get("opponent_md5")
        if not opp:
            raise RuntimeError("No opponent paired yet. Run 'pair' first.")
        gid = compute_game_id(ident["md5"], opp)
        if not text.lower().startswith(gid + " "):
            raise ValueError(f"Refusing to send non-game message: {text!r}")
        state = self.load_state()
        contact = state.get("contacts", {}).get(opp)
        if not contact or not contact.get("pub"):
            raise RuntimeError(f"Opponent {opp} has no saved public key in {self.state_path}")
        mid = uuid.uuid4().hex
        payload = {
            "v": 1,
            "from": ident["md5"],
            "name": ident["name"],
            "pub": ident["pub"],
            "text": text,
            "image": None,
            "avatar": None,
            "audio": None,
            "dur": None,
            "mid": mid,
            "kind": None,
            "ts": time.time(),
            "gid": None,
            "gname": None,
            "members": None,
            "ask": None,
        }
        ok = relay_send(opp, encrypt_payload(payload, contact["pub"]))
        if not ok:
            raise RuntimeError("Relay rejected message")
        return mid

    def is_ship_at(self, game: dict, row: int, col: int):
        for ship in game["ships"]:
            if (row, col) in ship_cells(ship):
                return ship
        return None

    def poll_once(self, ident: dict, priv, wait: float = 0.0) -> list:
        state = self.load_state()
        game = self.load_game(ident["md5"])
        seen = set(state.get("seen", []))
        paths = [p for p in relay_mailbox(ident["md5"], wait=wait) if p not in seen]
        if not paths:
            return []
        events = []
        delivered = []
        for path in paths:
            try:
                blob = relay_get(path)
            except Exception as e:
                events.append(f"(fetch failed for {path}: {e})")
                continue
            payload = decrypt_blob(blob, priv)
            seen.add(path)
            delivered.append(path)
            if not payload:
                continue
            frm = (payload.get("from") or "").lower()
            name = payload.get("name") or "?"
            pub = payload.get("pub")
            if pub and md5_matches(pub, frm):
                state.setdefault("contacts", {})[frm] = {"name": name, "pub": pub}
            if payload.get("kind") in ("avatar", "avatar-request", "contact-request", "contact-info"):
                continue
            text = (payload.get("text") or "").strip()
            opp = (game.get("opponent_md5") or "").lower()
            if opp and frm and frm != opp:
                events.append(f"Ignored message from non-opponent {name} ({frm[:8]})")
                continue
            if not opp and frm:
                game["opponent_md5"] = frm
                game["opponent_name"] = name
                opp = frm
            gid = compute_game_id(ident["md5"], opp) if opp else None
            parts = text.upper().replace(",", " ").split()
            if len(parts) == 3 and gid:
                if parts[0].lower() != gid:
                    events.append(f"Ignored message for other game {parts[0]} from {name}")
                    continue
                parts = parts[1:]
            if len(parts) == 2 and parts[0] in ("SHOT", "FIRE"):
                parsed = parse_cell(parts[1])
                if not parsed:
                    events.append(f"Invalid shot cell from {name}: {text}")
                    continue
                r, c = parsed
                cname = cell_name(r, c)
                hit_ship = self.is_ship_at(game, r, c)
                hit = hit_ship is not None
                game["my_marks"][cname] = "hit" if hit else "miss"
                game["turn_id"] = ident["md5"].lower()
                self.save_game(game)
                self.save_state({**state, "seen": list(seen)[-2000:]})
                reply = f"{gid} {'HIT' if hit else 'MISS'} {cname}"
                self.send_game_message(ident, game, reply)
                detail = f"HIT ({hit_ship['title']})" if hit else "MISS"
                events.append(f"<- {name} fired at {cname}: {detail}. Replied '{reply}'. YOUR TURN.")
            elif len(parts) in (1, 2) and parts[0] in ("HIT", "MISS"):
                hit = parts[0] == "HIT"
                cname = parts[1].upper() if len(parts) == 2 else (game.get("pending_shot") or "")
                parsed = parse_cell(cname)
                if not parsed:
                    events.append(f"Could not resolve cell for {text} from {name}")
                    continue
                cname = cell_name(*parsed)
                game["their_marks"][cname] = "hit" if hit else "miss"
                if game.get("pending_shot") == cname or len(parts) == 1:
                    game["pending_shot"] = None
                self.save_game(game)
                events.append(f"<- Result of your shot at {cname}: {'HIT!' if hit else 'MISS'}")
            else:
                events.append(f"<- Non-game message from {name}: {text}")
        state["seen"] = list(seen)[-2000:]
        self.save_state(state)
        for path in delivered:
            relay_delete(path)
        return events

    def choose_hunt_target(self, game: dict) -> str:
        """Simple hunt: if a previous shot hit, try an adjacent unshot square; else pick random unshot."""
        marks = game.get("their_marks", {})
        hits = [cell for cell, state in marks.items() if state == "hit"]
        # Prefer adjacent squares around the most recent hits first
        for hit_cell in reversed(hits):
            parsed = parse_cell(hit_cell)
            if not parsed:
                continue
            r, c = parsed
            neighbors = [
                cell_name(nr, nc)
                for nr, nc in ((r - 1, c), (r + 1, c), (r, c - 1), (r, c + 1))
                if 0 <= nr < 10 and 0 <= nc < 10 and cell_name(nr, nc) not in marks
            ]
            if neighbors:
                return random.choice(neighbors)
        unshot = [
            cell_name(r, c)
            for r in range(10)
            for c in range(10)
            if cell_name(r, c) not in marks
        ]
        if not unshot:
            raise RuntimeError("No unshot squares remaining.")
        return random.choice(unshot)

    def fire(self, ident: dict, cell_arg: str, force: bool = False) -> str:
        game = self.load_game(ident["md5"])
        opp = game.get("opponent_md5")
        if not opp:
            raise RuntimeError("No opponent paired yet. Run 'pair' first.")
        gid = compute_game_id(ident["md5"], opp)
        my_md5 = ident["md5"].lower()
        if not force:
            if game.get("turn_id") != my_md5:
                raise RuntimeError("It is not your turn. Poll for the opponent's shot first.")
            if game.get("pending_shot"):
                raise RuntimeError(f"Waiting for result of pending shot at {game['pending_shot']}.")
        if cell_arg.lower() == "auto":
            cname = self.choose_hunt_target(game)
        else:
            parsed = parse_cell(cell_arg)
            if not parsed:
                raise ValueError(f"Invalid cell {cell_arg!r} (expected A1..J10)")
            cname = cell_name(*parsed)
            if cname in game["their_marks"] and not force:
                raise RuntimeError(f"Already fired at {cname}.")
        msg = f"{gid} SHOT {cname}"
        self.send_game_message(ident, game, msg)
        game["their_marks"][cname] = "pending"
        game["pending_shot"] = cname
        game["turn_id"] = opp.lower()
        self.save_game(game)
        return f"-> Fired at {cname} ('{msg}'). Opponent's turn."

    def render_boards(self, ident: dict) -> str:
        game = self.load_game(ident["md5"])
        my_md5 = ident["md5"].lower()
        opp = game.get("opponent_md5")
        opp_name = game.get("opponent_name") or (opp[:8] if opp else "none")
        gid = compute_game_id(my_md5, opp) if opp else "(not paired)"
        turn_id = game.get("turn_id")
        if not opp:
            turn_str = "Not paired"
        elif turn_id == my_md5:
            turn_str = f"CLI OPPONENT'S TURN ({ident['name']})"
        else:
            turn_str = f"APP'S TURN ({opp_name})"

        ship_grid = {}
        for ship in game["ships"]:
            ch = "R" if ship["kind"] == "cruiser" else ship["title"][0].upper()
            for r, c in ship_cells(ship):
                ship_grid[(r, c)] = ch

        header = "    " + " ".join(f"{i:2d}" for i in range(1, 11))
        lines = [
            f"Identity : {ident['name']} ({my_md5})",
            f"Opponent : {opp_name} ({opp or 'none'})",
            f"Game ID  : {gid}",
            f"Turn     : {turn_str}",
        ]
        if game.get("pending_shot"):
            lines.append(f"Pending  : awaiting HIT/MISS for {game['pending_shot']}")
        lines.append("")
        lines.append("          MY FLEET (their shots at me)                   THEIR WATERS (my shots)")
        lines.append(f"{header}       {header}")
        for r in range(10):
            row_ch = chr(ord("A") + r)
            left = []
            right = []
            for c in range(10):
                cname = cell_name(r, c)
                m = game["my_marks"].get(cname)
                if m == "hit":
                    left.append(" X")
                elif m == "miss":
                    left.append(" o")
                elif (r, c) in ship_grid:
                    left.append(f" {ship_grid[(r, c)]}")
                else:
                    left.append(" .")
                t = game["their_marks"].get(cname)
                if t == "hit":
                    right.append(" X")
                elif t == "miss":
                    right.append(" o")
                elif t == "pending":
                    right.append(" ?")
                else:
                    right.append(" .")
            lines.append(f"  {row_ch} " + " ".join(left) + f"         {row_ch} " + " ".join(right))
        lines.append("")
        lines.append("Legend: C/B/R/S/D = my ships, X = hit, o = miss, ? = awaiting reply")
        return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description="Command-line Battleship Radar opponent over shortMessage")
    ap.add_argument("--dir", default=DEFAULT_DIR, help=f"Identity/game directory (default: {DEFAULT_DIR})")
    ap.add_argument("--name", default=DEFAULT_NAME, help=f"Display name when creating identity (default: {DEFAULT_NAME})")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("whoami", help="Show (or initialize) this CLI opponent's shortMessage identity")
    p_qr = sub.add_parser("qr", help="Write contact QR PNG and print QR JSON payload")
    p_qr.add_argument("--out", help="Output PNG path (default: <dir>/contact_qr.png)")

    p_pair = sub.add_parser("pair", help="Add Battleship Radar as opponent contact")
    p_pair.add_argument("--app-identity", default=DEFAULT_APP_IDENTITY, help="Path to Battleship Radar identity.json (reads only public md5/name/pub)")
    p_pair.add_argument("--qr-json", help="Contact QR JSON string instead of --app-identity")
    p_pair.add_argument("--md5", help="Opponent md5 (with --pub and --opp-name)")
    p_pair.add_argument("--pub", help="Opponent base64 SPKI public key")
    p_pair.add_argument("--opp-name", default="Battleship Radar", help="Opponent display name")

    sub.add_parser("status", help="Print boards, game ID, and whose turn it is")
    sub.add_parser("board", help="Alias for status")

    p_new = sub.add_parser("new-game", help="Reset marks and place a fresh random fleet")
    p_new.add_argument("--keep-fleet", action="store_true", help="Keep current ship layout and only clear shot marks")

    p_poll = sub.add_parser("poll", help="Poll shortMessage once (auto-replies HIT/MISS to incoming SHOT)")
    p_poll.add_argument("--wait", type=float, default=0.0, help="Long-poll wait seconds (default: 0)")

    p_fire = sub.add_parser("fire", help="Fire a shot at a cell (e.g. C4 or auto)")
    p_fire.add_argument("cell", help="Target cell A1..J10, or 'auto'")
    p_fire.add_argument("--force", action="store_true", help="Fire even if local turn tracking disagrees")

    p_play = sub.add_parser("play", help="Interactive play loop (auto-polls and accepts 'fire C4', 'poll', 'board', 'quit')")
    p_play.add_argument("--poll-wait", type=float, default=2.0, help="Seconds per poll cycle (default: 2)")

    p_auto = sub.add_parser("auto", help="Automatic opponent loop: polls, replies HIT/MISS, and fires on its turn (simple hunt)")
    p_auto.add_argument("--poll-wait", type=float, default=2.0, help="Seconds per long-poll cycle (default: 2)")
    p_auto.add_argument("--delay", type=float, default=0.8, help="Delay before firing on CLI turn (default: 0.8)")

    args = ap.parse_args()
    client = OpponentClient(Path(args.dir).expanduser())
    ident, priv, created = client.ensure_identity(name=args.name)
    if created:
        print(f"Created new CLI opponent identity in {client.home}: {ident['name']} ({ident['md5']})")

    if args.cmd == "whoami":
        print(f"dir : {client.home}")
        print(f"name: {ident['name']}")
        print(f"md5 : {ident['md5']}")
        return

    if args.cmd == "qr":
        out = Path(args.out).expanduser() if args.out else (client.home / "contact_qr.png")
        client.write_qr_png(ident, out)
        print(f"QR PNG written to: {out}")
        print(client.qr_payload(ident))
        return

    if args.cmd == "pair":
        if args.qr_json:
            obj = json.loads(args.qr_json)
            c = obj.get("contact", obj)
            md5, name, pub = c["md5"], c.get("name", "Battleship Radar"), c["pub"]
        elif args.md5 and args.pub:
            md5, name, pub = args.md5, args.opp_name, args.pub
        else:
            src = load_json(Path(args.app_identity).expanduser(), None)
            if not src or not src.get("md5") or not src.get("pub"):
                print(f"Could not read public identity fields from {args.app_identity}", file=sys.stderr)
                sys.exit(1)
            md5, name, pub = src["md5"], src.get("name", "Battleship Radar"), src["pub"]
        gid = client.add_opponent_contact(ident["md5"], md5, name, pub)
        print(f"Paired with {name} ({md5}).")
        print(f"Game ID: {gid}")
        print(client.render_boards(ident))
        return

    if args.cmd in ("status", "board"):
        print(client.render_boards(ident))
        return

    if args.cmd == "new-game":
        game = client.load_game(ident["md5"])
        if not args.keep_fleet:
            game["ships"] = random_fleet()
        game["my_marks"] = {}
        game["their_marks"] = {}
        game["pending_shot"] = None
        if game.get("opponent_md5"):
            gid = compute_game_id(ident["md5"], game["opponent_md5"])
            game["turn_id"] = gid.split("-")[0]
        else:
            game["turn_id"] = None
        client.save_game(game)
        print("Started new game.")
        print(client.render_boards(ident))
        return

    if args.cmd == "poll":
        events = client.poll_once(ident, priv, wait=args.wait)
        if events:
            for ev in events:
                print(ev)
        else:
            print("(no new messages)")
        print(client.render_boards(ident))
        return

    if args.cmd == "fire":
        print(client.fire(ident, args.cell, force=args.force))
        print(client.render_boards(ident))
        return

    if args.cmd == "auto":
        print(f"[auto] Starting automatic opponent loop for {ident['name']} ({ident['md5']})", flush=True)
        print(client.render_boards(ident), flush=True)
        my_md5 = ident["md5"].lower()
        while True:
            try:
                events = client.poll_once(ident, priv, wait=args.poll_wait)
                for ev in events:
                    ts = time.strftime("%H:%M:%S")
                    print(f"[{ts}] {ev}", flush=True)
                game = client.load_game(my_md5)
                if game.get("opponent_md5") and game.get("turn_id") == my_md5 and not game.get("pending_shot"):
                    if len(game.get("their_marks", {})) < 100:
                        if args.delay > 0:
                            time.sleep(args.delay)
                        target = client.choose_hunt_target(game)
                        out = client.fire(ident, target)
                        ts = time.strftime("%H:%M:%S")
                        print(f"[{ts}] {out}", flush=True)
            except KeyboardInterrupt:
                print("[auto] Stopped.", flush=True)
                break
            except Exception as e:
                ts = time.strftime("%H:%M:%S")
                print(f"[{ts}] [auto error] {e}", file=sys.stderr, flush=True)
                time.sleep(2.0)
        return

    if args.cmd == "play":
        print(client.render_boards(ident))
        print("\nCommands: fire C4 (or just C4), fire auto, poll, board, new-game, quit")
        while True:
            try:
                events = client.poll_once(ident, priv, wait=args.poll_wait)
                if events:
                    print("")
                    for ev in events:
                        print(ev)
                    print(client.render_boards(ident))
            except Exception as e:
                print(f"(poll error: {e})", file=sys.stderr)
            ready, _, _ = select.select([sys.stdin], [], [], 0.2)
            if not ready:
                continue
            line = sys.stdin.readline()
            if not line:
                break
            cmd = line.strip()
            if not cmd:
                continue
            low = cmd.lower()
            if low in ("q", "quit", "exit"):
                break
            if low in ("b", "board", "status"):
                print(client.render_boards(ident))
                continue
            if low == "poll":
                events = client.poll_once(ident, priv, wait=0)
                print("\n".join(events) if events else "(no new messages)")
                continue
            if low == "new-game":
                game = client.load_game(ident["md5"])
                game["ships"] = random_fleet()
                game["my_marks"] = {}
                game["their_marks"] = {}
                game["pending_shot"] = None
                if game.get("opponent_md5"):
                    game["turn_id"] = compute_game_id(ident["md5"], game["opponent_md5"]).split("-")[0]
                client.save_game(game)
                print("Started new game.")
                print(client.render_boards(ident))
                continue
            target = cmd.split()[1] if low.startswith("fire ") and len(cmd.split()) == 2 else cmd
            try:
                print(client.fire(ident, target))
                print(client.render_boards(ident))
            except Exception as e:
                print(f"Error: {e}")


if __name__ == "__main__":
    main()
