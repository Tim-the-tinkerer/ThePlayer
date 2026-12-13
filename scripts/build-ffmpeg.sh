#!/bin/bash
# Build a decode-only FFmpeg 9.1 for The Player.
# Encoders, muxers, filters, and network libraries are left out.
# Decoders, demuxers, VideoToolbox, and the audio resampler stay.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
PREFIX="${ROOT}/ThirdParty/ffmpeg"
STAMP="${PREFIX}/.decode-only-9.1"
SRC_ROOT="${ROOT}/ThirdParty/src"
SRC="${SRC_ROOT}/ffmpeg-9.1"
TARBALL="${SRC_ROOT}/ffmpeg-9.1.tar.xz"
URL="https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz"

# The installed libraries are what the app links. The tarball and the
# unpacked build tree are only needed while compiling, and they dominate
# the size of a copy of this project.
clean_source_tree() {
    rm -rf "${SRC_ROOT}" "${ROOT}/ThirdParty/pkgconfig"
}

# The installed dylibs record this directory in their install names.
# A copy of the project in another folder still has those old paths.
cache_built_here() {
    local lib="${PREFIX}/lib/libavcodec.dylib"
    [[ -f "${STAMP}" && -f "${lib}" && -f "${PREFIX}/include/libavcodec/avcodec.h" ]] || return 1
    local listing
    listing="$(otool -L "${lib}" 2>/dev/null)" || return 1
    local foreign
    foreign="$(printf '%s\n' "${listing}" | awk 'NR>1 { print $1 }' | grep 'ThirdParty/ffmpeg/' | grep -v -F "${PREFIX}/" || true)"
    [[ -z "${foreign}" ]]
}

if cache_built_here; then
    clean_source_tree
    echo "FFMPEG_BUILD_OK already built"
    exit 0
fi
if [[ -d "${PREFIX}" ]]; then
    echo "Cached FFmpeg was built for a different directory. Rebuilding..."
    rm -rf "${PREFIX}"
fi

mkdir -p "${SRC_ROOT}"
if [[ ! -f "${TARBALL}" ]]; then
    echo "Downloading FFmpeg 9.1..."
    curl -L --fail --retry 3 -o "${TARBALL}.partial" "${URL}"
    mv "${TARBALL}.partial" "${TARBALL}"
fi
if [[ ! -f "${SRC}/configure" ]]; then
    echo "Unpacking FFmpeg 9.1..."
    rm -rf "${SRC}"
    tar -xJf "${TARBALL}" -C "${SRC_ROOT}"
fi

# FFmpeg's lzma probe is check_lib lzma.h -llzma, not pkg-config.
# Homebrew keeps that header off the default compiler path.
LZMA_CFLAGS=""
LZMA_LDFLAGS=""
if pkg-config --exists liblzma; then
    LZMA_CFLAGS="$(pkg-config --cflags liblzma)"
    LZMA_LDFLAGS="$(pkg-config --libs-only-L liblzma)"
elif [[ -d /opt/homebrew/opt/xz ]]; then
    LZMA_CFLAGS="-I/opt/homebrew/opt/xz/include"
    LZMA_LDFLAGS="-L/opt/homebrew/opt/xz/lib"
elif [[ -d /usr/local/opt/xz ]]; then
    LZMA_CFLAGS="-I/usr/local/opt/xz/include"
    LZMA_LDFLAGS="-L/usr/local/opt/xz/lib"
fi
export PKG_CONFIG_PATH="/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/ffmpeg/lib/pkgconfig:/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

echo "Configuring decode-only FFmpeg..."
cd "${SRC}"
./configure \
    --prefix="${PREFIX}" \
    --enable-shared \
    --disable-static \
    --disable-programs \
    --disable-doc \
    --disable-debug \
    --disable-gpl \
    --disable-encoders \
    --disable-muxers \
    --disable-filters \
    --disable-avdevice \
    --disable-network \
    --disable-autodetect \
    --enable-pthreads \
    --enable-version3 \
    --enable-videotoolbox \
    --enable-audiotoolbox \
    --enable-libdav1d \
    --enable-libopus \
    --enable-libvpx \
    --enable-lzma \
    --enable-zlib \
    --enable-bzlib \
    --enable-swscale \
    --enable-swresample \
    --extra-version=decode \
    --cc=clang \
    --extra-cflags="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET} ${LZMA_CFLAGS}" \
    --extra-ldflags="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET} ${LZMA_LDFLAGS}"

echo "Compiling decode-only FFmpeg..."
make -j"${JOBS}"
make install
echo "decode-only 9.1" > "${STAMP}"
clean_source_tree
echo "FFMPEG_BUILD_OK ${PREFIX}"
