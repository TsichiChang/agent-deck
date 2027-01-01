"""Deterministic driver for the REAL bundled Vendor/agent-monitor/src/adapters/hermes.py.

Runs hermes.py unmodified over a real local AF_UNIX socket, translating sanitized native
Hermes plugin hook events into real Agent Monitor v1 NDJSON frames for deterministic
MonitorCore and DeckStore scenario replay.
"""

from datetime import datetime, timedelta, timezone
import importlib.util
import json
import os
import select
import shutil
import socket
import sys
import tempfile
import threading
import time
import uuid


def _parse_iso(ts):
    raw = ts.strip()
    if raw.endswith("Z"):
        raw = raw[:-1] + "+00:00"
    return datetime.fromisoformat(raw).astimezone(timezone.utc)


def _format_iso(dt):
    ms = dt.microsecond // 1000
    return dt.strftime("%Y-%m-%dT%H:%M:%S") + ".{:03d}Z".format(ms)


class _FakeHermesContext:
    def __init__(self, role="cli", hermes_version="0.9.0-test", cron_execution=None):
        self._role = role
        self.hermes_version = hermes_version
        self._cron_execution = cron_execution
        self.hooks = {}
        self.unloads = []

    def process_role(self):
        return self._role

    def current_cron_execution(self):
        return self._cron_execution

    def set_cron_execution(self, val):
        self._cron_execution = val

    def register_hook(self, name, cb, **kwargs):
        self.hooks.setdefault(name, []).append(cb)

    def on_unload(self, cb):
        self.unloads.append(cb)

    def fire(self, name, **kwargs):
        callbacks = self.hooks.get(name, [])
        for cb in callbacks:
            result = cb(**kwargs)
            if result is not None:
                raise AssertionError(
                    "Hermes hook {} must be read-only and return None, got {!r}".format(name, result)
                )


class _LocalUdsCaptureServer:
    """Real AF_UNIX NDJSON server capturing frames emitted by hermes._PersistentUdsClient."""

    def __init__(self, socket_path):
        self.socket_path = socket_path
        self._lock = threading.Lock()
        self._server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._server.bind(socket_path)
        self._server.listen(8)
        self._server.setblocking(False)
        self._stop = False
        self._accept_enabled = True
        self._client = None
        self._conn_seq = 0
        self._current_conn_id = None
        self._recv_buf = b""
        self._frames = []  # list of {"connectionId": str, "frame": dict}
        self._read_cursor = 0
        self._thread = threading.Thread(target=self._run, name="hermes-replay-uds", daemon=True)
        self._thread.start()

    def _run(self):
        while not self._stop:
            with self._lock:
                server_sock = self._server
                client = self._client
            rlist = []
            if server_sock is not None and client is None:
                rlist.append(server_sock)
            if client is not None:
                rlist.append(client)
            if not rlist:
                time.sleep(0.002)
                continue
            try:
                readable, _, _ = select.select(rlist, [], [], 0.005)
            except Exception:
                time.sleep(0.002)
                continue

            if server_sock is not None and server_sock in readable:
                try:
                    conn, _ = server_sock.accept()
                    conn.setblocking(False)
                    with self._lock:
                        self._conn_seq += 1
                        self._current_conn_id = "hermes-uds-{}".format(self._conn_seq)
                        self._client = conn
                        self._recv_buf = b""
                except BlockingIOError:
                    pass
                except Exception:
                    pass

            if client is not None and client in readable:
                try:
                    chunk = client.recv(65536)
                except BlockingIOError:
                    chunk = None
                except Exception:
                    chunk = b""

                if chunk == b"":
                    with self._lock:
                        if self._client is client:
                            try:
                                client.close()
                            except Exception:
                                pass
                            self._client = None
                elif chunk:
                    with self._lock:
                        self._recv_buf += chunk
                        conn_id = self._current_conn_id
                        while b"\n" in self._recv_buf:
                            line, self._recv_buf = self._recv_buf.split(b"\n", 1)
                            line = line.strip()
                            if not line:
                                continue
                            parsed = json.loads(line.decode("utf-8"))
                            self._frames.append({
                                "connectionId": conn_id,
                                "frame": parsed,
                            })

    def wait_for_client_count(self, min_conn_seq, timeout_s=3.0):
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            with self._lock:
                if self._conn_seq >= min_conn_seq and self._client is not None:
                    return self._current_conn_id
            time.sleep(0.002)
        raise TimeoutError("Timed out waiting for hermes.py UDS connection #{}".format(min_conn_seq))

    def wait_for_frame_count(self, min_total, timeout_s=3.0):
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            with self._lock:
                if len(self._frames) >= min_total:
                    return
            time.sleep(0.002)
        raise TimeoutError(
            "Timed out waiting for {} UDS frames (got {})".format(min_total, len(self._frames))
        )

    def wait_for_frame_type_since(self, start_index, target_type, timeout_s=3.0):
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            with self._lock:
                for entry in self._frames[start_index:]:
                    if entry["frame"].get("type") == target_type:
                        return
            time.sleep(0.002)
        raise TimeoutError("Timed out waiting for frame type {}".format(target_type))

    def frame_count(self):
        with self._lock:
            return len(self._frames)

    def take_new_frames(self):
        with self._lock:
            out = self._frames[self._read_cursor:]
            self._read_cursor = len(self._frames)
            return out

    def drop_client(self, allow_reconnect=False):
        with self._lock:
            conn_id = self._current_conn_id
            self._accept_enabled = bool(allow_reconnect)
            client = self._client
            self._client = None
            server_to_close = None if allow_reconnect else self._server
            if not allow_reconnect:
                self._server = None
        if client is not None:
            try:
                client.close()
            except Exception:
                pass
        if server_to_close is not None:
            try:
                server_to_close.close()
            except Exception:
                pass
            try:
                os.unlink(self.socket_path)
            except FileNotFoundError:
                pass
        return conn_id

    def enable_accept(self):
        with self._lock:
            if self._server is None:
                try:
                    os.unlink(self.socket_path)
                except FileNotFoundError:
                    pass
                srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                srv.bind(self.socket_path)
                srv.listen(8)
                srv.setblocking(False)
                self._server = srv
            self._accept_enabled = True

    def current_conn_seq(self):
        with self._lock:
            return self._conn_seq

    def close(self):
        self._stop = True
        try:
            self._thread.join(timeout=1.0)
        except Exception:
            pass
        with self._lock:
            client = self._client
            self._client = None
            server = self._server
            self._server = None
        if client is not None:
            try:
                client.close()
            except Exception:
                pass
        if server is not None:
            try:
                server.close()
            except Exception:
                pass


def _wait_client_drained(observer, server, expected_seq, timeout_s=3.0):
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        client = observer._client
        if client is None:
            return
        with client._lock:
            queue_empty = len(client._queue) == 0
            seq = client._seq
        if queue_empty and seq >= expected_seq:
            with server._lock:
                if len(server._frames) > 0:
                    last_seq = server._frames[-1]["frame"].get("seq", 0)
                    if last_seq >= expected_seq:
                        return
                elif expected_seq == 0:
                    return
        time.sleep(0.002)
    raise TimeoutError(
        "Timed out waiting for hermes.py UDS frames to drain through seq={}".format(expected_seq)
    )


def _run_non_interactive_probes(hermes_mod, probes, socket_path):
    results = []
    saved_env = dict(os.environ)
    saved_argv = list(sys.argv)
    try:
        for probe in probes:
            probe_id = probe["id"]
            os.environ.clear()
            os.environ["PATH"] = saved_env.get("PATH", "/usr/bin:/bin")
            os.environ["AGENT_MONITOR_SOCKET"] = socket_path
            for k, v in (probe.get("env") or {}).items():
                if v is not None:
                    os.environ[k] = str(v)

            sys.argv = ["hermes"] + [str(a) for a in (probe.get("argv") or [])]
            ctx = _FakeHermesContext(
                role=probe.get("role", "cli"),
                cron_execution=probe.get("cronExecution"),
            )
            ret = hermes_mod.register(ctx)
            if ret is not None:
                raise AssertionError(
                    "hermes.register() must return None for probe {}, got {!r}".format(probe_id, ret)
                )
            results.append({
                "id": probe_id,
                "hooksRegistered": len(ctx.hooks),
                "framesEmitted": 0,
            })
    finally:
        os.environ.clear()
        os.environ.update(saved_env)
        sys.argv = saved_argv
    return results


def run_scenario(request):
    adapter_path = request["adapterPath"]
    scenario = request["scenario"]
    base_dt = _parse_iso(scenario["baseTime"])
    clock_state = {"offset_ms": 0}

    def virtual_now_iso():
        return _format_iso(base_dt + timedelta(milliseconds=clock_state["offset_ms"]))

    tmp_dir = tempfile.mkdtemp(prefix="hm-drv-", dir="/tmp")
    socket_path = os.path.join(tmp_dir, "ingest.sock")
    server = _LocalUdsCaptureServer(socket_path)
    ctx = None

    try:
        spec = importlib.util.spec_from_file_location("_bundled_hermes_adapter", adapter_path)
        hermes_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(hermes_mod)

        # Control only wall-clock / OS-PID nondeterminism and reconnect retry speed in test harness;
        # ALL adapter logic in Vendor/agent-monitor/src/adapters/hermes.py executes verbatim.
        hermes_mod._utc_now_iso = virtual_now_iso
        hermes_mod._PROCESS_FP_RESOLVED = True
        hermes_mod._PROCESS_FP_CACHE = {
            "pid": 42001,
            "started_at": _format_iso(base_dt),
            "shared": False,
        }
        hermes_mod.MIN_RETRY_DELAY_S = 0.01
        hermes_mod.MAX_RETRY_DELAY_S = 0.03

        os.environ["AGENT_MONITOR_SOCKET"] = socket_path
        os.environ["HERMES_INTERACTIVE"] = "1"
        os.environ["AGENT_MONITOR_HERMES_HEARTBEAT_MS"] = "600000"
        os.environ.pop("AGENT_MONITOR_DISABLED", None)
        os.environ.pop("_HERMES_GATEWAY", None)
        os.environ.pop("HERMES_KANBAN_TASK", None)
        os.environ.pop("HERMES_CRON_JOB", None)
        os.environ.pop("HERMES_CRON_EXECUTION", None)
        sys.argv = ["hermes"]

        captured_observer = {"ref": None}
        original_observer_cls = hermes_mod._HermesObserver

        class _TrackedObserver(original_observer_cls):
            def __init__(self, inner_ctx):
                super().__init__(inner_ctx)
                captured_observer["ref"] = self

        hermes_mod._HermesObserver = _TrackedObserver

        ctx = _FakeHermesContext(role="cli", hermes_version="0.9.0-test")
        reg_ret = hermes_mod.register(ctx)
        if reg_ret is not None:
            raise AssertionError("hermes.register() must return None, got {!r}".format(reg_ret))
        observer = captured_observer["ref"]
        if observer is None or not ctx.hooks:
            raise AssertionError("Interactive Hermes plugin failed to register hooks")

        step_outputs = []
        all_probe_results = []
        total_frames = 0
        reconnect_count = 0

        for step in scenario.get("steps", []):
            advance_ms = int(step.get("advanceMs") or 0)
            if advance_ms > 0:
                clock_state["offset_ms"] += advance_ms

            step_events = []
            native_events = step.get("nativeEvents") or []

            for ev in native_events:
                kind = ev.get("kind")

                if kind == "hook":
                    prev_cron = ctx.current_cron_execution()
                    if "cronExecution" in ev:
                        ctx.set_cron_execution(ev["cronExecution"])
                    try:
                        ctx.fire(ev["hook"], **(ev.get("args") or {}))
                    finally:
                        ctx.set_cron_execution(prev_cron)

                    if observer._client is not None:
                        with observer._client._lock:
                            expected_seq = observer._client._seq
                        _wait_client_drained(observer, server, expected_seq)

                    for captured in server.take_new_frames():
                        total_frames += 1
                        step_events.append({
                            "kind": "frame",
                            "offsetMs": clock_state["offset_ms"],
                            "connectionId": captured["connectionId"],
                            "frame": captured["frame"],
                        })

                elif kind == "advance_with_heartbeats":
                    duration_ms = int(ev.get("durationMs") or 0)
                    interval_ms = max(1000, int(ev.get("intervalMs") or 20000))
                    remaining = duration_ms
                    while remaining > 0:
                        chunk_ms = min(interval_ms, remaining)
                        remaining -= chunk_ms
                        clock_state["offset_ms"] += chunk_ms
                        step_events.append({
                            "kind": "advance",
                            "advanceMs": chunk_ms,
                            "offsetMs": clock_state["offset_ms"],
                        })
                        if observer._client is not None:
                            snapshots = observer._snapshot_list()
                            with observer._client._lock:
                                if observer._client._connected and not observer._client._closing:
                                    observer._client._enqueue_locked({
                                        "type": "adapter.heartbeat",
                                        "occurred_at": virtual_now_iso(),
                                        "payload": {
                                            "interval_ms": interval_ms,
                                            "active_instance_count": len(snapshots),
                                            "dropped_count": 0,
                                        },
                                    })
                                    expected_seq = observer._client._seq
                                else:
                                    expected_seq = None
                            observer._client._wake()
                            if expected_seq is not None:
                                _wait_client_drained(observer, server, expected_seq)
                            for captured in server.take_new_frames():
                                total_frames += 1
                                step_events.append({
                                    "kind": "frame",
                                    "offsetMs": clock_state["offset_ms"],
                                    "connectionId": captured["connectionId"],
                                    "frame": captured["frame"],
                                })

                elif kind == "disconnect":
                    allow_reconnect = bool(ev.get("allowReconnect", False))
                    conn_id = server.drop_client(allow_reconnect=allow_reconnect)
                    # Wait briefly until _PersistentUdsClient observes EOF on the socket
                    deadline = time.monotonic() + 2.0
                    while observer._client is not None and time.monotonic() < deadline:
                        with observer._client._lock:
                            if not observer._client._connected:
                                break
                        time.sleep(0.002)
                    if conn_id:
                        step_events.append({
                            "kind": "eof",
                            "offsetMs": clock_state["offset_ms"],
                            "connectionId": conn_id,
                        })

                elif kind == "reconnect":
                    start_idx = server.frame_count()
                    next_seq = server.current_conn_seq() + 1
                    server.enable_accept()
                    server.wait_for_client_count(next_seq, timeout_s=3.0)
                    server.wait_for_frame_type_since(start_idx, "adapter.sync_end", timeout_s=3.0)
                    reconnect_count += 1
                    for captured in server.take_new_frames():
                        total_frames += 1
                        step_events.append({
                            "kind": "frame",
                            "offsetMs": clock_state["offset_ms"],
                            "connectionId": captured["connectionId"],
                            "frame": captured["frame"],
                        })

                elif kind == "non_interactive_probe":
                    probe_results = _run_non_interactive_probes(
                        hermes_mod,
                        ev.get("probes") or [],
                        socket_path,
                    )
                    all_probe_results.extend(probe_results)
                    # Confirm no stray frames arrived on the UDS socket
                    stray = server.take_new_frames()
                    if stray:
                        for captured in stray:
                            total_frames += 1
                            step_events.append({
                                "kind": "frame",
                                "offsetMs": clock_state["offset_ms"],
                                "connectionId": captured["connectionId"],
                                "frame": captured["frame"],
                            })

                else:
                    raise ValueError("Unsupported Hermes nativeEvent kind: {!r}".format(kind))

            step_outputs.append({
                "stepId": step["stepId"],
                "endOffsetMs": clock_state["offset_ms"],
                "events": step_events,
            })

        return {
            "adapterModule": "Vendor/agent-monitor/src/adapters/hermes.py",
            "framesEmitted": total_frames,
            "reconnectCount": reconnect_count,
            "nonInteractiveProbes": all_probe_results,
            "steps": step_outputs,
        }
    finally:
        if ctx is not None:
            for cb in ctx.unloads:
                try:
                    cb()
                except Exception:
                    pass
        server.close()
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main():
    raw = sys.stdin.read()
    request = json.loads(raw)
    output = run_scenario(request)
    sys.stdout.write(json.dumps(output, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
