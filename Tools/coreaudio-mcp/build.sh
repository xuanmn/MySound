#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="${SCRIPT_DIR}/bin"
mkdir -p "${BIN_DIR}"

SWIFT_FILES=()
while IFS= read -r -d '' file; do
  SWIFT_FILES+=("$file")
done < <(find "${SCRIPT_DIR}/Sources" -type f -name "*.swift" -print0)

swiftc -O \
  -swift-version 6 -strict-concurrency=complete \
  -target arm64-apple-macos14.2 \
  -framework Foundation \
  "${SWIFT_FILES[@]}" \
  -o "${BIN_DIR}/coreaudio-mcp"

chmod +x "${BIN_DIR}/coreaudio-mcp"
echo "Successfully compiled: ${BIN_DIR}/coreaudio-mcp"
