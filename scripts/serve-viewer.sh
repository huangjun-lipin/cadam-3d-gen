#!/usr/bin/env bash
# Start a local HTTP server for the 3D viewer using http-server.
#
# Prerequisite: npm install -g http-server
#
# Usage:
#   ./serve-viewer.sh [port] [model_file]
#
# Examples:
#   ./serve-viewer.sh                          # port 8080, no model
#   ./serve-viewer.sh 3000                     # port 3000, no model
#   ./serve-viewer.sh 8080 mug.stl             # port 8080, auto-load mug.stl
#
# The viewer supports STL, GLB, and OFF files.
# Open http://localhost:<port> in your browser.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(dirname "$SCRIPT_DIR")"
VIEWER_DIR="$SKILL_DIR/assets"

PORT="${1:-8080}"
MODEL_FILE="${2:-}"

# Check if http-server is installed
if ! command -v http-server &>/dev/null; then
  echo "Error: http-server not found. Install with:"
  echo "  npm install -g http-server"
  exit 1
fi

# Check if port is available
if lsof -i ":$PORT" &>/dev/null; then
  echo "Warning: Port $PORT is already in use"
  echo "Try a different port: $0 <port>"
  exit 1
fi

# Build viewer URL
VIEWER_URL="http://localhost:$PORT/templates/viewer.html"

if [[ -n "$MODEL_FILE" ]]; then
  if [[ ! -f "$MODEL_FILE" ]]; then
    echo "Error: Model file not found: $MODEL_FILE"
    exit 1
  fi
  
  # Copy model to assets directory for serving
  MODEL_BASENAME=$(basename "$MODEL_FILE")
  cp "$MODEL_FILE" "$VIEWER_DIR/$MODEL_BASENAME"
  
  # Build URL with file parameter
  VIEWER_URL="$VIEWER_URL?file=$MODEL_BASENAME"
  echo "Model: $MODEL_BASENAME"
fi

echo "Starting 3D viewer server with http-server..."
echo ""
echo "Viewer: $VIEWER_URL"
echo ""
echo "Supported formats: STL, GLB, OFF"
echo "Press Ctrl+C to stop"
echo ""

# Start http-server with CORS enabled and no caching
cd "$VIEWER_DIR"
http-server -p "$PORT" --cors -c-1
