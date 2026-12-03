// A deliberately small JSON-Schema subset validator (draft 2020-12 keywords only where
// listed below). The normative manifest/contract schemas in docs/ipwa/ are written in
// this subset so that the same file drives validation in Node, in the browser runtime
// and (by transcription) in the Swift host. Unknown keywords are a hard error, so a
// schema can never silently claim a constraint that is not enforced.
const SUPPORTED = new Set([
  '$schema', '$id', '$defs', '$ref', '$comment', 'title', 'description', 'examples',
  'type', 'properties', 'required', 'additionalProperties', 'enum', 'const',
  'pattern', 'minLength', 'maxLength', 'items', 'minItems', 'maxItems', 'uniqueItems',
  'minimum', 'maximum', 'oneOf', 'anyOf',
]);

const typeOf = (v) => {
  if (v === null) return 'null';
  if (Array.isArray(v)) return 'array';
  if (typeof v === 'number') return Number.isInteger(v) ? 'integer' : 'number';
  return typeof v;
};
const typeMatches = (want, v) => {
  const t = typeOf(v);
  return want === t || (want === 'number' && t === 'integer');
};

export function validateSchema(schema, value, root = schema, path = '$', errors = []) {
  if (schema === true) return errors;
  if (schema === false) { errors.push(`${path}: not allowed`); return errors; }
  for (const k of Object.keys(schema)) {
    if (!SUPPORTED.has(k)) throw new Error(`schema-lite: unsupported keyword "${k}" at ${path}`);
  }
  if (schema.$ref) {
    const m = /^#\/\$defs\/([A-Za-z0-9_.-]+)$/.exec(schema.$ref);
    if (!m || !root.$defs || !root.$defs[m[1]]) throw new Error(`schema-lite: bad $ref ${schema.$ref}`);
    validateSchema(root.$defs[m[1]], value, root, path, errors);
  }
  if (schema.type !== undefined) {
    const types = Array.isArray(schema.type) ? schema.type : [schema.type];
    if (!types.some((t) => typeMatches(t, value))) {
      errors.push(`${path}: expected ${types.join('|')}, got ${typeOf(value)}`);
      return errors;
    }
  }
  if (schema.const !== undefined && JSON.stringify(schema.const) !== JSON.stringify(value)) {
    errors.push(`${path}: must equal ${JSON.stringify(schema.const)}`);
  }
  if (schema.enum && !schema.enum.some((e) => JSON.stringify(e) === JSON.stringify(value))) {
    errors.push(`${path}: must be one of ${JSON.stringify(schema.enum)}`);
  }
  if (typeof value === 'string') {
    if (schema.minLength !== undefined && [...value].length < schema.minLength) errors.push(`${path}: shorter than ${schema.minLength}`);
    if (schema.maxLength !== undefined && [...value].length > schema.maxLength) errors.push(`${path}: longer than ${schema.maxLength}`);
    if (schema.pattern !== undefined && !new RegExp(schema.pattern, 'u').test(value)) errors.push(`${path}: does not match ${schema.pattern}`);
  }
  if (typeof value === 'number') {
    if (schema.minimum !== undefined && value < schema.minimum) errors.push(`${path}: < ${schema.minimum}`);
    if (schema.maximum !== undefined && value > schema.maximum) errors.push(`${path}: > ${schema.maximum}`);
  }
  if (Array.isArray(value)) {
    if (schema.minItems !== undefined && value.length < schema.minItems) errors.push(`${path}: fewer than ${schema.minItems} items`);
    if (schema.maxItems !== undefined && value.length > schema.maxItems) errors.push(`${path}: more than ${schema.maxItems} items`);
    if (schema.uniqueItems) {
      const seen = new Set(value.map((v) => JSON.stringify(v)));
      if (seen.size !== value.length) errors.push(`${path}: items not unique`);
    }
    if (schema.items !== undefined) value.forEach((v, i) => validateSchema(schema.items, v, root, `${path}[${i}]`, errors));
  }
  if (typeOf(value) === 'object') {
    const props = schema.properties || {};
    for (const r of schema.required || []) {
      if (!Object.prototype.hasOwnProperty.call(value, r)) errors.push(`${path}: missing required "${r}"`);
    }
    for (const [k, v] of Object.entries(value)) {
      if (Object.prototype.hasOwnProperty.call(props, k)) validateSchema(props[k], v, root, `${path}.${k}`, errors);
      else if (schema.additionalProperties === false) errors.push(`${path}: unexpected property "${k}"`);
      else if (typeof schema.additionalProperties === 'object') validateSchema(schema.additionalProperties, v, root, `${path}.${k}`, errors);
    }
  }
  if (schema.oneOf) {
    const ok = schema.oneOf.filter((s) => validateSchema(s, value, root, path, []).length === 0).length;
    if (ok !== 1) errors.push(`${path}: must match exactly one schema in oneOf (matched ${ok})`);
  }
  if (schema.anyOf) {
    if (!schema.anyOf.some((s) => validateSchema(s, value, root, path, []).length === 0)) errors.push(`${path}: must match at least one schema in anyOf`);
  }
  return errors;
}
