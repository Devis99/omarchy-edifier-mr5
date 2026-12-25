#!/usr/bin/env python3
"""Self-check for protocol framing, value guards, EQ share codes, and outages.
Run: python3 scripts/test_edifier.py"""
import asyncio
import os
import sys
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import edifier_daemon
from edifier_daemon import _clamp, decode_eq_share_code, encode_eq_share_code
from edifier_protocol import (
    build_command,
    build_eq_set,
    parse_acoustic_tuning,
    parse_response,
    sanitize_eq_name,
)


def test_clamp_catches_the_unread_sentinel():
    # -1 is "the device hasn't reported this field yet". build_eq_set masks
    # with & 0xFF, so an unclamped -1 reaches the speaker's DSP as 255.
    assert build_eq_set(0, 0, 0, -1, -1, -1, False)[3] == 255
    assert _clamp(-1, 20, 100, 20) == 20
    assert _clamp(-1, 0, 3, 0) == 0
    assert _clamp(-1, 0, 4, 0) == 0


def test_clamp_keeps_valid_values_and_bounds_the_rest():
    assert _clamp(30, 20, 100, 20) == 30
    assert _clamp(500, 20, 100, 20) == 100
    assert _clamp(None, 20, 100, 20) == 20
    assert _clamp("garbage", 20, 100, 20) == 20


def test_protocol_roundtrip_and_header_validation():
    payload = build_eq_set(2, 2, 0, 30, 3, 2, True)
    assert payload.hex() == "0202001e030201"
    pkt = build_command(213, payload)
    parsed = parse_response(pkt)
    assert parsed is not None
    assert parsed["checksum_ok"] is True
    assert parsed["command_index"] == 213
    tuning = parse_acoustic_tuning(parsed["payload"])
    assert tuning == {
        "mode": 2,
        "index": 2,
        "byte0": 0,
        "low_cutoff_freq": 30,
        "low_cutoff_slope": 3,
        "acoustic_space": 2,
        "desktop_control": True,
    }
    # Speaker responses use 0xBB as the header byte (commands use 0xAA)
    resp_body = bytes([0xBB]) + pkt[1:-1]
    resp_pkt = resp_body + bytes([sum(resp_body) & 0xFF])
    parsed_resp = parse_response(resp_pkt)
    assert parsed_resp is not None
    assert parsed_resp["checksum_ok"] is True
    assert parsed_resp["command_index"] == 213
    # Bad checksum flagged
    bad_chk = resp_pkt[:-1] + bytes([(resp_pkt[-1] + 1) & 0xFF])
    assert parse_response(bad_chk)["checksum_ok"] is False


def test_sanitize_eq_name_utf8_and_controls():
    assert sanitize_eq_name("  Movie\n\t\x00  ") == "Movie"
    # Multi-byte UTF-8 truncated cleanly without splitting a codepoint
    long_utf8 = "🎵" * 10  # 40 bytes
    out = sanitize_eq_name(long_utf8, max_bytes=20)
    assert len(out.encode("utf-8")) <= 20
    assert out == "🎵" * 5


def test_share_code_roundtrip_and_guards():
    code = encode_eq_share_code("Studio", [3, 2, 4, 6, 9, 10, 8, 6, 4])
    assert code.startswith("MR5EQ1:")
    name, gains, err = decode_eq_share_code(code)
    assert err == ""
    assert name == "Studio"
    assert gains == [3, 2, 4, 6, 9, 10, 8, 6, 4]

    # Reject bad prefix, oversized input, wrong band count
    assert decode_eq_share_code("INVALID:abc")[2] != ""
    assert decode_eq_share_code("MR5EQ1:" + "A" * 600)[2] != ""
    assert encode_eq_share_code("Short", [1, 2, 3]) == ""


class FakeClockLoop(asyncio.SelectorEventLoop):
    """Jumps straight to the next timer instead of waiting for it."""
    now = 1_000_000.0

    def time(self):
        return self.now

    def _run_once(self):
        if not self._ready and self._scheduled:
            self.now = max(self.now, self._scheduled[0].when())
        super()._run_once()


def simulate(reachable=lambda hour, resets: False, devices=lambda hour: (True, ""), drop_at=None):
    """Run the real connection loop for 24 fake hours; no Bluetooth, no log file.
    Returns (adapter resets, log lines)."""
    loop = FakeClockLoop()
    start = loop.now
    resets = 0

    def hour():
        return (loop.now - start) / 3600

    async def bluetoothctl(*args, timeout=5.0):
        nonlocal resets
        resets += args == ("power", "off")
        return devices(hour()) if args == ("devices", "Connected") else (True, "Powered: yes")

    async def connect():
        if not reachable(hour(), resets):
            await asyncio.sleep(3600)  # the daemon's own 15 s timeout ends this

    async def run():
        daemon = edifier_daemon.EdifierDaemon()
        daemon.address = "00:00:00:00:00:00"
        if drop_at is not None:
            loop.call_at(start + drop_at * 3600, daemon.state.update, {"connected": False})
        loop.call_at(start + 24 * 3600, daemon._stop.set)
        await daemon.connection_loop()

    client = mock.AsyncMock()
    client.connect = connect
    with (mock.patch.object(edifier_daemon, "_run_bluetoothctl", bluetoothctl),
          mock.patch.object(edifier_daemon, "BleakClient", return_value=client),
          mock.patch.object(edifier_daemon, "time", mock.Mock(time=loop.time)),
          mock.patch.object(edifier_daemon, "log") as log):
        loop.run_until_complete(run())
    loop.close()
    return resets, len(log.method_calls)


def test_outage_resets_once_and_logs_only_changes():
    # One "connect failed" line and one "hard reconnect" line for the whole day.
    assert simulate() == (1, 2)
    # The reset itself reconnects, then the link drops an hour in: a new
    # outage gets its own reset (2 x failed + reset, plus one "connected").
    assert simulate(lambda hour, resets: resets == 1 and hour < 1, drop_at=1) == (2, 5)
    # Never while another device is connected, or when that can't be checked.
    assert simulate(devices=lambda hour: (True, "Device 00:00:00:00:00:01 Mouse"))[0] == 0
    assert simulate(devices=lambda hour: (False, ""))[0] == 0
    # Skipping doesn't use the reset up.
    assert simulate(devices=lambda hour: (hour > 5, ""))[0] == 1


if __name__ == "__main__":
    test_clamp_catches_the_unread_sentinel()
    test_clamp_keeps_valid_values_and_bounds_the_rest()
    test_protocol_roundtrip_and_header_validation()
    test_sanitize_eq_name_utf8_and_controls()
    test_share_code_roundtrip_and_guards()
    test_outage_resets_once_and_logs_only_changes()
    print("ok")
