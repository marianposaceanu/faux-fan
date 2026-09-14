#!/usr/bin/env python3
"""Temporary CPU contention for tests, never for footprint measurements.

Workers have independent deadlines even if the supervisor is killed. Normal
exit, errors, Ctrl-C and SIGTERM all terminate and reap exactly our children.
"""
import argparse
import math
import signal
import subprocess
import sys
import time
from pathlib import Path


def load(workers, seconds):
    children = []
    try:
        for _ in range(workers):
            children.append(subprocess.Popen(
                [sys.executable, str(Path(__file__).resolve()), '--worker', str(seconds)],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL))
        print('CPU-load worker PIDs:', *(p.pid for p in children), flush=True)
        for child in children:
            if child.wait(timeout=seconds + 5) != 0:
                raise RuntimeError('CPU-load worker failed')
    finally:
        # Prevent a second interrupt from interrupting cleanup itself.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        for child in children:
            if child.poll() is None:
                child.terminate()
        for child in children:
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        assert all(child.poll() is not None for child in children)
        print('All CPU-load workers exited and were reaped.', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workers', type=int, default=1)
    parser.add_argument('--seconds', type=float, default=30)
    parser.add_argument('--worker', type=float, help=argparse.SUPPRESS)
    args = parser.parse_args()
    seconds = args.worker if args.worker is not None else args.seconds
    if not math.isfinite(seconds) or not 0 < seconds <= 300:
        parser.error('duration must be greater than zero and at most 300 seconds')
    if not 1 <= args.workers <= 32:
        parser.error('--workers must be between 1 and 32')
    if args.worker is not None:
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            sum(i * i for i in range(1000))
        return

    def interrupt(signum, frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    try:
        load(args.workers, seconds)
    except KeyboardInterrupt:
        sys.exit(130)


if __name__ == '__main__':
    main()
