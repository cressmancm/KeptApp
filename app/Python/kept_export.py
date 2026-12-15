"""Runs osxphotos so that nothing it does in the backup folder follows a link.

    python3 -I -B kept_export.py <backup folder> <osxphotos arguments...>

Kept's own work in the backup folder never follows a link (NoFollow.swift),
but osxphotos' does: it makes the date folders and copies each photo by path.
Anyone who can write to the share can plant a link there, say a "2026" folder
that's really a link to a folder on this Mac, which the Mac resolves locally.
The export then put photos in that folder, and with --update overwrote what
was there (production review S3, 2026-10-13). Checking the backup folder for
links before the export takes too long on a share of any size (over ten
minutes for this Mac's backup, 2026-10-14), and a link planted after the
check would be missed anyway.

So every write osxphotos makes in the backup folder is checked as it's made:

- Its own file operations (osxphotos' FileUtil: copy, makedirs, rename,
  unlink, rmdir, utime) and its sidecar writes are replaced with ones that
  open each folder from the backup folder down with O_NOFOLLOW and act
  relative to the folder they opened. A link swapped in at any moment has
  nothing to redirect.
- Anything else Python does in the backup folder is checked by an audit hook
  just before it happens. That is a check and then the act, so a link swapped
  in between them isn't caught.

A link is refused, never followed, and never removed: osxphotos records the
error, carries on with the rest, and this exits with LINK_REFUSED, which Kept
reports. Copies Kept doesn't make itself, the cleanup command's, go through
Kept's own helper, which refuses links too.

The backup folder must be given by its real path, as Kept stores it
(Destination.from): it is opened by path for each operation and must still be
that same folder.

    python3 -I -B kept_export.py <backup folder> --spot-check <export.db> <library> <count> <seconds>

checks that a random sample of files already in the backup still match their
originals, reading them the same way (spot_check).
"""

import builtins
import ctypes
import errno
import fcntl
import os
import pathlib
import runpy
import shutil
import stat
import struct
import sys
import threading
import time
import unicodedata

# Kept reads this exit status as "a link in the backup folder was refused".
LINK_REFUSED = 75

_state = threading.local()
_refused = set()
_refused_lock = threading.Lock()
_root = ""
_root_key = []


class LinkRefused(OSError):
    """A link in the backup folder, where a folder or file should be.

    ELOOP, not a PermissionError: osxphotos retries those, and a link is
    still a link a second later."""

    def __init__(self, shown):
        super().__init__(errno.ELOOP, f"Kept won't follow a link in the backup folder: {shown}")
        with _refused_lock:
            first = shown not in _refused
            _refused.add(shown)
        if first:
            print(f"Kept: {shown} in the backup folder is a link. Not following it.",
                  file=sys.stderr, flush=True)


class _Ours:
    """While Kept's own code acts: the audit hook leaves it alone."""

    def __enter__(self):
        self.outer = getattr(_state, "ours", False)
        _state.ours = True

    def __exit__(self, *_):
        _state.ours = self.outer


def _key(part):
    # A Mac's disks and shares usually ignore case, and names may arrive in
    # either Unicode form.
    return unicodedata.normalize("NFD", part).casefold()


def _parts(path):
    parts = [part for part in path.split("/") if part not in ("", ".")]
    # The system's own /tmp, /var and /etc are links into /private.
    if parts and parts[0] in ("tmp", "var", "etc"):
        parts.insert(0, "private")
    return parts


def _inside(path):
    """The names below the backup folder that `path` goes through, or None
    when it isn't in the backup folder. [] is the backup folder itself."""
    if isinstance(path, int) or path is None:
        return None
    try:
        path = os.fsdecode(os.fspath(path))
    except TypeError:
        return None
    if not path.startswith("/"):
        path = os.path.join(os.getcwd(), path)
    parts = _parts(path)
    if len(parts) < len(_root_key) or [_key(p) for p in parts[: len(_root_key)]] != _root_key:
        return None
    below = parts[len(_root_key):]
    if ".." in below:
        # Climbing out through whatever a folder below really is.
        raise LinkRefused("/".join(below))
    return below


def _open_root():
    descriptor = os.open(_root, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        real = fcntl.fcntl(descriptor, fcntl.F_GETPATH, bytes(1024)).split(b"\0", 1)[0]
        if [_key(p) for p in _parts(os.fsdecode(real))] != _root_key:
            raise LinkRefused(".")
    except BaseException:
        os.close(descriptor)
        raise
    return descriptor


def _open_folders(names, creating=False, mode=0o777):
    """Opens the backup folder, then each of `names` inside the one before,
    never through a link. Returns a descriptor the caller closes."""
    with _Ours():
        current = _open_root()
        try:
            for depth, name in enumerate(names):
                if creating:
                    try:
                        os.mkdir(name, mode, dir_fd=current)
                    except FileExistsError:
                        pass
                try:
                    following = os.open(
                        name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                        dir_fd=current)
                except OSError as error:
                    if _is_link(name, current):
                        raise LinkRefused("/".join(names[: depth + 1])) from error
                    raise
                os.close(current)
                current = following
        except BaseException:
            os.close(current)
            raise
        return current


def _is_link(name, folder):
    try:
        return stat.S_ISLNK(os.stat(name, dir_fd=folder, follow_symlinks=False).st_mode)
    except OSError:
        return False


def _open_in(names, flags, mode=0o666):
    """Opens the file `names` leads to, never through a link, `names[-1]`
    included."""
    folder = _open_folders(names[:-1])
    try:
        with _Ours():
            try:
                return os.open(names[-1], flags | os.O_NOFOLLOW | os.O_CLOEXEC, mode, dir_fd=folder)
            except OSError as error:
                if _is_link(names[-1], folder):
                    raise LinkRefused("/".join(names)) from error
                raise
    finally:
        os.close(folder)


def _check(path):
    """For what Kept doesn't do itself: that nothing on the way to `path`, or
    `path` itself, is a link. Then it happens by path."""
    names = _inside(path)
    if not names:
        return
    folder = _open_folders(names[:-1])
    try:
        with _Ours():
            if _is_link(names[-1], folder):
                raise LinkRefused("/".join(names))
    finally:
        os.close(folder)


# MARK: - osxphotos' file operations, done relative to open folders


def _copy(original):
    def copy(cls, src, dest):
        names = _inside(dest)
        if names is None:
            return original(cls, src, dest)
        src = os.fspath(src)
        if names:
            folder = _open_folders(names[:-1])
            try:
                with _Ours():
                    try:
                        is_folder = stat.S_ISDIR(
                            os.stat(names[-1], dir_fd=folder, follow_symlinks=False).st_mode)
                    except FileNotFoundError:
                        is_folder = False
            finally:
                os.close(folder)
        else:
            is_folder = True
        if is_folder:
            names = names + [os.path.basename(src)]
        descriptor = _open_in(names, os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
        try:
            with open(src, "rb") as source, os.fdopen(descriptor, "wb", closefd=False) as target:
                shutil.copyfileobj(source, target, 1 << 20)
            # As shutil.copy does.
            original_file = os.stat(src)
            os.fchmod(descriptor, stat.S_IMODE(original_file.st_mode))
        finally:
            os.close(descriptor)
        # The copy keeps the original's modification date, as the copy this
        # replaces (NSFileManager's) did. osxphotos records the copy's size and
        # date the moment this returns, and --update copies again any file
        # whose date no longer matches. Left with the date of copying, a file
        # on a network share reads about 2 seconds later once the server has
        # closed it, so about half of a new backup was copied again every
        # night (measured 2026-11-21: 35,296 of 66,081 files). A date that was
        # set stays as set. Done after the close, on a new descriptor, so no
        # write still on its way to the server can move it.
        descriptor = _open_in(names, os.O_RDONLY)
        try:
            with _Ours():
                # As osxphotos does, for shares that otherwise lose the times.
                fcntl.fcntl(descriptor, fcntl.F_NOCACHE, 1)
                os.utime(descriptor, ns=(original_file.st_atime_ns, original_file.st_mtime_ns))
        finally:
            os.close(descriptor)
        return True

    return classmethod(copy)


def _makedirs(original):
    def makedirs(cls, name, mode=0o777, exist_ok=False):
        names = _inside(name)
        if names is None:
            return original(cls, name, mode=mode, exist_ok=exist_ok)
        if not names:
            if not exist_ok:
                raise FileExistsError(errno.EEXIST, "File exists", os.fspath(name))
            return
        parent = _open_folders(names[:-1], creating=True, mode=mode)
        try:
            with _Ours():
                try:
                    os.mkdir(names[-1], mode, dir_fd=parent)
                except FileExistsError:
                    if not exist_ok:
                        raise
            os.close(_open_folders(names))
        finally:
            os.close(parent)

    return classmethod(makedirs)


def _remove(original, remove):
    def act(cls, path):
        names = _inside(path)
        if names is None:
            return original(cls, path)
        if not names:
            raise PermissionError(errno.EPERM, "Not removing the backup folder", os.fspath(path))
        folder = _open_folders(names[:-1])
        try:
            with _Ours():
                remove(names[-1], dir_fd=folder)
        finally:
            os.close(folder)

    return classmethod(act)


def _rename(original):
    def rename(cls, src, dest):
        source, target = _inside(src), _inside(dest)
        if source is None and target is None:
            return original(cls, src, dest)
        if not source or not target:
            # One end outside the backup folder: by path, after a check.
            _check(src)
            _check(dest)
            with _Ours():
                os.rename(os.fspath(src), os.fspath(dest))
            return dest
        from_folder = _open_folders(source[:-1])
        try:
            to_folder = _open_folders(target[:-1])
            try:
                with _Ours():
                    os.rename(source[-1], target[-1], src_dir_fd=from_folder, dst_dir_fd=to_folder)
            finally:
                os.close(to_folder)
        finally:
            os.close(from_folder)
        return dest

    return classmethod(rename)


def _utime(original, set_file_dates, creation):
    def utime(cls, path, times):
        names = _inside(path)
        if not names:
            return original(cls, path, times)
        descriptor = _open_in(names, os.O_RDONLY)
        try:
            with _Ours():
                # As osxphotos does, for shares that otherwise lose the times.
                fcntl.fcntl(descriptor, fcntl.F_NOCACHE, 1)
                os.utime(descriptor, times)
        finally:
            os.close(descriptor)
        # The creation date is set by path, through Foundation: a check, then
        # the act.
        import datetime

        _check(path)
        set_file_dates(os.fspath(path), datetime.datetime.fromtimestamp(times[1]), creation)

    return classmethod(utime)


_MODES = {"r": os.O_RDONLY, "w": os.O_WRONLY | os.O_CREAT | os.O_TRUNC,
          "a": os.O_WRONLY | os.O_CREAT | os.O_APPEND, "x": os.O_WRONLY | os.O_CREAT | os.O_EXCL}


def _open(file, mode="r", *args, **kwargs):
    """open(), for modules that write sidecars into the backup folder."""
    names = _inside(file)
    if not names or "opener" in kwargs:
        return builtins.open(file, mode, *args, **kwargs)
    flags = _MODES[next(c for c in mode if c in _MODES)]
    if "+" in mode:
        flags = (flags & ~os.O_WRONLY) | os.O_RDWR
    descriptor = _open_in(names, flags)
    try:
        return builtins.open(descriptor, mode, *args, **kwargs)
    except BaseException:
        os.close(descriptor)
        raise


def _write_sidecar(original):
    def write(self, filename, sidecar_str):
        original(self, filename, sidecar_str)
        names = _inside(filename)
        if not names:
            return
        # The sidecar's date is set, as a copy's is (_copy). osxphotos records
        # the sidecar's size and date the moment this returns and writes the
        # sidecar again when the date no longer matches. Left to the share,
        # the date read 30 to 60 seconds later by the next night, so every
        # sidecar written since was written again each night (measured
        # 2026-12-08: the same 1,490 of them). Whole seconds, which every
        # share keeps.
        descriptor = _open_in(names, os.O_RDONLY)
        try:
            with _Ours():
                fcntl.fcntl(descriptor, fcntl.F_NOCACHE, 1)
                now = int(time.time()) * 1_000_000_000
                os.utime(descriptor, ns=(now, now))
        finally:
            os.close(descriptor)

    return write


# MARK: - Everything else


# Audit events that act on a path, and which of their arguments are paths.
_EVENTS = {
    "open": (0,),
    "os.mkdir": (0,), "os.rename": (0, 1), "os.remove": (0,), "os.rmdir": (0,),
    "os.utime": (0,), "os.chmod": (0,), "os.chown": (0,), "os.chflags": (0,),
    "os.lchflags": (0,), "os.link": (0, 1), "os.symlink": (1,), "os.truncate": (0,),
    "os.setxattr": (0,), "os.removexattr": (0,),
    "shutil.copyfile": (1,), "shutil.copystat": (1,), "shutil.copytree": (1,),
    "shutil.move": (0, 1), "shutil.rmtree": (0,),
}
# The events among those that can name a folder to act relative to. Only
# Kept's code here does that.
_DIR_FD = {"os.mkdir": 2, "os.rename": 2, "os.remove": 1, "os.rmdir": 1, "os.utime": 3,
           "os.chmod": 2, "os.chown": 3, "os.link": 2, "os.symlink": 2, "shutil.rmtree": 1}


def _audit(event, args):
    if event == "os.scandir":
        _reading(args[0] if args else None)
        return
    paths = _EVENTS.get(event)
    if paths is None or getattr(_state, "ours", False):
        return
    if event in _DIR_FD and len(args) > _DIR_FD[event] and args[_DIR_FD[event]] is not None:
        return
    for index in paths:
        if index < len(args):
            _check(args[index])


# MARK: - Progress through the cleanup

# What Kept prints when osxphotos starts reading the backup folder for files
# no longer in Photos, and then at most once a minute while it reads.
CLEANUP_STARTED = "Kept: checking the backup folder for deleted photos."
CLEANUP_REPORT_SECS = 60

_cleanup = None


class _Cleanup:
    def __init__(self):
        self.started = self.reported = time.monotonic()


def _reading(path):
    """Each folder read while osxphotos cleans up. The cleanup reads the
    whole backup folder, which takes minutes on a NAS (twenty, when it read
    it twice), and prints nothing until it finds a file to move. The
    stall watchdog can't tell that from a hang (2026-10-28). Printed only as
    the reading moves on, so a folder that never answers still goes quiet."""
    cleanup = _cleanup
    if cleanup is None or path is None or isinstance(path, int):
        return
    now = time.monotonic()
    if now - cleanup.reported < CLEANUP_REPORT_SECS:
        return
    folder = os.fsdecode(path)
    if not folder.startswith(_root):
        return
    cleanup.reported = now
    folder = folder[len(_root):].strip("/") or "the backup folder"
    minutes = int((now - cleanup.started) // 60)
    print(f"Kept: still checking for deleted photos, {minutes} min so far. Now reading {folder}.",
          flush=True)


# MARK: - Reading a folder in one request

# osxphotos lists each folder of the backup once and takes every file's size
# and date from the listing, to spare a share a request per file. On a Mac
# Python's listing doesn't carry them, so there was a request per file after
# all: 125,004 of them, about ten minutes of a night when nothing had changed
# (measured 2026-12-08). macOS can return a folder's names, kinds, sizes, and
# dates together (getattrlistbulk), which is what Finder does. A year of this
# Mac's backup read that way in 12.7 seconds, against 35.4.

_ATTR_CMN_NAME = 0x00000001
_ATTR_CMN_OBJTYPE = 0x00000008
_ATTR_CMN_MODTIME = 0x00000400
_ATTR_CMN_ERROR = 0x20000000
_ATTR_CMN_RETURNED_ATTRS = 0x80000000
_ATTR_FILE_DATALENGTH = 0x00000200
_VREG, _VDIR, _VLNK = 1, 2, 5
# struct attrlist: what to return for each entry.
_WANTED = struct.pack(
    "<HH5I", 5, 0,
    _ATTR_CMN_RETURNED_ATTRS | _ATTR_CMN_ERROR | _ATTR_CMN_NAME | _ATTR_CMN_OBJTYPE
    | _ATTR_CMN_MODTIME,
    0, 0, _ATTR_FILE_DATALENGTH, 0)
_BULK_BUFFER = 256 * 1024

_libc = None


def _getattrlistbulk():
    global _libc
    if _libc is None:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.getattrlistbulk.argtypes = [
            ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint64]
        libc.getattrlistbulk.restype = ctypes.c_int
        _libc = libc
    return _libc.getattrlistbulk


class _Entry:
    """One name in a folder, as os.scandir's entries are, with what the
    folder's listing said of it. What the listing didn't say is asked for by
    path, as os.scandir's entries do."""

    __slots__ = ("name", "path", "_kind", "_size", "_seconds", "_nanoseconds")

    def __init__(self, folder, name, kind, size, modified):
        self.name = name
        self.path = os.path.join(folder, name)
        self._kind = kind
        self._size = size
        self._seconds, self._nanoseconds = modified if modified else (None, None)

    def is_symlink(self):
        if self._kind is None:
            return os.path.islink(self.path)
        return self._kind == _VLNK

    def is_dir(self, *, follow_symlinks=True):
        if self._kind == _VDIR:
            return True
        if self._kind is None or (self._kind == _VLNK and follow_symlinks):
            try:
                return stat.S_ISDIR(os.stat(self.path, follow_symlinks=follow_symlinks).st_mode)
            except FileNotFoundError:
                return False
        return False

    def is_file(self, *, follow_symlinks=True):
        if self._kind == _VREG:
            return True
        if self._kind is None or (self._kind == _VLNK and follow_symlinks):
            try:
                return stat.S_ISREG(os.stat(self.path, follow_symlinks=follow_symlinks).st_mode)
            except FileNotFoundError:
                return False
        return False

    def stat(self, *, follow_symlinks=True):
        if self._seconds is None:
            return os.stat(self.path, follow_symlinks=follow_symlinks)
        if self._kind == _VREG and self._size is not None:
            mode, size = stat.S_IFREG | 0o600, self._size
        elif self._kind == _VDIR:
            mode, size = stat.S_IFDIR | 0o700, 0
        else:
            return os.stat(self.path, follow_symlinks=follow_symlinks)
        seconds, nanoseconds = self._seconds, self._nanoseconds
        # As os.stat fills them in: whole seconds, then as floats, then as
        # nanoseconds. Only the kind, size, and modification date are from
        # the share; nothing in osxphotos reads the rest from a listing.
        moment = seconds + nanoseconds * 1e-9
        exact = seconds * 1_000_000_000 + nanoseconds
        return os.stat_result((mode, 0, 0, 1, 0, 0, size, seconds, seconds, seconds,
                               moment, moment, moment, exact, exact, exact))

    def __fspath__(self):
        return self.path


def _list_folder(folder):
    """Every entry of `folder`, from as few requests as they fit in. Raises
    when the share can't answer this way, or answers with something
    unexpected; the caller then lists the folder the old way."""
    bulk = _getattrlistbulk()
    buffer = ctypes.create_string_buffer(_BULK_BUFFER)
    entries = []
    with _Ours():
        descriptor = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        while True:
            count = bulk(descriptor, _WANTED, buffer, _BULK_BUFFER, 0)
            if count < 0:
                error = ctypes.get_errno()
                raise OSError(error, os.strerror(error), folder)
            if count == 0:
                return entries
            data = buffer.raw
            offset = 0
            for _ in range(count):
                (length,) = struct.unpack_from("<I", data, offset)
                common, _, _, of_file, _ = struct.unpack_from("<5I", data, offset + 4)
                field = offset + 24
                failed = 0
                if common & _ATTR_CMN_ERROR:
                    (failed,) = struct.unpack_from("<I", data, field)
                    field += 4
                if not common & _ATTR_CMN_NAME or length < 24 or offset + length > len(data):
                    raise ValueError("a folder entry without a name")
                name_offset, name_length = struct.unpack_from("<iI", data, field)
                name = os.fsdecode(data[field + name_offset: field + name_offset + name_length - 1])
                field += 8
                kind = size = modified = None
                if common & _ATTR_CMN_OBJTYPE:
                    (kind,) = struct.unpack_from("<I", data, field)
                    field += 4
                if common & _ATTR_CMN_MODTIME:
                    modified = struct.unpack_from("<qq", data, field)
                    field += 16
                if of_file & _ATTR_FILE_DATALENGTH:
                    (size,) = struct.unpack_from("<q", data, field)
                if failed:
                    kind = size = modified = None
                if not name or "/" in name:
                    raise ValueError("a folder entry with an unusable name")
                entries.append(_Entry(folder, name, kind, size, modified))
                offset += length
    finally:
        os.close(descriptor)


class _Listing:
    """What os.scandir returns, for a folder already read."""

    def __init__(self, entries):
        self._entries = entries

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def __iter__(self):
        return iter(self._entries)

    def close(self):
        pass


def _scandir(path="."):
    """os.scandir, for osxphotos' reading of the backup folder. Anywhere
    else, and whenever a folder can't be read in one request, it is
    os.scandir."""
    try:
        names = _inside(path)
    except OSError:
        names = None
    if names is None:
        return os.scandir(path)
    folder = os.fsdecode(os.fspath(path))
    try:
        entries = _list_folder(folder)
    except (OSError, ValueError, struct.error, UnicodeError, AttributeError):
        return os.scandir(path)
    _reading(folder)
    return _Listing(entries)


class _Shim:
    """A module with some of its names replaced, for one osxphotos module to
    see in place of the real one."""

    def __init__(self, module, **replaced):
        self._module = module
        self.__dict__.update(replaced)

    def __getattr__(self, name):
        return getattr(self._module, name)


# MARK: - Reading the backup folder once for the cleanup

# The cleanup read the whole backup folder twice: once for the files the keep
# rules name (collect_files_to_keep), then again for the files to move
# (run_cleanup_command), that time with a request per file to ask whether it
# is a file. About twenty minutes of every night on this Mac's NAS (measured
# 2026-12-07: 6.5 and 13). Now the first reading is kept for the second, and
# only a file that is about to be moved is asked about.

# (the folder walked, [(folder, [names in it that aren't folders])]) from the
# last complete walk of the backup folder.
_walked = None


def _walk(top, topdown=True, onerror=None, followlinks=False):
    """os.walk from the top down, from one request per folder."""
    try:
        names = _inside(top)
    except OSError:
        names = None
    if names is None or not topdown or onerror is not None or followlinks:
        yield from os.walk(top, topdown, onerror, followlinks)
        return
    global _walked
    top = os.fsdecode(os.fspath(top))
    seen = []
    pending = [top]
    while pending:
        folder = pending.pop()
        try:
            with _scandir(folder) as listing:
                entries = list(listing)
        except OSError:
            continue
        folders, others, links = [], [], set()
        for entry in entries:
            try:
                is_folder = entry.is_dir()
            except OSError:
                is_folder = False
            if is_folder:
                folders.append(entry.name)
                if entry.is_symlink():
                    links.add(entry.name)
            else:
                others.append(entry.name)
        seen.append((folder, list(others)))
        yield folder, folders, others
        # As os.walk: the caller may have pruned `folders`, and a link to a
        # folder is named but not entered.
        for name in reversed(folders):
            if name not in links:
                pending.append(os.path.join(folder, name))
    if not names:
        _walked = (top, seen)


def _candidates(top, keepers, normalize):
    """Each path in the backup folder that run_cleanup_command would act on
    if it is a file: not a folder, not kept, and not a dot file. The same
    tests it makes itself, on what the walk already knows."""
    top = os.fsdecode(os.fspath(top))
    if _walked is None or _walked[0] != top:
        for _ in _walk(top):
            pass
    seen = _walked[1] if _walked is not None and _walked[0] == top else []
    for folder, names in seen:
        for name in names:
            if name.startswith("."):
                continue
            path = pathlib.Path(folder, name)
            if normalize(str(path).lower()) not in keepers:
                yield path


def _started_cleaning():
    global _cleanup
    if _cleanup is None:
        print(CLEANUP_STARTED, flush=True)
        _cleanup = _Cleanup()


def _collecting(original, export):
    """Wraps collect_files_to_keep, osxphotos' first reading of the backup
    folder: its os.walk is _walk."""

    def collect(*args, **kwargs):
        _started_cleaning()
        export.os = _Shim(os, walk=_walk)
        try:
            return original(*args, **kwargs)
        finally:
            export.os = os

    return collect


def _cleaning(original, export):
    """Wraps run_cleanup_command, osxphotos' second reading of the backup
    folder. It goes through every path below the backup folder and acts on
    each that is a file, isn't kept, and isn't a dot file. Here it is handed
    only the paths that aren't kept and aren't dot files, from the walk
    already made, and asks the share about those alone."""

    def clean(*args, **kwargs):
        _started_cleaning()
        top = kwargs.get("dest_path")
        kept = kwargs.get("files_to_keep")
        if top is None or kept is None:
            # Not called as osxphotos 0.78 calls it. Left as it is.
            return original(*args, **kwargs)
        normalize = export.normalize_fs_path
        keepers = {normalize(str(name).lower()) for name in kept}
        whole = pathlib.Path(top)

        class Path(type(whole)):
            def rglob(self, pattern, **options):
                if pattern == "*" and not options and self == whole:
                    return _candidates(top, keepers, normalize)
                return super().rglob(pattern, **options)

        export.pathlib = _Shim(pathlib, Path=Path)
        try:
            return original(*args, **kwargs)
        finally:
            export.pathlib = pathlib

    return clean


def _set_root(root):
    global _root, _root_key
    _root = root
    _root_key = [_key(part) for part in _parts(root)]


def install(root):
    """Holds the export in `root` to the rules above."""
    _set_root(root)

    import osxphotos.fileutil as fileutil
    import osxphotos.sidecars as sidecars

    makers = {
        "copy": _copy,
        "makedirs": _makedirs,
        "unlink": lambda original: _remove(original, os.unlink),
        "rmdir": lambda original: _remove(original, os.rmdir),
        "rename": _rename,
        "utime": lambda original: _utime(
            original, fileutil.set_file_dates, fileutil.FileDateType.CREATION),
    }
    # Each class's own version of each, wherever osxphotos defines one.
    # FileUtilNoOp, for --dry-run, writes nothing and is left alone.
    replaced = {}
    for cls in (fileutil.FileUtilMacOS, fileutil.FileUtilShUtil, fileutil.FileUtil):
        for name, make in makers.items():
            if name in vars(cls):
                replaced[f"{cls.__name__}.{name}"] = (cls, name, make(vars(cls)[name].__func__))
    # osxphotos' own retries, on a share that stops answering for a moment
    # (--retry), wrapped around these as around the methods they replace.
    retrying = fileutil.retry_all_methods()(
        type("Guarded", (), {key.replace(".", "_"): method
                             for key, (_, _, method) in replaced.items()}))
    for key, (cls, name, _) in replaced.items():
        setattr(cls, name, vars(retrying)[key.replace(".", "_")])
    # The sidecars module's own name for open(), ahead of the built-in.
    sidecars.open = _open
    sidecars.SidecarWriter._write_sidecar = _write_sidecar(sidecars.SidecarWriter._write_sidecar)
    # osxphotos' record of each folder it has listed: its own name for os.
    import osxphotos.stat_cache as stat_cache

    stat_cache.os = _Shim(os, scandir=_scandir)
    # Both run only after the last photo, in this order, and are looked up
    # by name when they are. By the module's name: osxphotos.cli's own
    # "export" is the command.
    import importlib

    export = importlib.import_module("osxphotos.cli.export")
    export.collect_files_to_keep = _collecting(export.collect_files_to_keep, export)
    export.run_cleanup_command = _cleaning(export.run_cleanup_command, export)
    sys.addaudithook(_audit)


# MARK: - Spot-check (production review C2)

SPOT_CHECK = "--spot-check"


def _library_sources(library):
    """For each photo, the files in the library osxphotos may have copied."""
    import osxphotos

    photos = osxphotos.PhotosDB(dbfile=library)

    def sources(uuid):
        photo = photos.get_photo(uuid)
        # get_photo finds photos in Recently Deleted too, which the export
        # leaves out and whose copies it sets aside, though the backup index
        # still names them. Their copies aren't missing; they're kept in
        # Removed from Photos.
        if photo is None or photo.intrash:
            return []
        paths = (photo.path, photo.path_edited, photo.path_raw, photo.path_live_photo,
                 photo.path_edited_live_photo)
        return [path for path in paths if path]

    return sources


def _source_for(candidates, size, mtime):
    """The file osxphotos copied: the one still the size and age it was then
    (osxphotos' own signature, whole seconds). None when none is: not on
    this Mac (Optimize Mac Storage), or changed since, which the export
    copies again by itself."""
    for path in candidates:
        try:
            info = os.stat(path)
        except OSError:
            continue
        if stat.S_ISREG(info.st_mode) and info.st_size == size and int(info.st_mtime) == int(mtime):
            return path
    return None


def _compare(source, names, deadline):
    """"same", "different", "missing", "unreadable", or "unchecked" when
    time ran out partway."""
    import time

    try:
        descriptor = _open_in(names, os.O_RDONLY)
    except LinkRefused:
        raise
    except (FileNotFoundError, NotADirectoryError):
        return "missing"
    except OSError:
        return "unreadable"
    try:
        # Read from the share, not from what this Mac remembers of it.
        fcntl.fcntl(descriptor, fcntl.F_NOCACHE, 1)
        with open(source, "rb") as original, os.fdopen(descriptor, "rb", closefd=False) as copy:
            while True:
                if time.monotonic() > deadline:
                    return "unchecked"
                expected = original.read(1 << 20)
                try:
                    actual = copy.read(1 << 20)
                except OSError:
                    return "unreadable"
                if expected != actual:
                    return "different"
                if not expected:
                    return "same"
    finally:
        os.close(descriptor)


def spot_check(root, export_db, library, count, seconds, sources=None):
    """Compares a random sample of backed-up files with their originals in
    the Photos library, byte for byte. A copy that's damaged or can't be
    read loses its signature in the backup index, so the next
    backup's --update copies it again over the same name. Prints a line per
    file and a summary; returns the summary's counts."""
    import contextlib
    import sqlite3
    import time

    deadline = time.monotonic() + seconds
    _set_root(root)
    with contextlib.closing(sqlite3.connect(f"file:{export_db}?mode=ro", uri=True)) as db:
        rows = db.execute(
            "SELECT id, filepath, uuid, src_size, src_mtime FROM export_data "
            "WHERE src_size IS NOT NULL AND src_mtime IS NOT NULL AND dest_size IS NOT NULL "
            "AND error IS NULL ORDER BY random() LIMIT ?", (count,)).fetchall()
    if rows and sources is None:
        sources = _library_sources(library)
    same, damaged, skipped = 0, [], 0
    for index, (row_id, filepath, uuid, size, mtime) in enumerate(rows):
        source = _source_for(sources(uuid), size, mtime)
        names = _parts(filepath)
        if source is None or not names or ".." in names:
            skipped += 1
            continue
        try:
            result = _compare(source, names, deadline)
        except LinkRefused:
            # Not damage: the next export refuses the link and says so.
            skipped += 1
            continue
        if result == "unchecked":
            skipped += len(rows) - index
            break
        if result == "missing":
            # Not something to copy again: --update copies any copy it still
            # needs that's gone, by itself. One that's gone after an export
            # was set aside, an earlier copy of a photo whose date changed,
            # say, which the index still names.
            skipped += 1
            continue
        if result == "same":
            same += 1
        else:
            print(f"Spot-check: {result}: {filepath}", flush=True)
            damaged.append(row_id)
    if damaged:
        # No longer a signature osxphotos accepts, so the next --update
        # copies the photo again, over the same name, which the row still
        # holds for it.
        with contextlib.closing(sqlite3.connect(export_db)) as db, db:
            db.executemany(
                "UPDATE export_data SET dest_mode = NULL, dest_size = NULL, dest_mtime = NULL "
                "WHERE id = ?", [(row_id,) for row_id in damaged])
    print(f"Spot-check summary: {same + len(damaged)} checked, {len(damaged)} damaged, "
          f"{skipped} skipped", flush=True)
    return same + len(damaged), len(damaged), skipped


def main():
    if len(sys.argv) < 2 or not sys.argv[1].startswith("/"):
        print("usage: kept_export.py <backup folder> <osxphotos arguments...>", file=sys.stderr)
        print(f"       kept_export.py <backup folder> {SPOT_CHECK} <export.db> <library> "
              "<count> <seconds>", file=sys.stderr)
        return 2
    if sys.argv[2:3] == [SPOT_CHECK]:
        if len(sys.argv) != 7:
            print("spot-check: expected <export.db> <library> <count> <seconds>", file=sys.stderr)
            return 2
        spot_check(sys.argv[1], sys.argv[3], sys.argv[4], int(sys.argv[5]), float(sys.argv[6]))
        return 0
    install(sys.argv[1])
    sys.argv = ["osxphotos"] + sys.argv[2:]
    status = 0
    try:
        runpy.run_module("osxphotos", run_name="__main__", alter_sys=True)
    except SystemExit as exit:
        status = exit.code
    except BaseException:
        if not _refused:
            raise
        import traceback

        traceback.print_exc()
    if _refused:
        print(f"Kept: refused {len(_refused)} link(s) in the backup folder.", file=sys.stderr, flush=True)
        return LINK_REFUSED
    return status


if __name__ == "__main__":
    sys.exit(main())
