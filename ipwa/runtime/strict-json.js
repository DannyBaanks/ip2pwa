// Strict JSON parsing for security-relevant documents (manifest, provenance, contracts,
// bridge messages). JSON.parse silently keeps the *last* duplicate key, while other
// parsers (e.g. some Swift/ObjC ones) may keep the first: a classic parser-differential
// tampering vector. We reject duplicates, a BOM, lone surrogates and oversize input.
import { IpwaError, IPWA_ERRORS } from './errors.js';

export function parseStrictJSON(text, { maxBytes = 1 << 20, what = 'json' } = {}) {
  if (typeof text !== 'string') throw new IpwaError(IPWA_ERRORS.JSON, `${what}: not a string`);
  if (text.length > maxBytes) throw new IpwaError(IPWA_ERRORS.JSON, `${what}: larger than ${maxBytes} bytes`);
  if (text.charCodeAt(0) === 0xfeff) throw new IpwaError(IPWA_ERRORS.JSON, `${what}: BOM not allowed`);
  // lone surrogates make NFC/UTF-8 round trips ambiguous
  if (/[\ud800-\udbff](?![\udc00-\udfff])|(^|[^\ud800-\udbff])[\udc00-\udfff]/.test(text)) {
    throw new IpwaError(IPWA_ERRORS.JSON, `${what}: lone surrogate`);
  }
  checkDuplicateKeys(text, what);
  try {
    return JSON.parse(text);
  } catch (e) {
    throw new IpwaError(IPWA_ERRORS.JSON, `${what}: ${e.message}`);
  }
}

// Minimal scanner: tracks object nesting and the keys seen at each level.
// It only needs to be correct for text that JSON.parse would accept; anything
// else is rejected by JSON.parse afterwards.
function checkDuplicateKeys(text, what) {
  const stack = []; // each frame: {type:'o'|'a', keys:Set, expectKey:boolean}
  let i = 0;
  const n = text.length;
  while (i < n) {
    const ch = text[i];
    if (ch === '"') {
      let j = i + 1;
      let raw = '';
      while (j < n && text[j] !== '"') {
        if (text[j] === '\\') { raw += text[j] + text[j + 1]; j += 2; } else { raw += text[j]; j += 1; }
      }
      const top = stack[stack.length - 1];
      if (top && top.type === 'o' && top.expectKey) {
        let key;
        try { key = JSON.parse(`"${raw}"`); } catch { key = raw; }
        if (top.keys.has(key)) throw new IpwaError(IPWA_ERRORS.JSON, `${what}: duplicate key ${JSON.stringify(key)}`);
        top.keys.add(key);
        top.expectKey = false;
      }
      i = j + 1;
      continue;
    }
    if (ch === '{') stack.push({ type: 'o', keys: new Set(), expectKey: true });
    else if (ch === '[') stack.push({ type: 'a' });
    else if (ch === '}' || ch === ']') stack.pop();
    else if (ch === ',') { const top = stack[stack.length - 1]; if (top && top.type === 'o') top.expectKey = true; }
    i += 1;
  }
}

/** Canonical serialisation used by the packer: 2-space indent, trailing newline. */
export const canonicalJSON = (value) => JSON.stringify(value, null, 2) + '\n';
