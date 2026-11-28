#!/bin/sh
'''':
self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
[ -t 0 ] || for term in "konsole -e" "gnome-terminal --" "xfce4-terminal -x" "xterm -e"; do
  command -v "${term%% *}" >/dev/null 2>&1 && exec $term sh "$self" "$@"
done
command -v python3 >/dev/null 2>&1 && exec python3 "$self" "$@"
echo "Isle Map Bridge needs Python 3. Install it with your package manager." >&2
exit 1
'''
"""Isle Map Bridge (Linux / macOS).

Puts your position on a shared islemaps.com map. Whenever The Isle copies your
location to the clipboard, this sends it to your room. It never reads or
touches the game itself. Run it, answer two questions, play.

Parents: set DEFAULT_ROOM below to your family's room code so new players only
have to type a name.
"""

import base64
import hashlib
import json
import os
import re
import select
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
import webbrowser
from pathlib import Path
from urllib.parse import urlencode

DEFAULT_ROOM = ""

HOST = "www.islemaps.com"
USER_AGENT = "isle-map-bridge/1.0.1"
CLIPBOARD_POLL_SECONDS = 1.0
MIN_SEND_GAP_SECONDS = 2.5  # the site's own page enforces 2 s
PING_SECONDS = 30.0
MAX_BACKOFF_SECONDS = 60.0
MAX_NAME_LENGTH = 24
MENU = "[N] name   [R] room   [O] open map   [P] pause/resume   [Q] quit"

_NUMBER = r"-?\d{1,3}(?:,\d{3})*(?:\.\d+)?|-?\d+(?:\.\d+)?"
_COORDS_RE = re.compile(rf"^\s*({_NUMBER}),\s+({_NUMBER})(?:,\s+({_NUMBER}))?\s*$")
_ROOM_RE = re.compile(r"(?:room=)?([A-Za-z0-9]{4,12})\s*$")
_WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class RoomError(Exception):
    """The room could not be joined or created."""


# ---------- parsing (pure) ----------


def parse_coords(text):
    """'-12,345.6, 78,901.2,  3,456.7' -> map units, or None.

    The game copies 2-3 comma-grouped numbers; the site divides each by 1000.
    """
    match = _COORDS_RE.match(text)
    if match is None:
        return None
    lat, lng, alt = (
        None if part is None else float(part.replace(",", "")) / 1000.0 for part in match.groups()
    )
    return {"lat": lat, "lng": lng} if alt is None else {"lat": lat, "lng": lng, "alt": alt}


def parse_room(text):
    """Accept a bare room code or a pasted islemaps link; return the code or None."""
    match = _ROOM_RE.search(text.strip())
    return match.group(1).upper() if match else None


def clean_name(text):
    """Printable, trimmed, length-limited display name; None if nothing is left."""
    name = "".join(ch for ch in text if ch.isprintable()).strip()[:MAX_NAME_LENGTH].strip()
    return name or None


# ---------- saved settings ----------


def config_path():
    base = os.environ.get("XDG_CONFIG_HOME") or str(Path.home() / ".config")
    return Path(base) / "isle-map-bridge" / "config.json"


def load_config():
    try:
        saved = json.loads(config_path().read_text())
    except (OSError, ValueError):
        saved = {}
    return {
        "name": clean_name(str(saved.get("name", ""))),
        "room": parse_room(str(saved.get("room", ""))),
        "userId": saved.get("userId") or str(uuid.uuid4()),
    }


def save_config(config):
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(config, indent=2) + "\n")


# ---------- islemaps.com room API ----------


def post_json(path, body):
    request = urllib.request.Request(
        f"https://{HOST}{path}",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "User-Agent": USER_AGENT},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        return json.load(response)


def create_room():
    try:
        return post_json("/api/rooms/create", {})["roomCode"]
    except (urllib.error.HTTPError, KeyError, ValueError) as error:
        raise RoomError(f"Could not create a room ({error})") from error


def join_room(config):
    """The site answers HTTP 500 for a room code that does not exist."""
    body = {"userId": config["userId"], "username": config["name"]}
    try:
        reply = post_json(f"/api/rooms/{config['room']}/join", body)
    except urllib.error.HTTPError as error:
        raise RoomError(f"Room {config['room']} did not let us in") from error
    if not reply.get("success"):
        raise RoomError(f"Room {config['room']} did not let us in")


def map_link(room):
    return f"https://{HOST}/?room={room}"


class RoomSocket:
    """Just enough WebSocket (RFC 6455) client to talk to a room; stdlib only."""

    def __init__(self, config):
        query = urlencode({"userId": config["userId"], "username": config["name"]})
        raw = socket.create_connection((HOST, 443), timeout=15)
        self.sock = ssl.create_default_context().wrap_socket(raw, server_hostname=HOST)
        self.buffer = b""
        self.fragments = []
        self._handshake(f"/api/rooms/{config['room']}/stream?{query}")

    def _handshake(self, path):
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(
            (
                f"GET {path} HTTP/1.1\r\nHost: {HOST}\r\nUpgrade: websocket\r\n"
                f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                f"Sec-WebSocket-Version: 13\r\nUser-Agent: {USER_AGENT}\r\n\r\n"
            ).encode()
        )
        while b"\r\n\r\n" not in self.buffer:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("server closed during handshake")
            self.buffer += chunk
        head, self.buffer = self.buffer.split(b"\r\n\r\n", 1)
        expected = base64.b64encode(hashlib.sha1((key + _WS_GUID).encode()).digest())
        if b" 101 " not in head.split(b"\r\n", 1)[0] or expected not in head:
            raise ConnectionError("server refused the live connection")

    def _send_frame(self, opcode, payload):
        mask = os.urandom(4)
        masked = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
        self.sock.sendall(encode_frame_header(opcode, len(payload)) + mask + masked)

    def send_json(self, message):
        self._send_frame(0x1, json.dumps(message).encode())

    def ping(self):
        self._send_frame(0x9, b"")

    def receive(self):
        """Return the text messages that have arrived; never waits."""
        self.sock.settimeout(0)
        try:
            while True:
                chunk = self.sock.recv(4096)
                if not chunk:
                    raise ConnectionError("server closed the connection")
                self.buffer += chunk
        except (ssl.SSLWantReadError, BlockingIOError):
            pass
        finally:
            self.sock.settimeout(15)
        frames, self.buffer = decode_frames(self.buffer)
        return [text for frame in frames for text in self._handle(*frame)]

    def _handle(self, fin, opcode, payload):
        if opcode == 0x8:
            raise ConnectionError("server closed the connection")
        if opcode == 0x9:
            self._send_frame(0xA, payload)
        if opcode not in (0x0, 0x1):
            return []
        self.fragments.append(payload)
        if not fin:
            return []
        text = b"".join(self.fragments).decode(errors="replace")
        self.fragments = []
        return [text]

    def close(self):
        try:
            self._send_frame(0x8, struct.pack("!H", 1000))
        except OSError:
            pass
        self.sock.close()


def encode_frame_header(opcode, length):
    """Header of a final, masked client frame (mask key and payload follow)."""
    if length < 126:
        return struct.pack("!BB", 0x80 | opcode, 0x80 | length)
    if length < 65536:
        return struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, length)
    return struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, length)


def decode_frames(data):
    """Split unmasked server frames off the front of data.

    Returns ([(fin, opcode, payload), ...], leftover_bytes).
    """
    frames = []
    while len(data) >= 2:
        length, offset = data[1] & 0x7F, 2
        if length == 126:
            if len(data) < 4:
                break
            length, offset = struct.unpack("!H", data[2:4])[0], 4
        elif length == 127:
            if len(data) < 10:
                break
            length, offset = struct.unpack("!Q", data[2:10])[0], 10
        if len(data) < offset + length:
            break
        frames.append((bool(data[0] & 0x80), data[0] & 0x0F, data[offset : offset + length]))
        data = data[offset + length :]
    return frames, data


# ---------- clipboard and keyboard ----------


def clipboard_command():
    candidates = [
        ("wl-paste", ["wl-paste", "--no-newline"], "WAYLAND_DISPLAY"),
        ("xclip", ["xclip", "-o", "-selection", "clipboard"], "DISPLAY"),
        ("xsel", ["xsel", "--clipboard", "--output"], "DISPLAY"),
        ("pbpaste", ["pbpaste"], None),
    ]
    for tool, command, needs_env in candidates:
        if shutil.which(tool) and (needs_env is None or os.environ.get(needs_env)):
            return command
    sys.exit(
        "No clipboard tool found. Install one and run this again:\n"
        "  Wayland desktops: wl-clipboard      X11 desktops: xclip"
    )


def read_clipboard(command):
    try:
        result = subprocess.run(command, capture_output=True, timeout=3, check=False)
    except subprocess.TimeoutExpired:
        return ""
    return result.stdout.decode(errors="replace")


class Keyboard:
    """Single key presses without Enter, while still allowing normal prompts."""

    def __enter__(self):
        import termios
        import tty

        self._termios, self._tty = termios, tty
        self._fd = sys.stdin.fileno()
        self._saved = termios.tcgetattr(self._fd)
        tty.setcbreak(self._fd, termios.TCSANOW)  # TCSANOW keeps keys typed ahead
        return self

    def __exit__(self, *_):
        self._termios.tcsetattr(self._fd, self._termios.TCSADRAIN, self._saved)

    def key(self):
        if not select.select([sys.stdin], [], [], 0)[0]:
            return None
        return os.read(self._fd, 1).decode(errors="replace").lower()

    def ask(self, question):
        self._termios.tcsetattr(self._fd, self._termios.TCSADRAIN, self._saved)
        try:
            return ask(question)
        finally:
            self._tty.setcbreak(self._fd, self._termios.TCSANOW)


def ask(question):
    try:
        return input(question).strip()
    except EOFError:
        return ""


def say(message):
    print(f"{time.strftime('%H:%M:%S')}  {message}", flush=True)


# ---------- onboarding ----------


def ask_name(asker, current=None):
    hint = f" [{current}]" if current else ""
    while True:
        name = clean_name(asker(f"What name should show on the map?{hint} > ")) or current
        if name:
            return name
        print("Type a name, then press Enter.")


def ask_room(asker, current=None):
    """Return a room code, or None meaning 'make a new room'."""
    if current:
        question = f"Room code or link [{current}] (or type NEW for a new room) > "
    else:
        question = "Paste a room code or link (or press Enter for a new room) > "
    while True:
        answer = asker(question)
        if not answer:
            return current
        if answer.lower() == "new":
            return None
        room = parse_room(answer)
        if room:
            return room
        print("That doesn't look like a room code. It looks like ABC123.")


def onboard(config):
    print("\n=== Isle Map Bridge ===\nFirst-time setup. Two questions and you're done.\n")
    name = ask_name(ask, config["name"])
    room = ask_room(ask, config["room"] or DEFAULT_ROOM or None) or create_room()
    return {**config, "name": name, "room": room}


# ---------- the running bridge ----------


class Bridge:
    def __init__(self, config, keyboard):
        self.config = config
        self.keyboard = keyboard
        self.clipboard = clipboard_command()
        self.sock = None
        self.paused = False
        self.pending = None
        self.last_text = read_clipboard(self.clipboard)  # ignore what was already there
        self.next_connect = self.next_poll = self.next_send = self.next_ping = 0.0
        self.backoff = 1.0

    def banner(self):
        print(f"\nName: {self.config['name']}    Room: {self.config['room']}")
        print(f"Map:  {map_link(self.config['room'])}")
        print("Copy your location in the game and it shows up on the map.")
        print(MENU + "\n", flush=True)

    def run(self):
        self.banner()
        while True:
            key = self.keyboard.key()
            if key == "q":
                break
            self.on_key(key)
            self.tick(time.monotonic())
            time.sleep(0.15)
        self.disconnect()

    def tick(self, now):
        try:
            if self.sock is None and now >= self.next_connect:
                self.connect()
            if self.sock is not None:
                self.service_socket(now)
        except RoomError as error:
            say(f"{error}. The code may be wrong or the room may have expired.")
            self.change_room()
        except (OSError, ConnectionError) as error:
            self.drop(f"Connection problem ({error})", now)
        if now >= self.next_poll:
            self.next_poll = now + CLIPBOARD_POLL_SECONDS
            self.check_clipboard()

    def connect(self):
        join_room(self.config)
        self.sock = RoomSocket(self.config)
        self.backoff = 1.0
        self.next_ping = time.monotonic() + PING_SECONDS
        say(f"Connected to room {self.config['room']} as {self.config['name']}.")

    def service_socket(self, now):
        for text in self.sock.receive():
            self.on_message(text)
        if now >= self.next_ping:
            self.next_ping = now + PING_SECONDS
            self.sock.ping()
        if self.pending and not self.paused and now >= self.next_send:
            coord, self.pending = self.pending, None
            self.next_send = now + MIN_SEND_GAP_SECONDS
            message = {"type": "coordinate", **coord, **self.identity()}
            self.sock.send_json(message)
            say(f"Sent your position ({coord['lat']:.1f}, {coord['lng']:.1f}).")

    def identity(self):
        return {"userId": self.config["userId"], "username": self.config["name"]}

    def on_message(self, text):
        try:
            event = json.loads(text)
        except ValueError:
            return
        if not isinstance(event, dict) or event.get("userId") == self.config["userId"]:
            return
        labels = {"participant_joined": "joined", "participant_left": "left"}
        if event.get("type") in labels:
            who = clean_name(str(event.get("username", ""))) or "Someone"  # untrusted text
            say(f"{who} {labels[event['type']]} the room.")

    def check_clipboard(self):
        text = read_clipboard(self.clipboard)
        if text == self.last_text:
            return
        self.last_text = text
        coord = parse_coords(text)
        if coord is not None:
            self.pending = coord

    def drop(self, reason, now):
        self.disconnect()
        say(f"{reason}. Trying again in {self.backoff:.0f}s.")
        self.next_connect = now + self.backoff
        self.backoff = min(self.backoff * 2, MAX_BACKOFF_SECONDS)

    def disconnect(self):
        if self.sock is not None:
            try:
                self.sock.send_json({"type": "leave", "userId": self.config["userId"]})
            except OSError:
                pass
            self.sock.close()
            self.sock = None

    def on_key(self, key):
        if key == "n":
            self.reconfigure(name=ask_name(self.keyboard.ask, self.config["name"]))
        elif key == "r":
            self.change_room()
        elif key == "o":
            webbrowser.open(map_link(self.config["room"]))
            say("Opened the map in your browser.")
        elif key == "p":
            self.paused = not self.paused
            say("Paused. Your position is not being shared." if self.paused else "Sharing again.")
        elif key in ("?", "h", "\n"):
            self.banner()

    def change_room(self):
        room = ask_room(self.keyboard.ask, self.config["room"])
        try:
            self.reconfigure(room=room or create_room())
        except (RoomError, OSError) as error:
            say(f"{error}.")

    def reconfigure(self, **changes):
        self.disconnect()
        self.config = {**self.config, **changes}
        save_config(self.config)
        self.next_connect, self.backoff = 0.0, 1.0
        self.banner()


def main():
    if not sys.stdin.isatty():
        sys.exit("Isle Map Bridge needs a terminal window. Open one and run it there.")
    config = load_config()
    try:
        if "--setup" in sys.argv[1:] or not (config["name"] and config["room"]):
            config = onboard(config)
        save_config(config)
        with Keyboard() as keyboard:
            Bridge(config, keyboard).run()
    except KeyboardInterrupt:
        pass
    except (RoomError, OSError) as error:
        sys.exit(f"Isle Map Bridge stopped: {error}")
    print("\nBye!")


if __name__ == "__main__":
    main()
