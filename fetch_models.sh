#!/bin/bash
# Fetches what the People feature runs on, pinned to fixed upstream revisions
# and checked by SHA-256: two face models into Resources/Models and the ONNX
# Runtime library into Resources/Runtime. Skips anything already there and
# correct. build_app.sh runs this before building.
#
#   ONNX Runtime 1.32.0    MIT          https://github.com/microsoft/onnxruntime/releases/tag/v1.32.0
#   YuNet (face finder)    MIT          https://huggingface.co/opencv/face_detection_yunet
#   SFace (face matcher)   Apache-2.0   https://huggingface.co/opencv/face_recognition_sface
set -euo pipefail
cd "$(dirname "$0")"
DEST="Resources/Models"
mkdir -p "$DEST"

fetch() {  # name url sha256
    local name="$1" url="$2" sha="$3" path="$DEST/$1"
    if [ -f "$path" ] && [ "$(shasum -a 256 "$path" | cut -d' ' -f1)" = "$sha" ]; then return; fi
    echo "Downloading $name…"
    curl -fsSL --retry 3 -o "$path.part" "$url"
    if [ "$(shasum -a 256 "$path.part" | cut -d' ' -f1)" != "$sha" ]; then
        rm -f "$path.part"
        echo "ERROR: $name does not match its expected SHA-256." >&2
        exit 1
    fi
    mv "$path.part" "$path"
}

fetch yunet.onnx \
    "https://huggingface.co/opencv/face_detection_yunet/resolve/3cc26e7f1014a5ee5d74a42acee58bafc9d0a310/face_detection_yunet_2023mar.onnx" \
    8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4
fetch sface.onnx \
    "https://huggingface.co/opencv/face_recognition_sface/resolve/3d7082438a6e4551e840c9b2bb60b71e8da4b524/face_recognition_sface_2021dec.onnx" \
    0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79

# The runtime library (Apple Silicon build), unpacked from Microsoft's release archive.
RUNTIME="Resources/Runtime/libonnxruntime.dylib"
RUNTIME_SHA=51c5a25a3dfafd74f62f403e6e0dc7881d97c0e627c703a4d9548c5677abc8fd
if ! { [ -f "$RUNTIME" ] && [ "$(shasum -a 256 "$RUNTIME" | cut -d' ' -f1)" = "$RUNTIME_SHA" ]; }; then
    echo "Downloading the ONNX Runtime…"
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    curl -fsSL --retry 3 -o "$WORK/ort.tgz" \
        "https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-osx-arm64-1.32.0.tgz"
    if [ "$(shasum -a 256 "$WORK/ort.tgz" | cut -d' ' -f1)" != "8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043" ]; then
        echo "ERROR: the ONNX Runtime archive does not match its expected SHA-256." >&2
        exit 1
    fi
    tar -xzf "$WORK/ort.tgz" -C "$WORK"
    mkdir -p Resources/Runtime Resources/Licenses
    cp "$WORK/onnxruntime-osx-arm64-1.32.0/lib/libonnxruntime.1.32.0.dylib" "$RUNTIME"
    cp "$WORK/onnxruntime-osx-arm64-1.32.0/LICENSE" Resources/Licenses/onnxruntime-LICENSE.txt
    if [ "$(shasum -a 256 "$RUNTIME" | cut -d' ' -f1)" != "$RUNTIME_SHA" ]; then
        echo "ERROR: the unpacked ONNX Runtime library does not match its expected SHA-256." >&2
        exit 1
    fi
fi
