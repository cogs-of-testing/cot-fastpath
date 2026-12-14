# cython: language_level=3
# cython: boundscheck=False
# cython: wraparound=False
# cython: infer_types=True
# cython: cdivision=True
"""Cython implementation of allocators for fastpath."""

from libc.stdint cimport INT32_MAX, int32_t, uint32_t, uint64_t
from libc.string cimport memset
from cpython.mem cimport PyMem_Free, PyMem_Malloc, PyMem_Realloc


# ========================================================================
# StringPool implementation
# ========================================================================

cdef uint64_t _GOLDEN = 0x9E3779B97F4A7C15
cdef uint64_t _MIX = 0xFF51AFD7ED558CCD
cdef Py_ssize_t _INITIAL_SLOTS = 256


cdef inline uint32_t _slot_hash(Py_ssize_t parent_idx, Py_hash_t name_hash) noexcept:
    cdef uint64_t x = (<uint64_t>name_hash) ^ ((<uint64_t>parent_idx) * _GOLDEN)
    x ^= x >> 33
    x *= _MIX
    x ^= x >> 33
    return <uint32_t>x


cdef int _table_init(HashTable* table, Py_ssize_t capacity) except -1:
    """Point table at a new empty slot array; on failure table is left unchanged."""
    cdef HashSlot* slots = <HashSlot*>PyMem_Malloc(capacity * sizeof(HashSlot))
    if slots == NULL:
        raise MemoryError()
    memset(slots, 0xFF, capacity * sizeof(HashSlot))  # every idx -1: empty
    table.slots = slots
    table.mask = capacity - 1
    table.used = 0
    return 0


cdef inline void _table_put(HashTable* table, int32_t idx, uint32_t slot_hash) noexcept:
    cdef size_t i = slot_hash & table.mask
    while table.slots[i].idx >= 0:
        i = (i + 1) & table.mask
    table.slots[i].idx = idx
    table.slots[i].hash = slot_hash
    table.used += 1


cdef int _table_make_room(HashTable* table) except -1:
    """Grow table if one more entry would make it more than 3/4 full."""
    if (table.used + 1) * 4 <= (table.mask + 1) * 3:
        return 0
    cdef HashSlot* old = table.slots
    cdef Py_ssize_t old_capacity = table.mask + 1
    cdef Py_ssize_t i
    _table_init(table, old_capacity * 2)
    for i in range(old_capacity):
        if old[i].idx >= 0:
            _table_put(table, old[i].idx, old[i].hash)
    PyMem_Free(old)
    return 0


cdef class StringPool:
    """String interning pool."""
    # Attributes declared in allocator.pxd

    def __cinit__(self):
        self.strings = []
        self.table.slots = NULL
        _table_init(&self.table, _INITIAL_SLOTS)

    def __dealloc__(self):
        PyMem_Free(self.table.slots)

    cpdef Py_ssize_t intern(self, str s):
        """Intern a string and return its ID."""
        cdef list strings = self.strings
        cdef uint32_t slot_hash = _slot_hash(0, hash(s))
        cdef size_t i = slot_hash & self.table.mask
        cdef int32_t candidate
        cdef str candidate_str
        while True:
            candidate = self.table.slots[i].idx
            if candidate < 0:
                break
            if self.table.slots[i].hash == slot_hash:
                candidate_str = <str>strings[candidate]
                if candidate_str is s or candidate_str == s:
                    return candidate
            i = (i + 1) & self.table.mask

        cdef Py_ssize_t string_id = len(strings)
        if string_id >= INT32_MAX:
            raise OverflowError("StringPool is limited to 2**31 - 1 strings")
        _table_make_room(&self.table)
        strings.append(s)
        _table_put(&self.table, <int32_t>string_id, slot_hash)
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

cdef Py_ssize_t _INITIAL_NODES = 128


cdef class TreeAllocator:
    """Tree allocator for paths."""
    # Attributes declared in allocator.pxd

    def __cinit__(self):
        self.nodes = NULL
        self.node_count = 0
        self.node_capacity = 0
        self.children.slots = NULL
        self.children.mask = 0
        self.children.used = 0
        self.string_pool = None
        self.relative_root = -1
        self.absolute_root = -1
        self.drive_roots = {}
        self.node_strs = None

    def __init__(self, string_pool, bint cache_strings=True):
        self.string_pool = string_pool

        self.node_capacity = _INITIAL_NODES
        self.nodes = <TreeNode*>PyMem_Malloc(self.node_capacity * sizeof(TreeNode))
        if self.nodes == NULL:
            raise MemoryError()
        _table_init(&self.children, _INITIAL_SLOTS)

        # Relative root with empty string
        self.nodes[0].parent_idx = -1
        self.nodes[0].name_id = string_pool.intern("")
        self.nodes[0].depth = 0
        self.relative_root = 0

        # Absolute root with "/"
        self.nodes[1].parent_idx = -1
        self.nodes[1].name_id = string_pool.intern("/")
        self.nodes[1].depth = 0
        self.absolute_root = 1
        self.node_count = 2

        if cache_strings:
            self.node_strs = [".", "/"]

    def __dealloc__(self):
        PyMem_Free(self.nodes)
        PyMem_Free(self.children.slots)

    cdef Py_ssize_t _find(self, Py_ssize_t parent_idx, str name, Py_hash_t name_hash) except -2:
        """Index of the child of parent_idx called name, or -1."""
        cdef list strings = self.string_pool.strings
        cdef uint32_t slot_hash = _slot_hash(parent_idx, name_hash)
        cdef size_t i = slot_hash & self.children.mask
        cdef int32_t candidate
        cdef str candidate_name
        while True:
            candidate = self.children.slots[i].idx
            if candidate < 0:
                return -1
            if (
                self.children.slots[i].hash == slot_hash
                and self.nodes[candidate].parent_idx == parent_idx
            ):
                candidate_name = <str>strings[self.nodes[candidate].name_id]
                if candidate_name is name or (
                    hash(candidate_name) == name_hash and candidate_name == name
                ):
                    return candidate
            i = (i + 1) & self.children.mask

    cdef Py_ssize_t _add_node(self, Py_ssize_t parent_idx, Py_ssize_t name_id) except -1:
        """Internal method to add a node (C-level)."""
        cdef Py_ssize_t new_capacity
        cdef TreeNode* new_nodes
        cdef Py_ssize_t node_idx = self.node_count

        if node_idx >= INT32_MAX or name_id >= INT32_MAX:
            raise OverflowError("TreeAllocator is limited to 2**31 - 1 nodes and names")
        # Before the node exists, so a failed allocation leaves the tree consistent.
        _table_make_room(&self.children)

        if node_idx >= self.node_capacity:
            new_capacity = self.node_capacity * 2
            new_nodes = <TreeNode*>PyMem_Realloc(self.nodes, new_capacity * sizeof(TreeNode))
            if new_nodes == NULL:
                raise MemoryError()
            self.nodes = new_nodes
            self.node_capacity = new_capacity

        self.nodes[node_idx].parent_idx = <int32_t>parent_idx
        self.nodes[node_idx].name_id = <int32_t>name_id
        self.nodes[node_idx].depth = self.nodes[parent_idx].depth + 1
        self.node_count += 1
        if self.node_strs is not None:
            self.node_strs.append(None)

        _table_put(
            &self.children,
            <int32_t>node_idx,
            _slot_hash(parent_idx, hash(<str>self.string_pool.strings[name_id])),
        )
        return node_idx

    cdef Py_ssize_t _child(self, Py_ssize_t parent_idx, str name) except -1:
        """Index of the child called name, created if missing. Interns only on creation."""
        cdef Py_ssize_t found = self._find(parent_idx, name, hash(name))
        if found >= 0:
            return found
        return self._add_node(parent_idx, self.string_pool.intern(name))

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
        """Find a child node by parent and name id; None if there is none."""
        cdef str name = <str>self.string_pool.strings[name_id]
        cdef Py_ssize_t found = self._find(parent_idx, name, hash(name))
        return None if found < 0 else found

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
        self._separator = "/"
        self._prev = None
        self._marks = NULL
        self._mark_count = 0
        self._mark_capacity = 0

    def __dealloc__(self):
        PyMem_Free(self._marks)

    cdef int _mark(self, Py_ssize_t sep_pos, Py_ssize_t node_idx, bint canonical) except -1:
        cdef Py_ssize_t capacity
        cdef PrefixMark* marks
        if self._mark_count >= self._mark_capacity:
            capacity = self._mark_capacity * 2 if self._mark_capacity else 32
            marks = <PrefixMark*>PyMem_Realloc(self._marks, capacity * sizeof(PrefixMark))
            if marks == NULL:
                raise MemoryError()
            self._marks = marks
            self._mark_capacity = capacity
        self._marks[self._mark_count].sep_pos = sep_pos
        self._marks[self._mark_count].node_idx = <int32_t>node_idx
        self._marks[self._mark_count].canonical = canonical
        self._mark_count += 1
        return 0

    def __init__(self, str separator="/", bint cache_strings=True):
        """cache_strings keeps each node's rendered string once built: faster str(),
        but the strings stay alive as long as the allocator does."""
        self._separator = separator
        self.string_pool = StringPool()
        self.tree = TreeAllocator(self.string_pool, cache_strings)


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

        for part_str in split_parts:
            # Skip empty parts and dots, but not the root marker
            if not part_str or part_str == '.':
                continue
            # Root marker just sets the root, don't create node for it
            if part_str == '/':
                continue

            current_idx = self.tree._child(current_idx, part_str)

        return current_idx

    cpdef from_string(self, str path_str):
        """Node index for a path string, creating nodes as needed."""
        if path_str == '.':
            return self.tree.relative_root
        if path_str == '/':
            return self.tree.absolute_root
        if len(self._separator) != 1:
            return self._from_string_split(path_str)

        cdef Py_UCS4 sep = self._separator[0]
        cdef Py_ssize_t n = len(path_str)
        cdef Py_ssize_t current_idx = -1
        cdef Py_ssize_t start = 0
        cdef bint canonical = True
        cdef Py_ssize_t i, j, common, limit, k
        cdef str prev = self._prev

        # Reuse the previous input's resolution up to the deepest shared separator.
        if prev is not None:
            limit = min(n, len(prev))
            common = 0
            while common < limit and path_str[common] == prev[common]:
                common += 1
            k = self._mark_count - 1
            while k >= 0 and self._marks[k].sep_pos >= common:
                k -= 1
            if k >= 0:
                start = self._marks[k].sep_pos + 1
                current_idx = self._marks[k].node_idx
                canonical = self._marks[k].canonical
                self._mark_count = k + 1
        if current_idx < 0:
            self._mark_count = 0
            if n > 0 and path_str[0] == sep:
                current_idx = self.tree.absolute_root
                self._mark(0, current_idx, True)
                start = 1
            else:
                current_idx = self.tree.relative_root

        i = start
        while True:
            j = i
            while j < n and path_str[j] != sep:
                j += 1
            if j == i or (j == i + 1 and path_str[i] == '.'):
                # Empty or '.' components are dropped, so the input is not in rendered form.
                canonical = False
            else:
                current_idx = self.tree._child(current_idx, path_str[i:j])
            if j >= n:
                break
            self._mark(j, current_idx, canonical)
            i = j + 1
        self._prev = path_str

        cdef list strs = self.tree.node_strs
        if canonical and strs is not None and strs[current_idx] is None:
            strs[current_idx] = path_str
        return current_idx

    cdef Py_ssize_t _from_string_split(self, str path_str) except -1:
        """from_string for separators longer than one character."""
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

            current_idx = self.tree._child(current_idx, part_str)

        cdef list strs = self.tree.node_strs
        if canonical and strs is not None and strs[current_idx] is None:
            strs[current_idx] = path_str

        return current_idx

    cpdef get_parts(self, Py_ssize_t node_idx):
        """Get parts of a path."""
        return self.tree.get_parts(node_idx)

    cpdef str get_str(self, Py_ssize_t node_idx):
        """Rendered path string for a node; cached when the allocator caches strings."""
        if node_idx < 0 or node_idx >= self.tree.node_count:
            raise IndexError("Invalid node index")

        cdef list strs = self.tree.node_strs
        cdef object cached = None
        if strs is not None:
            cached = strs[node_idx]
            if cached is not None:
                return <str>cached
        elif node_idx == self.tree.relative_root:
            return "."
        elif node_idx == self.tree.absolute_root:
            return "/"

        # Walk up to the nearest ancestor with a rendered string: a cached one, or a root.
        cdef list names = []
        cdef Py_ssize_t curr = node_idx
        cdef object ancestor = None
        while True:
            if strs is not None:
                ancestor = strs[curr]
                if ancestor is not None:
                    break
            elif self.tree.nodes[curr].parent_idx < 0:
                ancestor = "/" if curr == self.tree.absolute_root else "."
                break
            names.append(self.string_pool.get_string(self.tree.nodes[curr].name_id))
            curr = self.tree.nodes[curr].parent_idx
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

        if strs is not None:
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

                    current_idx = self.tree._child(current_idx, part_str)
            else:
                # Simple part without separator
                current_idx = self.tree._child(current_idx, part_str)

        return current_idx

    cpdef stats(self):
        """Get allocator statistics."""
        return {
            'string_count': len(self.string_pool),
            'node_count': self.tree.node_count,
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
