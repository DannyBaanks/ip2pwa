// IPWA typed errors. Shared by the packer (Node) and the web runtime (browser).
// No DOM or Node APIs here: this file must load in both environments unchanged.

export const IPWA_ERRORS = Object.freeze({
  // container
  ZIP_MALFORMED: 'IPWA_E_ZIP_MALFORMED',
  ZIP_UNSUPPORTED: 'IPWA_E_ZIP_UNSUPPORTED',
  PATH: 'IPWA_E_PATH',
  DUPLICATE: 'IPWA_E_DUPLICATE',
  SYMLINK: 'IPWA_E_SYMLINK',
  BOMB: 'IPWA_E_BOMB',
  LIMIT: 'IPWA_E_LIMIT',
  CRC: 'IPWA_E_CRC',
  // manifest / integrity
  JSON: 'IPWA_E_JSON',
  SCHEMA: 'IPWA_E_MANIFEST_SCHEMA',
  SEMANTIC: 'IPWA_E_MANIFEST_SEMANTIC',
  VERSION: 'IPWA_E_VERSION',
  INTEGRITY_MISSING: 'IPWA_E_INTEGRITY_MISSING',
  INTEGRITY_FORMAT: 'IPWA_E_INTEGRITY_FORMAT',
  HASH_MISMATCH: 'IPWA_E_HASH_MISMATCH',
  UNLISTED: 'IPWA_E_UNLISTED_ENTRY',
  MISSING: 'IPWA_E_MISSING_ENTRY',
  PIN_MISMATCH: 'IPWA_E_PIN_MISMATCH',
  // runtime / bridge
  INVALID_ARGS: 'IPWA_E_INVALID_ARGS',
  CAPABILITY_UNAVAILABLE: 'IPWA_E_CAPABILITY_UNAVAILABLE',
  PERMISSION_DENIED: 'IPWA_E_PERMISSION_DENIED',
  METHOD_DENIED: 'IPWA_E_METHOD_DENIED',
  TIMEOUT: 'IPWA_E_TIMEOUT',
  CANCELLED: 'IPWA_E_CANCELLED',
  PROTOCOL: 'IPWA_E_PROTOCOL',
  NATIVE_FAILURE: 'IPWA_E_NATIVE_FAILURE',
  WASM_INSTANTIATE: 'IPWA_E_WASM_INSTANTIATE',
  KAT_FAILED: 'IPWA_E_KAT_FAILED',
  NOT_VERIFIED: 'IPWA_E_NOT_VERIFIED',
  ORIGIN_DENIED: 'IPWA_E_ORIGIN_DENIED',
});

const KNOWN = new Set(Object.values(IPWA_ERRORS));

export class IpwaError extends Error {
  constructor(code, message, detail) {
    super(`${code}: ${message}`);
    if (!KNOWN.has(code)) throw new TypeError(`unknown IPWA error code ${code}`);
    this.name = 'IpwaError';
    this.code = code;
    this.detail = detail === undefined ? null : detail;
  }
  toJSON() {
    return { code: this.code, message: this.message, detail: this.detail };
  }
}

export const isIpwaError = (e, code) => e instanceof IpwaError && (code === undefined || e.code === code);
