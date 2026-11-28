"""Behaviour tests for the Python half of isle-map.sh."""

import contextlib
import importlib.machinery
import importlib.util
import io
import json
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "isle-map.sh"


def load_script():
    loader = importlib.machinery.SourceFileLoader("isle_map", str(SCRIPT))
    spec = importlib.util.spec_from_loader("isle_map", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


isle_map = load_script()


class ParseCoordsTest(unittest.TestCase):
    def test_game_clipboard_text_with_altitude(self):
        self.assertEqual(
            isle_map.parse_coords("-12,345.6, 78,901.25,  3,456.7"),
            {"lat": -12345.6 / 1000, "lng": 78901.25 / 1000, "alt": 3456.7 / 1000},
        )

    def test_altitude_is_optional(self):
        self.assertEqual(
            isle_map.parse_coords("1,234.5, -678.25"),
            {"lat": 1234.5 / 1000, "lng": -678.25 / 1000},
        )

    def test_large_and_ungrouped_numbers(self):
        self.assertEqual(
            isle_map.parse_coords("-1,234,567.0, 250, 0.5"),
            {"lat": -1234567.0 / 1000, "lng": 250 / 1000, "alt": 0.5 / 1000},
        )

    def test_other_clipboard_text_is_ignored(self):
        for text in (
            "",
            "hello, world",
            "https://www.islemaps.com/?room=ABC123",
            "12345",
            "1, 2, 3, 4",
            "call me at 555, 1234 please",
        ):
            with self.subTest(text=text):
                self.assertIsNone(isle_map.parse_coords(text))


class ParseRoomTest(unittest.TestCase):
    def test_accepts_code_or_link(self):
        for text in ("ABC123", " abc123 ", "https://www.islemaps.com/?room=ABC123"):
            with self.subTest(text=text):
                self.assertEqual(isle_map.parse_room(text), "ABC123")

    def test_rejects_non_codes(self):
        for text in ("", "abc", "not a room!", "https://www.islemaps.com/"):
            with self.subTest(text=text):
                self.assertIsNone(isle_map.parse_room(text))


class CleanNameTest(unittest.TestCase):
    def test_trims_strips_control_characters_and_limits_length(self):
        self.assertEqual(isle_map.clean_name("  Rex\x07\n "), "Rex")
        self.assertEqual(len(isle_map.clean_name("x" * 100)), isle_map.MAX_NAME_LENGTH)

    def test_blank_name_is_none(self):
        self.assertIsNone(isle_map.clean_name(" \t\n"))


class RoomEventTest(unittest.TestCase):
    def announce(self, username):
        bridge = isle_map.Bridge.__new__(isle_map.Bridge)
        bridge.config = {"userId": "me"}
        event = {"type": "participant_joined", "userId": "them", "username": username}
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            bridge.on_message(json.dumps(event))
        return printed.getvalue()

    def test_terminal_escape_codes_in_other_players_names_are_not_printed(self):
        line = self.announce("\x1b]0;owned\x07Rex\x1b[2J\x9b31m")
        self.assertIn("]0;ownedRex[2J31m joined the room.", line)
        self.assertFalse(set(line) & {"\x1b", "\x07", "\x9b"})

    def test_missing_or_non_text_name_falls_back(self):
        self.assertIn("Someone joined the room.", self.announce(""))
        self.assertIn("123 joined the room.", self.announce(123))


class FrameCodecTest(unittest.TestCase):
    def test_client_header_lengths(self):
        self.assertEqual(isle_map.encode_frame_header(0x1, 5), b"\x81\x85")
        self.assertEqual(isle_map.encode_frame_header(0x1, 300), b"\x81\xfe\x01\x2c")
        self.assertEqual(
            isle_map.encode_frame_header(0x1, 70000), b"\x81\xff" + (70000).to_bytes(8, "big")
        )

    def test_decodes_complete_frames_and_keeps_the_partial_tail(self):
        long_payload = b"y" * 300
        data = (
            b"\x81\x02hi"
            + b"\x89\x00"
            + b"\x01\x7e\x01\x2c"
            + long_payload
            + b"\x81\x05he"  # truncated frame
        )
        frames, leftover = isle_map.decode_frames(data)
        self.assertEqual(frames, [(True, 0x1, b"hi"), (True, 0x9, b""), (False, 0x1, long_payload)])
        self.assertEqual(leftover, b"\x81\x05he")

    def test_incomplete_header_is_left_alone(self):
        self.assertEqual(isle_map.decode_frames(b"\x81"), ([], b"\x81"))
        self.assertEqual(isle_map.decode_frames(b"\x81\x7e\x01"), ([], b"\x81\x7e\x01"))


if __name__ == "__main__":
    unittest.main()
