# cython: language_level=3
# cython: boundscheck=False
# cython: wraparound=False
# cython: infer_types=True
# cython: cdivision=True
"""Cython implementation of path classes for fastpath."""

cimport cython

import io
import os

from fastpath.allocator cimport PathAllocator, TreeAllocator, TreeNode, get_default_allocator


# ========================================================================
# PureFastPath implementation
# ========================================================================

@cython.no_gc
@cython.freelist(64)
cdef class PureFastPath:
    """Pure fast path implementation."""

    cdef public PathAllocator _allocator  # Typed for better performance
    cdef public Py_ssize_t _node_idx

    def __cinit__(self):
        self._allocator = None
        self._node_idx = -1

    cdef PureFastPath _derive(self, Py_ssize_t node_idx):
        """A path of the same type and allocator for node_idx, without running __init__."""
        cdef PureFastPath result = type(self).__new__(type(self))
        result._allocator = self._allocator
        result._node_idx = node_idx
        return result

    cdef Py_ssize_t _node_of(self, other) except -1:
        """Node index of other (a path or path string) in this path's allocator."""
        if isinstance(other, PureFastPath) and (<PureFastPath>other)._allocator is self._allocator:
            return (<PureFastPath>other)._node_idx
        return self._allocator.from_string(other if isinstance(other, str) else os.fspath(other))

    cdef Py_ssize_t _ancestor_steps(self, Py_ssize_t base_idx):
        """How many levels base_idx is above this path, or -1 if it is not an ancestor."""
        cdef TreeNode* nodes = self._allocator.tree.nodes
        cdef Py_ssize_t idx = self._node_idx
        cdef Py_ssize_t steps = nodes[idx].depth - nodes[base_idx].depth
        cdef Py_ssize_t i
        if steps < 0:
            return -1
        for i in range(steps):
            idx = nodes[idx].parent_idx
        return steps if idx == base_idx else -1

    def __init__(self, *args, allocator=None, _node_idx=None, **kwargs):
        """Initialize path from parts or string."""
        # Internal creation with node_idx
        if _node_idx is not None:
            if allocator is None:
                allocator = get_default_allocator()
            self._allocator = allocator
            self._node_idx = _node_idx
            return

        # Normal creation from path parts
        if allocator is None:
            allocator = get_default_allocator()
        self._allocator = allocator

        # Handle single string argument - use from_string
        if len(args) == 1 and isinstance(args[0], str):
            self._node_idx = self._allocator.from_string(args[0])
            return

        # Call allocator.from_parts with the provided parts
        self._node_idx = self._allocator.from_parts(*args)

    def __str__(self):
        """Get string representation."""
        return self._allocator.get_str(self._node_idx)

    def __fspath__(self):
        """Return the path string for os-level APIs (os.PathLike)."""
        return self._allocator.get_str(self._node_idx)

    def __repr__(self):
        """Get repr representation."""
        return f"PureFastPath({str(self)!r})"

    def __truediv__(self, other):
        """Handle path joining with / operator - optimized."""
        if not isinstance(other, str):
            return NotImplemented

        return self._derive(self._allocator.join(self._node_idx, other))

    def __hash__(self):
        """Hash based on allocator and node index."""
        return hash(id(self._allocator)) ^ self._node_idx

    def __eq__(self, other):
        """Equality comparison."""
        if isinstance(other, str):
            return str(self) == other
        if not isinstance(other, PureFastPath):
            return NotImplemented
        return (self._allocator is other._allocator and
                self._node_idx == other._node_idx)

    def __ne__(self, other):
        """Inequality comparison."""
        result = self.__eq__(other)
        if result is NotImplemented:
            return result
        return not result

    def __lt__(self, other):
        """Less than comparison."""
        if not isinstance(other, PureFastPath):
            return NotImplemented
        return str(self) < str(other)

    def __le__(self, other):
        """Less than or equal comparison."""
        if not isinstance(other, PureFastPath):
            return NotImplemented
        return str(self) <= str(other)

    def __gt__(self, other):
        """Greater than comparison."""
        if not isinstance(other, PureFastPath):
            return NotImplemented
        return str(self) > str(other)

    def __ge__(self, other):
        """Greater than or equal comparison."""
        if not isinstance(other, PureFastPath):
            return NotImplemented
        return str(self) >= str(other)

    @property
    def parts(self):
        """Tuple of path components."""
        return self._allocator.get_parts(self._node_idx)

    @property
    def parent(self):
        """The parent directory."""
        return self._derive(self._allocator.get_parent(self._node_idx))

    @property
    def parents(self):
        """The ancestors of this path, nearest first, ending at its root."""
        cdef TreeNode* nodes = self._allocator.tree.nodes
        cdef Py_ssize_t idx = self._node_idx
        cdef list ancestors = []
        while nodes[idx].parent_idx >= 0:
            idx = nodes[idx].parent_idx
            ancestors.append(self._derive(idx))
        return tuple(ancestors)

    @property
    def name(self):
        """The final component."""
        # Root paths have empty names
        if self._node_idx == self._allocator.tree.absolute_root:
            return ""
        if self._node_idx == self._allocator.tree.relative_root:
            return ""
        return self._allocator.get_name(self._node_idx)

    @property
    def stem(self):
        """The final component without suffix."""
        cdef str name = self.name
        cdef Py_ssize_t dot_pos = name.rfind('.')

        if dot_pos <= 0:  # No extension or hidden file
            return name

        return name[:dot_pos]

    @property
    def suffix(self):
        """The file extension."""
        cdef str name = self.name
        cdef Py_ssize_t dot_pos = name.rfind('.')

        if dot_pos <= 0:  # No extension or hidden file
            return ""

        return name[dot_pos:]

    cpdef bint is_absolute(self):
        """Return True if the path is absolute."""
        return self._allocator.is_absolute(self._node_idx)

    def joinpath(self, *parts):
        """Join one or more path components."""
        if not parts:
            return self

        current = self
        for part in parts:
            current = current / part

        return current

    def relative_to(self, other):
        """Return the relative path to another path."""
        cdef Py_ssize_t base_idx = self._node_of(other)
        cdef Py_ssize_t steps = self._ancestor_steps(base_idx)
        if steps < 0:
            raise ValueError(f"{str(self)!r} is not relative to {self._allocator.get_str(base_idx)!r}")

        # Read the names first: creating nodes below may move the node array.
        cdef TreeAllocator tree = self._allocator.tree
        cdef list strings = self._allocator.string_pool.strings
        cdef list names = [None] * steps
        cdef Py_ssize_t idx = self._node_idx
        cdef Py_ssize_t i
        for i in range(steps - 1, -1, -1):
            names[i] = strings[tree.nodes[idx].name_id]
            idx = tree.nodes[idx].parent_idx

        cdef Py_ssize_t current = tree.relative_root
        for i in range(steps):
            current = tree._child(current, <str>names[i])
        return self._derive(current)

    def is_relative_to(self, other):
        """Return True if the path is relative to another path."""
        return self._ancestor_steps(self._node_of(other)) >= 0

    def with_name(self, name):
        """Return a new path with the file name changed."""
        if not self.name:
            raise ValueError(f"{str(self)!r} has an empty name")
        return self.parent / name

    def with_suffix(self, suffix):
        """Return a new path with the file suffix changed."""
        if not self.name:
            raise ValueError(f"{str(self)!r} has an empty name")
        return self.parent / (self.stem + suffix)

    def with_stem(self, stem):
        """Return a new path with the stem changed."""
        if not self.name:
            raise ValueError(f"{str(self)!r} has an empty name")
        return self.parent / (stem + self.suffix)


# ========================================================================
# FastPath implementation
# ========================================================================

cdef class FastPath(PureFastPath):
    """Fast path implementation with filesystem operations."""

    @classmethod
    def cwd(cls):
        """The current working directory."""
        return cls(os.getcwd())

    def open(self, mode="r", buffering=-1, encoding=None, errors=None, newline=None):
        """Open the file, as the built-in open() does."""
        if "b" not in mode and hasattr(io, "text_encoding"):  # added in Python 3.10
            encoding = io.text_encoding(encoding)
        return io.open(self._allocator.get_str(self._node_idx), mode, buffering, encoding, errors, newline)

    def lstat(self):
        """Like stat(), but does not follow a symbolic link."""
        return os.lstat(self._allocator.get_str(self._node_idx))

    def chmod(self, mode, *, follow_symlinks=True):
        """Change the file's mode, as os.chmod() does."""
        os.chmod(self._allocator.get_str(self._node_idx), mode, follow_symlinks=follow_symlinks)

    def symlink_to(self, target, target_is_directory=False):
        """Make this path a symbolic link pointing to target."""
        os.symlink(target, self._allocator.get_str(self._node_idx), target_is_directory)

    def samefile(self, other_path):
        """Whether this path and other_path point to the same file."""
        other_stat = other_path.stat() if isinstance(other_path, FastPath) else os.stat(other_path)
        return os.path.samestat(os.stat(self._allocator.get_str(self._node_idx)), other_stat)

    cpdef bint exists(self):
        """Check if path exists."""
        import os.path
        return os.path.exists(str(self))

    cpdef bint is_file(self):
        """Check if path is a file."""
        import os.path
        return os.path.isfile(str(self))

    cpdef bint is_dir(self):
        """Check if path is a directory."""
        import os.path
        return os.path.isdir(str(self))

    cpdef bint is_symlink(self):
        """Check if path is a symlink."""
        import os.path
        return os.path.islink(str(self))

    def stat(self):
        """Get stat info."""
        import os
        return os.stat(str(self))

    def read_text(self, encoding='utf-8', errors='strict'):
        """Read text from file."""
        with open(str(self), 'r', encoding=encoding, errors=errors) as f:
            return f.read()

    def read_bytes(self):
        """Read bytes from file."""
        with open(str(self), 'rb') as f:
            return f.read()

    def write_text(self, data, encoding='utf-8', errors='strict'):
        """Write text to file."""
        with open(str(self), 'w', encoding=encoding, errors=errors) as f:
            return f.write(data)

    def write_bytes(self, data):
        """Write bytes to file."""
        with open(str(self), 'wb') as f:
            return f.write(data)

    def iterdir(self):
        """Iterate over directory contents."""
        import os
        for name in os.listdir(str(self)):
            yield self / name

    def glob(self, pattern):
        """Glob pattern matching."""
        import pathlib
        path = pathlib.Path(str(self))
        for p in path.glob(pattern):
            yield type(self)(str(p))

    def rglob(self, pattern):
        """Recursive glob pattern matching."""
        import pathlib
        path = pathlib.Path(str(self))
        for p in path.rglob(pattern):
            yield type(self)(str(p))

    def mkdir(self, mode=0o777, parents=False, exist_ok=False):
        """Create directory."""
        import os
        if parents:
            os.makedirs(str(self), mode=mode, exist_ok=exist_ok)
        else:
            try:
                os.mkdir(str(self), mode=mode)
            except FileExistsError:
                if not exist_ok:
                    raise

    def touch(self, mode=0o666, exist_ok=True):
        """Create file if it doesn't exist, or update its access/modification time."""
        import os
        if exist_ok and self.exists():
            # Update modification time
            os.utime(str(self), None)
        else:
            # Create the file
            flags = os.O_CREAT | os.O_WRONLY
            if not exist_ok:
                flags |= os.O_EXCL
            fd = os.open(str(self), flags, mode)
            os.close(fd)

    def rmdir(self):
        """Remove directory."""
        import os
        os.rmdir(str(self))

    def unlink(self, missing_ok=False):
        """Remove file."""
        import os
        try:
            os.unlink(str(self))
        except FileNotFoundError:
            if not missing_ok:
                raise

    def rename(self, target):
        """Rename file or directory."""
        import os
        os.rename(str(self), str(target))
        return type(self)(str(target))

    def replace(self, target):
        """Replace file or directory."""
        import os
        os.replace(str(self), str(target))
        return type(self)(str(target))

    def resolve(self, strict=False):
        """Resolve to absolute path."""
        import pathlib
        path = pathlib.Path(str(self))
        resolved = path.resolve(strict=strict)
        return type(self)(str(resolved))

    def absolute(self):
        """Return absolute path."""
        import os
        return type(self)(os.path.abspath(str(self)))

    def expanduser(self):
        """Expand ~ and ~user."""
        import os.path
        return type(self)(os.path.expanduser(str(self)))
