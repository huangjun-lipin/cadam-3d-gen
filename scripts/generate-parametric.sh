#!/usr/bin/env bash
# Generate a parametric OpenSCAD model — mirrors CADAM's openSCAD.ts logic.
#
# Usage:
#   ./generate-parametric.sh [options] <code_file.scad>
#
# Options:
#   -o <file>    Output STL file (preview: also writes <file>.off for colors)
#   -off         Also generate an OFF file (preserves per-face color from color())
#   -svg         Generate SVG instead (for 2D objects)
#   -export      Export mode (binstl + fast-csg); default is preview mode
#   -D<var>=<val>  Pass parameter overrides to OpenSCAD (repeatable)
#   -lib <name>  Force-load a library (BOSL2, BOSL, MCAD) — auto-detected otherwise
#   -v           Verbose: print the openscad command before running
#   -h           Show this help
#
# Requires: openscad CLI installed (brew install openscad on macOS)
#
# Modes (matching CADAM openSCAD.ts):
#   preview (default):
#     --backend=manifold --enable=lazy-union --enable=roof
#     dual output: -o out.stl -o out.off  (OFF preserves per-face color)
#     if stderr contains "Current top level object is not a 3D object."
#       → auto-fallback to SVG export
#   export (-export):
#     --export-format=binstl --enable=manifold --enable=fast-csg --enable=lazy-union
#     single output: -o out.stl
#
# Library detection:
#   Strips comments & strings from the .scad source, then matches
#   (include|use)\s*<LIB/  to avoid substring false-positives (BOSL2 vs BOSL).
#
# Version detection:
#   OpenSCAD 2025.x uses --backend=manifold; older (e.g. 2021.01) uses
#   --enable=manifold.  The script probes `openscad --version` once.

set -euo pipefail

# --- SECTION: globals & defaults ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(dirname "$SCRIPT_DIR")"

MODE="preview"          # preview | export
OUTPUT=""               # primary output path (STL or SVG)
WANT_OFF=false          # also write OFF companion
WANT_SVG=false          # force SVG output (2D objects)
VERBOSE=false
EXTRA_PARAMS=()         # -D... flags
FORCE_LIBS=()           # libraries forced via -lib

# Known libraries (mirrors CADAM src/lib/libraries.ts order: MCAD, BOSL2, BOSL).
# Detection uses regex so BOSL2 does not also match BOSL.
KNOWN_LIBS=(MCAD BOSL2 BOSL)

# --- SECTION: helper functions ---
die()  { echo "Error: $*" >&2; exit 1; }
info() { echo "$*" >&2; }
dbg()  { $VERBOSE && echo "[dbg] $*" >&2 || true; }

usage() {
  sed -n '2,/^$/{ s/^# \{0,1\}//; p; }' "$0"
  exit 0
}

# strip_strings_and_comments <file>
# Emits the source with string literals and comments blanked out (spaces
# preserved, newlines kept) so library-detection regexes only see active code.
# Pure-bash single-pass scanner — mirrors openSCAD.ts stripStringsAndComments().
strip_strings_and_comments() {
  local file="$1"
  awk '
  {
    line = $0
    out  = ""
    n    = length(line)
    i    = 1
    while (i <= n) {
      c = substr(line, i, 1)
      # double-quoted string (with backslash escapes)
      if (c == "\"") {
        i++
        while (i <= n) {
          cc = substr(line, i, 1)
          if (cc == "\\") { i += 2; continue }
          if (cc == "\"") { i++; break }
          i++
        }
        out = out " "
      }
      # line comment
      else if (c == "/" && substr(line, i+1, 1) == "/") {
        # rest of line is comment — emit nothing
        i = n + 1
      }
      # block comment start
      else if (c == "/" && substr(line, i+1, 1) == "*") {
        i += 2
        # scan until closing */  (may span lines — handled by outer loop via
        # a flag; for simplicity we handle single-line blocks here and let
        # multi-line blocks be handled by the RS="" trick below)
        while (i <= n) {
          if (substr(line, i, 1) == "*" && substr(line, i+1, 1) == "/") {
            i += 2; break
          }
          i++
        }
        out = out " "
      }
      else {
        out = out c
        i++
      }
    }
    print out
  }' "$file"
}

# detect_libraries <scad_file>
# Prints detected library names, one per line.
detect_libraries() {
  local scad="$1"
  local active
  active="$(strip_strings_and_comments "$scad")"
  for lib in "${KNOWN_LIBS[@]}"; do
    # (include|use)\s*<LIB/  — anchored so BOSL2 does not also match BOSL.
    if echo "$active" | grep -Eq "(include|use)[[:space:]]*<${lib}/"; then
      echo "$lib"
    fi
  done
}

# Probe OpenSCAD major version year (e.g. 2021, 2025).
# Returns "" if version cannot be parsed.
probe_openscad_year() {
  local ver
  ver="$(openscad --version 2>&1 | head -1)" || true
  # Typical: "OpenSCAD version 2021.01" or "OpenSCAD 2025.03.25"
  if [[ "$ver" =~ ([0-9]{4}) ]]; then
    echo "${BASH_REMATCH[1]}"
  fi
}

# --- SECTION: argument parsing ---
SCAD_FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)   usage ;;
    -v)          VERBOSE=true; shift ;;
    -export)     MODE="export"; shift ;;
    -off)        WANT_OFF=true; shift ;;
    -svg)        WANT_SVG=true; shift ;;
    -o)          [[ $# -ge 2 ]] || die "-o requires an argument"; OUTPUT="$2"; shift 2 ;;
    -D*)         EXTRA_PARAMS+=("$1"); shift ;;
    -lib)        [[ $# -ge 2 ]] || die "-lib requires an argument"; FORCE_LIBS+=("$2"); shift 2 ;;
    -*)          die "Unknown option: $1" ;;
    *)           [[ -z "$SCAD_FILE" ]] || die "Unexpected argument: $1"; SCAD_FILE="$1"; shift ;;
  esac
done

[[ -n "$SCAD_FILE" ]] || { usage; exit 1; }
[[ -f "$SCAD_FILE" ]] || die "SCAD file not found: $SCAD_FILE"

# If -svg is set, force output extension to .svg unless user gave one.
if $WANT_SVG && [[ -z "$OUTPUT" ]]; then
  OUTPUT="${SCAD_FILE%.scad}.svg"
fi
# Default output: same basename as input, .stl
if [[ -z "$OUTPUT" ]]; then
  OUTPUT="${SCAD_FILE%.scad}.stl"
fi

# --- SECTION: openscad detection & version probe ---
command -v openscad &>/dev/null || die "openscad not found. Install with:
  macOS: brew install openscad
  Linux: apt install openscad"

OSCAD_YEAR="$(probe_openscad_year)"
dbg "OpenSCAD year: ${OSCAD_YEAR:-unknown}"

# 2025.x switched from --enable=manifold to --backend=manifold.
# Older releases (2021.01 etc.) need the old --enable= flag.
USE_BACKEND_MANIFOLD=false
if [[ -n "$OSCAD_YEAR" && "$OSCAD_YEAR" -ge 2025 ]]; then
  USE_BACKEND_MANIFOLD=true
fi

# --- SECTION: library detection ---
# Merge auto-detected + forced libraries, deduplicated.
declare -A LIB_MAP
for lib in "${FORCE_LIBS[@]+"${FORCE_LIBS[@]}"}"; do LIB_MAP["$lib"]=1; done
while IFS= read -r lib; do
  [[ -n "$lib" ]] && LIB_MAP["$lib"]=1
done < <(detect_libraries "$SCAD_FILE")

DETECTED_LIBS=("${!LIB_MAP[@]+"${!LIB_MAP[@]}"}")
if [[ ${#DETECTED_LIBS[@]} -gt 0 ]]; then
  info "Detected libraries: ${DETECTED_LIBS[*]}"
  # Resolve library paths. Libraries live next to the script under libs/<name>/
  # (user is expected to place them there, e.g. from CADAM's /libraries/).
  LIB_SEARCH_DIRS=(
    "$SCRIPT_DIR/libs"
    "$SKILL_DIR/libs"
    "$HOME/.local/share/openscad/libraries"
  )
  LIB_INCLUDE_FLAGS=()
  for lib in "${DETECTED_LIBS[@]}"; do
    found=""
    for dir in "${LIB_SEARCH_DIRS[@]}"; do
      if [[ -d "$dir/$lib" ]]; then
        found="$dir/$lib"
        break
      fi
    done
    if [[ -n "$found" ]]; then
      # -L adds a library search path; OpenSCAD resolves <LIB/file.scad> against it.
      LIB_INCLUDE_FLAGS+=("-L" "$found")
      dbg "  $lib → $found"
    else
      info "Warning: library '$lib' detected but not found in search paths; OpenSCAD may fail."
    fi
  done
fi

# --- SECTION: build flags ---
# Manifold flag depends on version: 2025.x → --backend=manifold, else --enable=manifold.
if $USE_BACKEND_MANIFOLD; then
  MANIFOLD_FLAG="--backend=manifold"
else
  MANIFOLD_FLAG="--enable=manifold"
fi

FLAGS=()
if [[ "$MODE" == "export" ]]; then
  # exportFile() from openSCAD.ts:
  #   --export-format=binstl --enable=manifold --enable=fast-csg --enable=lazy-union
  FLAGS+=(
    --export-format=binstl
    "$MANIFOLD_FLAG"
    --enable=fast-csg
    --enable=lazy-union
  )
elif $WANT_SVG; then
  # SVG fallback / forced SVG path:
  #   --export-format=svg --backend=manifold --enable=lazy-union --enable=roof
  FLAGS+=(
    --export-format=svg
    "$MANIFOLD_FLAG"
    --enable=lazy-union
    --enable=roof
  )
else
  # preview() from openSCAD.ts:
  #   --backend=manifold --enable=lazy-union --enable=roof
  FLAGS+=(
    "$MANIFOLD_FLAG"
    --enable=lazy-union
    --enable=roof
  )
fi

# --- SECTION: run openscad ---
# Build the output arguments.
# Preview mode: primary -o OUTPUT (STL), plus -o OFF_PATH if -off requested.
# Export mode: single -o OUTPUT.
# SVG mode:    single -o OUTPUT (SVG).

OFF_PATH=""
CMD=(openscad "$SCAD_FILE")
CMD+=("${EXTRA_PARAMS[@]+"${EXTRA_PARAMS[@]}"}")
CMD+=("${LIB_INCLUDE_FLAGS[@]+"${LIB_INCLUDE_FLAGS[@]}"}")

if [[ "$MODE" == "export" ]]; then
  CMD+=(-o "$OUTPUT")
elif $WANT_SVG; then
  CMD+=(-o "$OUTPUT")
else
  # preview
  CMD+=(-o "$OUTPUT")
  if $WANT_OFF; then
    OFF_PATH="${OUTPUT%.stl}.off"
    CMD+=(-o "$OFF_PATH")
  fi
fi

CMD+=("${FLAGS[@]}")

if $VERBOSE; then
  info "Running: ${CMD[*]}"
fi

# Capture stderr so we can inspect it for the SVG-fallback trigger.
STDERR_LOG="$(mktemp)"
trap 'rm -f "$STDERR_LOG"' EXIT

info "Compiling $SCAD_FILE → $OUTPUT (mode=$MODE)"
set +e
"${CMD[@]}" 2>"$STDERR_LOG"
RC=$?
set -e
STDERR_CONTENT="$(cat "$STDERR_LOG")"
[[ -z "$STDERR_CONTENT" ]] || echo "$STDERR_CONTENT" >&2

# --- SECTION: svg fallback ---
# Mirrors openSCAD.ts preview(): if STL compile failed with
# "Current top level object is not a 3D object." → retry as SVG.
# Only applies in preview mode when not already doing SVG.
if [[ $RC -ne 0 && "$MODE" == "preview" && "$WANT_SVG" != "true" ]]; then
  if echo "$STDERR_CONTENT" | grep -qF "Current top level object is not a 3D object."; then
    SVG_OUT="${OUTPUT%.stl}.svg"
    info "STL failed: object is not 3D — falling back to SVG export → $SVG_OUT"

    SVG_FLAGS=(
      --export-format=svg
      "$MANIFOLD_FLAG"
      --enable=lazy-union
      --enable=roof
    )
    SVG_CMD=(openscad "$SCAD_FILE")
    SVG_CMD+=("${EXTRA_PARAMS[@]+"${EXTRA_PARAMS[@]}"}")
    SVG_CMD+=("${LIB_INCLUDE_FLAGS[@]+"${LIB_INCLUDE_FLAGS[@]}"}")
    SVG_CMD+=(-o "$SVG_OUT")
    SVG_CMD+=("${SVG_FLAGS[@]}")

    $VERBOSE && info "SVG fallback: ${SVG_CMD[*]}"
    set +e
    "${SVG_CMD[@]}" 2>&1 | tee - "$STDERR_LOG" >&2
    SVG_RC=$?
    set -e
    if [[ $SVG_RC -eq 0 && -f "$SVG_OUT" ]]; then
      info "SVG fallback succeeded: $SVG_OUT"
      OUTPUT="$SVG_OUT"   # report the SVG as the final output
      RC=0
    else
      die "SVG fallback also failed (rc=$SVG_RC). Original STL error preserved above."
    fi
  else
    die "OpenSCAD exited with code $RC"
  fi
elif [[ $RC -ne 0 ]]; then
  die "OpenSCAD exited with code $RC"
fi

# --- SECTION: report results ---
if [[ -f "$OUTPUT" ]]; then
  SIZE="$(ls -lh "$OUTPUT" | awk '{print $5}')"
  info "Done: $OUTPUT ($SIZE)"
else
  info "Done (no output file created)"
fi

if [[ -n "$OFF_PATH" && -f "$OFF_PATH" ]]; then
  OFF_SIZE="$(ls -lh "$OFF_PATH" | awk '{print $5}')"
  info "OFF:  $OFF_PATH ($OFF_SIZE)"
fi
