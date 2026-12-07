#!/bin/bash
# Собирает ./macscreen (нужен Xcode или Command Line Tools)
set -euo pipefail
cd "$(dirname "$0")"
swiftc -O -swift-version 5 -o macscreen Sources/*.swift
echo "ok: $(pwd)/macscreen"
