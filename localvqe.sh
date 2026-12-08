#!/bin/bash
# LocalVQE for clean.py: builds its C library from source at a pinned commit with our patch
# (localvqe.patch adds localvqe_set_prealign) and fetches the model, both into models/.
# CPU only. Needs Xcode Command Line Tools, uv and the network; no brew.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/.build/localvqe" M="$HERE/models"
COMMIT=f53063c9eb2a85f96479867d1dd911dc3bf6319b
MODEL=localvqe-v1.4-aec-200K-f32.gguf
SHA=b6e43138588a83bfe903ab5e143b4020b91c1e1629f5a575ac5855ff0003c731
URL=https://huggingface.co/LocalAI-io/LocalVQE/resolve/29ca38495cba9d6393a92a4dd890f28dd81f758d/$MODEL

mkdir -p "$M"
if ! echo "$SHA  $M/$MODEL" | shasum -a 256 -c --status 2>/dev/null; then
  curl -fsSL "$URL" -o "$M/$MODEL.part"
  echo "$SHA  $M/$MODEL.part" | shasum -a 256 -c --status \
    || { rm -f "$M/$MODEL.part"; echo "localvqe: model checksum mismatch" >&2; exit 1; }
  mv "$M/$MODEL.part" "$M/$MODEL"
fi

[ -d "$SRC/.git" ] || git clone -q https://github.com/localai-org/LocalVQE.git "$SRC"
git -C "$SRC" checkout -qf "$COMMIT" 2>/dev/null \
  || { git -C "$SRC" fetch -q origin && git -C "$SRC" checkout -qf "$COMMIT"; }
git -C "$SRC" submodule update -q --init ggml/vendor/ggml
git -C "$SRC" apply "$HERE/localvqe.patch"
uvx cmake@4.4.4 -S "$SRC/ggml" -B "$SRC/ggml/build" -DCMAKE_BUILD_TYPE=Release \
  -DLOCALVQE_BUILD_SHARED=ON -DGGML_METAL=OFF -DGGML_BLAS=OFF
uvx cmake@4.4.4 --build "$SRC/ggml/build" -j4 --target localvqe_shared
cp "$SRC/ggml/build/liblocalvqe.dylib" "$M/liblocalvqe.dylib.part"  # cp follows the version symlinks
mv "$M/liblocalvqe.dylib.part" "$M/liblocalvqe.dylib"
echo "localvqe: OK"
