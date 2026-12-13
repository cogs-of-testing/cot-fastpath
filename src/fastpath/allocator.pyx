# cython: language_level=3
# cython: boundscheck=False
# cython: wraparound=False
# cython: infer_types=True
# cython: cdivision=True
"""Cython implementation of allocators for fastpath."""

from libc.stdlib cimport malloc, realloc, free
from cpython.ref cimport Py_INCREF, Py_DECREF
from cpython.dict cimport PyDict_GetItem, PyDict_SetItem
from cpython.list cimport PyList_Append, PyList_GET_ITEM, PyList_GET_SIZE


# ========================================================================
# StringPool implementation
# ========================================================================

cdef class StringPool:
    """String interning pool."""
    # Attributes declared in allocator.pxd

    def __cinit__(self):
        self.strings = []
        self.string_map = {}

    cpdef Py_ssize_t intern(self, str s):
        """Intern a string and return its ID."""
        # Try to get existing ID - typed as dict allows PyDict_GetItem optimization
        cdef object existing = self.string_map.get(s)
        if existing is not None:
            return <Py_ssize_t>existing

        # Add new string - cache length to avoid repeated calls
        cdef Py_ssize_t string_id = len(self.strings)
        self.strings.append(s)
        self.string_map[s] = string_id
        return string_id

    cpdef str get_string(self, Py_ssize_t string_id):
        """Get the string associated with an ID."""
        return <str>self.strings[string_id]

    def __len__(self):
        return len(self.strings)


# ========================================================================
# TreeAllocator implementation
# ========================================================================
# TreeNode structure declared in allocator.pxd

cdef class TreeAllocator:
    """Tree allocator for paths."""
    # Attributes declared in allocator.pxd

    def __cinit__(self):
        self.nodes = NULL
        self.node_count = 0
        self.node_capacity = 0
        self.string_pool = None
        self.relative_root = -1
        self.absolute_root = -1
        self.drive_roots = {}
        self.children_map = {}  # Fast child lookup
        self.node_strs = []

    def __init__(self, string_pool):
        self.string_pool = string_pool

        # Initialize nodes array
        self.node_capacity = 128
        self.nodes = <TreeNode*>malloc(self.node_capacity * sizeof(TreeNode))
        if self.nodes == NULL:
            raise MemoryError()

        # Add root nodes
        # Relative root with empty string
        cdef Py_ssize_t empty_id = string_pool.intern("")
        self.nodes[0].parent_idx = -1
        self.nodes[0].name_id = empty_id
        self.nodes[0].depth = 0
        self.relative_root = 0
        self.node_count = 1

        # Absolute root with "/"
        cdef Py_ssize_t slash_id = string_pool.intern("/")
        self.nodes[1].parent_idx = -1
        self.nodes[1].name_id = slash_id
        self.nodes[1].depth = 0
        self.absolute_root = 1
        self.node_count = 2

        self.node_strs = [".", "/"]

    def __dealloc__(self):
        if self.nodes != NULL:
            free(self.nodes)

    cdef Py_ssize_t _add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id) except -1:
        """Internal method to add a node (C-level)."""
        cdef Py_ssize_t new_capacity
        cdef TreeNode* new_nodes
        cdef Py_ssize_t node_idx

        # Grow array if needed
        if self.node_count >= self.node_capacity:
            new_capacity = self.node_capacity * 2
            new_nodes = <TreeNode*>realloc(
                self.nodes, new_capacity * sizeof(TreeNode)
            )
            if new_nodes == NULL:
                raise MemoryError()
            self.nodes = new_nodes
            self.node_capacity = new_capacity

        node_idx = self.node_count
        self.nodes[node_idx].parent_idx = parent_idx
        self.nodes[node_idx].name_id = name_id
        # Calculate depth from parent
        self.nodes[node_idx].depth = self.nodes[parent_idx].depth + 1
        self.node_count += 1
        self.node_strs.append(None)

        # Add to children map for O(1) lookup
        self.children_map[(parent_idx, name_id)] = node_idx

        return node_idx

    cpdef add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id):
        """Add a new node to the tree."""
        return self._add_node(parent_idx, name_id)

    cpdef get_parts(self, Py_ssize_t node_idx):
        """Get path parts for a node - optimized with depth field and pre-allocation."""
        if node_idx < 0 or node_idx >= self.node_count:
            raise IndexError("Invalid node index")

        # Check if this is a root
        if node_idx == self.absolute_root:
            return ('/',)
        if node_idx == self.relative_root:
            return ()

        # Get depth directly from node - O(1) instead of O(n)
        cdef Py_ssize_t depth = self.nodes[node_idx].depth

        # Walk up to find if absolute
        cdef Py_ssize_t curr = node_idx
        while self.nodes[curr].parent_idx >= 0:
            curr = self.nodes[curr].parent_idx
        cdef bint is_absolute = (curr == self.absolute_root)

        # Pre-allocate list with exact size - avoids resizing
        cdef Py_ssize_t parts_size = depth + (1 if is_absolute else 0)
        cdef list parts = [None] * parts_size
        cdef str name
        cdef Py_ssize_t i

        # Fill list backwards from the end - avoids insert() and reverse()
        curr = node_idx
        i = parts_size - 1
        while i >= (1 if is_absolute else 0):
            name = self.string_pool.get_string(self.nodes[curr].name_id)
            parts[i] = name
            curr = self.nodes[curr].parent_idx
            i -= 1

        # Add root marker for absolute paths
        if is_absolute:
            parts[0] = '/'

        return tuple(parts)

    cpdef find_child(self, Py_ssize_t parent_idx, Py_ssize_t name_id):
        """Find a child node by parent and name - O(1) with hashmap."""
        return self.children_map.get((parent_idx, name_id))

    cpdef get_parent_idx(self, Py_ssize_t node_idx):
        """Get parent index of a node."""
        if node_idx < 0 or node_idx >= self.node_count:
            raise IndexError("Invalid node index")
        return self.nodes[node_idx].parent_idx

    cpdef get_name_id(self, Py_ssize_t node_idx):
        """Get name ID of a node."""
        if node_idx < 0 or node_idx >= self.node_count:
            raise IndexError("Invalid node index")
        return self.nodes[node_idx].name_id

    cpdef get_root_type(self, Py_ssize_t node_idx):
        """Get root type of a path."""
        if node_idx == self.relative_root:
            return "relative"
        elif node_idx == self.absolute_root:
            return "absolute"

        # Check drive roots
        for drive, root_idx in self.drive_roots.items():
            if root_idx == node_idx:
                return "drive"

        return "unknown"

    cpdef bint is_root(self, Py_ssize_t node_idx):
        """Check if node is a root."""
        if node_idx == self.relative_root or node_idx == self.absolute_root:
            return True

        # Check drive roots
        for drive, root_idx in self.drive_roots.items():
            if root_idx == node_idx:
                return True

        return False


# ========================================================================
# PathAllocator implementation
# ========================================================================

cdef class PathAllocator:
    """Path allocator."""
    # Attributes declared in allocator.pxd

    def __cinit__(self):
        self.string_pool = None
        self.tree = None
        self.cache = {}
        self._separator = "/"

    def __init__(self, str separator="/"):
        self._separator = separator

        # Create string pool
        self.string_pool = StringPool()

        # Create tree allocator
        self.tree = TreeAllocator(self.string_pool)

        # Create cache
        self.cache = {}

    def from_parts(self, *parts, **kwargs):
        """Create path from parts (accepts varargs or single iterable)."""
        # Handle single iterable argument
        if len(parts) == 1 and not isinstance(parts[0], str):
            try:
                parts = tuple(parts[0])
            except TypeError:
                pass  # Keep as is if not iterable

        if len(parts) == 0:
            return self.tree.relative_root

        # Split parts by separator (pathlib behavior) - typed for performance
        cdef list split_parts = []
        cdef str part_str
        cdef list sub_parts
        cdef Py_ssize_t i
        cdef str p

        for part in parts:
            part_str = str(part)
            if self._separator in part_str:
                # Split by separator, filter empty except for absolute paths
                sub_parts = part_str.split(self._separator)
                if sub_parts and sub_parts[0] == '':
                    split_parts.extend(['/' if i == 0 else p for i, p in enumerate(sub_parts) if p or i == 0])
                else:
                    split_parts.extend([p for p in sub_parts if p])
            else:
                if part_str:  # Skip empty strings
                    split_parts.append(part_str)

        if not split_parts:
            return self.tree.relative_root

        # Determine root
        cdef Py_ssize_t current_idx
        cdef str first_str = <str>split_parts[0]

        if first_str == '/':
            current_idx = self.tree.absolute_root
        else:
            current_idx = self.tree.relative_root

        # Process each part - typed variables for performance
        cdef Py_ssize_t name_id
        cdef object child_idx

        for part_str in split_parts:
            # Skip empty parts and dots, but not the root marker
            if not part_str or part_str == '.':
                continue
            # Root marker just sets the root, don't create node for it
            if part_str == '/':
                continue

            # Intern the part
            name_id = self.string_pool.intern(part_str)

            # Find or create child node
            child_idx = self.tree.find_child(current_idx, name_id)

            if child_idx is None:
                current_idx = self.tree._add_node(current_idx, name_id)
            else:
                current_idx = child_idx

        return current_idx

    cpdef from_string(self, str path_str):
        """Create path from string - optimized to avoid double splitting."""
        # Check cache first
        cdef object cached = self.cache.get(path_str)
        if cached is not None:
            return cached

        # Handle special cases
        if path_str == '.':
            return self.tree.relative_root
        if path_str == '/':
            return self.tree.absolute_root

        # Split path by separator - typed for performance
        cdef list parts = path_str.split(self._separator)
        cdef bint is_absolute = parts and parts[0] == ''

        # Determine root
        cdef Py_ssize_t current_idx
        if is_absolute:
            current_idx = self.tree.absolute_root
        else:
            current_idx = self.tree.relative_root

        # Process each part directly without re-splitting - typed variables
        cdef str part_str
        cdef Py_ssize_t name_id
        cdef object child_idx
        # The input is already the rendered form unless some part is dropped
        # (apart from the empty part before a leading separator).
        cdef bint canonical = True
        cdef Py_ssize_t pos = -1

        for part_str in parts:
            pos += 1
            # Skip empty parts, dots, and the root marker
            if not part_str or part_str == '.' or part_str == '/':
                if not (pos == 0 and is_absolute):
                    canonical = False
                continue

            # Intern the part
            name_id = self.string_pool.intern(part_str)

            # Find or create child node
            child_idx = self.tree.find_child(current_idx, name_id)

            if child_idx is None:
                current_idx = self.tree._add_node(current_idx, name_id)
            else:
                current_idx = child_idx

        if canonical and self.tree.node_strs[current_idx] is None:
            self.tree.node_strs[current_idx] = path_str

        # Cache the result
        self.cache[path_str] = current_idx
        return current_idx

    cpdef get_parts(self, Py_ssize_t node_idx):
        """Get parts of a path."""
        return self.tree.get_parts(node_idx)

    cpdef str get_str(self, Py_ssize_t node_idx):
        """Rendered path string for a node, computed once and then cached."""
        if node_idx < 0 or node_idx >= self.tree.node_count:
            raise IndexError("Invalid node index")

        cdef list strs = self.tree.node_strs
        cdef object cached = strs[node_idx]
        if cached is not None:
            return <str>cached

        # Walk up to the nearest ancestor with a rendered string; roots always have one.
        cdef list names = []
        cdef Py_ssize_t curr = node_idx
        cdef object ancestor = cached
        while ancestor is None:
            names.append(self.string_pool.get_string(self.tree.nodes[curr].name_id))
            curr = self.tree.nodes[curr].parent_idx
            ancestor = strs[curr]
        names.reverse()

        cdef str tail = self._separator.join(names)
        cdef str prefix = <str>ancestor
        cdef str result
        if curr == self.tree.relative_root:
            result = tail
        elif prefix.endswith(self._separator):
            result = prefix + tail
        else:
            result = prefix + self._separator + tail

        strs[node_idx] = result
        return result

    cpdef get_parent(self, Py_ssize_t node_idx):
        """Get parent node index."""
        if node_idx < 0 or node_idx >= self.tree.node_count:
            raise IndexError("Invalid node index")

        cdef Py_ssize_t parent_idx = self.tree.nodes[node_idx].parent_idx
        if parent_idx < 0:
            return node_idx  # Root is its own parent

        return parent_idx

    cpdef get_name(self, Py_ssize_t node_idx):
        """Get name of a node."""
        if node_idx < 0 or node_idx >= self.tree.node_count:
            raise IndexError("Invalid node index")

        # Root paths have empty names (pathlib behavior)
        if node_idx == self.tree.absolute_root or node_idx == self.tree.relative_root:
            return ""

        cdef Py_ssize_t name_id = self.tree.nodes[node_idx].name_id
        return self.string_pool.get_string(name_id)

    def join(self, Py_ssize_t base_idx, *parts):
        """Join path parts - optimized to avoid reconstructing from parts."""
        if not parts:
            return base_idx

        # Start from the base node
        cdef Py_ssize_t current_idx = base_idx
        cdef str part_str
        cdef Py_ssize_t name_id
        cdef object child_idx
        cdef list sub_parts

        # Process each part
        for part in parts:
            part_str = str(part)

            # Skip empty strings and dots
            if not part_str or part_str == '.':
                continue

            # Handle separators in the part (pathlib behavior)
            if self._separator in part_str:
                # Split and process each sub-part
                sub_parts = part_str.split(self._separator)
                for part_str in sub_parts:
                    if not part_str or part_str == '.':
                        continue

                    # Intern and find/create node
                    name_id = self.string_pool.intern(part_str)
                    child_idx = self.tree.find_child(current_idx, name_id)

                    if child_idx is None:
                        current_idx = self.tree._add_node(current_idx, name_id)
                    else:
                        current_idx = child_idx
            else:
                # Simple part without separator
                name_id = self.string_pool.intern(part_str)
                child_idx = self.tree.find_child(current_idx, name_id)

                if child_idx is None:
                    current_idx = self.tree._add_node(current_idx, name_id)
                else:
                    current_idx = child_idx

        return current_idx

    cpdef stats(self):
        """Get allocator statistics."""
        return {
            'string_count': len(self.string_pool),
            'node_count': self.tree.node_count,
            'cache_size': len(self.cache),
        }

    cpdef bint is_absolute(self, Py_ssize_t node_idx):
        """Check if path is absolute."""
        # Walk up to root
        cdef Py_ssize_t current = node_idx
        while current >= 0 and self.tree.nodes[current].parent_idx >= 0:
            current = self.tree.nodes[current].parent_idx

        return current == self.tree.absolute_root


# ========================================================================
# Global default allocator
# ========================================================================

cdef PathAllocator _default_allocator = None


cpdef PathAllocator get_default_allocator():
    """Get or create the default allocator."""
    global _default_allocator
    if _default_allocator is None:
        _default_allocator = PathAllocator()
    return _default_allocator
