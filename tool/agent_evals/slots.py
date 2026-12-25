"""Lets the agents of several runs take turns with tests and builds, so that they don't starve the machine or each other.

`shims/guard.py` asks before a heavy command by writing `<id>.want` and waits for `<id>.go`. The time spent waiting does not
count as the agent's. A slot is an operating system file lock, so other programs can share the same ones
(`AGENT_EVALS_SLOTS` names their folder) and a harness that is killed holds none.
"""

from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
import os
from pathlib import Path
import threading
import time
from typing import BinaryIO

from box import default_root

if os.name == 'nt':
    import msvcrt
else:
    import fcntl

COUNT = 2  # Set by run.py --heavy.


def take() -> BinaryIO | None:
    """A free slot, or None. Closing the file gives it back."""
    folder = Path(os.environ.get('AGENT_EVALS_SLOTS') or default_root() / 'slots')
    folder.mkdir(parents=True, exist_ok=True)
    return next((file for number in range(1, COUNT + 1) if (file := _try_lock(folder / f'slot-{number}.lock'))), None)


@contextmanager
def slot() -> Iterator[None]:
    """For the tests that graders run."""
    while not (file := take()):
        time.sleep(1)
    with file:
        yield


@contextmanager
def only_one(path: Path) -> Iterator[None]:
    """Waits while another harness holds this file."""
    while not (file := _try_lock(path)):
        time.sleep(1)
    with file:
        yield


def _try_lock(path: Path) -> BinaryIO | None:
    file = open(path, 'a+b')
    try:
        file.seek(0)
        if os.name == 'nt':
            msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return file
    except OSError:
        file.close()
        return None


class Gate:
    """Hands slots to one run and ends the run when its own time is up."""

    def __init__(self, folder: Path, timeout: float, on_timeout: Callable[[], None]) -> None:
        folder.mkdir(exist_ok=True)
        self.folder, self.timeout, self.on_timeout = folder, timeout, on_timeout
        self.waited, self.timed_out = 0.0, False
        self._held: dict[str, BinaryIO] = {}
        self._asked: dict[str, float] = {}
        self._over: set[str] = set()
        self._end = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def finished(self, call: str) -> None:
        """The tool call has its result."""
        self._over.add(call)

    def close(self) -> None:
        self._end.set()
        self._thread.join()
        for file in self._held.values():
            file.close()

    def _run(self) -> None:
        started = last = time.monotonic()
        tried = 0.0
        while not self._end.wait(0.3):
            now = time.monotonic()
            (self.folder / 'alive').touch()
            for call in [call for call in self._held if call in self._over]:
                self._held.pop(call).close()
            for request in self.folder.glob('*.want'):
                if request.stem not in self._over and request.stem not in self._held:
                    self._asked.setdefault(request.stem, now)
            waiting = [call for call in self._asked if call not in self._over]
            # A run that holds one slot doesn't get a second, or its parallel calls would shut the others out.
            if waiting and not self._held:
                # Once a second, so that programs that share the slots have the same chance.
                file = take() if now - tried >= 1 else None
                tried = now if now - tried >= 1 else tried
                if file:
                    self._held[waiting[0]] = file
                    del self._asked[waiting[0]]
                    (self.folder / f'{waiting[0]}.go').touch()
                else:
                    self.waited += now - last
            last = now
            if now - started - self.waited > self.timeout and not self.timed_out:
                self.timed_out = True
                self.on_timeout()
