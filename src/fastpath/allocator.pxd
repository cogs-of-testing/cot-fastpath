# cython: language_level=3
"""Cython forward declarations for allocator module.

This file declares the public interface that path.pyx needs to access.
Implementation details remain in allocator.pyx.
"""

from libc.stdint cimport int32_t, uint32_t


# TreeNode structure used by TreeAllocator; 32-bit fields keep it at 12 bytes
cdef struct TreeNode:
    int32_t parent_idx
    int32_t name_id
    int32_t depth  # Depth from root for fast parts retrieval


# A child-table slot: the node and the 32-bit hash it was placed by. The hash
# rules out most mismatches without reading the node record, and lets the
# table grow without re-reading every name.
cdef struct ChildSlot:
    int32_t node_idx  # -1: empty
    uint32_t hash


cdef class StringPool:
    # Public attributes that path.pyx needs to access
    cdef public list strings
    cdef public dict string_map

    # Public methods
    cpdef Py_ssize_t intern(self, str s)
    cpdef str get_string(self, Py_ssize_t string_id)


cdef class TreeAllocator:
    # Public attributes that path.pyx needs to access
    cdef TreeNode* nodes
    cdef Py_ssize_t node_count
    cdef Py_ssize_t node_capacity
    # Open-addressing child table keyed by (parent_idx, name), read back from the node
    cdef ChildSlot* slots
    cdef Py_ssize_t slot_mask
    cdef Py_ssize_t slot_used
    cdef public StringPool string_pool
    cdef public Py_ssize_t relative_root
    cdef public Py_ssize_t absolute_root
    cdef public dict drive_roots
    # node_idx -> rendered path string, None until first requested; roots are pre-filled.
    # The list itself is None when the allocator does not cache strings.
    cdef list node_strs

    # Internal C method
    cdef Py_ssize_t _add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id) except -1
    cdef Py_ssize_t _child(self, Py_ssize_t parent_idx, str name) except -1
    cdef Py_ssize_t _find(self, Py_ssize_t parent_idx, str name, Py_hash_t name_hash) except -2
    cdef int _alloc_slots(self, Py_ssize_t capacity) except -1
    cdef void _insert_slot(self, int32_t node_idx, uint32_t slot_hash) noexcept
    cdef int _grow_slots(self) except -1

    # Public methods
    cpdef add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id)
    cpdef get_parts(self, Py_ssize_t node_idx)
    cpdef find_child(self, Py_ssize_t parent_idx, Py_ssize_t name_id)
    cpdef get_parent_idx(self, Py_ssize_t node_idx)
    cpdef get_name_id(self, Py_ssize_t node_idx)
    cpdef get_root_type(self, Py_ssize_t node_idx)
    cpdef bint is_root(self, Py_ssize_t node_idx)


# What from_string resolved at one separator of the previous input string
cdef struct PrefixMark:
    Py_ssize_t sep_pos  # index of the separator in the string
    int32_t node_idx  # node for everything left of it
    int32_t canonical  # whether that part was already in rendered form


cdef class PathAllocator:
    # Public attributes that path.pyx needs to access
    cdef public StringPool string_pool
    cdef public TreeAllocator tree
    cdef public str _separator
    # Previous from_string input and its marks, so the next call can start from
    # the deepest directory both strings share (walk order shares almost all).
    cdef str _prev
    cdef PrefixMark* _marks
    cdef Py_ssize_t _mark_count
    cdef Py_ssize_t _mark_capacity

    cdef int _mark(self, Py_ssize_t sep_pos, Py_ssize_t node_idx, bint canonical) except -1
    cdef Py_ssize_t _from_string_split(self, str path_str) except -1

    # Public methods
    cpdef from_string(self, str path_str)
    cpdef get_parts(self, Py_ssize_t node_idx)
    cpdef str get_str(self, Py_ssize_t node_idx)
    cpdef get_parent(self, Py_ssize_t node_idx)
    cpdef get_name(self, Py_ssize_t node_idx)
    cpdef stats(self)
    cpdef bint is_absolute(self, Py_ssize_t node_idx)


# Global default allocator function
cpdef PathAllocator get_default_allocator()
