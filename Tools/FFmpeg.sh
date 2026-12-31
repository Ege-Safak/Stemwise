#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
archive=.build/ffmpeg-9.1.tar.xz
if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 3 "https://ffmpeg.org/releases/${archive##*/}" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
echo "1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433  $archive" | shasum -a 256 -c -

work=$(mktemp -d .build/ffmpeg.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
tar -xf "$archive" -C "$work" --strip-components 1
(
    cd "$work"
    export MACOSX_DEPLOYMENT_TARGET=15.0
    # Local containers and the Float32 capture pipe in, stereo PCM16 out.
    ./configure --disable-everything --disable-autodetect --disable-network \
        --disable-programs --enable-ffmpeg --disable-avdevice --disable-swscale \
        --disable-doc --disable-debug --enable-small --enable-zlib \
        --extra-ldflags=-Wl,-dead_strip --enable-protocol=file,pipe \
        --enable-demuxer=wav,w64,aiff,caf,au,flac,mp3,aac,ogg,mov,matroska,avi,asf,flv,mpegps,mpegts,ac3,eac3,ape,wv,pcm_f32le \
        --enable-parser=aac,aac_latm,ac3,flac,mpegaudio,opus,vorbis \
        --enable-decoder='pcm_*,adpcm_ima_wav,adpcm_ima_qt,adpcm_ms,flac,alac,mp1float,mp2float,mp3float,aac,aac_latm,vorbis,opus,ac3,eac3,wmav1,wmav2,wmapro,wmalossless,ape,wavpack' \
        --enable-filter=aresample,alimiter --enable-encoder=pcm_s16le --enable-muxer=pcm_s16le
    make -j"$(sysctl -n hw.ncpu)" ffmpeg
)
codesign --force --sign - "$work/ffmpeg"
mv "$work/ffmpeg" .build/ffmpeg
