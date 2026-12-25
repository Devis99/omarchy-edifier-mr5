#!/usr/bin/env python3
"""
Persistent background daemon that holds one BLE connection open to the
Edifier MR5 and serves state/commands over a local Unix socket.

A daemon (rather than reconnecting per-command) exists because reconnecting
this speaker's BLE peripheral repeatedly in quick succession was observed to
get flaky (BlueZ/the adapter needed a power-cycle to recover). Holding one
long-lived connection avoids that entirely. The adapter is power-cycled
("hard reconnect") when asked, or automatically after repeated failed connects
(once per outage), which is what recovers the speaker after a reboot.
"""
import asyncio
import base64
import fcntl
import json
import logging
from logging.handlers import RotatingFileHandler
import os
import signal
import sys
import tempfile
import time
from pathlib import Path

from bleak import BleakClient, BleakScanner

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from edifier_protocol import (
    CMD,
    CUSTOM_EQ_GAIN_MAX,
    CUSTOM_EQ_GAIN_MIN,
    EDIFIER_MANUFACTURER_ID,
    LOW_CUTOFF_FREQ_MAX,
    LOW_CUTOFF_FREQ_MIN,
    READ_UUID,
    WRITE_UUID,
    build_command,
    build_custom_eq_band_set,
    build_custom_eq_name_set,
    build_eq_set,
    parse_acoustic_tuning,
    parse_custom_eq,
    parse_response,
    sanitize_eq_name,
)

CACHE_DIR = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "edifier-mr5"
CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "edifier-mr5"
CONFIG_FILE = CONFIG_DIR / "config.json"
EQ_PROFILES_FILE = CONFIG_DIR / "eq_profiles.json"
LOG_FILE = CACHE_DIR / "daemon.log"
LOCK_FILE = CACHE_DIR / "daemon.lock"
SOCKET_PATH = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp")) / "edifier-mr5.sock"

RECONNECT_DELAYS = [2, 4, 8, 15, 30]
# After a warm reboot the Intel adapter can keep stale LE state and the speaker
# never shows up again until the adapter is power-cycled. Do that ourselves
# after this many failed connects in a row: once per outage, at most once per
# cooldown, and never while another Bluetooth device is connected.
AUTO_HARD_RECONNECT_AFTER = 3
AUTO_HARD_RECONNECT_COOLDOWN = 600
MAX_SHARE_CODE_LEN = 512
NOTIFY_WAIT_TIMEOUT = 0.45

os.umask(0o077)  # config/cache/socket contain only a BLE MAC + EQ names, but keep them owner-only
CACHE_DIR.mkdir(parents=True, exist_ok=True)
CONFIG_DIR.mkdir(parents=True, exist_ok=True)
CACHE_DIR.chmod(0o700)
CONFIG_DIR.chmod(0o700)
for _f in (CONFIG_FILE, EQ_PROFILES_FILE, LOG_FILE, LOCK_FILE):
    if _f.exists():
        _f.chmod(0o600)  # repair perms on files left world-readable by older plugin versions

_log_handler = RotatingFileHandler(LOG_FILE, maxBytes=512 * 1024, backupCount=2)
_log_handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
log = logging.getLogger("edifier-daemon")
log.setLevel(logging.INFO)
log.addHandler(_log_handler)


def _atomic_write_json(path: Path, data) -> None:
    """Write JSON atomically via a sibling temp file + os.replace so a crash
    mid-write never leaves a truncated config or presets file behind."""
    fd, tmp_path = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def load_config() -> dict:
    if CONFIG_FILE.exists():
        try:
            data = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}
    return {}


def save_config(cfg: dict) -> None:
    _atomic_write_json(CONFIG_FILE, cfg)


def load_eq_profiles() -> dict:
    if EQ_PROFILES_FILE.exists():
        try:
            data = json.loads(EQ_PROFILES_FILE.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}
    return {}


def save_eq_profiles(profiles: dict) -> None:
    log.info("save_eq_profiles: %d presets", len(profiles))
    _atomic_write_json(EQ_PROFILES_FILE, profiles)


async def _run_bluetoothctl(*args: str, timeout: float = 5.0) -> tuple[bool, str]:
    try:
        proc = await asyncio.create_subprocess_exec(
            "bluetoothctl", *args,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        )
        out, _ = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        return proc.returncode == 0, out.decode(errors="ignore")
    except asyncio.TimeoutError:
        try:
            proc.kill()
        except Exception:
            pass
        return False, ""
    except Exception:
        return False, ""


async def bluetooth_powered() -> bool:
    """Best-effort check of the adapter's power state via bluetoothctl, so a
    powered-off adapter can be reported as a plain "Bluetooth is off" instead
    of raw BlueZ/D-Bus exception text."""
    ok, out = await _run_bluetoothctl("show", timeout=5.0)
    if not ok and not out:
        return True  # can't tell either way, don't block a real attempt on it
    return "Powered: no" not in out


async def no_device_connected() -> bool:
    """True only when bluetoothctl positively reports nothing connected."""
    ok, out = await _run_bluetoothctl("devices", "Connected")
    return ok and "Device " not in out


def friendly_connect_error(e: Exception) -> str:
    lowered = str(e).lower()
    if "notready" in lowered or "not ready" in lowered or "no default controller" in lowered:
        return "Bluetooth is off"
    return str(e)


def _clamp(value, low: int, high: int, fallback: int) -> int:
    try:
        n = int(value)
    except (TypeError, ValueError):
        return fallback
    return max(low, min(high, n))


def encode_eq_share_code(name: str, gains: list[int]) -> str:
    clean_name = sanitize_eq_name(name)
    if not clean_name or len(gains) != 9:
        return ""
    clamped = [_clamp(g, CUSTOM_EQ_GAIN_MIN, CUSTOM_EQ_GAIN_MAX, 10) for g in gains]
    payload = json.dumps({"n": clean_name, "g": clamped}, separators=(",", ":")).encode("utf-8")
    return "MR5EQ1:" + base64.urlsafe_b64encode(payload).decode("ascii")


def decode_eq_share_code(code: str) -> tuple[str | None, list[int] | None, str]:
    text = str(code or "").strip()
    if not text.startswith("MR5EQ1:"):
        return None, None, "Not a recognized EQ share code"
    if len(text) > MAX_SHARE_CODE_LEN:
        return None, None, "EQ share code is too long"
    try:
        raw = base64.urlsafe_b64decode(text[len("MR5EQ1:"):])
        payload = json.loads(raw.decode("utf-8"))
        if not isinstance(payload, dict) or not isinstance(payload.get("g"), list):
            return None, None, "Invalid EQ share code"
        name = sanitize_eq_name(payload.get("n", ""))
        gains = [_clamp(g, CUSTOM_EQ_GAIN_MIN, CUSTOM_EQ_GAIN_MAX, 10) for g in payload["g"]][:9]
    except Exception as e:
        return None, None, f"Invalid EQ share code: {e}"
    if not name or len(gains) != 9:
        return None, None, "Invalid EQ share code"
    return name, gains, ""


class EdifierDaemon:
    def __init__(self):
        self.client: BleakClient | None = None
        self.address: str | None = load_config().get("address")
        self.state = {
            "connected": False,
            "address": self.address,
            "firmware_version": None,
            "volume_max": None,
            "volume": None,
            "eq_mode": None,
            "low_cutoff_freq": None,
            "low_cutoff_slope": None,
            "acoustic_space": None,
            "desktop_control": None,
            "custom_eq_bands": None,
            "custom_eq_name": "",
            "eq_profiles": sorted(load_eq_profiles().keys()),
            "eq_share_code": "",
            "last_raw": None,
            "last_error": "",
            "last_update_ts": 0,
        }
        self._custom_eq_byte0 = 0
        self._custom_eq_date_bytes = b"\x00\x00\x00\x00"
        self._eq_index = 2
        self._eq_byte0 = 0
        self._stop = asyncio.Event()
        self._write_lock = asyncio.Lock()
        # Serializes all connect/disconnect/scan/hard-reconnect work so the
        # background connection_loop can never race with a user-triggered action.
        self._conn_lock = asyncio.Lock()
        self._auto_reset_armed = True  # one automatic power-cycle per outage
        self._last_failure = ""  # last logged connect failure, to log only changes
        self._notify_events: dict[int, asyncio.Event] = {}
        self._clients: set[asyncio.StreamWriter] = set()

    # ---------- discovery ----------

    async def discover(self) -> bool:
        log.info("scanning for Edifier BLE device...")
        devices = await BleakScanner.discover(timeout=10.0, return_adv=True)
        for device, adv in devices.values():
            name = device.name or adv.local_name or ""
            if EDIFIER_MANUFACTURER_ID in (adv.manufacturer_data or {}) or "edifier ble" in name.lower():
                log.info("found %s (%s)", device.address, name)
                self.address = device.address
                save_config({"address": self.address})
                return True
        log.warning("no Edifier BLE device found in scan")
        return False

    # ---------- notifications ----------

    def _on_notify(self, _handle, data: bytearray):
        parsed = parse_response(bytes(data))
        if not parsed or not parsed["checksum_ok"]:
            return
        idx = parsed["command_index"]
        payload = parsed["payload"]
        now = time.time()
        self.state["last_raw"] = {"index": idx, "payload_hex": payload.hex()}
        log.info("notify idx=%s payload=%s", idx, payload.hex())
        if idx == CMD["version_query"] and len(payload) >= 1:
            self.state["firmware_version"] = ".".join(str(b) for b in payload)
        elif idx == CMD["device_volume_query"] and len(payload) >= 2:
            self.state["volume_max"] = payload[0]
            self.state["volume"] = payload[1]
        elif idx == CMD["eq_query"] and len(payload) >= 1:
            self.state["eq_mode"] = payload[0]
            tuning = parse_acoustic_tuning(payload)
            if tuning:
                self._eq_index = tuning["index"]
                self._eq_byte0 = tuning["byte0"]
                self.state["low_cutoff_freq"] = tuning["low_cutoff_freq"]
                self.state["low_cutoff_slope"] = tuning["low_cutoff_slope"]
                self.state["acoustic_space"] = tuning["acoustic_space"]
                self.state["desktop_control"] = tuning["desktop_control"]
        elif idx == CMD["custom_eq_query"]:
            parsed_eq = parse_custom_eq(payload)
            if parsed_eq:
                self.state["custom_eq_bands"] = parsed_eq["bands"]
                self.state["custom_eq_name"] = parsed_eq["name"]
                self._custom_eq_byte0 = parsed_eq["byte0"]
                self._custom_eq_date_bytes = parsed_eq["date_bytes"]
        self.state["last_update_ts"] = now
        ev = self._notify_events.get(idx)
        if ev is not None:
            ev.set()

    # ---------- connection lifecycle ----------

    async def _disconnected_cb(self, _client):
        log.warning("disconnected")
        self.state["connected"] = False
        self.state["last_update_ts"] = time.time()

    async def _connect_once_locked(self) -> bool:
        if not await bluetooth_powered():
            self.state["last_error"] = "Bluetooth is off"
            return False
        try:
            if not self.address:
                if not await self.discover():
                    self.state["last_error"] = "Device not found during BLE scan"
                    return False
            client = BleakClient(
                self.address,
                disconnected_callback=lambda c: asyncio.create_task(self._disconnected_cb(c)),
            )
            await asyncio.wait_for(client.connect(), timeout=15.0)
            await client.start_notify(READ_UUID, self._on_notify)
            self.client = client
            self.state["connected"] = True
            self._auto_reset_armed = True
            self._last_failure = ""
            self.state["address"] = self.address
            self.state["last_error"] = ""
            log.info("connected to %s", self.address)
            await self._query_all()
            return True
        except Exception as e:
            failure = str(e) or type(e).__name__  # timeouts have no text
            if failure != self._last_failure:
                log.warning("connect failed: %s", failure)
                self._last_failure = failure
            self.state["last_error"] = friendly_connect_error(e)
            self.client = None
            self.state["connected"] = False
            return False

    async def connect_once(self) -> bool:
        async with self._conn_lock:
            return await self._connect_once_locked()

    async def connection_loop(self):
        delay_idx = 0
        last_hard = 0.0
        while not self._stop.is_set():
            if not self.state["connected"]:
                ok = await self.connect_once()
                if ok:
                    delay_idx = 0
                    while self.state["connected"] and not self._stop.is_set():
                        await asyncio.sleep(1)
                else:
                    delay_idx += 1
                    if (self._auto_reset_armed and delay_idx >= AUTO_HARD_RECONNECT_AFTER
                            and time.time() - last_hard >= AUTO_HARD_RECONNECT_COOLDOWN
                            and await bluetooth_powered()
                            and await no_device_connected()):
                        self._auto_reset_armed = False
                        last_hard = time.time()
                        if await self.hard_reconnect():
                            delay_idx = 0
                            continue
                    delay = RECONNECT_DELAYS[min(delay_idx - 1, len(RECONNECT_DELAYS) - 1)]
                    try:
                        await asyncio.wait_for(self._stop.wait(), timeout=delay)
                    except asyncio.TimeoutError:
                        pass
            else:
                try:
                    await asyncio.wait_for(self._stop.wait(), timeout=1.0)
                except asyncio.TimeoutError:
                    pass

    async def _disconnect_client(self):
        """Drop the BLE link, giving up after 5s. A BlueZ disconnect can hang
        forever when the adapter is already gone."""
        if not self.client:
            return
        client = self.client
        self.client = None
        self.state["connected"] = False
        try:
            await asyncio.wait_for(client.disconnect(), timeout=5.0)
        except Exception:
            pass

    async def reconnect(self) -> bool:
        async with self._conn_lock:
            await self._disconnect_client()
            return await self._connect_once_locked()

    async def rescan(self) -> bool:
        async with self._conn_lock:
            await self._disconnect_client()
            self.address = None
            if not await self.discover():
                self.state["last_error"] = "Device not found during BLE scan"
                return False
            return await self._connect_once_locked()

    async def hard_reconnect(self) -> bool:
        async with self._conn_lock:
            log.info("hard reconnect: power-cycling adapter")
            await self._disconnect_client()
            await _run_bluetoothctl("power", "off", timeout=5.0)
            await asyncio.sleep(2.0)
            await _run_bluetoothctl("power", "on", timeout=5.0)
            await asyncio.sleep(2.0)
            return await self._connect_once_locked()

    # ---------- device commands ----------

    async def _send(self, name: str, payload: bytes = b"") -> bool:
        if not self.client or not self.state["connected"]:
            return False
        pkt = build_command(CMD[name], payload)
        async with self._write_lock:
            try:
                await self.client.write_gatt_char(WRITE_UUID, pkt, response=False)
                return True
            except Exception as e:
                log.warning("write failed (%s): %s", name, e)
                self.state["last_error"] = friendly_connect_error(e)
                return False

    async def _query_and_wait(self, query_name: str, timeout: float = NOTIFY_WAIT_TIMEOUT) -> bool:
        cmd_idx = CMD[query_name]
        ev = asyncio.Event()
        self._notify_events[cmd_idx] = ev
        try:
            if not await self._send(query_name):
                return False
            try:
                await asyncio.wait_for(ev.wait(), timeout=timeout)
                return True
            except asyncio.TimeoutError:
                return False
        finally:
            if self._notify_events.get(cmd_idx) is ev:
                del self._notify_events[cmd_idx]

    async def _write_and_refresh(self, set_name: str, payload: bytes, query_name: str) -> None:
        if not await self._send(set_name, payload):
            return
        await asyncio.sleep(0.08)
        await self._query_and_wait(query_name)

    async def _query_all(self):
        for name in ("version_query", "device_volume_query", "eq_query", "custom_eq_query"):
            await self._query_and_wait(name, timeout=0.6)
            await asyncio.sleep(0.05)

    async def set_volume(self, value):
        vol_max = self.state.get("volume_max")
        upper = vol_max if isinstance(vol_max, int) and vol_max > 0 else 100
        v = _clamp(value, 0, upper, self.state.get("volume") or 0)
        await self._write_and_refresh("device_volume_set", bytes([v]), "device_volume_query")

    async def set_eq(self, mode):
        m = _clamp(mode, 0, 2, 0)
        # Include the last-known acoustic-tuning tail so switching sound mode
        # doesn't clear/reset it (mode + tuning share one struct on the wire).
        if self.state.get("low_cutoff_freq") is not None:
            payload = build_eq_set(
                m, self._eq_index, self._eq_byte0,
                self.state["low_cutoff_freq"], self.state["low_cutoff_slope"],
                self.state["acoustic_space"], bool(self.state["desktop_control"]),
            )
        else:
            payload = bytes([m & 0xFF])
        await self._write_and_refresh("eq_set", payload, "eq_query")

    async def set_acoustic_tuning(self, low_cutoff_freq=None, low_cutoff_slope=None,
                                   acoustic_space=None, desktop_control=None):
        # Never write acoustic tuning until we have read the speaker's real
        # eq_mode and tuning bytes; otherwise we'd overwrite live DSP state
        # with guessed defaults.
        if self.state.get("eq_mode") is None or self.state.get("low_cutoff_freq") is None:
            log.warning("ignoring set_acoustic_tuning before initial device state is loaded")
            return
        mode = _clamp(self.state["eq_mode"], 0, 2, 0)
        freq = low_cutoff_freq if low_cutoff_freq is not None else self.state["low_cutoff_freq"]
        slope = low_cutoff_slope if low_cutoff_slope is not None else self.state["low_cutoff_slope"]
        space = acoustic_space if acoustic_space is not None else self.state["acoustic_space"]
        desktop = bool(desktop_control) if desktop_control is not None else bool(self.state["desktop_control"])
        # Clamp here so an unread sentinel (-1) never masks to 255 on the wire.
        freq = _clamp(freq, LOW_CUTOFF_FREQ_MIN, LOW_CUTOFF_FREQ_MAX, LOW_CUTOFF_FREQ_MIN)
        slope = _clamp(slope, 0, 3, 0)
        space = _clamp(space, 0, 4, 0)
        payload = build_eq_set(mode, self._eq_index, self._eq_byte0, freq, slope, space, desktop)
        await self._write_and_refresh("eq_set", payload, "eq_query")

    async def set_custom_eq_band(self, band_index, gain):
        bands = self.state.get("custom_eq_bands")
        try:
            idx = int(band_index)
        except (TypeError, ValueError):
            return
        if not bands or not (0 <= idx < len(bands)):
            return
        g = _clamp(gain, CUSTOM_EQ_GAIN_MIN, CUSTOM_EQ_GAIN_MAX, bands[idx]["gain"])
        freq = bands[idx]["freq"]
        payload = build_custom_eq_band_set(self._custom_eq_byte0, idx, freq, g)
        await self._write_and_refresh("custom_eq_set", payload, "custom_eq_query")

    async def set_custom_eq_name(self, name: str):
        clean = sanitize_eq_name(name)
        if not clean:
            return
        payload = build_custom_eq_name_set(self._custom_eq_date_bytes, clean)
        await self._write_and_refresh("custom_eq_name_set", payload, "custom_eq_query")

    async def save_eq_profile(self, name: str):
        clean = sanitize_eq_name(name)
        if not clean:
            return
        bands = self.state.get("custom_eq_bands")
        if not bands:
            return
        profiles = load_eq_profiles()
        profiles[clean] = [b["gain"] for b in bands]
        save_eq_profiles(profiles)
        self.state["eq_profiles"] = sorted(profiles.keys())

    async def delete_eq_profile(self, name: str):
        profiles = load_eq_profiles()
        if name in profiles:
            del profiles[name]
            save_eq_profiles(profiles)
            self.state["eq_profiles"] = sorted(profiles.keys())

    def export_eq_profile(self, name: str) -> str:
        profiles = load_eq_profiles()
        gains = profiles.get(name)
        if not gains:
            return ""
        return encode_eq_share_code(name, gains)

    async def import_eq_profile(self, code: str):
        name, gains, err = decode_eq_share_code(code)
        if err or not name or not gains:
            self.state["last_error"] = err or "Invalid EQ share code"
            return
        profiles = load_eq_profiles()
        profiles[name] = gains
        save_eq_profiles(profiles)
        self.state["eq_profiles"] = sorted(profiles.keys())
        self.state["last_error"] = ""

    async def apply_eq_profile(self, name: str):
        profiles = load_eq_profiles()
        gains = profiles.get(name)
        bands = self.state.get("custom_eq_bands")
        if not gains or not bands:
            return
        for band_index, gain in enumerate(gains):
            if band_index >= len(bands):
                break
            freq = bands[band_index]["freq"]
            g = _clamp(gain, CUSTOM_EQ_GAIN_MIN, CUSTOM_EQ_GAIN_MAX, 10)
            payload = build_custom_eq_band_set(self._custom_eq_byte0, band_index, freq, g)
            await self._send("custom_eq_set", payload)
            await asyncio.sleep(0.16)
        await self.set_custom_eq_name(name)

    # ---------- socket server ----------

    async def handle_client(self, reader, writer):
        self._clients.add(writer)
        try:
            while not self._stop.is_set():
                line = await reader.readline()
                if not line:
                    return
                if await self._handle_request(line, writer):
                    return
        except (ConnectionResetError, BrokenPipeError):
            pass
        except Exception as e:
            log.exception("client error")
            try:
                writer.write((json.dumps({"ok": False, "error": str(e)}) + "\n").encode())
                await writer.drain()
            except Exception:
                pass
        finally:
            self._clients.discard(writer)
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    async def _handle_request(self, line: bytes, writer) -> bool:
        """Handle one request line. Returns True if the client should close."""
        try:
            req = json.loads(line.decode("utf-8"))
            if not isinstance(req, dict):
                raise ValueError("request must be a JSON object")
        except Exception as e:
            writer.write((json.dumps({"ok": False, "error": f"invalid request: {e}"}) + "\n").encode())
            await writer.drain()
            return False

        cmd = req.get("cmd")
        if cmd == "status":
            pass
        elif cmd == "set_volume":
            await self.set_volume(req.get("value", 0))
        elif cmd == "set_eq":
            await self.set_eq(req.get("mode", 0))
        elif cmd == "set_acoustic_tuning":
            await self.set_acoustic_tuning(
                low_cutoff_freq=req.get("low_cutoff_freq"),
                low_cutoff_slope=req.get("low_cutoff_slope"),
                acoustic_space=req.get("acoustic_space"),
                desktop_control=req.get("desktop_control"),
            )
        elif cmd == "set_custom_eq_band":
            await self.set_custom_eq_band(req.get("band", 0), req.get("gain", 0))
        elif cmd == "set_custom_eq_name":
            await self.set_custom_eq_name(req.get("name", ""))
        elif cmd == "save_eq_profile":
            await self.save_eq_profile(req.get("name", ""))
        elif cmd == "delete_eq_profile":
            await self.delete_eq_profile(req.get("name", ""))
        elif cmd == "apply_eq_profile":
            await self.apply_eq_profile(req.get("name", ""))
        elif cmd == "export_eq_profile":
            self.state["eq_share_code"] = self.export_eq_profile(req.get("name", ""))
        elif cmd == "import_eq_profile":
            await self.import_eq_profile(req.get("code", ""))
        elif cmd == "reconnect":
            await self.reconnect()
        elif cmd == "hard_reconnect":
            await self.hard_reconnect()
        elif cmd == "rescan":
            await self.rescan()
        elif cmd == "shutdown":
            writer.write((json.dumps({"ok": True}) + "\n").encode())
            await writer.drain()
            self._stop.set()
            return True
        else:
            writer.write((json.dumps({"ok": False, "error": f"unknown command: {cmd}"}) + "\n").encode())
            await writer.drain()
            return False

        resp = dict(self.state)
        resp["ok"] = True
        writer.write((json.dumps(resp) + "\n").encode())
        await writer.drain()
        return False

    async def run(self):
        try:
            if SOCKET_PATH.exists():
                SOCKET_PATH.unlink()
            server = await asyncio.start_unix_server(self.handle_client, path=str(SOCKET_PATH))
        except OSError as e:
            log.error("could not bind control socket at %s: %s", SOCKET_PATH, e)
            return
        log.info("daemon listening on %s", SOCKET_PATH)

        loop = asyncio.get_running_loop()
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, self._stop.set)

        conn_task = asyncio.create_task(self.connection_loop())
        await self._stop.wait()
        server.close()
        for w in list(self._clients):
            try:
                w.close()
            except Exception:
                pass
        try:
            await asyncio.wait_for(server.wait_closed(), timeout=2.0)
        except asyncio.TimeoutError:
            pass
        conn_task.cancel()
        try:
            await conn_task
        except asyncio.CancelledError:
            pass
        await self._disconnect_client()
        if SOCKET_PATH.exists():
            try:
                SOCKET_PATH.unlink()
            except OSError:
                pass
        log.info("daemon stopped")


def acquire_singleton_lock():
    """Refuse to start a second daemon. Opens in a+ mode and acquires flock
    before truncating so a losing contender never wipes the live daemon's PID."""
    lock_fd = open(LOCK_FILE, "a+")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock_fd.close()
        log.info("another daemon instance already holds the lock, exiting")
        return None
    lock_fd.seek(0)
    lock_fd.truncate()
    lock_fd.write(str(os.getpid()))
    lock_fd.flush()
    return lock_fd


def main():
    lock_fd = acquire_singleton_lock()
    if lock_fd is None:
        return
    daemon = EdifierDaemon()
    try:
        asyncio.run(daemon.run())
    except KeyboardInterrupt:
        pass
    finally:
        lock_fd.close()


if __name__ == "__main__":
    main()
