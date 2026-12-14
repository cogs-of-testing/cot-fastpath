"""Fast and memory-efficient pathlib implementation for Python."""

from .allocator import PathAllocator
from .allocator import StringPool
from .allocator import TreeAllocator
from .allocator import get_default_allocator
from .path import FastPath
from .path import PureFastPath


__all__ = [
    "FastPath",
    "PathAllocator",
    "PureFastPath",
    "StringPool",
    "TreeAllocator",
    "get_default_allocator",
]

# For backward compatibility
ROOT_PARENT = -1
