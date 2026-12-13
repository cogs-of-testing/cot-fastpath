# cython: language_level=3
"""Cython forward declarations for allocator module.

This file declares the public interface that path.pyx needs to access.
Implementation details remain in allocator.pyx.
"""

# TreeNode structure used by TreeAllocator
cdef struct TreeNode:
    Py_ssize_t parent_idx
    Py_ssize_t name_id
    Py_ssize_t depth  # Depth from root for fast parts retrieval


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
    cdef public StringPool string_pool
    cdef public Py_ssize_t relative_root
    cdef public Py_ssize_t absolute_root
    cdef public dict drive_roots
    # node_idx -> {component name: child node_idx}, None until the node has a child
    cdef list children
    # node_idx -> rendered path string, None until first requested; roots are pre-filled
    cdef list node_strs

    # Internal C method
    cdef Py_ssize_t _add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id) except -1
    cdef Py_ssize_t _child(self, Py_ssize_t parent_idx, str name) except -1

    # Public methods
    cpdef add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id)
    cpdef get_parts(self, Py_ssize_t node_idx)
    cpdef find_child(self, Py_ssize_t parent_idx, Py_ssize_t name_id)
    cpdef get_parent_idx(self, Py_ssize_t node_idx)
    cpdef get_name_id(self, Py_ssize_t node_idx)
    cpdef get_root_type(self, Py_ssize_t node_idx)
    cpdef bint is_root(self, Py_ssize_t node_idx)


cdef class PathAllocator:
    # Public attributes that path.pyx needs to access
    cdef public StringPool string_pool
    cdef public TreeAllocator tree
    cdef public dict cache
    cdef public str _separator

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
