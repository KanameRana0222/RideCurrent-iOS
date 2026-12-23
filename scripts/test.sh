#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun --sdk macosx swiftc Core/*.swift Tests/main.swift -o build/SessionTests
build/SessionTests
