#!/bin/bash
# Read the per-port bearer token written by the core for control API writes.
api_curl() {
    local port=$1 file token
    shift
    file="${SLUICE_API_TOKEN_DIR:-$HOME/Library/Application Support/Sluice}/api-token-$port"
    [[ -r $file ]] || { echo "missing control API token: $file" >&2; return 1; }
    token=$(<"$file")
    curl -H "Authorization: Bearer $token" "$@"
}
