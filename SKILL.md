---
name: cadam-3d-gen
description: Generate 3D models via two pipelines — parametric OpenSCAD CAD (code-driven, manifold, printable) and creative mesh (image-to-3D via gpt-image-2/Gemini/Flux seed images then Meshy/SAM-3D/Tripo/Hunyuan3D backends). Extracted from CADAM/Adam. Includes offline 3D viewer with bundled Three.js.
short_description: Generate parametric CAD and creative 3D mesh models.
short_description_zh: 生成参数化 CAD 模型和创意 3D Mesh 模型。
version: 2
updated: 2026-08-22T10:30:00Z
---

# CADAM 3D Generation

Generate 3D models through two distinct pipelines extracted from the CADAM (Adam) project:

1. **Parametric (OpenSCAD)** — Code-driven CAD models, manifold, 3D-printable, with live parameter editing
2. **Creative (Mesh)** — AI image-to-3D pipeline for organic/artistic models

## Before you start

If the user's message only invokes this skill (e.g. "use cadam-3d-gen skill") without a concrete request, ask what they want to generate:
- For parametric: what object, what parameters should be exposed
- For creative: what style (fast/quality/ultra), whether they have a seed image

Do not generate anything until the goal is clear.

## Pipeline 1: Parametric (OpenSCAD)

### Workflow

1. **Generate OpenSCAD code** using the system prompt from `references/prompts.md` → "Parametric System Prompt"
2. **Follow the code rules** from `references/prompts.md` → "OpenSCAD Code Rules":
   - Geometry: manifold, 3D-printable, use modules
   - BOSL2 library for advanced primitives (screws, organic shapes)
   - Parameters: snake_case, Customizer comments for UI widgets
   - Colors: `color()` calls with `*_color` parameters
3. **Compile and validate** using `scripts/generate-parametric.sh`:
   ```bash
   ./scripts/generate-parametric.sh model.scad output.stl
   ```
4. **Preview** using the offline viewer:
   ```bash
   ./scripts/serve-viewer.sh 8080 output.stl
   ```
   Then open http://localhost:8080/templates/viewer.html?file=output.stl

### Key Files

- `references/prompts.md` — Complete parametric system prompt and code rules
- `references/api-reference.md` — Tool schemas (`build_parametric_model`, `answer_user`)
- `scripts/generate-parametric.sh` — Compile OpenSCAD to STL with CADAM flags
- `assets/templates/viewer.html` — Offline 3D viewer (STL/GLB/OFF)

## Pipeline 2: Creative (Mesh)

### Workflow

1. **Generate seed image** (if needed) using `scripts/generate-seed-image.sh`:
   ```bash
   export OPENAI_API_KEY="sk-..."
   ./scripts/generate-seed-image.sh "a ceramic mug" seed.png openai
   ```
   Or use Flux:
   ```bash
   export FAL_KEY="your_fal_key"
   ./scripts/generate-seed-image.sh "a ceramic mug" seed.png flux
   ```

2. **Generate 3D mesh** using `scripts/generate-mesh.sh`:
   ```bash
   export FAL_KEY="your_fal_key"
   ./scripts/generate-mesh.sh https://example.com/seed.png fast output.glb
   ```
   
   Modes:
   - `fast` — Tripo v2.5 textureless (default, fastest)
   - `quality` — SAM 3D with segmentation
   - `ultra` — Meshy v6 Preview with PBR

3. **Preview** using the offline viewer:
   ```bash
   ./scripts/serve-viewer.sh 8080 output.glb
   ```

### Key Files

- `references/prompts.md` — Creative system prompt, `INSTRUCTIONS_3D`, prompt patterns
- `references/api-reference.md` — Tool schema (`create_mesh`), backend configs, fal.ai API patterns
- `scripts/generate-seed-image.sh` — Generate seed image via OpenAI or Flux
- `scripts/generate-mesh.sh` — Submit to fal.ai backends (Tripo/SAM/Meshy)
- `assets/templates/viewer.html` — Offline 3D viewer (STL/GLB/OFF)

## Offline 3D Viewer

The viewer at `assets/templates/viewer.html` is completely self-contained:
- **No CDN required** — uses import maps to load Three.js from `assets/viewer/`
- **Bundled libraries**: Three.js v0.160.1, OrbitControls, GLTFLoader, STLLoader, RGBELoader
- **HDR environment**: `assets/viewer/city.hdr` for realistic lighting
- **Supported formats**: STL, GLB, OFF (with per-face colors from OpenSCAD)
- **Features**: Drag-and-drop, orthographic/perspective toggle, auto-center/fit

### Viewer Usage

**Prerequisite**: Install `http-server` globally (required for production deployment):
```bash
npm install -g http-server
```

**Option 1: Serve with http-server (Recommended for deployment)**
```bash
# Serve the entire assets directory
cd assets
http-server -p 8080 --cors -c-1
# Open http://localhost:8080/templates/viewer.html
# Then drag-and-drop a model file, or use ?file= parameter:
# http://localhost:8080/templates/viewer.html?file=model.stl
```

**Option 2: Serve with script**
```bash
./scripts/serve-viewer.sh 8080 model.stl
# Opens http://localhost:8080/templates/viewer.html?file=model.stl
```

**Option 3: Direct file open (limited functionality)**
```bash
# Copy viewer.html and viewer/ directory to any web-accessible location
# Open viewer.html in browser, drag-and-drop model
# Note: Some features may not work due to CORS restrictions
```

### Viewer Assets

```
assets/
├── templates/
│   └── viewer.html          # Self-contained viewer (12KB)
└── viewer/
    ├── three.module.min.js  # Three.js core (655KB)
    ├── OrbitControls.js     # Camera controls (30KB)
    ├── GLTFLoader.js        # GLB/glTF loader (106KB)
    ├── STLLoader.js         # STL loader (10KB)
    ├── RGBELoader.js        # HDR environment loader (11KB)
    └── city.hdr             # HDR environment map (1.5MB)
```

Total size: ~2.3MB (all offline, no external dependencies)

## Environment Variables

| Variable | Purpose | Required For |
|----------|---------|--------------|
| `OPENAI_API_KEY` | gpt-image-2 seed images | Seed image generation (openai provider) |
| `GOOGLE_API_KEY` | Gemini fallback images | Fallback image generation |
| `FAL_KEY` | fal.ai backends | Mesh generation (all modes), Flux images |
| `ANTHROPIC_API_KEY` | Chat agent | AI-assisted code generation |

Get API keys:
- OpenAI: https://platform.openai.com/api-keys
- Google: https://aistudio.google.com/apikey
- fal.ai: https://fal.ai/dashboard/keys
- Anthropic: https://console.anthropic.com/

## Reference Documents

- `references/prompts.md` — All system prompts, code rules, and prompt patterns
- `references/api-reference.md` — Tool schemas, backend configs, API patterns, file formats

## Source Code Reference

Original CADAM source: `/Users/junhuang/fe/CADAM/`

| Component | Path |
|-----------|------|
| Parametric system prompt | `src/server/aiChat.ts` L134-290 |
| Creative system prompt | `src/server/aiChat.ts` L292-301 |
| Tool definitions | `shared/chatAi.ts` |
| 3D image instructions | `src/server/imageGen.ts` L16-17 |
| Mesh generation pipeline | `src/server/mesh.ts` |
| Image generation providers | `src/server/imageGen.ts` |
| OpenSCAD WASM compiler | `src/worker/openSCAD.ts` |
| Parameter parsing | `shared/parseParameters.ts` |
| Prompt generator | `src/routes/api/prompt-generator.ts` |
| 3D viewer components | `src/components/viewer/` |
| OFF parser | `src/utils/offParser.ts` |
