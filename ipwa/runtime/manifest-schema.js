// Normative IPWA manifest schema, v0.1 (experimental).
// docs/ipwa/manifest.schema.json is GENERATED from this object
// (node tools/ipwa/gen-schema.mjs) and a test fails if they drift.
// The runtime validates with its *own* copy of this schema; a package can never
// ship a more permissive schema for itself.

const HEX64 = '^[0-9a-f]{64}$';
const HEX40 = '^[0-9a-f]{40}$';
const SEMVER = '^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)(\\+[0-9A-Za-z.-]+)?$';
// package-relative path: no leading slash, no "." / ".." segments, no backslash, no ':'
const RELPATH = '^(?!/)(?!.*(^|/)\\.{1,2}(/|$))(?!.*//)[A-Za-z0-9._@+~-]+(/[A-Za-z0-9._@+~ -]+)*$';

export const STATUS = ['DISCOVERED', 'TRANSLATABLE', 'LINKABLE', 'RUNNABLE', 'INVOCABLE', 'SEMANTICALLY_VERIFIED', 'BLOCKED', 'FAILED'];
export const STRATEGIES = ['web', 'wasm', 'swift-adapted', 'swift-original', 'linked-native', 'fallback', 'unavailable'];
export const CAPABILITY_IDS = ['audio.playback', 'audio.equalizer', 'audio.spectrum', 'audio.session.background', 'files.import', 'lifecycle.foreground'];
export const EVIDENCE_LABELS = ['DEMONSTRATED', 'INFERRED', 'NOT_DEMONSTRATED', 'FAILED'];

export const MANIFEST_SCHEMA = {
  $schema: 'https://json-schema.org/draft/2020-12/schema',
  $id: 'https://github.com/DannyBaanks/ip2pwa/docs/ipwa/manifest.schema.json',
  title: 'IPWA manifest v0.1 (experimental)',
  type: 'object',
  additionalProperties: false,
  required: ['format', 'formatVersion', 'package', 'runtime', 'web', 'wasm', 'capabilities', 'native', 'provenance', 'evidence', 'integrity'],
  properties: {
    format: { const: 'ipwa' },
    formatVersion: { type: 'string', pattern: SEMVER },
    package: {
      type: 'object', additionalProperties: false,
      required: ['id', 'name', 'version', 'licenses'],
      properties: {
        id: { type: 'string', pattern: '^[a-z0-9]+(\\.[a-z0-9-]+){2,}$', maxLength: 128 },
        name: { type: 'string', minLength: 1, maxLength: 64 },
        version: { type: 'string', pattern: SEMVER },
        description: { type: 'string', maxLength: 512 },
        licenses: {
          type: 'array', maxItems: 16,
          items: {
            type: 'object', additionalProperties: false, required: ['component', 'spdx'],
            properties: {
              component: { type: 'string', minLength: 1, maxLength: 128 },
              spdx: { type: 'string', pattern: '^([A-Za-z0-9.+-]+|NOASSERTION)$' },
              file: { $ref: '#/$defs/relpath' },
              note: { type: 'string', maxLength: 512 },
            },
          },
        },
      },
    },
    runtime: {
      type: 'object', additionalProperties: false, required: ['min', 'bridge'],
      properties: {
        min: { type: 'string', pattern: SEMVER },
        bridge: { const: 'ipwa.bridge.v1' },
      },
    },
    web: {
      type: 'object', additionalProperties: false, required: ['root', 'entry', 'remoteContent', 'network'],
      properties: {
        root: { const: 'web/' },
        entry: { $ref: '#/$defs/relpath' },
        remoteContent: { const: 'deny' },
        network: {
          type: 'object', additionalProperties: false, required: ['connect', 'img'],
          properties: {
            connect: { $ref: '#/$defs/origins' },
            img: { $ref: '#/$defs/origins' },
            note: { type: 'string', maxLength: 512 },
          },
        },
      },
    },
    wasm: { type: 'array', maxItems: 64, items: { $ref: '#/$defs/wasmModule' } },
    capabilities: { type: 'array', maxItems: 32, items: { $ref: '#/$defs/capability' } },
    native: {
      oneOf: [
        { type: 'null' },
        {
          type: 'object', additionalProperties: false, required: ['kind', 'path', 'status', 'evidence'],
          properties: {
            kind: { enum: ['source-only', 'prebuilt-unsigned'] },
            path: { $ref: '#/$defs/relpath' },
            status: { enum: ['CODE_WRITTEN', 'COMPILED', 'EXECUTED', 'HARDWARE_VALIDATED'] },
            evidence: { enum: EVIDENCE_LABELS },
            note: { type: 'string', maxLength: 1024 },
          },
        },
      ],
    },
    provenance: {
      type: 'object', additionalProperties: false, required: ['sources', 'builder', 'patches'],
      properties: {
        sources: { type: 'array', minItems: 1, maxItems: 16, items: { $ref: '#/$defs/source' } },
        builder: {
          type: 'object', additionalProperties: false, required: ['tool', 'version', 'translator'],
          properties: {
            tool: { const: 'ipwa' },
            version: { type: 'string', pattern: SEMVER },
            translator: {
              type: 'object', additionalProperties: false, required: ['repo', 'commit', 'dirty', 'zig'],
              properties: {
                repo: { type: 'string', pattern: '^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' },
                commit: { type: 'string', pattern: HEX40 },
                dirty: { type: 'boolean' },
                zig: { type: 'string', pattern: SEMVER },
              },
            },
            sourceDateEpoch: { type: 'integer', minimum: 315532800, maximum: 4102444800 },
          },
        },
        patches: {
          type: 'array', maxItems: 32,
          items: {
            type: 'object', additionalProperties: false, required: ['path', 'sha256', 'appliesTo'],
            properties: { path: { $ref: '#/$defs/relpath' }, sha256: { type: 'string', pattern: HEX64 }, appliesTo: { type: 'string', maxLength: 128 } },
          },
        },
      },
    },
    evidence: {
      type: 'object', additionalProperties: false, required: ['path', 'labels'],
      properties: {
        path: { $ref: '#/$defs/relpath' },
        labels: { type: 'array', items: { enum: EVIDENCE_LABELS }, uniqueItems: true, minItems: 1 },
      },
    },
    integrity: {
      type: 'object', additionalProperties: false, required: ['algorithm', 'file', 'scope'],
      properties: {
        algorithm: { const: 'sha256' },
        file: { const: 'integrity.sha256' },
        scope: { const: 'integrity-only-not-authenticity' },
      },
    },
  },
  $defs: {
    relpath: { type: 'string', pattern: RELPATH, maxLength: 240 },
    sha256: { type: 'string', pattern: HEX64 },
    origins: {
      type: 'array', maxItems: 16, uniqueItems: true,
      items: { type: 'string', pattern: '^(https:|https://[a-z0-9.-]+(:[0-9]{1,5})?|https://\\*\\.[a-z0-9.-]+)$' },
    },
    argSpec: {
      type: 'object', additionalProperties: false, required: ['name', 'type'],
      properties: {
        name: { type: 'string', pattern: '^[a-zA-Z][a-zA-Z0-9_]{0,31}$' },
        type: { enum: ['i64', 'bool', 'enum'] },
        values: { type: 'object', additionalProperties: { type: 'integer', minimum: 0, maximum: 255 } },
      },
    },
    wasmModule: {
      type: 'object', additionalProperties: false,
      required: ['id', 'path', 'sha256', 'size', 'abi', 'export', 'args', 'returns', 'status', 'provenance'],
      properties: {
        id: { type: 'string', pattern: '^[a-z0-9]+(\\.[a-z0-9_]+)+$', maxLength: 96 },
        path: { $ref: '#/$defs/relpath' },
        sha256: { $ref: '#/$defs/sha256' },
        size: { type: 'integer', minimum: 8, maximum: 33554432 },
        abi: { const: 'ip2pwa.run3.i64.v0' },
        export: { const: 'run' },
        args: { type: 'array', maxItems: 3, items: { $ref: '#/$defs/argSpec' } },
        returns: {
          type: 'object', additionalProperties: false, required: ['type'],
          properties: { type: { enum: ['i64', 'bool'] }, note: { type: 'string', maxLength: 256 } },
        },
        status: { enum: STATUS },
        role: { enum: ['product', 'probe', 'negative-control'] },
        provenance: { $ref: '#/$defs/relpath' },
        note: { type: 'string', maxLength: 1024 },
      },
    },
    capability: {
      type: 'object', additionalProperties: false, required: ['id', 'version', 'required', 'resolution'],
      properties: {
        id: { enum: CAPABILITY_IDS },
        version: { type: 'integer', minimum: 1, maximum: 1 },
        required: { type: 'boolean' },
        resolution: { type: 'array', minItems: 1, maxItems: 7, uniqueItems: true, items: { enum: STRATEGIES } },
        permissions: { type: 'array', maxItems: 8, uniqueItems: true, items: { enum: ['audio.background', 'files.user-selected'] } },
        note: { type: 'string', maxLength: 512 },
      },
    },
    source: {
      oneOf: [
        {
          type: 'object', additionalProperties: false, required: ['kind', 'repo', 'commit', 'role'],
          properties: {
            kind: { const: 'git' },
            repo: { type: 'string', pattern: '^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' },
            commit: { type: 'string', pattern: HEX40 },
            role: { type: 'string', maxLength: 128 },
            subtree: { $ref: '#/$defs/relpath' },
          },
        },
        {
          type: 'object', additionalProperties: false, required: ['kind', 'name', 'sha256', 'size', 'signed', 'role'],
          properties: {
            kind: { const: 'ipa' },
            name: { type: 'string', pattern: '^[A-Za-z0-9._-]+\\.ipa$' },
            sha256: { $ref: '#/$defs/sha256' },
            size: { type: 'integer', minimum: 1 },
            signed: { type: 'boolean' },
            role: { type: 'string', maxLength: 128 },
            origin: { type: 'string', maxLength: 256 },
          },
        },
      ],
    },
  },
};

export const PROVENANCE_SCHEMA = {
  $schema: 'https://json-schema.org/draft/2020-12/schema',
  title: 'IPWA wasm provenance v0.1',
  type: 'object', additionalProperties: false,
  required: ['schema', 'module', 'source', 'translation', 'reference', 'kat'],
  properties: {
    schema: { const: 'ipwa.provenance.v0.1' },
    module: { type: 'string', maxLength: 96 },
    source: {
      type: 'object', additionalProperties: false, required: ['ipaSha256', 'binary', 'symbol', 'vaddr', 'section'],
      properties: {
        ipaSha256: { type: 'string', pattern: HEX64 },
        binary: { type: 'string', maxLength: 256 },
        symbol: { type: 'string', maxLength: 512 },
        demangled: { type: 'string', maxLength: 512 },
        vaddr: { type: 'string', pattern: '^[0-9a-f]{1,16}$' },
        section: { type: 'string', maxLength: 64 },
        instructions: { type: 'integer', minimum: 1 },
        sourceFile: { type: 'string', maxLength: 256 },
      },
    },
    translation: {
      type: 'object', additionalProperties: false, required: ['tool', 'commit', 'translateJson'],
      properties: {
        tool: { const: 'ip2pwa' }, commit: { type: 'string', pattern: HEX40 },
        dirty: { type: 'boolean' },
        translateJson: { type: 'string', maxLength: 240 },
        command: { type: 'string', maxLength: 1024 },
      },
    },
    reference: {
      type: 'object', additionalProperties: false, required: ['kind', 'description'],
      properties: {
        kind: { enum: ['source-transcription', 'native-twin', 'none'] },
        description: { type: 'string', maxLength: 1024 },
        independentChecks: { type: 'array', maxItems: 8, items: { type: 'string', maxLength: 256 } },
      },
    },
    kat: {
      type: 'array', maxItems: 256,
      items: {
        type: 'object', additionalProperties: false, required: ['args', 'expect'],
        properties: {
          args: { type: 'array', maxItems: 3, items: { type: 'string', pattern: '^-?[0-9]{1,20}$' } },
          expect: { type: 'string', pattern: '^-?[0-9]{1,20}$' },
          tag: { type: 'string', maxLength: 64 },
        },
      },
    },
    blockers: { type: 'array', maxItems: 16, items: { type: 'string', maxLength: 512 } },
  },
};

export const RUNTIME_VERSION = '0.1.0';
export const SUPPORTED_FORMAT = { major: 0, minor: 1 };
