"""Small shared helpers: tool discovery, subprocess calls, atomic JSON, hashing."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Sequence

from harness import ROOT

CLI_CMD = "run.bat" if os.name == "nt" else "./run.sh"
SETUP_CMD = "setup.bat" if os.name == "nt" else "./setup.sh"


class ExternalToolError(RuntimeError):
    """Raised when FFmpeg/FFprobe (or another external tool) returns a non-zero exit code."""


def project_path(path: str | Path) -> Path:
    """Resolve a configured path against the harness root, independent of the caller's cwd."""
    candidate = Path(path).expanduser()
    return candidate if candidate.is_absolute() else ROOT / candidate


# Project-local tool folders, searched before PATH. setup.sh / setup.ps1 puts tools in .tools/.
LOCAL_TOOL_DIRS = (
    ".tools/conda/Library/bin",
    ".tools/conda/bin",
    ".tools/conda/Scripts",
    ".tools/ffmpeg/bin",
    ".tools/ffmpeg",
    ".tools/bin",
)


def _is_windows() -> bool:
    return os.name == "nt"


def _is_executable(path: Path) -> bool:
    return path.is_file() and (_is_windows() or os.access(path, os.X_OK))


def executable(name: str, env_name: str | None = None) -> str:
    """Find an executable: explicit environment override, project-local tools, then PATH."""
    if env_name and os.environ.get(env_name):
        return os.environ[env_name]
    win = _is_windows()
    suffixes = ("", ".exe", ".cmd", ".bat") if win and not os.path.splitext(name)[1] else ("",)
    if os.path.isabs(name) or (win and len(name) >= 2 and name[1] == ":"):
        for ext in suffixes:
            candidate = Path(f"{name}{ext}")
            if _is_executable(candidate):
                return str(candidate)
    else:
        for folder in LOCAL_TOOL_DIRS:
            for ext in suffixes:
                candidate = ROOT / folder / f"{name}{ext}"
                if _is_executable(candidate):
                    return str(candidate)
    found = shutil.which(name)
    if found:
        return found
    hint = f" or set {env_name}" if env_name else ""
    raise FileNotFoundError(f"{name} not found. Run {SETUP_CMD} (installs FFmpeg into .tools/){hint}.")


def ffmpeg_filter_path(path: str | Path) -> str:
    """Escape a filesystem path for FFmpeg filter options (ass=filename, drawtext=fontfile)."""
    return Path(path).resolve().as_posix().replace("'", r"\\'").replace(":", r"\:")


def file_lock(handle, *, blocking: bool = True) -> bool:
    """Acquire an exclusive lock on an open file handle (POSIX fcntl or Windows msvcrt)."""
    if os.name == "nt":
        import msvcrt
        handle.seek(0, os.SEEK_END)
        if handle.tell() == 0:
            handle.write(b"\0" if "b" in getattr(handle, "mode", "") else "\0")
            handle.flush()
        while True:
            handle.seek(0)
            try:
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                return True
            except OSError:
                if not blocking:
                    return False
                time.sleep(0.05)
    import fcntl
    flags = fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB)
    try:
        fcntl.flock(handle, flags)
        return True
    except BlockingIOError:
        if not blocking:
            return False
        raise


def file_unlock(handle) -> None:
    """Release an exclusive lock previously acquired with file_lock()."""
    if os.name == "nt":
        import msvcrt
        handle.seek(0)
        try:
            msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
        except OSError:
            pass
        return
    import fcntl
    fcntl.flock(handle, fcntl.LOCK_UN)


def pid_alive(pid: Any) -> bool:
    """Return True while the process with OS pid is alive."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    if os.name == "nt":
        import ctypes
        kernel32 = ctypes.windll.kernel32
        handle = kernel32.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
        if not handle:
            return False
        try:
            code = ctypes.c_ulong()
            return bool(kernel32.GetExitCodeProcess(handle, ctypes.byref(code)) and code.value == 259)
        finally:
            kernel32.CloseHandle(handle)
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def ffmpeg() -> str:
    return executable("ffmpeg", "FFMPEG_BINARY")


def ffprobe() -> str:
    return executable("ffprobe", "FFPROBE_BINARY")


def run_command(command: Sequence[str | os.PathLike], *, capture_output: bool = True,
                timeout: float | None = None) -> subprocess.CompletedProcess[str]:
    """Run an external command without a shell and surface stderr on failure."""
    result = subprocess.run(
        [str(part) for part in command], check=False, text=True, encoding="utf-8", errors="replace",
        stdout=subprocess.PIPE if capture_output else None,
        stderr=subprocess.PIPE if capture_output else None, timeout=timeout,
    )
    if result.returncode:
        detail = (result.stderr or result.stdout or "").strip()
        raise ExternalToolError(f"Command failed ({result.returncode}): {' '.join(map(str, command))}\n{detail[-4000:]}")
    return result


def ensure_parent(path: str | Path) -> Path:
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    return target


def write_json(path: str | Path, value: Any) -> Path:
    """Write JSON atomically (temp file + rename), so readers never see half a file."""
    target = ensure_parent(path)
    temporary = target.with_name(f".{target.name}.{os.getpid()}.tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2, default=str), encoding="utf-8")
    temporary.replace(target)
    return target


def read_json(path: str | Path, default: Any = None) -> Any:
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def sha256_file(path: str | Path) -> str:
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def format_seconds(seconds: float | None) -> str:
    if seconds is None:
        return "-"
    total = int(round(seconds))
    hours, rest = divmod(total, 3600)
    minutes, secs = divmod(rest, 60)
    return f"{hours}:{minutes:02d}:{secs:02d}" if hours else f"{minutes}:{secs:02d}"
