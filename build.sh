#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

target="${APP:-Stemwise.app}"
if [[ "$target" != *.app || ( -e "$target" && ! -f "$target/Contents/MacOS/Stemwise" ) ]]; then
    echo "APP must be a path for a Stemwise app bundle." >&2
    exit 1
fi

if ! xcrun --no-cache metal --version >/dev/null 2>&1; then
    echo "Install Xcode’s Metal Toolchain in Xcode → Settings → Components, then run the build again." >&2
    exit 1
fi

case "$*" in
    "") ;;
    --models) Tools/Models/prepare.sh ;;
    *) echo "Usage: ./build.sh [--models]" >&2; exit 2 ;;
esac

manifest=Resources/Models/manifest.json
models=(Resources/Models/draft.mlxfn Resources/Models/stem_fission_v1_small_{encoder,separator}.safetensors)
for file in "${models[@]}"; do
    name=${file##*/}
    name=${name##*_}
    # The original Draft graph's hash doubles as its stable resume ID.
    # Fresh exports have process-specific MLX IDs and a local checksum.
    if [[ "$name" == draft.mlxfn && -f Resources/Models/draft.sha256 ]]; then
        expected=$(<Resources/Models/draft.sha256)
    else
        expected=$(plutil -extract "${name%.*}" raw "$manifest")
    fi
    if [[ ! -s "$file" || "$(shasum -a 256 "$file" | cut -d' ' -f1)" != "$expected" ]]; then
        echo "Missing or mismatched $file. Run ./build.sh --models to prepare the models and build." >&2
        exit 1
    fi
done

ffmpeg="${FFMPEG:-.build/ffmpeg}"
if [[ -z "${FFMPEG:-}" && ( ! -x "$ffmpeg" || Tools/FFmpeg.sh -nt "$ffmpeg" ) ]]; then
    Tools/FFmpeg.sh
fi
if [[ ! -x "$ffmpeg" ]] || ! lipo -verify_arch arm64 "$ffmpeg" ||
    ! otool -arch arm64 -L "$ffmpeg" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// { exit 1 }'; then
    echo "Set FFMPEG to a standalone arm64 FFmpeg linked only to macOS system libraries." >&2
    exit 1
fi

# Explicit on Swift 6.3, the default from Swift 6.4.
swift build --build-system swiftbuild --force-resolved-versions -c release --product Stemwise

mkdir -p "$(dirname "$target")"
stage=$(mktemp -d "$(dirname "$target")/.Stemwise.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Stemwise.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/"{MacOS,Resources}
cp Resources/Info.plist "$app/Contents/"
cp -c Resources/Stemwise.icns Docs/StemFission-LICENSE.txt "$manifest" "${models[@]}" "$resources/"
cp -R .build/release/{mlx-swift_Cmlx,Stemwise_Stemwise}.bundle "$resources/"
if [[ -z "${FFMPEG:-}" ]]; then cp -c Docs/FFmpeg-LICENSE.txt "$resources/"; fi
cp -c "$ffmpeg" "$resources/ffmpeg"
xcrun strip -x -o "$app/Contents/MacOS/Stemwise" .build/release/Stemwise
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

# Publish only a verified bundle, leaving the previous build intact on failure.
xcrun swift -e '
    import Foundation
    let files = FileManager.default
    let built = URL(fileURLWithPath: CommandLine.arguments[1])
    let target = URL(fileURLWithPath: CommandLine.arguments[2])
    if files.fileExists(atPath: target.path) {
        _ = try files.replaceItemAt(target, withItemAt: built)
    } else {
        try files.moveItem(at: built, to: target)
    }
' "$app" "$target"
echo "Built $target"
