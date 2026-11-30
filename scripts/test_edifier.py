#!/usr/bin/env python3
"""Self-check for protocol framing, value guards, and EQ share codes.
Run: python3 scripts/test_edifier.py"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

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


if __name__ == "__main__":
    test_clamp_catches_the_unread_sentinel()
    test_clamp_keeps_valid_values_and_bounds_the_rest()
    test_protocol_roundtrip_and_header_validation()
    test_sanitize_eq_name_utf8_and_controls()
    test_share_code_roundtrip_and_guards()
    print("ok")
