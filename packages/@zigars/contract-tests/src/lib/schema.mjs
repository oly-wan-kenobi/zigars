// Pure helpers over tools/list results: placeholder detection, size and
// naming statistics, and minimal valid arguments built from an inputSchema.

/** The generic description that older manifests gave every undocumented argument. */
export const PLACEHOLDER_DESCRIPTION = "Tool argument.";

/**
 * Values that make sense against the bundled fixture project, keyed by
 * argument name. A value is used only when it matches the argument's schema
 * type, so a later schema change falls back to a generic value instead of
 * sending an argument the server would reject.
 */
export const PREFERRED_ARGUMENTS = Object.freeze({
  path: "src/main.zig",
  file: "src/main.zig",
  symbol: "add",
  topic: "add",
  query: "add",
  dependency: "example",
  url: "https://example.invalid/example.tar.gz",
  edits: "[]",
  current: "{}",
  baseline: "{}",
});

/** Counts schema nodes, at any depth, whose description is the placeholder. */
export function countPlaceholderDescriptions(schema) {
  if (Array.isArray(schema)) return schema.reduce((n, item) => n + countPlaceholderDescriptions(item), 0);
  if (!schema || typeof schema !== "object") return 0;
  let count = schema.description === PLACEHOLDER_DESCRIPTION ? 1 : 0;
  for (const [key, value] of Object.entries(schema)) {
    // `default`, `enum`, `const`, and `examples` hold instance data, not schemas.
    if (key === "default" || key === "enum" || key === "const" || key === "examples") continue;
    count += countPlaceholderDescriptions(value);
  }
  return count;
}

/** Summarizes a tools/list result: count, byte size, and naming problems. */
export function toolsListStats(listResult) {
  const tools = listResult.tools ?? [];
  const placeholderTools = [];
  let placeholderDescriptions = 0;
  for (const tool of tools) {
    const n = countPlaceholderDescriptions(tool.inputSchema);
    if (n > 0) placeholderTools.push(tool.name);
    placeholderDescriptions += n;
  }
  const titleEqualsName = tools.filter((t) => t.title === t.name).map((t) => t.name);
  return {
    count: tools.length,
    bytes: Buffer.byteLength(JSON.stringify(listResult)),
    withOutputSchema: tools.filter((t) => t.outputSchema).length,
    titleEqualsName: titleEqualsName.length,
    titleEqualsNameTools: titleEqualsName,
    placeholderDescriptions,
    placeholderTools,
  };
}

function schemaTypes(schema) {
  if (!schema || typeof schema !== "object") return [];
  if (Array.isArray(schema.type)) return schema.type;
  if (typeof schema.type === "string") return [schema.type];
  return [];
}

/** Whether a JSON value is an instance of one of the schema's declared types. */
export function matchesSchemaType(value, schema) {
  const types = schemaTypes(schema);
  if (types.length === 0) return true;
  if (Array.isArray(schema.enum) && !schema.enum.includes(value)) return false;
  return types.some((type) => {
    switch (type) {
      case "string":
        return typeof value === "string";
      case "integer":
        return Number.isInteger(value);
      case "number":
        return typeof value === "number";
      case "boolean":
        return typeof value === "boolean";
      case "array":
        return Array.isArray(value);
      case "object":
        return value !== null && typeof value === "object" && !Array.isArray(value);
      case "null":
        return value === null;
      default:
        return false;
    }
  });
}

/** A value that satisfies `schema`, preferring `preferred` when it fits. */
export function valueForSchema(schema, preferred) {
  if (preferred !== undefined && matchesSchemaType(preferred, schema)) return preferred;
  if (schema?.default !== undefined) return schema.default;
  if (schema && "const" in schema) return schema.const;
  if (Array.isArray(schema?.enum) && schema.enum.length > 0) return schema.enum[0];
  const type = schemaTypes(schema).find((t) => t !== "null") ?? (schemaTypes(schema).includes("null") ? "null" : "string");
  switch (type) {
    case "string":
      return "x".repeat(Math.max(1, schema?.minLength ?? 1));
    case "integer":
    case "number": {
      if (typeof schema?.minimum === "number") return schema.minimum;
      if (typeof schema?.exclusiveMinimum === "number") return type === "integer" ? Math.floor(schema.exclusiveMinimum) + 1 : schema.exclusiveMinimum + 1;
      return 1;
    }
    case "boolean":
      return false;
    case "array": {
      const n = schema?.minItems ?? 0;
      return Array.from({ length: n }, () => valueForSchema(schema.items ?? {}));
    }
    case "object":
      return minimalArguments(schema);
    case "null":
      return null;
    default:
      return "x";
  }
}

/** The smallest argument object that satisfies an inputSchema's `required` list. */
export function minimalArguments(inputSchema, preferred = PREFERRED_ARGUMENTS) {
  const properties = inputSchema?.properties ?? {};
  const args = {};
  for (const name of inputSchema?.required ?? []) {
    args[name] = valueForSchema(properties[name] ?? {}, preferred[name]);
  }
  return args;
}

/**
 * The argument sets to call an outputSchema tool with: the minimal arguments,
 * plus `output_format: "json"` when the tool offers it, since that switch can
 * change the structuredContent shape.
 */
export function outputSchemaVariants(tool, preferred = PREFERRED_ARGUMENTS) {
  const base = minimalArguments(tool.inputSchema, preferred);
  const variants = [{ label: tool.name, args: base }];
  const format = tool.inputSchema?.properties?.output_format;
  if (format && matchesSchemaType("json", format) && base.output_format !== "json") {
    variants.push({ label: `${tool.name}[output_format=json]`, args: { ...base, output_format: "json" } });
  }
  return variants;
}

/**
 * Compares tools/list naming statistics against the checked-in allowance.
 * More than allowed is a regression; fewer means the allowance is stale and
 * must be lowered so the problem cannot silently come back.
 */
export function compareToBaseline(stats, allowance, profile) {
  const problems = [];
  for (const key of ["titleEqualsName", "placeholderDescriptions"]) {
    const allowed = allowance?.[key] ?? 0;
    const actual = stats[key];
    if (actual > allowed) {
      problems.push(`${profile}: ${key} is ${actual}, above the allowed ${allowed} (a title equal to the tool name or a "${PLACEHOLDER_DESCRIPTION}" description reappeared)`);
    } else if (actual < allowed) {
      problems.push(`${profile}: ${key} dropped to ${actual} (allowed ${allowed}); lower toolsList.${profile}.${key} in baseline.json to ${actual} so it cannot come back`);
    }
  }
  return problems;
}
