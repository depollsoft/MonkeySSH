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

    On Windows they share a job object, which also ends them when the harness itself is stopped. Elsewhere they are found
    by the box's variable in their environment."""

    def __init__(self, box: Path) -> None:
        self._mark = f'AGENT_EVAL_BOX={box}'
        self._job = _new_job() if WINDOWS else None

    def start(self, args: list[str], **options: object) -> subprocess.Popen:
        if not WINDOWS:
            return subprocess.Popen(args, **options)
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
        for _ in range(5):  # One that is just starting another can be a step ahead.
            left = [int(line.split(None, 1)[0]) for line in subprocess.run(
                ['ps', 'axeww', '-o', 'pid=,command='], capture_output=True, text=True, errors='replace', check=False,
            ).stdout.splitlines() if f'{line} '.count(f' {self._mark} ')]
            for pid in left:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if not left:
                break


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
