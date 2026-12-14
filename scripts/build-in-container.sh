#!/bin/sh
# Build the Cython extensions in place inside a container, so the host needs no C compiler.
# PYTHON_VERSION picks the interpreter (and so the ABI tag of the .so files).
set -eu

PYTHON_VERSION="${PYTHON_VERSION:-3.12}"
IMAGE="docker.io/library/python:${PYTHON_VERSION}-bookworm"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

exec podman run --rm \
    --userns=keep-id \
    -v "${ROOT}:/src:Z" \
    -v fastpath-pip-cache:/tmp/pip-cache \
    -e PIP_CACHE_DIR=/tmp/pip-cache \
    -e HOME=/tmp \
    -w /src \
    "${IMAGE}" \
    sh -c 'pip install --quiet --user "Cython>=3.0" "setuptools>=65" "setuptools-scm[toml]>=8" wheel \
        && python setup.py build_ext --inplace'
