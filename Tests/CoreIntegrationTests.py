#!/usr/bin/env python3
"""Hardware-independent lifecycle checks for the CORE_TESTING Swift core.

The core is concurrent, so these also cover independent connections and
termination signals delivered during a blocked initialization.
"""
import json
import os
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

SIZE = 1512
PROTOCOL = 2
STATUS, VISIBLE, HIDDEN, ENABLE, PAUSE, STOP, RELOAD_CONFIG = range(1, 8)

def request(path, command, timeout=3):
    client = socket.socket(socket.AF_UNIX)
    client.settimeout(timeout)
    client.connect(path)
    client.sendall(struct.pack("<I", command))
    data = bytearray()
    while len(data) < SIZE:
        part = client.recv(SIZE - len(data))
        if not part:
            raise RuntimeError("incomplete snapshot")
        data += part
    client.close()
    assert len(data) == SIZE and struct.unpack_from("<I", data, 0)[0] == PROTOCOL
    return data

def wait_request(path, command=STATUS, seconds=3):
    deadline = time.monotonic() + seconds
    while True:
        try: return request(path, command)
        except (FileNotFoundError, ConnectionRefusedError, socket.timeout):
            if time.monotonic() >= deadline: raise
            time.sleep(.02)

def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".build/checks/swift-core")
    with tempfile.TemporaryDirectory(prefix="ff.", dir="/tmp") as directory:
        path = os.path.join(directory, "c.sock")
        # Every core started below inherits an isolated settings directory, so no
        # lifecycle check can read, create, or lock the real settings file.
        os.environ["FF_CONFIG_DIRECTORY"] = os.path.join(directory, "settings")
        processes = []
        try:
            # Unsafe lock objects must fail closed.
            os.symlink("missing", path + ".lock")
            bad = subprocess.run([binary, path], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            assert bad.returncode == 1
            os.unlink(path + ".lock")
            open(path + ".lock", "w").close(); os.chmod(path + ".lock", 0o666)
            bad = subprocess.run([binary, path], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            assert bad.returncode == 1
            os.unlink(path + ".lock")

            core = subprocess.Popen([binary, path], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            processes.append(core); first = wait_request(path)
            assert first[6] == 1 and len(first) == SIZE
            abandoned = socket.socket(socket.AF_UNIX); abandoned.connect(path); abandoned.sendall(b"\x01"); abandoned.close()
            slow = socket.socket(socket.AF_UNIX); slow.connect(path); slow.sendall(b"\x01\0")
            # A half-open client must not delay another connection's status.
            start = time.monotonic()
            assert request(path, STATUS)[6] == 1
            assert time.monotonic() - start < .5, "slow client blocked independent status request"
            time.sleep(1.1); slow.close()
            assert request(path, STATUS)[6] == 1

            # Saturation is intentionally bounded: excess same-user connections
            # may be rejected, but draining them must restore normal service.
            stalled = []
            rejected = 0
            try:
                for _ in range(16):
                    client = socket.socket(socket.AF_UNIX)
                    client.settimeout(.5)
                    try:
                        client.connect(path)
                        client.sendall(b"\x01")
                        stalled.append(client)
                    except OSError:
                        rejected += 1
                        client.close()
                    time.sleep(.01)
                for client in select.select(stalled, [], [], .2)[0]:
                    try:
                        rejected += client.recv(SIZE) == b""
                    except OSError:
                        rejected += 1
                assert rejected > 0, "connection overload did not enforce its bound"
            finally:
                for client in stalled: client.close()
            deadline = time.monotonic() + 4
            while True:
                try:
                    assert request(path, STATUS)[6] == 1
                    break
                except (OSError, RuntimeError):
                    if time.monotonic() >= deadline: raise
                    time.sleep(.05)
            assert core.poll() is None, "connection overload terminated the core"

            duplicate = subprocess.run([binary, path], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            assert duplicate.returncode == 1
            assert request(path, STOP)[11] == 1
            assert core.wait(timeout=3) == 0
            assert not os.path.exists(path)

            # Signals arriving while initialization blocks are buffered, not lost.
            for termination in (signal.SIGTERM, signal.SIGINT):
                starting = subprocess.Popen(
                    [binary, path], stderr=subprocess.PIPE,
                    env={**os.environ, "FF_TEST_SLOW_START": "1"})
                processes.append(starting)
                assert select.select([starting.stderr], [], [], 3)[0], "startup fixture not ready"
                assert starting.stderr.readline() == b"initializing\n"
                starting.send_signal(termination)
                assert starting.wait(timeout=4) == 0, "startup signal did not stop gracefully"
                assert not os.path.exists(path)

            launcher = subprocess.run([binary, path, "--daemon"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            assert launcher.returncode == 0
            enabled = wait_request(path, ENABLE)
            first_temp = struct.unpack_from("<d", enabled, 272)[0]
            assert enabled[4] == 1
            assert request(path, HIDDEN)[4] == 1
            time.sleep(12)
            later = request(path, STATUS)
            assert struct.unpack_from("<d", later, 272)[0] > first_temp
            # Reconnects work and termination signals perform the same safe stop path.
            assert request(path, STATUS)[0:4] == struct.pack("<I", PROTOCOL)
            os.kill(_lock_owner(path + ".lock"), signal.SIGTERM)
            deadline = time.monotonic() + 4
            while os.path.exists(path) and time.monotonic() < deadline: time.sleep(.02)
            assert not os.path.exists(path)
        finally:
            # The detached process is not in `processes`; stop it through this
            # test's private socket before removing the lock/socket directory.
            if os.path.exists(path):
                try: request(path, STOP)
                except (OSError, RuntimeError): pass
                deadline = time.monotonic() + 4
                while os.path.exists(path) and time.monotonic() < deadline: time.sleep(.02)
            for process in processes:
                if process.poll() is None:
                    process.terminate()
                    try: process.wait(timeout=2)
                    except subprocess.TimeoutExpired: process.kill(); process.wait()
            for leaf in (path, path + ".lock"):
                try: os.unlink(leaf)
                except FileNotFoundError: pass
    cli_checks(binary)
    print("CoreIntegrationTests: passed")


def cli(binary, socket, *arguments, config=None):
    """Run one CLI command against an explicit fixture socket and settings directory."""
    environment = {**os.environ}
    if config:
        environment["FF_CONFIG_DIRECTORY"] = config
    done = subprocess.run([binary, socket, *arguments], capture_output=True, text=True, env=environment)
    return done.returncode, done.stdout, done.stderr


def cli_checks(binary):
    """Offline and live command-line checks. No real preferences, permission, or
    power writes: the fixture binary forbids them at compile time, and the
    settings file is redirected into a temporary directory."""
    with tempfile.TemporaryDirectory(prefix="ff-cli.", dir="/tmp") as directory:
        socket_path = os.path.join(directory, "c.sock")
        config = os.path.join(directory, "settings")
        settings = os.path.join(config, "config.json")
        run = lambda *a: cli(binary, socket_path, *a, config=config)

        # A fixture build given no isolated directory has no settings file at all.
        # It must refuse rather than fall through to the real one.
        bare = {k: v for k, v in os.environ.items() if k != "FF_CONFIG_DIRECTORY"}
        done = subprocess.run([binary, socket_path, "config", "path"], capture_output=True, text=True, env=bare)
        assert done.returncode == 1 and "FF_CONFIG_DIRECTORY" in done.stderr, done.stderr

        # Help and usage.
        code, out, _ = run("--help")
        assert code == 0 and "config reload" in out and "config.json" in out, out
        assert "Values are rejected, not clamped" in out and "--daemon" in out, out
        assert run("--version")[0] == 0
        assert run("bogus")[0] == 2, "an unknown command must be a usage error"
        assert run("status", "extra")[0] == 2
        assert run("config")[0] == 2 and run("config", "set", "start-celsius")[0] == 2

        # Offline: status must not start anything.
        code, out, _ = run("status")
        assert code == 0 and "not running" in out, out
        assert not os.path.exists(socket_path), "status started a core"
        assert not os.path.exists(settings), "a read-only command created the settings file"
        code, out, _ = run("config", "path")
        assert code == 0 and out.strip() == settings, out
        code, out, _ = run("config", "show")
        assert code == 0 and "not created yet" in out and "not running" in out, out
        assert run("pause")[0] == 0 and run("stop")[0] == 0, "offline pause/stop are reported, not failures"
        assert not os.path.exists(socket_path), "an offline pause or stop started a core"

        # Offline writes.
        assert run("config", "set", "start-celsius", "85")[0] == 0
        assert json.loads(open(settings).read())["start-celsius"] == 85
        assert run("config", "set", "minimum-hold-seconds", "300")[0] == 0
        stored = json.loads(open(settings).read())
        assert stored == {"version": 1, "start-celsius": 85, "recovery-celsius": 70,
                          "minimum-hold-seconds": 300}, stored

        # Rejected values keep the file exactly as it was.
        before = open(settings).read()
        for arguments, expected in [
            (("config", "set", "start-celsius", "95"), 1),
            (("config", "set", "minimum-hold-seconds", "30"), 1),
            (("config", "set", "recovery-celsius", "84"), 1),
            (("config", "set", "start-celsius", "hot"), 2),
            (("config", "set", "hysteresis", "5"), 2),
        ]:
            code, _, err = run(*arguments)
            assert code == expected, f"{arguments} exited {code}, expected {expected}"
            assert err.strip(), f"{arguments} failed without saying why"
        assert open(settings).read() == before, "a rejected value modified the settings file"

        report = json.loads(run("config", "show", "--json")[1])
        assert report["running"] is False and report["file"]["start-celsius"] == 85, report
        assert report["effective"] == report["file"] and report["defaults"]["start-celsius"] == 80, report

        # Live: enable starts the core, which reads the file it was configured with.
        code, out, err = run("enable")
        assert code == 0, out + err
        try:
            wait_request(socket_path)
            state = json.loads(run("status", "--json")[1])
            assert state["running"] and state["automation_enabled"], state
            assert state["settings"] == {"start-celsius": 85, "recovery-celsius": 70,
                                         "minimum-hold-seconds": 300}, state
            assert state["settings_present"] and not state["settings_notice"], state

            # A live change applies without restarting, and without re-enabling.
            assert run("config", "set", "recovery-celsius", "65")[0] == 0
            state = json.loads(run("status", "--json")[1])
            assert state["settings"]["recovery-celsius"] == 65, state
            assert state["automation_enabled"], "changing a setting altered automation"

            # A hand edit needs the explicit reload; there is no watcher.
            with open(settings, "w") as handle:
                json.dump({"version": 1, "start-celsius": 78, "recovery-celsius": 65,
                           "minimum-hold-seconds": 120}, handle)
            assert json.loads(run("status", "--json")[1])["settings"]["start-celsius"] == 85
            assert run("config", "reload")[0] == 0
            assert json.loads(run("status", "--json")[1])["settings"]["start-celsius"] == 78

            # A broken hand edit is a notice: the core keeps the settings it has
            # and stays enabled.
            with open(settings, "w") as handle:
                handle.write("{ not json")
            code, _, err = run("config", "reload")
            assert code == 1 and "valid JSON" in err, err
            state = json.loads(run("status", "--json")[1])
            assert state["settings"]["start-celsius"] == 78, state
            assert state["automation_enabled"], "a bad settings file paused automation"
            assert "valid JSON" in state["settings_notice"], state
            code, out, err = run("config", "show")
            assert code == 1 and "Settings notice" in out, out + err

            # Writing over a broken file is refused rather than silently replacing it.
            assert run("config", "set", "start-celsius", "80")[0] == 1
            assert open(settings).read() == "{ not json"
            # Reset is the deliberate exception: it repairs the broken file in
            # place, and the running core picks the repaired settings up.
            code, out, err = run("config", "reset")
            assert code == 0, out + err
            assert json.loads(open(settings).read())["start-celsius"] == 80
            assert json.loads(run("status", "--json")[1])["settings"]["start-celsius"] == 80

            code, out, _ = run("pause")
            assert code == 0 and "paused" in out, out
            assert not json.loads(run("status", "--json")[1])["automation_enabled"]
        finally:
            code, out, _ = run("stop")
            assert code == 0, out
        for _ in range(200):
            if not os.path.exists(socket_path):
                break
            time.sleep(.02)
        assert not os.path.exists(socket_path), "stop left the core running"
        assert "not running" in run("status")[1]

        stale_protocol_check(binary, directory, config)
        unreachable_core_checks(binary, directory, config)


def unreachable_core_checks(binary, directory, config):
    """A socket nobody answers is not the same as no core at all. Only a definite
    absence of a listener may be reported as 'not running'."""
    # Bound but never listening: connect fails with ECONNREFUSED, which proves
    # nothing is there. Reporting it plainly and exiting 0 is correct.
    stale = os.path.join(directory, "stale.listener")
    holder = socket.socket(socket.AF_UNIX)
    holder.bind(stale)
    code, out, err = cli(binary, stale, "status", config=config)
    assert code == 0 and "not running" in out, (code, out, err)
    code, out, err = cli(binary, stale, "stop", config=config)
    assert code == 0 and "Nothing to stop" in out, (code, out, err)
    holder.close()
    os.unlink(stale)

    # Accepted, then dropped without an answer. A core may well be running and
    # holding Low Power Mode, so this must fail loudly rather than report a stop
    # that never happened.
    silent = os.path.join(directory, "silent.sock")
    server = socket.socket(socket.AF_UNIX)
    server.bind(silent)
    server.listen(2)

    def serve():
        for _ in range(2):
            connection, _ = server.accept()
            connection.recv(4)
            connection.close()

    worker = threading.Thread(target=serve, daemon=True)
    worker.start()
    code, out, err = cli(binary, silent, "status", config=config)
    assert code == 1 and "Cannot connect" in err, (code, out, err)
    code, out, err = cli(binary, silent, "stop", config=config)
    assert code == 1 and "not running" not in out and "Stopped" not in out, (code, out, err)
    worker.join(5)
    server.close()
    os.unlink(silent)


def stale_protocol_check(binary, directory, config):
    """A core speaking protocol 1 must produce the upgrade instruction rather than
    a receive timeout or a misread of the appended settings."""
    path = os.path.join(directory, "stale.sock")
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen(1)

    def serve():
        connection, _ = server.accept()
        connection.recv(4)
        connection.sendall(struct.pack("<I", 1) + bytes(956))
        connection.close()

    worker = threading.Thread(target=serve, daemon=True)
    worker.start()
    code, out, err = cli(binary, path, "status", config=config)
    worker.join(5)
    server.close()
    os.unlink(path)
    assert code == 1, f"a stale core was accepted: {out}"
    assert "Reopen a matching version" in err and "Stop cooling & quit" in err, err

def _lock_owner(lock_path):
    output = subprocess.check_output(["/usr/sbin/lsof", "-t", lock_path], text=True)
    return int(output.splitlines()[0])

if __name__ == "__main__":
    main()
