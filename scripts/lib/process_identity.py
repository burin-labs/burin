"""Kernel process birth identity shared by owned process lifecycles."""

import ctypes
import errno
import os
from pathlib import Path
import struct
import sys
import uuid


# Darwin LP64 struct kinfo_proc (sys/sysctl.h) offsets. sysctl KERN_PROC_PID reads
# any user's process, unlike proc_pidinfo, which refuses a recycled root-owned PID.
KINFO_PROC_SIZE = 648
KP_STARTTIME = 0  # kp_proc.p_starttime: int64 sec, int32 usec
KP_FLAG = 32  # kp_proc.p_flag
KP_STAT = 36  # kp_proc.p_stat
P_WEXIT = 0x2000  # sys/proc.h: the process is tearing down and takes no more signals
KP_PID = 40  # kp_proc.p_pid
KP_UID = 420  # kp_eproc.e_ucred.cr_uid (effective)
KP_PPID = 560  # kp_eproc.e_ppid


def identity(pid):
    if sys.platform == "linux":
        try:
            # Pin one proc directory so PID reuse cannot mix two processes'
            # status and birth records. Its inode owner is not the task UID:
            # Linux changes proc ownership with dumpability and during exit.
            directory = os.open(f"/proc/{pid}", os.O_RDONLY | os.O_DIRECTORY)
            try:
                stat = read_proc_file(directory, "stat")
                status = read_proc_file(directory, "status")
            finally:
                os.close(directory)
        except (FileNotFoundError, ProcessLookupError):
            return None
        uid = next(int(line.split()[2]) for line in status.splitlines() if line.startswith("Uid:"))
        fields = stat.rsplit(")", 1)[1].split()
        boot = uuid.UUID(Path("/proc/sys/kernel/random/boot_id").read_text().strip())
        return {"pid": pid, "ppid": int(fields[1]), "uid": uid,
                "birth": [int(fields[19]), 0], "boot": str(boot),
                "status": 5 if fields[0] == "Z" else 4 if fields[0] in ("T", "t") else 2,
                "exiting": fields[0] in ("X", "x")}
    if sys.platform != "darwin":
        raise OSError("kernel process identity requires macOS or Linux")
    libc = ctypes.CDLL(None, use_errno=True)
    mib = (ctypes.c_int * 4)(1, 14, 1, pid)  # CTL_KERN, KERN_PROC, KERN_PROC_PID
    buffer = ctypes.create_string_buffer(KINFO_PROC_SIZE)
    size = ctypes.c_size_t(KINFO_PROC_SIZE)
    if libc.sysctl(mib, 4, buffer, ctypes.byref(size), None, 0) != 0:
        raise OSError(ctypes.get_errno(), f"cannot measure process {pid}")
    if size.value == 0:
        return None
    if size.value != KINFO_PROC_SIZE:
        raise OSError(errno.EIO, f"cannot measure process {pid}: {size.value} bytes")
    raw = buffer.raw
    start_sec, start_usec = struct.unpack_from("<qi", raw, KP_STARTTIME)
    measured = struct.unpack_from("<i", raw, KP_PID)[0]
    if measured != pid:
        raise OSError(errno.EIO, f"cannot measure process {pid}: kernel returned {measured}")
    return {"pid": measured, "ppid": struct.unpack_from("<i", raw, KP_PPID)[0],
            "uid": struct.unpack_from("<I", raw, KP_UID)[0],
            "birth": [start_sec, start_usec], "status": raw[KP_STAT],
            "exiting": bool(struct.unpack_from("<i", raw, KP_FLAG)[0] & P_WEXIT)}


def read_proc_file(directory, name):
    with os.fdopen(os.open(name, os.O_RDONLY, dir_fd=directory)) as source:
        return source.read()


def same_process(expected, current):
    return current is not None and current.get("boot") == expected.get("boot") and all(
        current[key] == expected[key] for key in ("pid", "uid", "birth"))


def recorded_process_state(expected, current):
    """A later birth proves exit; an ambiguous identity change proves nothing."""
    if current is None:
        return "gone"
    if same_process(expected, current):
        return "gone" if current["status"] == 5 else "live"
    if (current.get("boot") == expected.get("boot")
            and tuple(current["birth"]) > tuple(expected["birth"])):
        return "gone"
    return "unmeasured"
