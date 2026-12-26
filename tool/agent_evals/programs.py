"""Ends everything a run started, however deep, and whatever it was started from."""

from __future__ import annotations

import ctypes
import os
from pathlib import Path
import signal
import subprocess

WINDOWS = os.name == 'nt'
CREATE_SUSPENDED = 0x4


class Programs:
    """The agent of one box and all programs under it.

    On Windows they share a job object, which also ends them when the harness itself is stopped. On POSIX each launch has its own
    process group."""

    def __init__(self, box: Path) -> None:
        self._groups: set[int] = set()
        self._job = _new_job() if WINDOWS else None

    def start(self, args: list[str], **options: object) -> subprocess.Popen:
        if not WINDOWS:
            process = subprocess.Popen(args, start_new_session=True, **options)
            self._groups.add(process.pid)
            return process
        # Only what is started from inside the job belongs to it, so the program may not run before it is there.
        process = subprocess.Popen(args, creationflags=CREATE_SUSPENDED, **options)
        handle = ctypes.c_void_p(int(process._handle))
        if not _kernel().AssignProcessToJobObject(ctypes.c_void_p(self._job), handle) or ctypes.WinDLL('ntdll').NtResumeProcess(handle):
            process.kill()
            raise ctypes.WinError(ctypes.get_last_error())
        return process

    def stop(self) -> None:
        if WINDOWS:
            _kernel().TerminateJobObject(ctypes.c_void_p(self._job), 1)
            return
        for group in self._groups.copy():
            try:
                os.killpg(group, signal.SIGKILL)
            except ProcessLookupError:
                pass
            self._groups.discard(group)

    def close(self) -> None:
        self.stop()
        if WINDOWS and self._job:
            _kernel().CloseHandle(ctypes.c_void_p(self._job))
            self._job = None


def _kernel() -> ctypes.CDLL:
    return ctypes.WinDLL('kernel32', use_last_error=True)


def _new_job() -> int:
    create = _kernel().CreateJobObjectW
    create.restype = ctypes.c_void_p
    job = create(None, None)
    # JOBOBJECT_EXTENDED_LIMIT_INFORMATION with nothing set but JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE.
    limits = (ctypes.c_uint32 * (36 if ctypes.sizeof(ctypes.c_void_p) == 8 else 28))()
    limits[4] = 0x2000
    if not job or not _kernel().SetInformationJobObject(ctypes.c_void_p(job), 9, limits, ctypes.sizeof(limits)):
        raise ctypes.WinError(ctypes.get_last_error())
    return job
