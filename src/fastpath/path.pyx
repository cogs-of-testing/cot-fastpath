# cython: language_level=3
# cython: boundscheck=False
# cython: wraparound=False
# cython: infer_types=True
# cython: cdivision=True
"""Cython implementation of path classes for fastpath."""


# Global default allocator
_default_allocator = None


def get_default_allocator():
    """Get or create the default allocator."""
    global _default_allocator
    if _default_allocator is None:
        from .allocator import PathAllocator
        _default_allocator = PathAllocator()
    return _default_allocator


# ========================================================================
# PureFastPath implementation
# ========================================================================

cdef class PureFastPath:
    """Pure fast path implementation."""

    cdef public object _allocator  # PathAllocator instance
    cdef public Py_ssize_t _node_idx

    def __cinit__(self):
        self._allocator = None
        self._node_idx = -1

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
        cdef tuple parts = self._allocator.get_parts(self._node_idx)
        if not parts:
            return "."
        cdef str separator = self._allocator._separator
        # Handle absolute paths specially
        if parts and parts[0] == '/':
            if len(parts) == 1:
                return '/'
            return separator + separator.join(parts[1:])
        return separator.join(parts)

    def __repr__(self):
        """Get repr representation."""
        return f"PureFastPath({str(self)!r})"

    def __truediv__(self, other):
        """Handle path joining with / operator."""
        if not isinstance(other, str):
            return NotImplemented

        cdef Py_ssize_t new_idx = self._allocator.join(self._node_idx, other)

        # Create new path object with the new index
        return type(self)(allocator=self._allocator, _node_idx=new_idx)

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
        cdef Py_ssize_t parent_idx = self._allocator.get_parent(self._node_idx)
        return type(self)(allocator=self._allocator, _node_idx=parent_idx)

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
        if isinstance(other, str):
            other = type(self)(other, allocator=self._allocator)
        elif not isinstance(other, PureFastPath):
            other = type(self)(other, allocator=self._allocator)

        # Get parts for both paths - typed for performance
        cdef tuple self_parts = self.parts
        cdef tuple other_parts = other.parts
        cdef Py_ssize_t i
        cdef Py_ssize_t self_len = len(self_parts)
        cdef Py_ssize_t other_len = len(other_parts)

        # Check if self starts with other
        if self_len < other_len:
            raise ValueError(f"{str(self)!r} is not relative to {str(other)!r}")

        for i in range(other_len):
            if self_parts[i] != other_parts[i]:
                raise ValueError(f"{str(self)!r} is not relative to {str(other)!r}")

        # Return the remaining parts
        cdef tuple remaining = self_parts[other_len:]
        if not remaining:
            return type(self)(".", allocator=self._allocator)
        return type(self)(*remaining, allocator=self._allocator)

    def is_relative_to(self, other):
        """Return True if the path is relative to another path."""
        try:
            self.relative_to(other)
            return True
        except ValueError:
            return False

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
