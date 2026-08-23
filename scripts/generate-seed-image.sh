#!/usr/bin/env bash
# Generate a seed image for 3D mesh generation using gpt-image-2, Gemini, or Flux.
#
# Usage:
#   ./generate-seed-image.sh <prompt> [output.png] [provider] [quality] [reference_image]
#
# Providers:
#   openai  - gpt-image-2 via OpenAI Responses API (default)
#   gemini  - Gemini 3 Pro Image Preview via Google Generative AI
#   flux    - Flux Pro via fal.ai (auto-selects kontext when reference_image is given)
#
# Parameters:
#   prompt           - Text description of the 3D model to generate
#   output           - Output file path (default: seed.png)
#   provider         - openai | gemini | flux (default: openai)
#   quality          - low | medium | high (default: high, openai only)
#                      low~$0.006, medium~$0.053, high~$0.21
#   reference_image  - Optional image path or URL for edit/multi-modal mode
#
# Requires:
#   OPENAI_API_KEY   (for openai provider)
#   GOOGLE_API_KEY   (for gemini provider)
#   FAL_KEY          (for flux provider)
#
# Examples:
#   export OPENAI_API_KEY="sk-..."
#   ./generate-seed-image.sh "a ceramic mug with handle" seed.png openai high
#   ./generate-seed-image.sh "make it red" seed.png openai high ./original.png
#
#   export GOOGLE_API_KEY="AI..."
#   ./generate-seed-image.sh "a ceramic mug with handle" seed.png gemini
#
#   export FAL_KEY="fal_..."
#   ./generate-seed-image.sh "a ceramic mug with handle" seed.png flux
#   ./generate-seed-image.sh "edit this mug" seed.png flux high ./ref.png

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <prompt> [output.png] [provider] [quality] [reference_image]"
  echo ""
  echo "Providers:"
  echo "  openai  - gpt-image-2 via OpenAI (default)"
  echo "  gemini  - Gemini 3 Pro Image Preview via Google"
  echo "  flux    - Flux Pro via fal.ai"
  echo ""
  echo "Quality (openai only): low | medium | high (default: high)"
  echo "Reference image: path or URL for edit / multi-modal mode"
  echo ""
  echo "The 3D instructions preamble is automatically prepended."
  exit 1
fi

PROMPT="$1"
OUTPUT="${2:-seed.png}"
PROVIDER="${3:-openai}"
QUALITY="${4:-high}"
REFERENCE_IMAGE="${5:-}"

# Validate quality
case "$QUALITY" in
  low|medium|high) ;;
  *)
    echo "Error: Invalid quality '$QUALITY'. Use: low, medium, high"
    exit 1
    ;;
esac

# Shared 3D instructions from CADAM
INSTRUCTIONS_3D="You are generating a fully textured and rendered 3D model. Output one centered 3D model or multiple centered objects, no text. Plain white background (or an empty background which provides optimal contrast with the textures of the 3D model), neutral lighting, and a soft shadow directly under the 3D model. Keep the entire object fully in-frame with 5–10% padding; no cropping. Make sure the description strongly impacts the form and shape of the 3D Model not just the surface texture"

FULL_PROMPT="$INSTRUCTIONS_3D $PROMPT"

echo "Generating seed image..."
echo "Prompt: $PROMPT"
echo "Provider: $PROVIDER"
echo "Quality: $QUALITY"
if [[ -n "$REFERENCE_IMAGE" ]]; then
  echo "Reference image: $REFERENCE_IMAGE"
fi
echo "Output: $OUTPUT"

# Helper: encode an image file to base64 (single line, no wrapping)
encode_image_b64() {
  local path="$1"
  if [[ ! -f "$path" ]]; then
    echo "Error: Reference image not found: $path" >&2
    exit 1
  fi
  base64 -i "$path" | tr -d '\n'
}

# Helper: check if a string looks like a URL
is_url() {
  [[ "$1" =~ ^https?:// ]]
}

case "$PROVIDER" in
  openai)
    if [[ -z "${OPENAI_API_KEY:-}" ]]; then
      echo "Error: OPENAI_API_KEY not set"
      exit 1
    fi

    echo "Calling gpt-image-2 via OpenAI Responses API..."

    # Build the input content array
    # If reference_image is provided, include it as an input_image for editing
    if [[ -n "$REFERENCE_IMAGE" ]]; then
      if is_url "$REFERENCE_IMAGE"; then
        REF_B64="$REFERENCE_IMAGE"
        REF_TYPE="url"
      else
        REF_B64=$(encode_image_b64 "$REFERENCE_IMAGE")
        REF_TYPE="base64"
      fi

      # Build input with image for editing (multi-turn or first-turn edit)
      INPUT_JSON=$(python3 -c "
import json, sys

content_parts = []

# Add the reference image
if '$REF_TYPE' == 'url':
    content_parts.append({
        'type': 'input_image',
        'image_url': '$REF_B64'
    })
else:
    content_parts.append({
        'type': 'input_image',
        'image_url': 'data:image/jpeg;base64,$REF_B64'
    })

# Add the text prompt
content_parts.append({
    'type': 'input_text',
    'text': '''$FULL_PROMPT'''
})

messages = [{'role': 'user', 'content': content_parts}]
print(json.dumps(messages))
")
    else
      INPUT_JSON=$(python3 -c "
import json
messages = [{'role': 'user', 'content': '$FULL_PROMPT'}]
print(json.dumps(messages))
")
    fi

    RESULT=$(curl -s -X POST "https://api.openai.com/v1/responses" \
      -H "Authorization: Bearer $OPENAI_API_KEY" \
      -H "Content-Type: application/json" \
      -d "{
        \"model\": \"gpt-5.4\",
        \"input\": $INPUT_JSON,
        \"tools\": [{
          \"type\": \"image_generation\",
          \"model\": \"gpt-image-2\",
          \"quality\": \"$QUALITY\",
          \"size\": \"1024x1024\",
          \"output_format\": \"jpeg\",
          \"background\": \"opaque\",
          \"moderation\": \"low\"
        }]
      }")

    # Extract image data and call_id (for multi-turn editing)
    IMAGE_B64=$(echo "$RESULT" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for item in data.get('output', []):
    if item.get('type') == 'image_generation_call' and item.get('result'):
        print(item['result'])
        break
" 2>/dev/null || echo "")

    CALL_ID=$(echo "$RESULT" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for item in data.get('output', []):
    if item.get('type') == 'image_generation_call' and item.get('id'):
        print(item['id'])
        break
" 2>/dev/null || echo "")

    if [[ -z "$IMAGE_B64" ]]; then
      echo "Error: No image in response"
      echo "Response: $RESULT" | head -50
      exit 1
    fi

    echo "$IMAGE_B64" | base64 -d > "$OUTPUT"

    if [[ -n "$CALL_ID" ]]; then
      echo "Call ID (for multi-turn editing): $CALL_ID"
    fi
    ;;

  gemini)
    if [[ -z "${GOOGLE_API_KEY:-}" ]]; then
      echo "Error: GOOGLE_API_KEY not set"
      exit 1
    fi

    echo "Calling Gemini 3 Pro Image Preview..."

    # Build contents for Gemini
    if [[ -n "$REFERENCE_IMAGE" ]]; then
      if is_url "$REFERENCE_IMAGE"; then
        echo "Error: Gemini provider requires a local file path for reference_image (not URL)"
        exit 1
      fi

      REF_B64=$(encode_image_b64 "$REFERENCE_IMAGE")

      # Detect MIME type from file extension
      MIME_TYPE=$(file -b --mime-type "$REFERENCE_IMAGE" 2>/dev/null || echo "image/png")

      CONTENTS_JSON=$(python3 -c "
import json
contents = [{
    'role': 'user',
    'parts': [
        {
            'inlineData': {
                'mimeType': '$MIME_TYPE',
                'data': '$REF_B64'
            }
        },
        {
            'text': '''$FULL_PROMPT'''
        }
    ]
}]
print(json.dumps(contents))
")
    else
      CONTENTS_JSON=$(python3 -c "
import json
contents = [{
    'role': 'user',
    'parts': [
        {
            'text': '''$FULL_PROMPT'''
        }
    ]
}]
print(json.dumps(contents))
")
    fi

    RESULT=$(curl -s -X POST \
      "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-image-preview:generateContent?key=$GOOGLE_API_KEY" \
      -H "Content-Type: application/json" \
      -d "{
        \"contents\": $CONTENTS_JSON,
        \"generationConfig\": {
          \"responseModalities\": [\"TEXT\", \"IMAGE\"]
        }
      }")

    # Extract image data from Gemini response
    IMAGE_B64=$(echo "$RESULT" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for candidate in data.get('candidates', []):
    content = candidate.get('content', {})
    for part in content.get('parts', []):
        inline_data = part.get('inlineData') or part.get('inline_data')
        if inline_data and inline_data.get('data'):
            print(inline_data['data'])
            break
    else:
        continue
    break
" 2>/dev/null || echo "")

    if [[ -z "$IMAGE_B64" ]]; then
      echo "Error: No image in Gemini response"
      echo "Response: $RESULT" | head -50
      exit 1
    fi

    echo "$IMAGE_B64" | base64 -d > "$OUTPUT"
    ;;

  flux)
    if [[ -z "${FAL_KEY:-}" ]]; then
      echo "Error: FAL_KEY not set"
      exit 1
    fi

    if [[ -n "$REFERENCE_IMAGE" ]]; then
      # Use kontext multi-modal endpoint when reference image is provided
      echo "Calling Flux Pro Kontext (multi-modal) via fal.ai..."

      if is_url "$REFERENCE_IMAGE"; then
        IMAGE_URLS="[\"$REFERENCE_IMAGE\"]"
      else
        # For local files, we need to upload or use data URI
        # fal.ai kontext accepts image_urls, so we'll use a data URI
        REF_B64=$(encode_image_b64 "$REFERENCE_IMAGE")
        MIME_TYPE=$(file -b --mime-type "$REFERENCE_IMAGE" 2>/dev/null || echo "image/png")
        IMAGE_URLS="[\"data:$MIME_TYPE;base64,$REF_B64\"]"
      fi

      RESULT=$(curl -s -X POST "https://fal.run/fal-ai/flux-pro/kontext/max/multi" \
        -H "Authorization: Key $FAL_KEY" \
        -H "Content-Type: application/json" \
        -d "{
          \"prompt\": \"$FULL_PROMPT\",
          \"image_urls\": $IMAGE_URLS,
          \"safety_tolerance\": \"6\"
        }")
    else
      # Pure text-to-image endpoint
      echo "Calling Flux Pro (text-to-image) via fal.ai..."

      RESULT=$(curl -s -X POST "https://fal.run/fal-ai/flux-pro/v1.1" \
        -H "Authorization: Key $FAL_KEY" \
        -H "Content-Type: application/json" \
        -d "{
          \"prompt\": \"$FULL_PROMPT\",
          \"safety_tolerance\": \"6\"
        }")
    fi

    IMAGE_URL=$(echo "$RESULT" | python3 -c "
import sys, json
data = json.load(sys.stdin)
images = data.get('images', [])
if images:
    print(images[0].get('url', ''))
" 2>/dev/null || echo "")

    if [[ -z "$IMAGE_URL" ]]; then
      echo "Error: No image URL in response"
      echo "Response: $RESULT" | head -50
      exit 1
    fi

    curl -s -L "$IMAGE_URL" -o "$OUTPUT"
    ;;

  *)
    echo "Error: Unknown provider '$PROVIDER'. Use: openai, gemini, flux"
    exit 1
    ;;
esac

if [[ -f "$OUTPUT" ]]; then
  SIZE=$(ls -lh "$OUTPUT" | awk '{print $5}')
  echo "Done! Saved: $OUTPUT ($SIZE)"
else
  echo "Error: Failed to save image"
  exit 1
fi
