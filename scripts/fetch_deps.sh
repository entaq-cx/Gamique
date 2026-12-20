#!/usr/bin/env bash
# Fetches Box2D v3.2.0, Jolt Physics v5.7.0, optional Tracy profiler, and SDL3 3.4.x into third_party/ for Linux/macOS CI & local dev.
set -euo pipefail

SDL_VERSION="3.4.22"
BOX2D_VERSION="3.2.0"
JOLT_VERSION="5.7.0"
TRACY_VERSION="0.11.1"
INCLUDE_TRACY=0
SKIP_SDL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sdl) SDL_VERSION="$2"; shift 2 ;;
    --box2d) BOX2D_VERSION="$2"; shift 2 ;;
    --jolt) JOLT_VERSION="$2"; shift 2 ;;
    --tracy) TRACY_VERSION="$2"; INCLUDE_TRACY=1; shift 2 ;;
    --include-tracy) INCLUDE_TRACY=1; shift ;;
    --skip-sdl) SKIP_SDL=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
THIRD_PARTY="$ROOT/third_party"
DOWNLOADS="$THIRD_PARTY/downloads"
mkdir -p "$DOWNLOADS"

echo "[Gamique] Downloading Box2D v$BOX2D_VERSION..."
curl -fsSL "https://github.com/erincatto/box2d/archive/refs/tags/v${BOX2D_VERSION}.tar.gz" -o "$DOWNLOADS/box2d.tar.gz"
tar -xzf "$DOWNLOADS/box2d.tar.gz" -C "$THIRD_PARTY"

echo "[Gamique] Downloading Jolt Physics v$JOLT_VERSION..."
curl -fsSL "https://github.com/jrouwe/JoltPhysics/archive/refs/tags/v${JOLT_VERSION}.tar.gz" -o "$DOWNLOADS/jolt.tar.gz"
tar -xzf "$DOWNLOADS/jolt.tar.gz" -C "$THIRD_PARTY"

if [[ "$INCLUDE_TRACY" -eq 1 ]]; then
  echo "[Gamique] Downloading Tracy v$TRACY_VERSION..."
  curl -fsSL "https://github.com/wolfpld/tracy/archive/refs/tags/v${TRACY_VERSION}.tar.gz" -o "$DOWNLOADS/tracy.tar.gz"
  tar -xzf "$DOWNLOADS/tracy.tar.gz" -C "$THIRD_PARTY"
fi

if [[ "$SKIP_SDL" -eq 0 ]]; then
  SDL_PREFIX="$THIRD_PARTY/SDL3-$SDL_VERSION"
  if [[ ! -f "$SDL_PREFIX/include/SDL3/SDL.h" ]]; then
    echo "[Gamique] Building SDL3 $SDL_VERSION from release tarball into $SDL_PREFIX..."
    curl -fsSL "https://github.com/libsdl-org/SDL/releases/download/release-${SDL_VERSION}/SDL3-${SDL_VERSION}.tar.gz" -o "$DOWNLOADS/sdl3.tar.gz"
    tar -xzf "$DOWNLOADS/sdl3.tar.gz" -C "$DOWNLOADS"
    CMAKE_GEN_ARGS=()
    if command -v ninja >/dev/null 2>&1; then
      CMAKE_GEN_ARGS=(-G Ninja)
    fi
    cmake "${CMAKE_GEN_ARGS[@]}" -S "$DOWNLOADS/SDL3-${SDL_VERSION}" -B "$DOWNLOADS/sdl3-build" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX="$SDL_PREFIX" \
      -DSDL_TEST_LIBRARY=OFF \
      -DSDL_TESTS=OFF \
      -DSDL_EXAMPLES=OFF
    cmake --build "$DOWNLOADS/sdl3-build" --parallel
    cmake --install "$DOWNLOADS/sdl3-build"
  fi
fi

rm -rf "$DOWNLOADS"
echo "[Gamique] Dependencies ready in $THIRD_PARTY"
