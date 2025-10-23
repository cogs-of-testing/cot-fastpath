"""Fast and memory-efficient pathlib implementation for Python."""

from .allocator import StringPool, TreeAllocator, PathAllocator
from .path import PureFastPath, FastPath

__all__ = [
    "StringPool",
    "TreeAllocator",
    "PathAllocator",
    "PureFastPath",
    "FastPath",
]

# For backward compatibility
ROOT_PARENT = -1
