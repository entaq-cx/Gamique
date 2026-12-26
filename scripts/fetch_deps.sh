#!/usr/bin/env bash
# Fetches Box2D v3.2.0, Jolt Physics v5.7.0, optional Tracy profiler, optional SDL3_shadercross, and SDL3 3.4.x into third_party/ for Linux/macOS CI & local dev.
set -euo pipefail

SDL_VERSION="3.4.22"
BOX2D_VERSION="3.2.0"
JOLT_VERSION="5.7.0"
TRACY_VERSION="0.11.1"
SDL_SHA256=""
BOX2D_SHA256=""
JOLT_SHA256=""
TRACY_SHA256=""
INCLUDE_TRACY=0
INCLUDE_SHADERCROSS=0
SKIP_SDL=0
SKIP_PHYSICS=0
SKIP_VERIFY=0
FORCE=0

usage() {
  cat <<'EOF'
Usage: ./scripts/fetch_deps.sh [options]

Options:
  --sdl <ver>              SDL3 version (default: 3.4.22)
  --box2d <ver>            Box2D version (default: 3.2.0)
  --jolt <ver>             Jolt Physics version (default: 5.7.0)
  --tracy <ver>            Tracy version and enable download (default: 0.11.1)
  --include-tracy          Download Tracy profiler
  --include-shadercross    Download latest SDL3_shadercross artifact via GitHub CLI (`gh`)
  --skip-sdl               Skip SDL3 download/build
  --skip-physics           Skip Box2D and Jolt downloads
  --force                  Re-download even if destination already exists
  --skip-verify            Skip SHA-256 checksum verification
  --sdl-sha256 <hex>       Override expected SHA-256 for SDL3 tarball
  --box2d-sha256 <hex>     Override expected SHA-256 for Box2D tarball
  --jolt-sha256 <hex>      Override expected SHA-256 for Jolt tarball
  --tracy-sha256 <hex>     Override expected SHA-256 for Tracy tarball
  -h, --help               Show this help message
EOF
}

require_arg() {
  if [[ $# -lt 2 || -z "$2" ]]; then
    echo "Missing value for $1" >&2
    exit 1
  fi
}

pinned_sha256() {
  case "$1" in
    "SDL3-3.4.22.tar.gz")       echo "60311d7eb782ba4db8dcf29c01c25e04071973a464a31dd96016dcdbe3ec9427" ;;
    "box2d-3.2.0.tar.gz")       echo "ffec747b27a2267016f8d0240d658c82d187fb2271fa0f69fcbe53fbc067180d" ;;
    "JoltPhysics-5.7.0.tar.gz") echo "ac6d688a326ee83ecb2e8f26f40675b2db53d53ce15959fc983abc95ebbcc782" ;;
    "tracy-0.11.1.tar.gz")      echo "2c11ca816f2b756be2730f86b0092920419f3dabc7a7173829ffd897d91888a1" ;;
    *)                          echo "" ;;
  esac
}

verify_sha256() {
  local file="$1"
  local key="$2"
  local override="$3"

  if [[ "$SKIP_VERIFY" -eq 1 ]]; then
    echo "[Gamique] Skipping SHA-256 verification for $key (--skip-verify)."
    return 0
  fi

  local expected=""
  if [[ -n "$override" ]]; then
    expected="$(printf '%s' "$override" | tr '[:upper:]' '[:lower:]')"
  else
    expected="$(pinned_sha256 "$key")"
  fi

  local actual=""
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | awk '{print tolower($1)}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$file" | awk '{print tolower($1)}')"
  else
    echo "Neither sha256sum nor shasum found; install one or pass --skip-verify" >&2
    exit 1
  fi

  if [[ -n "$expected" ]]; then
    if [[ "$actual" != "$expected" ]]; then
      echo "SHA-256 mismatch for $key: expected $expected, got $actual" >&2
      exit 1
    fi
    echo "[Gamique] Verified SHA-256 for $key"
  else
    echo "[Gamique] WARNING: No pinned SHA-256 for $key; computed $actual" >&2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sdl) require_arg "$@"; SDL_VERSION="$2"; shift 2 ;;
    --box2d) require_arg "$@"; BOX2D_VERSION="$2"; shift 2 ;;
    --jolt) require_arg "$@"; JOLT_VERSION="$2"; shift 2 ;;
    --tracy) require_arg "$@"; TRACY_VERSION="$2"; INCLUDE_TRACY=1; shift 2 ;;
    --sdl-sha256) require_arg "$@"; SDL_SHA256="$2"; shift 2 ;;
    --box2d-sha256) require_arg "$@"; BOX2D_SHA256="$2"; shift 2 ;;
    --jolt-sha256) require_arg "$@"; JOLT_SHA256="$2"; shift 2 ;;
    --tracy-sha256) require_arg "$@"; TRACY_SHA256="$2"; shift 2 ;;
    --include-tracy) INCLUDE_TRACY=1; shift ;;
    --include-shadercross) INCLUDE_SHADERCROSS=1; shift ;;
    --skip-sdl) SKIP_SDL=1; shift ;;
    --skip-physics) SKIP_PHYSICS=1; shift ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
THIRD_PARTY="$ROOT/third_party"
DOWNLOADS="$THIRD_PARTY/downloads"
mkdir -p "$DOWNLOADS"
trap 'rm -rf "$DOWNLOADS"' EXIT

if [[ "$SKIP_PHYSICS" -eq 0 ]]; then
  if [[ "$FORCE" -eq 1 || ! -f "$THIRD_PARTY/box2d-${BOX2D_VERSION}/include/box2d/box2d.h" ]]; then
    echo "[Gamique] Downloading Box2D v$BOX2D_VERSION..."
    BOX2D_KEY="box2d-${BOX2D_VERSION}.tar.gz"
    curl -fsSL "https://github.com/erincatto/box2d/archive/refs/tags/v${BOX2D_VERSION}.tar.gz" -o "$DOWNLOADS/$BOX2D_KEY"
    verify_sha256 "$DOWNLOADS/$BOX2D_KEY" "$BOX2D_KEY" "$BOX2D_SHA256"
    tar -xzf "$DOWNLOADS/$BOX2D_KEY" -C "$THIRD_PARTY"
  else
    echo "[Gamique] Box2D v$BOX2D_VERSION already present (skipping; pass --force to re-download)."
  fi

  if [[ "$FORCE" -eq 1 || ! -f "$THIRD_PARTY/JoltPhysics-${JOLT_VERSION}/Jolt/Jolt.h" ]]; then
    echo "[Gamique] Downloading Jolt Physics v$JOLT_VERSION..."
    JOLT_KEY="JoltPhysics-${JOLT_VERSION}.tar.gz"
    curl -fsSL "https://github.com/jrouwe/JoltPhysics/archive/refs/tags/v${JOLT_VERSION}.tar.gz" -o "$DOWNLOADS/$JOLT_KEY"
    verify_sha256 "$DOWNLOADS/$JOLT_KEY" "$JOLT_KEY" "$JOLT_SHA256"
    tar -xzf "$DOWNLOADS/$JOLT_KEY" -C "$THIRD_PARTY"
  else
    echo "[Gamique] Jolt Physics v$JOLT_VERSION already present (skipping; pass --force to re-download)."
  fi
fi

if [[ "$INCLUDE_TRACY" -eq 1 ]]; then
  if [[ "$FORCE" -eq 1 || ! -f "$THIRD_PARTY/tracy-${TRACY_VERSION}/public/tracy/TracyC.h" ]]; then
    echo "[Gamique] Downloading Tracy v$TRACY_VERSION..."
    TRACY_KEY="tracy-${TRACY_VERSION}.tar.gz"
    curl -fsSL "https://github.com/wolfpld/tracy/archive/refs/tags/v${TRACY_VERSION}.tar.gz" -o "$DOWNLOADS/$TRACY_KEY"
    verify_sha256 "$DOWNLOADS/$TRACY_KEY" "$TRACY_KEY" "$TRACY_SHA256"
    tar -xzf "$DOWNLOADS/$TRACY_KEY" -C "$THIRD_PARTY"
  else
    echo "[Gamique] Tracy v$TRACY_VERSION already present (skipping; pass --force to re-download)."
  fi
fi

if [[ "$SKIP_SDL" -eq 0 ]]; then
  SDL_PREFIX="$THIRD_PARTY/SDL3-$SDL_VERSION"
  if [[ "$FORCE" -eq 1 || ! -f "$SDL_PREFIX/include/SDL3/SDL.h" ]]; then
    echo "[Gamique] Building SDL3 $SDL_VERSION from release tarball into $SDL_PREFIX..."
    SDL_KEY="SDL3-${SDL_VERSION}.tar.gz"
    curl -fsSL "https://github.com/libsdl-org/SDL/releases/download/release-${SDL_VERSION}/${SDL_KEY}" -o "$DOWNLOADS/$SDL_KEY"
    verify_sha256 "$DOWNLOADS/$SDL_KEY" "$SDL_KEY" "$SDL_SHA256"
    tar -xzf "$DOWNLOADS/$SDL_KEY" -C "$DOWNLOADS"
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
  else
    echo "[Gamique] SDL3 $SDL_VERSION already present at $SDL_PREFIX (skipping; pass --force to rebuild)."
  fi
fi

if [[ "$INCLUDE_SHADERCROSS" -eq 1 ]]; then
  SC_DIR="$THIRD_PARTY/SDL3_shadercross"
  if [[ "$FORCE" -eq 0 && -n "$(find "$SC_DIR" -maxdepth 3 -type f -name shadercross 2>/dev/null || true)" ]]; then
    echo "[Gamique] SDL3_shadercross already present at $SC_DIR (skipping; pass --force to re-download)."
  else
    if ! command -v gh >/dev/null 2>&1; then
      echo "GitHub CLI ('gh') is required for --include-shadercross. Install 'gh' (and authenticate with 'gh auth login') or build libsdl-org/SDL_shadercross from source into $SC_DIR." >&2
      exit 1
    fi
    HOST_OS="$(uname -s)"
    HOST_ARCH="$(uname -m)"
    case "${HOST_OS}_${HOST_ARCH}" in
      Linux_x86_64)  SC_ARTIFACT="SDL3_shadercross-linux-x64" ;;
      Darwin_arm64)  SC_ARTIFACT="SDL3_shadercross-macos-arm64" ;;
      Darwin_x86_64) SC_ARTIFACT="SDL3_shadercross-macos-x64" ;;
      *)
        echo "Unsupported platform for prebuilt SDL3_shadercross artifact: ${HOST_OS}_${HOST_ARCH}. Build libsdl-org/SDL_shadercross from source instead." >&2
        exit 1
        ;;
    esac
    echo "[Gamique] Finding latest successful main build of SDL3_shadercross..."
    RUN_ID="$(gh run list --repo libsdl-org/SDL_shadercross --branch main --event push --status success --limit 1 --json databaseId --jq '.[0].databaseId')"
    if [[ -z "$RUN_ID" ]]; then
      echo "Failed to locate a successful SDL3_shadercross main branch run." >&2
      exit 1
    fi
    mkdir -p "$SC_DIR"
    echo "[Gamique] Downloading $SC_ARTIFACT (run $RUN_ID)..."
    gh run download "$RUN_ID" --repo libsdl-org/SDL_shadercross --name "$SC_ARTIFACT" --dir "$SC_DIR"
    for archive in "$SC_DIR"/*.tar.gz; do
      [[ -e "$archive" ]] || continue
      tar -xzf "$archive" -C "$SC_DIR"
      rm -f "$archive"
    done
  fi
fi

echo "[Gamique] Dependencies ready in $THIRD_PARTY"
