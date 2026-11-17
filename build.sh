#!/bin/sh
# Builds the fitlock binary into ./build/fitlock.
set -e
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 -framework AppKit -framework Network -framework CryptoKit -framework WebKit -framework AVFoundation \
  -framework CoreAudio -framework CoreMediaIO \
  -o build/fitlock Sources/*.swift
echo "built build/fitlock"
