#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${SCRIPT_DIR}/bin/coreaudio-mcp"

# Always rebuild before running smoke tests so stale binaries are never tested silently.
"${SCRIPT_DIR}/build.sh"

echo "=== Running coreaudio-mcp Automated Smoke Tests ==="

send_request() {
  local req="$1"
  printf '%s\n' "$req" | "${BIN}" 2>/dev/null
}

echo "Test 1: initialize handshake..."
RESP1=$(send_request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0"}}}')
echo "$RESP1" | grep -q '"protocolVersion":"2024-11-05"'
echo "$RESP1" | grep -q '"name":"coreaudio-mcp"'
echo "  Passed."

echo "Test 2: tools/list..."
RESP2=$(send_request '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
echo "$RESP2" | grep -q '"name":"search_apis"'
echo "$RESP2" | grep -q '"name":"get_api_details"'
echo "$RESP2" | grep -q '"name":"get_code_recipe"'
echo "$RESP2" | grep -q '"name":"check_realtime_safety"'
echo "  Passed."

echo "Test 3: tools/call search_apis..."
RESP3=$(send_request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_apis","arguments":{"query":"tap"}}}')
echo "$RESP3" | grep -q "CATapDescription"
echo "$RESP3" | grep -q "AudioHardwareCreateProcessTap"
echo "  Passed."

echo "Test 4: tools/call get_api_details..."
RESP4=$(send_request '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_api_details","arguments":{"symbol":"CATapDescription"}}}')
echo "$RESP4" | grep -q "CATapDescription"
echo "$RESP4" | grep -q "System Audio Recording"
echo "$RESP4" | grep -q "Public Apple SDK API"
echo "  Passed."

echo "Test 5: tools/call get_code_recipe..."
RESP5=$(send_request '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_code_recipe","arguments":{"recipe_id":"process_tap_setup"}}}')
echo "$RESP5" | grep -q "AudioHardwareCreateProcessTap"
echo "  Passed."

echo "Test 6: tools/call check_realtime_safety (detect unsafe malloc, Task, print, pipe escaping)..."
UNSAFE_REQ='{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"check_realtime_safety","arguments":{"code":"func render() {\n  malloc(1024)\n  Task{ await doWork() }\n  print(\"a | b\")\n}"}}}'
RESP6=$(send_request "$UNSAFE_REQ")
echo "$RESP6" | grep -q "VIOLATIONS DETECTED"
echo "$RESP6" | grep -q "Heap Allocation"
echo "$RESP6" | grep -q "Swift Concurrency"
echo "$RESP6" | grep -q "Logging or I/O"
echo "$RESP6" | grep -Fq '\\|'
echo "  Passed."

echo "Test 7: tools/call check_realtime_safety (ignores comments, strings & substring identifiers)..."
SAFE_REQ='{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"check_realtime_safety","arguments":{"code":"/* multi-line comment\n   malloc(1024)\n   Task { }\n*/\nfunc render() {\n  let msg = \"malloc(64) print(x)\" // Task { }\n  readData(ptr)\n  myOffset(4)\n  vDSP_vsmul(samples, 1, &gain, samples, 1, count)\n}"}}}'
RESP7=$(send_request "$SAFE_REQ")
echo "$RESP7" | grep -q "PASSED AUDIT"
echo "  Passed."

echo "Test 8: JSON-RPC 2.0 notifications produce no response across all methods..."
[ -z "$(send_request '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{}}')" ]
[ -z "$(send_request '{"jsonrpc":"2.0","method":"ping","params":{}}')" ]
[ -z "$(send_request '{"jsonrpc":"2.0","method":"tools/list","params":{}}')" ]
[ -z "$(send_request '{"jsonrpc":"2.0","method":"tools/call","params":{"name":"get_api_details","arguments":{"symbol":"vDSP_maxv"}}}')" ]
RESP8_MAXV=$(send_request '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"get_api_details","arguments":{"symbol":"vDSP_maxv"}}}')
echo "$RESP8_MAXV" | grep -q "vDSP_maxv"
echo "  Passed."

echo "Test 9: JSON-RPC 2.0 parse error (-32700 + id:null) vs invalid request (-32600)..."
RESP9_PARSE=$(send_request '{not valid json')
echo "$RESP9_PARSE" | grep -q '"id":null'
echo "$RESP9_PARSE" | grep -q -- '-32700'
RESP9_VER=$(send_request '{"jsonrpc":"1.0","id":9,"method":"ping"}')
echo "$RESP9_VER" | grep -q -- '-32600'
RESP9_MISSING=$(send_request '{"jsonrpc":"2.0","id":10}')
echo "$RESP9_MISSING" | grep -q -- '-32600'
echo "$RESP9_MISSING" | grep -q '"id":10'
echo "  Passed."

echo "Test 10: check_realtime_safety handles CRLF, multiline strings, C char literals & Swift interpolation..."
RESP10_SAFE=$(send_request '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"check_realtime_safety","arguments":{"code":"let s = \"\"\"\r\nmalloc(64)\r\n\"\"\"\r\nchar q = '\''\"'\'';\r\nvDSP_vsmul(src, 1, &gain, dst, 1, count)"}}}')
echo "$RESP10_SAFE" | grep -q "PASSED AUDIT"
RESP10_INTERP=$(send_request '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"check_realtime_safety","arguments":{"code":"let a = 1\r\nlet s = \"val: \\(malloc(8))\""}}}')
echo "$RESP10_INTERP" | grep -q "Line 2"
echo "$RESP10_INTERP" | grep -q "Heap Allocation"
echo "  Passed."

echo "=== All 10 Smoke Tests Passed Successfully! ==="
