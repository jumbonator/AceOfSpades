#!/usr/bin/env bash
# Build the AceOfSpades engine image with Apple `container` (BuildKit).
# Image is linux/amd64 (engine is x86_64-only) and runs via Rosetta on Apple Silicon.
# Run once after installing Apple `container`; AceOfSpades.app then runs this image.
set -euo pipefail
cd "$(dirname "$0")/engine"

if ! command -v container >/dev/null 2>&1; then
    echo "ERROR: Apple 'container' not installed."
    echo "  Download the signed .pkg from https://github.com/apple/container/releases,"
    echo "  install it, then re-run this script."
    exit 1
fi

echo "==> Starting container subsystem (auto-installs default kernel on first run)"
container system start --enable-kernel-install || true

echo "==> Building aceofspades-engine:latest (linux/amd64, via Rosetta)"
container build --arch amd64 -t aceofspades-engine:latest .

echo "==> Built aceofspades-engine:latest"
echo "    AceOfSpades will run it automatically. Manual run:"
echo "    container run -d --name aceofspades-engine --arch amd64 -p 127.0.0.1:6878:6878 aceofspades-engine:latest"
