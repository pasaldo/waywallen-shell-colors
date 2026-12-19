#!/usr/bin/env python3
"""Observa Waywallen y regenera la paleta de Quickshell para el monitor elegido.

Solo usa la biblioteca estándar: habla WebSocket a mano contra el daemon de
Waywallen y decodifica los protobuf mínimos que necesita (no depende de
`websockets` ni de `protobuf`).
"""

import argparse
import base64
import errno
import fcntl
import logging
from logging.handlers import RotatingFileHandler
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import time

HEALTHY_STATES = (1, 2, 3)  # starting, playing, paused (no stopped=4)
STOPPED_STATE = 4
WS_HOST = "127.0.0.1"

log = logging.getLogger("waywallen-shell-colors")
running = True


def handle_signal(signum, _frame):
    global running
    running = False


# ---------------------------------------------------------------------------
# Protobuf mínimo (wire format) y eventos de Waywallen
# ---------------------------------------------------------------------------

def read_varint(buf, pos):
    result = 0
    shift = 0
    while True:
        if pos >= len(buf):
            raise ValueError("varint truncado")
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, pos
        shift += 7
        if shift > 70:
            raise ValueError("varint demasiado largo")


def iter_fields(buf):
    pos = 0
    size = len(buf)
    while pos < size:
        key, pos = read_varint(buf, pos)
        field = key >> 3
        wire = key & 0x07
        if field == 0:
            raise ValueError("field number 0")
        if wire == 0:
            value, pos = read_varint(buf, pos)
        elif wire == 1:
            if pos + 8 > size:
                raise ValueError("fixed64 truncado")
            value = bytes(buf[pos:pos + 8])
            pos += 8
        elif wire == 2:
            length, pos = read_varint(buf, pos)
            if pos + length > size:
                raise ValueError("bytes truncado")
            value = bytes(buf[pos:pos + length])
            pos += length
        elif wire == 5:
            if pos + 4 > size:
                raise ValueError("fixed32 truncado")
            value = bytes(buf[pos:pos + 4])
            pos += 4
        else:
            raise ValueError(f"wire type no soportado: {wire}")
        yield field, wire, value


def decode_text(raw):
    return raw.decode("utf-8", "replace")


def parse_display_info(buf):
    display_id = None
    name = ""
    for field, wire, value in iter_fields(buf):
        if field == 1 and wire == 0:
            display_id = value
        elif field == 2 and wire == 2:
            name = decode_text(value)
    return display_id, name


def parse_presentation_target(buf):
    for field, wire, value in iter_fields(buf):
        if field == 1 and wire == 0:
            return ("display", value)
        if field == 2 and wire == 2:
            return ("canvas", decode_text(value))
    return None


def parse_presentation_info(buf):
    wallpaper_id = ""
    targets = []
    state = 0
    for field, wire, value in iter_fields(buf):
        if field == 1 and wire == 2:
            wallpaper_id = decode_text(value)
        elif field == 2 and wire == 2:
            target = parse_presentation_target(value)
            if target:
                targets.append(target)
        elif field == 3 and wire == 0:
            state = value
    return {"wallpaper_id": wallpaper_id, "targets": targets, "state": state}


def decode_event(buf):
    """Devuelve una lista de eventos (tipo, datos) de un mensaje Event."""
    events = []
    for field, wire, value in iter_fields(buf):
        if field == 1 and wire == 2:  # DisplaySnapshot
            displays = []
            for sub_field, sub_wire, sub_value in iter_fields(value):
                if sub_field == 1 and sub_wire == 2:
                    displays.append(parse_display_info(sub_value))
            events.append(("display_snapshot", displays))
        elif field == 2 and wire == 2:  # DisplayChanged
            if value:
                events.append(("display_changed", parse_display_info(value)))
        elif field == 3 and wire == 0:  # DisplayRemoved
            events.append(("display_removed", value))
        elif field == 26 and wire == 2:  # WallpaperPresentationSnapshot
            presentations = []
            for sub_field, sub_wire, sub_value in iter_fields(value):
                if sub_field == 1 and sub_wire == 2:
                    presentations.append(parse_presentation_info(sub_value))
            events.append(("presentations", presentations))
    return events


def decode_server_frame(buf):
    """Extrae eventos de un ServerFrame (field 2 = Event)."""
    events = []
    for field, wire, value in iter_fields(buf):
        if field == 2 and wire == 2:
            events.extend(decode_event(value))
    return events


# ---------------------------------------------------------------------------
# Cliente WebSocket mínimo (texto/binario, sin extensiones)
# ---------------------------------------------------------------------------

class WebSocketClosed(Exception):
    pass


class WebSocketClient:
    def __init__(self, host, port, timeout=5.0):
        self.host = host
        self.port = port
        self.timeout = timeout
        self.sock = None
        self.buf = bytearray()
        self.fragment_opcode = None
        self.fragment_payload = bytearray()

    def connect(self):
        self.sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        request = (
            f"GET / HTTP/1.1\r\n"
            f"Host: {self.host}:{self.port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n"
            "\r\n"
        )
        self.sock.sendall(request.encode("ascii"))
        data = bytearray()
        while b"\r\n\r\n" not in data:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("EOF durante el handshake WebSocket")
            data.extend(chunk)
            if len(data) > 65536:
                raise ConnectionError("handshake WebSocket demasiado grande")
        head, rest = bytes(data).split(b"\r\n\r\n", 1)
        status_line = head.split(b"\r\n", 1)[0]
        if b" 101 " not in status_line:
            raise ConnectionError(f"handshake WebSocket rechazado: {status_line!r}")
        self.buf = bytearray(rest)
        self.sock.setblocking(False)

    def close(self):
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None

    def send_frame(self, opcode, payload=b""):
        # Los frames de cliente deben ir enmascarados.
        mask = os.urandom(4)
        header = bytearray([0x80 | opcode])
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def _extract_frames(self):
        """Consume self.buf y devuelve los mensajes de datos completos."""
        messages = []
        while True:
            if len(self.buf) < 2:
                return messages
            first = self.buf[0]
            second = self.buf[1]
            fin = bool(first & 0x80)
            opcode = first & 0x0F
            masked = bool(second & 0x80)
            length = second & 0x7F
            index = 2
            if length == 126:
                if len(self.buf) < 4:
                    return messages
                length = struct.unpack("!H", self.buf[2:4])[0]
                index = 4
            elif length == 127:
                if len(self.buf) < 10:
                    return messages
                length = struct.unpack("!Q", self.buf[2:10])[0]
                index = 10
            if masked:
                if len(self.buf) < index + 4:
                    return messages
                mask = bytes(self.buf[index:index + 4])
                index += 4
            else:
                mask = None
            if len(self.buf) < index + length:
                return messages
            payload = bytes(self.buf[index:index + length])
            del self.buf[:index + length]
            if mask is not None:
                payload = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))

            if opcode == 0x8:  # close
                raise WebSocketClosed("close recibido del daemon")
            if opcode == 0x9:  # ping -> pong
                try:
                    self.send_frame(0xA, payload)
                except OSError as exc:
                    raise ConnectionError(f"no se pudo responder ping: {exc}") from exc
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode in (0x1, 0x2):
                if fin:
                    messages.append(payload)
                else:
                    self.fragment_opcode = opcode
                    self.fragment_payload = bytearray(payload)
                continue
            if opcode == 0x0:
                if self.fragment_opcode is None:
                    raise ValueError("frame de continuación sin inicio")
                self.fragment_payload.extend(payload)
                if fin:
                    messages.append(bytes(self.fragment_payload))
                    self.fragment_opcode = None
                    self.fragment_payload = bytearray()
                continue
            # Ignorar opcodes reservados/desconocidos.

    def recv_messages(self, timeout):
        """Espera hasta `timeout` y devuelve los mensajes completos disponibles."""
        messages = []
        timeout = max(0.0, timeout)
        try:
            readable, _, _ = select.select([self.sock], [], [], timeout)
        except (OSError, ValueError) as exc:
            raise ConnectionError(f"select falló: {exc}") from exc
        if not readable:
            return messages
        try:
            chunk = self.sock.recv(65536)
        except BlockingIOError:
            return messages
        except OSError as exc:
            raise ConnectionError(f"recv falló: {exc}") from exc
        if not chunk:
            raise WebSocketClosed("EOF del daemon")
        self.buf.extend(chunk)
        messages.extend(self._extract_frames())
        return messages


# ---------------------------------------------------------------------------
# Estado del monitor objetivo
# ---------------------------------------------------------------------------

class MonitorState:
    def __init__(self, monitor_name):
        self.monitor_name = monitor_name
        self.target_display_id = None
        self.presentations = []
        self.seen_display_snapshot = False
        self.seen_presentations = False

    def apply_event(self, event):
        kind, data = event
        if kind == "display_snapshot":
            self.seen_display_snapshot = True
            self.target_display_id = None
            for display_id, name in data:
                if name == self.monitor_name and display_id is not None:
                    self.target_display_id = display_id
        elif kind == "display_changed":
            display_id, name = data
            if name == self.monitor_name and display_id is not None:
                self.target_display_id = display_id
            elif display_id is not None and display_id == self.target_display_id:
                self.target_display_id = None
        elif kind == "display_removed":
            if data == self.target_display_id:
                self.target_display_id = None
        elif kind == "presentations":
            self.seen_presentations = True
            self.presentations = data

    def target_wallpaper_id(self):
        if self.target_display_id is None:
            return None
        matches = []
        for presentation in self.presentations:
            wallpaper_id = presentation.get("wallpaper_id") or ""
            state = presentation.get("state", 0)
            if not wallpaper_id:
                continue
            for target_kind, target_value in presentation.get("targets", []):
                if target_kind == "display" and target_value == self.target_display_id:
                    matches.append((wallpaper_id, state))
                    break
        if not matches:
            return None
        for wallpaper_id, state in matches:
            if state != STOPPED_STATE:
                return wallpaper_id
        return None


# ---------------------------------------------------------------------------
# Daemon Waywallen
# ---------------------------------------------------------------------------

def get_ws_port():
    cmd = [
        "busctl", "--user", "get-property",
        "org.waywallen.waywallen.Daemon",
        "/org/waywallen/waywallen/Daemon",
        "org.waywallen.waywallen.Daemon1",
        "WsPort",
    ]
    output = subprocess.check_output(cmd, text=True, timeout=3).strip()
    parts = output.split()
    if not parts:
        raise ValueError(f"respuesta busctl vacía: {output!r}")
    port = int(parts[-1])
    if not 0 < port < 65536:
        raise ValueError(f"puerto WS inválido: {port}")
    return port


def interruptible_sleep(seconds):
    end = time.monotonic() + seconds
    while running and time.monotonic() < end:
        time.sleep(min(0.2, max(0.0, end - time.monotonic())))


def apply_wallpaper(apply_script, wallpaper_id):
    cmd = [apply_script, "apply", str(wallpaper_id)]
    log.info("regenerando paleta para wallpaper de Waywallen id=%s", wallpaper_id)
    try:
        result = subprocess.run(cmd, stdin=subprocess.DEVNULL, timeout=180)
    except subprocess.TimeoutExpired:
        log.error("tiempo agotado ejecutando %s", " ".join(cmd))
        return False
    except OSError as exc:
        log.error("no se pudo ejecutar %s: %s", " ".join(cmd), exc)
        return False
    if result.returncode != 0:
        log.error("falló %s (código %s)", " ".join(cmd), result.returncode)
        return False
    return True


def watch_loop(monitor, debounce, apply_script, lock_path):
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock_file = open(lock_path, "a+")
    try:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        if exc.errno in (errno.EACCES, errno.EAGAIN):
            log.info("ya hay otra instancia del watcher en ejecución; saliendo")
            lock_file.close()
            return 0
        raise
    lock_file.seek(0)
    lock_file.truncate()
    lock_file.write(f"{os.getpid()}\n")
    lock_file.flush()

    log.info("watcher iniciado (monitor=%s, debounce=%.1fs)", monitor, debounce)
    retry_delay = 2.0
    try:
        while running:
            port = None
            try:
                port = get_ws_port()
            except Exception as exc:  # busctl falla si Waywallen aún no arrancó
                log.warning("Waywallen no disponible (%s); reintento en %.0fs", exc, retry_delay)
                interruptible_sleep(retry_delay)
                continue

            ws = WebSocketClient(WS_HOST, port, timeout=5.0)
            try:
                ws.connect()
                log.info("conectado al WebSocket de Waywallen en %s:%s", WS_HOST, port)
                retry_delay = 2.0
                state = MonitorState(monitor)
                pending_id = None
                pending_deadline = None
                last_applied_id = None  # solo dentro de esta conexión

                while running:
                    now = time.monotonic()
                    timeout = 0.25
                    if pending_deadline is not None:
                        timeout = max(0.0, min(timeout, pending_deadline - now))

                    messages = ws.recv_messages(timeout)
                    state_changed = False
                    for payload in messages:
                        try:
                            events = decode_server_frame(payload)
                        except ValueError as exc:
                            log.warning("mensaje WS no decodificable: %s", exc)
                            continue
                        for event in events:
                            state.apply_event(event)
                            state_changed = True

                    if state_changed:
                        current = state.target_wallpaper_id()
                        if current and current != last_applied_id:
                            if current != pending_id or pending_deadline is None:
                                if current != pending_id:
                                    log.debug(
                                        "wallpaper observado en %s (display_id=%s): %s",
                                        monitor, state.target_display_id, current,
                                    )
                                pending_id = current
                                pending_deadline = time.monotonic() + debounce
                        elif current == last_applied_id:
                            # Se volvió al wallpaper cuya paleta ya está activa
                            # antes de que venciera el debounce: cancelar.
                            pending_id = None
                            pending_deadline = None
                        elif not current and pending_deadline is not None:
                            # El snapshot puede pasar brevemente por STOPPED durante
                            # una transición; no cancelamos el pendiente.
                            pass

                    now = time.monotonic()
                    if pending_deadline is not None and now >= pending_deadline:
                        target = pending_id
                        pending_deadline = None
                        if target and target != last_applied_id:
                            ok = apply_wallpaper(apply_script, target)
                            if ok:
                                last_applied_id = target
                                pending_id = None
                                log.info("paleta aplicada para wallpaper id=%s", target)
                            else:
                                # Reintentar sin perder el objetivo.
                                pending_id = target
                                pending_deadline = time.monotonic() + 5.0
            except (ConnectionError, WebSocketClosed, OSError, ValueError) as exc:
                if running:
                    log.warning("conexión WS cerrada (%s); reintento en %.0fs", exc, retry_delay)
            finally:
                ws.close()

            if running:
                interruptible_sleep(retry_delay)
    finally:
        try:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
            lock_file.close()
        except OSError:
            pass
        log.info("watcher detenido")
    return 0


def print_current(monitor, timeout=8.0):
    deadline = time.monotonic() + timeout
    while running and time.monotonic() < deadline:
        try:
            port = get_ws_port()
        except Exception as exc:
            log.warning("Waywallen no disponible (%s)", exc)
            interruptible_sleep(0.5)
            continue
        ws = WebSocketClient(WS_HOST, port, timeout=3.0)
        try:
            ws.connect()
            state = MonitorState(monitor)
            settled_at = None
            while running and time.monotonic() < deadline:
                messages = ws.recv_messages(0.25)
                for payload in messages:
                    try:
                        events = decode_server_frame(payload)
                    except ValueError as exc:
                        log.warning("mensaje WS no decodificable: %s", exc)
                        continue
                    for event in events:
                        state.apply_event(event)
                if state.seen_display_snapshot and state.seen_presentations:
                    if settled_at is None:
                        settled_at = time.monotonic()
                    current = state.target_wallpaper_id()
                    if current:
                        print(current)
                        return 0
                    if time.monotonic() - settled_at >= 0.5:
                        print(
                            f"monitor {monitor} sin wallpaper activo en Waywallen",
                            file=sys.stderr,
                        )
                        return 1
        except (ConnectionError, WebSocketClosed, OSError, ValueError) as exc:
            log.warning("conexión WS fallida (%s)", exc)
            interruptible_sleep(0.5)
        finally:
            ws.close()
    print(f"No se pudo consultar el wallpaper actual de {monitor}", file=sys.stderr)
    return 1


def setup_logging(log_dir, to_stderr=False):
    log_dir.mkdir(parents=True, exist_ok=True)
    log.setLevel(logging.DEBUG)
    formatter = logging.Formatter("%(asctime)s %(levelname)s %(message)s")
    handler = RotatingFileHandler(
        log_dir / "watcher.log", maxBytes=256 * 1024, backupCount=2, encoding="utf-8"
    )
    handler.setFormatter(formatter)
    log.addHandler(handler)
    if to_stderr:
        stream = logging.StreamHandler(sys.stderr)
        stream.setFormatter(formatter)
        log.addHandler(stream)


def main():
    home = Path.home()
    default_log_dir = Path(os.environ.get(
        "XDG_STATE_HOME", str(home / ".local" / "state")
    )) / "waywallen-shell-colors"
    default_script = Path(__file__).resolve().with_name("waywallen-shell-colors.sh")
    runtime_dir = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"))

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--monitor", default=os.environ.get("WAYWALLEN_SHELL_MONITOR", "DP-1"))
    parser.add_argument(
        "--debounce", type=float,
        default=float(os.environ.get("WAYWALLEN_SHELL_DEBOUNCE", "1.5")),
    )
    parser.add_argument("--apply-script", default=str(default_script))
    parser.add_argument("--log-dir", default=str(default_log_dir))
    parser.add_argument(
        "--lock-file", default=str(runtime_dir / "waywallen-shell-colors-watch.lock")
    )
    parser.add_argument("--print-current", action="store_true")
    args = parser.parse_args()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    if args.print_current:
        setup_logging(Path(args.log_dir), to_stderr=False)
        return print_current(args.monitor)

    setup_logging(Path(args.log_dir), to_stderr=False)
    return watch_loop(
        args.monitor, args.debounce, args.apply_script, Path(args.lock_file)
    )


if __name__ == "__main__":
    sys.exit(main())
