#!/usr/bin/env python3
"""Hardware-independent lifecycle checks for the CORE_TESTING Swift core.

The core is concurrent, so these also cover independent connections and
termination signals delivered during a blocked initialization.
"""
import os
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

SIZE = 960
STATUS, VISIBLE, HIDDEN, ENABLE, PAUSE, STOP = range(1, 7)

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
    assert len(data) == SIZE and struct.unpack_from("<I", data, 0)[0] == 1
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
            assert request(path, STATUS)[0:4] == struct.pack("<I", 1)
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
    print("CoreIntegrationTests: passed")

def _lock_owner(lock_path):
    output = subprocess.check_output(["/usr/sbin/lsof", "-t", lock_path], text=True)
    return int(output.splitlines()[0])

if __name__ == "__main__":
    main()
