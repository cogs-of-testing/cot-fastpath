"""Setup script with Cython extension support."""

from setuptools import setup, find_packages
from Cython.Build import cythonize


# Define Cython extensions
extensions = cythonize(
    [
        "src/fastpath/allocator.pyx",
        "src/fastpath/path.pyx",
    ],
    compiler_directives={
        'language_level': "3",
        'boundscheck': False,
        'wraparound': False,
        'cdivision': True,
        'embedsignature': True,
    },
)


if __name__ == "__main__":
    setup(
        ext_modules=extensions,
        packages=find_packages(where="src"),
        package_dir={"": "src"},
    )
