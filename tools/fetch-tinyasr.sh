#!/bin/bash
# Gets the pinned TinyASR source and the five model files KehDo uses, then builds the static library.
# Needs Rust (https://rustup.rs). Output goes to vendor/tinyasr (gitignored); build.sh runs this when it is missing.
set -euo pipefail
cd "$(dirname "$0")/.."

# git checks every file against this commit, so a changed upstream cannot slip in.
COMMIT=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
DIR=vendor/tinyasr

command -v cargo >/dev/null || { echo "Rust is needed to build TinyASR: https://rustup.rs"; exit 1; }
if [ "$(git -C "$DIR" rev-parse HEAD 2>/dev/null)" != "$COMMIT" ]; then
  rm -rf "$DIR" && mkdir -p "$DIR"
  git -C "$DIR" init -q
  git -C "$DIR" remote add origin https://github.com/dkaraush/tinyasr.git
  # The full repo is 2 GB (38 language packs): fetch file contents only for the paths below.
  git -C "$DIR" sparse-checkout set --no-cone /Cargo.toml /LICENSE /src/ /include/ \
    /models/en-ru-uk.tzf.gz /models/hi-mr-ur.tzf.gz /models/ta-te-kn-ml.tzf.gz /models/silero_vad.onnx.gz /models/tinylid.bin.gz
  git -C "$DIR" fetch -q --depth 1 --filter=blob:none origin "$COMMIT"
  git -C "$DIR" checkout -q "$COMMIT"
fi

(cd "$DIR" && MACOSX_DEPLOYMENT_TARGET=14.0 cargo build -q --release --features c-api)
mkdir -p "$DIR/bundle"
gunzip -c "$DIR/models/en-ru-uk.tzf.gz" > "$DIR/bundle/en.tzf"
gunzip -c "$DIR/models/hi-mr-ur.tzf.gz" > "$DIR/bundle/hi.tzf"
gunzip -c "$DIR/models/ta-te-kn-ml.tzf.gz" > "$DIR/bundle/te.tzf"
gunzip -c "$DIR/models/silero_vad.onnx.gz" > "$DIR/bundle/vad.onnx"
gunzip -c "$DIR/models/tinylid.bin.gz" > "$DIR/bundle/tinylid.bin"
cp "$DIR/LICENSE" "$DIR/bundle/LICENSE-TinyASR.txt"
echo "TinyASR ready in $DIR"
