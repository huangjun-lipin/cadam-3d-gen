#!/usr/bin/env bash
# Generate a creative 3D mesh via fal.ai APIs.
#
# Usage:
#   ./generate-mesh.sh <image_url> [mode] [output.glb] [polygonCount] [topology]
#
# Modes:
#   fast    - Tripo v2.5 textureless (default, fastest)
#   quality - SAM 3D with full Moondream3→Gemini→SAM segmentation pipeline
#   ultra   - Meshy v6 Preview with PBR
#
# Optional params:
#   polygonCount - target polygon/face count (mode-specific clamping applied)
#   topology     - quads|polys (ultra mode only; maps to quad|triangle for Meshy)
#
# Requires:
#   FAL_KEY        - fal.ai API key (all modes)
#   GOOGLE_API_KEY - Google AI key (quality mode only, for Gemini genericization)
#
# Example:
#   export FAL_KEY="your_fal_key"
#   export GOOGLE_API_KEY="your_google_key"
#   ./generate-mesh.sh https://example.com/seed.png quality output.glb 10000

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <image_url> [mode] [output.glb] [polygonCount] [topology]"
  echo ""
  echo "Modes:"
  echo "  fast    - Tripo v2.5 textureless (default)"
  echo "  quality - SAM 3D with Moondream3→Gemini→SAM segmentation pipeline"
  echo "  ultra   - Meshy v6 Preview with PBR"
  echo ""
  echo "Optional:"
  echo "  polygonCount - target polygon/face count"
  echo "  topology     - quads|polys (ultra mode only)"
  echo ""
  echo "Requires FAL_KEY; quality mode also requires GOOGLE_API_KEY"
  exit 1
fi

IMAGE_URL="$1"
MODE="${2:-fast}"
OUTPUT="${3:-output.glb}"
POLYGON_COUNT="${4:-}"
MESH_TOPOLOGY="${5:-}"

if [[ -z "${FAL_KEY:-}" ]]; then
  echo "Error: FAL_KEY environment variable not set"
  echo "Get your key at https://fal.ai/dashboard/keys"
  exit 1
fi

echo "Generating mesh from: $IMAGE_URL"
echo "Mode: $MODE"
echo "Output: $OUTPUT"
[[ -n "$POLYGON_COUNT" ]] && echo "Polygon count: $POLYGON_COUNT"
[[ -n "$MESH_TOPOLOGY" ]] && echo "Topology: $MESH_TOPOLOGY"

# ── Helper: submit a fal.ai queue job and return the JSON response ──
fal_submit() {
  local endpoint="$1"
  local payload="$2"
  curl -s -X POST "https://queue.fal.run/${endpoint}" \
    -H "Authorization: Key ${FAL_KEY}" \
    -H "Content-Type: application/json" \
    -d "$payload"
}

# ── Helper: run a fal.ai queue job synchronously (submit + poll) ──
# Returns the final result JSON on stdout.
fal_run_sync() {
  local endpoint="$1"
  local payload="$2"
  local label="$3"

  echo "  → Submitting ${label}..."
  local RESULT
  RESULT=$(fal_submit "$endpoint" "$payload")

  local REQUEST_ID
  REQUEST_ID=$(echo "$RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('request_id',''))" 2>/dev/null || echo "")

  if [[ -z "$REQUEST_ID" ]]; then
    echo "  ✗ Failed to submit ${label}"
    echo "  Response: $RESULT"
    return 1
  fi

  echo "  → Job ${REQUEST_ID} submitted, polling..."
  fal_poll "$REQUEST_ID"
}

# ── Helper: poll a fal.ai queue job until completion ──
# Returns the final result JSON on stdout.
fal_poll() {
  local request_id="$1"
  while true; do
    local STATUS_RESP
    STATUS_RESP=$(curl -s "https://queue.fal.run/${request_id}/status" \
      -H "Authorization: Key ${FAL_KEY}")

    local STATUS
    STATUS=$(echo "$STATUS_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")

    if [[ "$STATUS" == "COMPLETED" ]]; then
      curl -s "https://queue.fal.run/${request_id}" \
        -H "Authorization: Key ${FAL_KEY}"
      return 0
    elif [[ "$STATUS" == "FAILED" ]]; then
      echo "  ✗ Job ${request_id} failed" >&2
      echo "  Response: $STATUS_RESP" >&2
      return 1
    elif [[ "$STATUS" == "IN_QUEUE" || "$STATUS" == "IN_PROGRESS" ]]; then
      echo "  … ${STATUS} (waiting...)" >&2
      sleep 5
    else
      echo "  ✗ Unknown status: $STATUS" >&2
      echo "  Response: $STATUS_RESP" >&2
      return 1
    fi
  done
}

# ── Helper: extract mesh URL from final result JSON ──
extract_mesh_url() {
  python3 -c "
import sys, json
data = json.load(sys.stdin)
for key in ['mesh', 'model', 'output', 'model_mesh']:
    if key in data:
        val = data[key]
        if isinstance(val, dict):
            print(val.get('url', val.get('location', '')))
        elif isinstance(val, str):
            print(val)
        break
" 2>/dev/null
}

# ══════════════════════════════════════════════════════════════════════════════
# MODE DISPATCH
# ══════════════════════════════════════════════════════════════════════════════

case "$MODE" in

# ────────────────────────────────────────────────────────────────────────────
# FAST MODE — Tripo v2.5 textureless
# ────────────────────────────────────────────────────────────────────────────
fast)
  # face_limit: clamp to max 50000
  FACE_LIMIT=50000
  if [[ -n "$POLYGON_COUNT" ]]; then
    FACE_LIMIT=$(python3 -c "print(min(int('${POLYGON_COUNT}'), 50000))")
  fi

  echo "Submitting to Tripo v2.5 (textureless, face_limit=${FACE_LIMIT})..."
  RESULT=$(fal_submit "tripo3d/tripo/v2.5/image-to-3d" "{
    \"image_url\": \"${IMAGE_URL}\",
    \"texture\": \"no\",
    \"orientation\": \"default\",
    \"face_limit\": ${FACE_LIMIT}
  }")
  ;;

# ────────────────────────────────────────────────────────────────────────────
# ULTRA MODE — Meshy v6 Preview with PBR
# ────────────────────────────────────────────────────────────────────────────
ultra)
  # topology: quads → 'quad', anything else → 'triangle'
  if [[ "$MESH_TOPOLOGY" == "quads" ]]; then
    MESHY_TOPOLOGY="quad"
  else
    MESHY_TOPOLOGY="triangle"
  fi

  # target_polycount: default 30000, clamp [200, 300000]
  TARGET_POLYCOUNT=30000
  if [[ -n "$POLYGON_COUNT" ]]; then
    TARGET_POLYCOUNT=$(python3 -c "print(max(200, min(300000, int('${POLYGON_COUNT}'))))")
  fi

  echo "Submitting to Meshy v6 Preview (topology=${MESHY_TOPOLOGY}, polycount=${TARGET_POLYCOUNT})..."
  RESULT=$(fal_submit "fal-ai/meshy/v6-preview/image-to-3d" "{
    \"image_url\": \"${IMAGE_URL}\",
    \"topology\": \"${MESHY_TOPOLOGY}\",
    \"target_polycount\": ${TARGET_POLYCOUNT},
    \"symmetry_mode\": \"auto\",
    \"should_remesh\": true,
    \"should_texture\": true,
    \"enable_pbr\": true
  }")
  ;;

# ────────────────────────────────────────────────────────────────────────────
# QUALITY MODE — SAM 3D full pipeline
#   1. Moondream3 long caption
#   2. Gemini 2.5 Flash Lite genericization
#   3. SAM-3/image segmentation (simple → caption → box fallback)
#   4. SAM-3/3d-objects
# ────────────────────────────────────────────────────────────────────────────
quality)
  if [[ -z "${GOOGLE_API_KEY:-}" ]]; then
    echo "Error: GOOGLE_API_KEY required for quality mode (Gemini genericization)"
    exit 1
  fi

  echo "=== QUALITY MODE: SAM 3D Pipeline ==="
  echo "Step 1: Moondream3 long caption..."

  # Step 1: Get long caption from Moondream3
  MOONDREAM_RESULT=$(fal_submit "fal-ai/moondream3-preview/caption" "{
    \"length\": \"long\",
    \"image_url\": \"${IMAGE_URL}\"
  }")

  MOONDREAM_REQUEST_ID=$(echo "$MOONDREAM_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('request_id',''))" 2>/dev/null || echo "")

  if [[ -z "$MOONDREAM_REQUEST_ID" ]]; then
    echo "Warning: Moondream3 submission failed, continuing without caption"
    LONG_CAPTION=""
  else
    echo "  Polling Moondream3..."
    MOONDREAM_FINAL=$(fal_poll "$MOONDREAM_REQUEST_ID")
    LONG_CAPTION=$(echo "$MOONDREAM_FINAL" | python3 -c "
import sys, json
data = json.load(sys.stdin)
print(data.get('output', '') if isinstance(data, dict) else '')
" 2>/dev/null || echo "")

    if [[ -n "$LONG_CAPTION" ]]; then
      echo "  Caption: ${LONG_CAPTION:0:100}..."

      # Step 2: Genericize caption with Gemini 2.5 Flash Lite
      echo "Step 2: Genericizing caption with Gemini..."

      GENERICIZE_PROMPT="Replace ALL character names, brand names, IP names, and proper nouns with generic visual descriptions. Keep sentence structure intact.

Rules:
- Replace ANY character name (Pikachu, Sonic, Mario, Dexter, SpongeBob, etc.) with visual descriptions
- \"Pikachu\" -> \"yellow creature with pointed ears\"
- \"Sonic\" -> \"blue spiky creature\"
- \"Dexter\" -> \"boy with glasses\" or \"humanoid figure\"
- \"SpongeBob\" -> \"yellow sponge creature\"
- Remove references like \"from Dexter's Laboratory\" or \"from Pokemon\"
- Keep color, pose, action, and position descriptions
- Keep ALL non-name words exactly the same

Input: ${LONG_CAPTION}

Output:"

      GEMINI_RESPONSE=$(curl -s -X POST \
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash-lite:generateContent?key=${GOOGLE_API_KEY}" \
        -H "Content-Type: application/json" \
        -d "{
          \"contents\": [{
            \"parts\": [{\"text\": \"${GENERICIZE_PROMPT}\"}]
          }]
        }")

      GENERICIZED=$(echo "$GEMINI_RESPONSE" | python3 -c "
import sys, json
data = json.load(sys.stdin)
try:
    text = data['candidates'][0]['content']['parts'][0]['text'].strip()
    print(text)
except:
    print('')
" 2>/dev/null || echo "")

      if [[ -n "$GENERICIZED" ]]; then
        LONG_CAPTION="$GENERICIZED"
        echo "  Genericized: ${LONG_CAPTION:0:100}..."
      else
        echo "  Warning: Gemini genericization failed, using original caption"
      fi
    fi
  fi

  # Step 3: Try SAM-3/image segmentation
  echo "Step 3: SAM-3/image segmentation..."
  MASK_URL=""
  MIN_SCORE=0.25

  # Try simple prompt first
  echo "  Trying 'all the 3d models in the image'..."
  SAM_SIMPLE_RESULT=$(fal_submit "fal-ai/sam-3/image" "{
    \"image_url\": \"${IMAGE_URL}\",
    \"prompt\": \"all the 3d models in the image\",
    \"apply_mask\": false,
    \"include_scores\": true
  }")

  SAM_SIMPLE_REQUEST_ID=$(echo "$SAM_SIMPLE_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('request_id',''))" 2>/dev/null || echo "")

  if [[ -n "$SAM_SIMPLE_REQUEST_ID" ]]; then
    SAM_SIMPLE_FINAL=$(fal_poll "$SAM_SIMPLE_REQUEST_ID")

    # Extract score and mask URL
    read -r SIMPLE_SCORE SIMPLE_MASK < <(echo "$SAM_SIMPLE_FINAL" | python3 -c "
import sys, json
data = json.load(sys.stdin)
masks = data.get('masks', [])
scores = data.get('scores', [])
score = scores[0] if scores and isinstance(scores[0], (int, float)) else 0
mask_url = ''
if masks and isinstance(masks[0], dict):
    mask_url = masks[0].get('url', '')
print(f'{score} {mask_url}')
" 2>/dev/null || echo "0 ")

    echo "  Simple prompt score: $SIMPLE_SCORE"

    if (( $(echo "$SIMPLE_SCORE >= $MIN_SCORE" | bc -l) )) && [[ -n "$SIMPLE_MASK" ]]; then
      MASK_URL="$SIMPLE_MASK"
      echo "  ✓ Using simple prompt mask"
    fi
  fi

  # Fallback to genericized caption if simple failed
  if [[ -z "$MASK_URL" && -n "$LONG_CAPTION" ]]; then
    echo "  Trying genericized caption fallback..."
    SAM_CAPTION_RESULT=$(fal_submit "fal-ai/sam-3/image" "{
      \"image_url\": \"${IMAGE_URL}\",
      \"prompt\": $(echo "$LONG_CAPTION" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))"),
      \"apply_mask\": false,
      \"include_scores\": true
    }")

    SAM_CAPTION_REQUEST_ID=$(echo "$SAM_CAPTION_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('request_id',''))" 2>/dev/null || echo "")

    if [[ -n "$SAM_CAPTION_REQUEST_ID" ]]; then
      SAM_CAPTION_FINAL=$(fal_poll "$SAM_CAPTION_REQUEST_ID")

      read -r CAPTION_SCORE CAPTION_MASK < <(echo "$SAM_CAPTION_FINAL" | python3 -c "
import sys, json
data = json.load(sys.stdin)
masks = data.get('masks', [])
scores = data.get('scores', [])
score = scores[0] if scores and isinstance(scores[0], (int, float)) else 0
mask_url = ''
if masks and isinstance(masks[0], dict):
    mask_url = masks[0].get('url', '')
print(f'{score} {mask_url}')
" 2>/dev/null || echo "0 ")

      echo "  Caption prompt score: $CAPTION_SCORE"

      if (( $(echo "$CAPTION_SCORE >= $MIN_SCORE" | bc -l) )) && [[ -n "$CAPTION_MASK" ]]; then
        MASK_URL="$CAPTION_MASK"
        echo "  ✓ Using caption fallback mask"
      fi
    fi
  fi

  # Step 4: Build SAM-3/3d-objects input
  echo "Step 4: SAM-3/3d-objects generation..."

  if [[ -n "$MASK_URL" ]]; then
    echo "  Using mask URL: ${MASK_URL:0:50}..."
    SAM3D_PAYLOAD="{
      \"image_url\": \"${IMAGE_URL}\",
      \"mask_urls\": [\"${MASK_URL}\"]
    }"
  else
    echo "  No valid mask, using full-image box fallback"
    SAM3D_PAYLOAD="{
      \"image_url\": \"${IMAGE_URL}\",
      \"box_prompts\": [{\"x_min\": 51, \"y_min\": 51, \"x_max\": 973, \"y_max\": 973, \"object_id\": 1}]
    }"
  fi

  RESULT=$(fal_submit "fal-ai/sam-3/3d-objects" "$SAM3D_PAYLOAD")

  # Parse request_id for quality mode
  REQUEST_ID=$(echo "$RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('request_id',''))" 2>/dev/null || echo "")

  if [[ -z "$REQUEST_ID" ]]; then
    echo "Error: Failed to submit SAM 3D job"
    echo "Response: $RESULT"
    exit 1
  fi

  echo "Job submitted: $REQUEST_ID"
  echo "Polling for completion..."

  # Poll for result (quality mode has its own polling loop)
  while true; do
    STATUS_RESP=$(curl -s "https://queue.fal.run/$REQUEST_ID/status" \
      -H "Authorization: Key $FAL_KEY")

    STATUS=$(echo "$STATUS_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")

    if [[ "$STATUS" == "COMPLETED" ]]; then
      echo "Job completed!"

      RESULT_RESP=$(curl -s "https://queue.fal.run/$REQUEST_ID" \
        -H "Authorization: Key $FAL_KEY")

      MESH_URL=$(echo "$RESULT_RESP" | extract_mesh_url)

      if [[ -z "$MESH_URL" ]]; then
        echo "Warning: Could not extract mesh URL from response"
        echo "Full response: $RESULT_RESP"
        exit 1
      fi

      echo "Downloading mesh to: $OUTPUT"
      curl -s -L "$MESH_URL" -o "$OUTPUT"

      if [[ -f "$OUTPUT" ]]; then
        SIZE=$(ls -lh "$OUTPUT" | awk '{print $5}')
        echo "Done! Size: $SIZE"
      else
        echo "Error: Download failed"
        exit 1
      fi
      break

    elif [[ "$STATUS" == "FAILED" ]]; then
      echo "Error: Job failed"
      echo "Response: $STATUS_RESP"
      exit 1

    elif [[ "$STATUS" == "IN_QUEUE" || "$STATUS" == "IN_PROGRESS" ]]; then
      echo "Status: $STATUS (waiting...)"
      sleep 5

    else
      echo "Unknown status: $STATUS"
      echo "Response: $STATUS_RESP"
      exit 1
    fi
  done
  ;;

*)
  echo "Error: Unknown mode '$MODE'. Use: fast, quality, or ultra"
  exit 1
  ;;
esac

# ══════════════════════════════════════════════════════════════════════════════
# PARALLEL POLLING & DOWNLOAD (for fast/ultra — quality handles its own flow)
# ══════════════════════════════════════════════════════════════════════════════

if [[ "$MODE" != "quality" ]]; then
  # Parse request_id
  REQUEST_ID=$(echo "$RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('request_id',''))" 2>/dev/null || echo "")

  if [[ -z "$REQUEST_ID" ]]; then
    echo "Error: Failed to submit job"
    echo "Response: $RESULT"
    exit 1
  fi

  echo "Job submitted: $REQUEST_ID"
  echo "Polling for completion..."

  # Poll for result
  while true; do
    STATUS_RESP=$(curl -s "https://queue.fal.run/$REQUEST_ID/status" \
      -H "Authorization: Key $FAL_KEY")

    STATUS=$(echo "$STATUS_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")

    if [[ "$STATUS" == "COMPLETED" ]]; then
      echo "Job completed!"

      # Get result
      RESULT_RESP=$(curl -s "https://queue.fal.run/$REQUEST_ID" \
        -H "Authorization: Key $FAL_KEY")

      # Extract mesh URL
      MESH_URL=$(echo "$RESULT_RESP" | extract_mesh_url)

      if [[ -z "$MESH_URL" ]]; then
        echo "Warning: Could not extract mesh URL from response"
        echo "Full response: $RESULT_RESP"
        exit 1
      fi

      echo "Downloading mesh to: $OUTPUT"
      curl -s -L "$MESH_URL" -o "$OUTPUT"

      if [[ -f "$OUTPUT" ]]; then
        SIZE=$(ls -lh "$OUTPUT" | awk '{print $5}')
        echo "Done! Size: $SIZE"
      else
        echo "Error: Download failed"
        exit 1
      fi
      break

    elif [[ "$STATUS" == "FAILED" ]]; then
      echo "Error: Job failed"
      echo "Response: $STATUS_RESP"
      exit 1

    elif [[ "$STATUS" == "IN_QUEUE" || "$STATUS" == "IN_PROGRESS" ]]; then
      echo "Status: $STATUS (waiting...)"
      sleep 5

    else
      echo "Unknown status: $STATUS"
      echo "Response: $STATUS_RESP"
      exit 1
    fi
  done
fi
