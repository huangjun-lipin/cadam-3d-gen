# CADAM 3D Generation — API Reference

> Modeling-only API reference. All parameters verbatim from the CADAM codebase.

---

## 1. Tool Definitions

Three tools exposed to the AI agent, each defined with `tool()` from the `ai` SDK with Zod schemas.

### 1.1 `build_parametric_model`

Create or update a complete OpenSCAD CAD artifact. After the browser compiles it, inspect the returned multi-view preview sheet and call this tool again if the model needs another revision.

**Input Schema** (`parametricArtifactSchema`):

```typescript
z.object({
  title: z.string().min(1),          // Display name for the artifact
  version: z.string().default('v1'), // Semantic version tag
  code: z.string().min(20),          // Full OpenSCAD source code (min 20 chars)
})
```

**Output Schema** (`parametricCompileOutputSchema`):

```typescript
z.object({
  status: z.literal('success'),
  message: z.string(),
  inspection: z.object({
    views: z.array(
      z.enum(['ISO', 'FRONT', 'BACK', 'LEFT', 'RIGHT', 'TOP', 'BOTTOM'])
    ),
    imageAttached: z.boolean(),
  }).optional(),
})
```

### 1.2 `answer_user`

Send the final user-facing chat message. Use this for normal non-CAD replies, and after a CAD build when the multi-view preview satisfies the user request.

**Input Schema** (`answerUserSchema`):

```typescript
z.object({
  message: z.string().min(1), // The text message to display to the user
})
```

**Output Schema**: Same as input (`answerUserSchema`) — echoed back for confirmation.

### 1.3 `create_mesh`

Create a 3D mesh from text, images, or an existing mesh plus edit instructions.

**Input Schema** (`createMeshInputSchema`):

```typescript
z.object({
  text: z.string().optional(),                          // Text description / edit instruction
  imageIds: z.array(z.string()).optional(),             // Reference image IDs from storage
  meshId: z.string().optional(),                        // Existing mesh to edit (branch anchor)
  model: z.enum(['fast', 'quality', 'ultra']).optional(), // Generation quality tier
  meshTopology: z.enum(['quads', 'polys']).optional(),  // Quad vs triangle topology
  polygonCount: z.number().optional(),                  // Target polygon/face count
})
```

**Output Schema** (`createMeshOutputSchema`):

```typescript
z.object({
  id: z.string(),                                  // UUID of the created mesh record
  fileType: z.enum(['glb', 'stl', 'obj', 'fbx']), // Output file format
})
```

**File type selection logic** (from `handleMeshRequest`):

```typescript
// For quad topology, allow user to choose format (default to FBX for better quad support)
if ((model === 'quality' || model === 'ultra') && meshTopology === 'quads') {
  fileType = preferredFormat || 'fbx';
} else {
  // For non-quad topology, default to GLB
  fileType = 'glb';
}
```

---

## 2. Mesh Generation Pipeline

Three quality tiers route to different 3D backends.

### 2.1 Ultra Mode — Meshy v6 Preview

**Endpoint**: `fal-ai/meshy/v6-preview/image-to-3d`

```typescript
// Topology: default to triangle (Meshy standard), but respect quad if requested
const meshyTopology = meshTopology === 'quads' ? 'quad' : 'triangle';

// Polycount: default 30000, clamp between 200 and 300000 (Meshy v6 API limit)
const safePolycount = polygonCount
  ? Math.max(200, Math.min(300000, polygonCount))
  : 30000;

const meshyInput = {
  image_url: baseImageUrl,
  topology: meshyTopology as 'quad' | 'triangle',
  target_polycount: safePolycount,
  symmetry_mode: 'auto' as const,
  should_remesh: true,
  should_texture: true,
  enable_pbr: true,   // PBR textures for max quality
};
```

**Parameter summary**:

| Parameter | Type | Default | Range | Notes |
|-----------|------|---------|-------|-------|
| `image_url` | `string` | — | — | Generated seed image URL |
| `topology` | `'quad' \| 'triangle'` | `'triangle'` | — | `'quad'` when `meshTopology === 'quads'` |
| `target_polycount` | `number` | `30000` | `200`–`300000` | Clamped via `Math.max(200, Math.min(300000, ...))` |
| `symmetry_mode` | `'auto'` | `'auto'` | — | Auto-detect symmetry |
| `should_remesh` | `boolean` | `true` | — | Always remesh |
| `should_texture` | `boolean` | `true` | — | Always texture |
| `enable_pbr` | `boolean` | `true` | — | PBR material textures |

Ultra has its own image generation sub-stages and skips the shared initial image generation block. It generates its own seed image inside the ultra code path.

### 2.2 Quality Mode — SAM 3D (Four-Step Pipeline)

**Endpoint**: `fal-ai/sam-3/3d-objects`

#### Step 1: Moondream3 Captioning

```typescript
const longResult = await fal.subscribe('fal-ai/moondream3-preview/caption', {
  input: { length: 'long', image_url: imageUrl },
});
// Extract: longData.output (string)
```

#### Step 2: Gemini Genericize Caption

Replace character/brand/IP names with visual descriptions to avoid copyright issues:

```typescript
const genericizePrompt = `Replace ALL character names, brand names, IP names, and proper nouns with generic visual descriptions. Keep sentence structure intact.

Rules:
- Replace ANY character name (Pikachu, Sonic, Mario, Dexter, SpongeBob, etc.) with visual descriptions
- "Pikachu" -> "yellow creature with pointed ears"
- "Sonic" -> "blue spiky creature"
- "Dexter" -> "boy with glasses" or "humanoid figure"
- "SpongeBob" -> "yellow sponge creature"
- Remove references like "from Dexter's Laboratory" or "from Pokemon"
- Keep color, pose, action, and position descriptions
- Keep ALL non-name words exactly the same

Input: ${longCaption}

Output:`;

const genericResult = await getGoogleGenAI().models.generateContent({
  model: 'gemini-2.5-flash-lite',
  contents: [{ role: 'user', parts: [{ text: genericizePrompt }] }],
});
```

#### Step 3: SAM-3/Image Segmentation

Try two prompts in sequence; accept the first with score ≥ `MIN_MASK_SCORE`:

```typescript
const MIN_MASK_SCORE = 0.25;

// Prompt 1 (simple):
const result = await fal.subscribe('fal-ai/sam-3/image', {
  input: {
    image_url: imageUrl,
    prompt: 'all the 3d models in the image',
    apply_mask: false,
    include_scores: true,
  },
});

// Prompt 2 (fallback — genericized Moondream caption):
// Same API call with prompt = longCaption
```

Accept the first mask where `score >= MIN_MASK_SCORE`. If both fail, fall through to box prompt.

#### Step 4: SAM-3/3D-Objects Submission

```typescript
interface Sam3dInput {
  image_url: string;
  mask_urls?: string[];
  box_prompts?: {
    x_min: number; y_min: number;
    x_max: number; y_max: number;
    object_id: number;
  }[];
}

const sam3dInput: Sam3dInput = { image_url: imageUrl };

// With mask (from Step 3):
if (maskUrl) {
  sam3dInput.mask_urls = [maskUrl];
}

// Fallback — full-image box prompt (5% inset, assumes 1024×1024):
else {
  sam3dInput.box_prompts = [
    { x_min: 51, y_min: 51, x_max: 973, y_max: 973, object_id: 1 },
  ];
}

await fal.queue.submit('fal-ai/sam-3/3d-objects', {
  input: sam3dInput,
});
```

### 2.3 Fast Mode — Tripo v2.5 (Textureless)

**Endpoint**: `tripo3d/tripo/v2.5/image-to-3d`

```typescript
const TEXTURELESS_MAX_POLYGONS = 50000;

const tripoInput = {
  image_url: imageInputs[0],
  texture: 'no' as const,
  orientation: 'default' as const,
  // Cap face count for textureless generations at 50k
  ...(polygonCount !== undefined
    ? { face_limit: Math.min(polygonCount, TEXTURELESS_MAX_POLYGONS) }
    : { face_limit: TEXTURELESS_MAX_POLYGONS }),
};
```

**Parameter summary**:

| Parameter | Type | Default | Notes |
|-----------|------|---------|-------|
| `image_url` | `string` | — | Generated seed image URL |
| `texture` | `'no'` | `'no'` | Always textureless |
| `orientation` | `'default'` | `'default'` | Standard orientation |
| `face_limit` | `number` | `50000` | Capped at `TEXTURELESS_MAX_POLYGONS` (50000) |

> **Note**: Tripo H3.1 (newer model) returns `downstream_service_error` on textureless requests. Reverted to v2.5 until fixed.

### 2.4 Image Generation Fallback Chain

All modes go through `generateMeshImage()` which tries providers in order:

```
gpt-image-2  →  Gemini 3 Pro  →  Flux (fal-ai)
```

Per-mode quality for gpt-image-2:

```typescript
const QUALITY_BY_MESH_MODEL: Record<'fast' | 'quality' | 'ultra', GptImageQuality> = {
  fast: 'low',     // ~$0.006/image — draft quality
  quality: 'high', // ~$0.21/image — final seed fidelity
  ultra: 'high',   // ~$0.21/image — final seed fidelity
};
```

### 2.5 Preview Generation — Hunyuan3D Mini Turbo

**Endpoint**: `fal-ai/hunyuan3d/v2/mini/turbo`

Used for fast previews across all modes:

```typescript
await fal.queue.submit('fal-ai/hunyuan3d/v2/mini/turbo', {
  input: { input_image_url: imageUrl },
});
```

---

## 3. Image Generation Providers

Shared 3D prompt preamble used by all providers:

```typescript
export const INSTRUCTIONS_3D =
  'You are generating a fully textured and rendered 3D model. Output one centered 3D model or multiple centered objects, no text. Plain white background (or an empty background which provides optimal contrast with the textures of the 3D model), neutral lighting, and a soft shadow directly under the 3D model. Keep the entire object fully in-frame with 5–10% padding; no cropping. Make sure the description strongly impacts the form and shape of the 3D Model not just the surface texture';
```

### 3.1 gpt-image-2 (Primary)

**Orchestrator model**: `gpt-5.4` (Responses API)
**Image model**: `gpt-image-2`

```typescript
const response = await openAI.responses.create({
  model: 'gpt-5.4',
  input,
  tools: [
    {
      type: 'image_generation',
      model: 'gpt-image-2',
      quality,              // GptImageQuality: 'low' | 'medium' | 'high'
      size: '1024x1024',
      output_format: 'jpeg',
      background: 'opaque',
      moderation: 'low',
    },
  ],
});
```

**Parameter summary**:

| Parameter | Value | Notes |
|-----------|-------|-------|
| `model` (orchestrator) | `'gpt-5.4'` | Responses API orchestrator |
| `model` (image tool) | `'gpt-image-2'` | Actual image generation model |
| `quality` | `'low'` / `'medium'` / `'high'` | Per mesh mode: fast→`'low'`, quality/ultra→`'high'` |
| `size` | `'1024x1024'` | Fixed square |
| `output_format` | `'jpeg'` | Faster than png; downstream 3D pipelines don't need alpha |
| `background` | `'opaque'` | No transparency needed |
| `moderation` | `'low'` | Minimal content filtering |

**Multi-turn editing**: When `priorImageCallId` is provided, the prior `image_generation_call` is referenced by ID (canonical edit pattern) instead of re-encoding the image as base64.

**Return type**:

```typescript
type GptImage2Result = {
  imageBytes: Buffer;
  imageCallId: string | null;   // For multi-turn threading
  contentType: 'image/jpeg';
};
```

### 3.2 Gemini 3 Pro Image Preview (Fallback 1)

**Model**: `gemini-3-pro-image-preview`

```typescript
const chat = googleGenAI.chats.create({
  model: 'gemini-3-pro-image-preview',
  config: {
    responseModalities: [Modality.TEXT, Modality.IMAGE],
  },
});

const response = await chat.sendMessage({
  message: messageContent,  // [{ text: prompt }, { inlineData: { mimeType, data: base64 } }]
});
```

**Parameter summary**:

| Parameter | Value | Notes |
|-----------|-------|-------|
| `model` | `'gemini-3-pro-image-preview'` | Multi-turn chat-based image generation |
| `responseModalities` | `[TEXT, IMAGE]` | Returns both text and image parts |

Returns PNG bytes. Google Search grounding is built into this model.

### 3.3 Flux (Fallback 2)

Two endpoints depending on whether reference images are available:

**With reference images** — `fal-ai/flux-pro/kontext/max/multi`:

```typescript
const result = await fal.run('fal-ai/flux-pro/kontext/max/multi', {
  input: {
    prompt: enhancedPrompt,
    image_urls: imageInputs,     // Array of reference image URLs
    safety_tolerance: '6',
  },
});
```

**Without reference images** — `fal-ai/flux-pro/v1.1`:

```typescript
const result = await fal.run('fal-ai/flux-pro/v1.1', {
  input: {
    prompt: enhancedPrompt,
    safety_tolerance: '6',
  },
});
```

**Parameter summary**:

| Parameter | Value | Notes |
|-----------|-------|-------|
| `prompt` | `string` | Enhanced with `INSTRUCTIONS_3D` preamble |
| `image_urls` | `string[]` | Reference images (kontext/max/multi only) |
| `safety_tolerance` | `'6'` | Most permissive safety level |

Returns PNG bytes.

---

## 4. OpenSCAD Compilation

### 4.1 Preview Mode

Dual output: primary STL (for downloads) + companion OFF file (for per-face color rendering).

```typescript
const exportParams = [
  '--backend=manifold',
  '--enable=lazy-union',
  '--enable=roof',
];

// Primary: STL + OFF companion
const render = await this.executeOpenscad(
  data.code,
  data.fileType,
  parameters.concat(exportParams),
  [{ path: '/out.off', key: 'off' }],   // Extra output: OFF file
);
```

**Key flags**:

| Flag | Purpose |
|------|---------|
| `--backend=manifold` | Required for color-aware mesh (per-face RGBA in OFF) |
| `--enable=lazy-union` | Efficient CSG union |
| `--enable=roof` | Enable roof() function |

Multi-output via two `-o` flags (`/out.stl` + `/out.off`) is supported by the 2025.03.25 playground WASM build. Preview STL falls back to ASCII (larger, slower to parse); the on-demand download path in `exportFile()` forces `binstl`.

### 4.2 Export Mode

Single output, binary STL:

```typescript
const EXPORT_FORMAT_FLAGS: Record<string, string> = {
  stl: 'binstl',
  dxf: 'dxf',
};

const exportFormat = EXPORT_FORMAT_FLAGS[data.fileType] ?? 'binstl';

parameters.push(`--export-format=${exportFormat}`);
parameters.push(`--enable=manifold`);
parameters.push(`--enable=fast-csg`);
parameters.push(`--enable=lazy-union`);
```

**Key flags**:

| Flag | Purpose |
|------|---------|
| `--export-format=binstl` | Binary STL output (compact, fast parse) |
| `--enable=manifold` | Manifold CSG engine |
| `--enable=fast-csg` | Fast CSG optimizations |
| `--enable=lazy-union` | Efficient CSG union |

### 4.3 Library Detection

Before compiling, detect which libraries the code actually uses. A single-pass scanner strips string literals and comments first so only active code is tested:

```typescript
// Strip strings and comments to avoid false positives
const activeCode = stripStringsAndComments(code);

for (const library of libraries) {
  const libraryStatement = new RegExp(`(include|use)\\s*<${library.name}/`);
  if (libraryStatement.test(activeCode) && !importLibraries.includes(library.name)) {
    importLibraries.push(library.name);
    // Fetch and unzip library into /libraries/<name>/
  }
}
```

**`stripStringsAndComments` logic**: Single-pass scanner over OpenSCAD's lexical shapes:
- Double-quoted strings with backslash escapes → replaced with space
- `//` line comments → removed to newline
- `/* */` block comments → replaced with space
- Newlines preserved so nothing merges across lines

Without this, a commented-out `include <BOSL2/std.scad>` would trigger a library fetch — and a failed fetch is fatal to the compile.

### 4.4 SVG Fallback

When the 3D preview fails with "Current top level object is not a 3D object.", re-run as 2D SVG export:

```typescript
if (render.log.stdErr.includes('Current top level object is not a 3D object.')) {
  const svgExport = await this.executeOpenscad(
    data.code,
    'svg',
    parameters.concat([
      '--export-format=svg',
      '--backend=manifold',
      '--enable=lazy-union',
      '--enable=roof',
    ]),
  );
}
```

### 4.5 Parameter Passing

Parameters from the UI are passed as `-D` defines:

```typescript
const parameters = data.params.map(({ name, type, value }) => {
  if (type === 'string' && typeof value === 'string') {
    value = this.escapeShell(value);       // "escaped \"string\""
  } else if (type === 'number[]' && Array.isArray(value)) {
    value = `[${value.join(',')}]`;        // [1,2,3]
  } else if (type === 'string[]' && Array.isArray(value)) {
    value = `[${value.map(item => this.escapeShell(item)).join(',')}]`;
  }
  return `-D${name}=${value}`;
});
```

---

## 5. OFF Parser

### 5.1 OFF Format Specification

OpenSCAD's 2025.x WASM build emits OFF files where each face line may end with RGBA bytes (0–255) after the vertex indices — this is how `color()` declarations in SCAD source are recovered.

```
OFF
<numVertices> <numFaces> <numEdges>
<x> <y> <z>                              (numVertices lines)
...
<n> <v1> <v2> ... <vn> [r g b a]         (numFaces lines)
...
```

- Face lines: `<n>` vertex indices, optionally followed by 3 (RGB) or 4 (RGBA) color values in 0–255 range
- OpenSCAD's manifold backend emits RGB (3 trailing values); some OFF producers emit RGBA (4)

### 5.2 Types

```typescript
type OffFace = {
  vertices: [number, number, number];   // Triangle vertex indices
  color: [number, number, number, number] | null;  // RGBA in 0–1 range; null if no color
};

type ParsedOff = {
  vertices: [number, number, number][];
  faces: OffFace[];
};
```

### 5.3 Parsing Logic

**Header**: First line matches `/^OFF(\s|$)/`. Counts may be on the same line or the next line.

**Color normalization** (0–255 → 0–1):

```typescript
let color: [number, number, number, number] | null = null;
if (trailing.length >= 4) {
  // RGBA
  color = [
    trailing[0] / 255,
    trailing[1] / 255,
    trailing[2] / 255,
    trailing[3] / 255,
  ];
} else if (trailing.length >= 3) {
  // RGB → alpha = 1
  color = [trailing[0] / 255, trailing[1] / 255, trailing[2] / 255, 1];
}
```

**Fan triangulation** for n-gons (n > 3):

```typescript
if (n === 3) {
  faces.push({ vertices: [verts[0], verts[1], verts[2]], color });
} else if (n > 3) {
  // Fan-triangulate from vertex 0. Correct only for convex polygons.
  // OpenSCAD's manifold backend emits triangles exclusively, so n > 3
  // is effectively a defensive branch.
  for (let j = 1; j < n - 1; j++) {
    faces.push({
      vertices: [verts[0], verts[j], verts[j + 1]],
      color,
    });
  }
}
```

**Validation**: Faces whose vertex count doesn't match the declared size, or whose indices aren't integers in range `[0, numVertices)`, are silently skipped.

**Truncation guard**: If the file has fewer non-blank lines than `cursor + numVertices + numFaces`, parsing fails with a clear error rather than a confusing TypeError.

---

## 6. File Format Support

### Input Formats

| Format | Notes |
|--------|-------|
| STL | Binary and ASCII supported |
| GLB / GLTF | Via Three.js GLTFLoader |
| OFF | With per-face RGBA colors (parsed by `offParser.ts`) |

### Output Formats

| Format | Notes |
|--------|-------|
| STL (binary) | Default export format (`--export-format=binstl`) |
| GLB | Default for non-quad mesh topology |
| OBJ | Supported via `MeshFileType` |
| FBX | Default for quad topology (`preferredFormat || 'fbx'`) |

**File type selection** (from `handleMeshRequest`):

```typescript
type MeshFileType = 'glb' | 'stl' | 'obj' | 'fbx';

// Quad topology: user can choose, defaults to FBX
if ((model === 'quality' || model === 'ultra') && meshTopology === 'quads') {
  fileType = preferredFormat || 'fbx';
} else {
  fileType = 'glb';
}
```

---

## 7. Viewer Technologies

### Three.js

- **Version**: v0.160.1
- Bundled offline with the viewer HTML — no CDN dependency

### Loaders

| Loader | Format | Notes |
|--------|--------|-------|
| `GLTFLoader` | GLB / GLTF | Primary mesh format |
| `STLLoader` | STL (binary/ASCII) | Fallback for parametric exports |
| `RGBELoader` | HDR environment maps | Loads `city.hdr` for scene lighting |

### Environment / HDR

- **Environment map**: `city.hdr` — loaded via `RGBELoader` and applied as scene environment for PBR rendering
- Provides realistic reflections and ambient lighting on textured meshes

### OFF Parser Integration

- The custom `parseColoredOff()` function (see Section 5) is used client-side to render OpenSCAD `color()` calls
- Parsed OFF data is converted to Three.js `BufferGeometry` with per-face vertex colors
- Enables real-time preview of colored parametric models directly from the OpenSCAD manifold backend output
