"""Setup script with Cython extension support."""

from Cython.Build import cythonize
from setuptools import find_packages
from setuptools import setup
from setuptools.extension import Extension


# Define Cython extensions with explicit dependencies for cache invalidation
extensions = cythonize(
    [
        Extension(
            "fastpath.allocator",
            ["src/fastpath/allocator.pyx"],
            depends=["src/fastpath/allocator.pxd"],
        ),
        Extension(
            "fastpath.path",
            ["src/fastpath/path.pyx"],
            depends=["src/fastpath/allocator.pxd"],
        ),
    ],
    compiler_directives={
        "language_level": "3",
        "boundscheck": False,
        "wraparound": False,
        "cdivision": True,
        "embedsignature": True,
    },
)


if __name__ == "__main__":
    setup(
        ext_modules=extensions,
        packages=find_packages(where="src"),
        package_dir={"": "src"},
    )
