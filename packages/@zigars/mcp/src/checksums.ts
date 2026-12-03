import crypto from "node:crypto";

export interface ChecksumErrorOptions {
  code?: string;
  archiveName?: string;
}

export class ChecksumError extends Error {
  code: string;
  archiveName?: string;

  constructor(message: string, options: ChecksumErrorOptions = {}) {
    super(message);
    this.name = "ChecksumError";
    this.code = options.code ?? "ERR_ZIGARS_CHECKSUM";
    this.archiveName = options.archiveName;
  }
}

export function parseChecksums(text: string): Map<string, string> {
  if (typeof text !== "string") {
    throw new TypeError("checksum text must be a string");
  }

  const entries = new Map();
  for (const [index, rawLine] of text.split(/\r?\n/).entries()) {
    const line = rawLine.trim();
    if (line.length === 0 || line.startsWith("#")) {
      continue;
    }

    const match = /^([a-fA-F0-9]{64})\s+\*?(.+)$/.exec(line);
    if (!match) {
      throw new ChecksumError(`Invalid checksum line ${index + 1}`, {
        code: "ERR_ZIGARS_CHECKSUM_PARSE",
      });
    }

    entries.set(match[2].trim(), match[1].toLowerCase());
  }
  return entries;
}

export function checksumForArchive(entries: Map<string, string>, archiveName: string): string {
  const checksum = entries.get(archiveName);
  if (!checksum) {
    throw new ChecksumError(`Missing checksum for ${archiveName}`, {
      code: "ERR_ZIGARS_CHECKSUM_MISSING",
      archiveName,
    });
  }
  return checksum;
}

export function sha256(buffer: string | NodeJS.ArrayBufferView): string {
  return crypto.createHash("sha256").update(buffer).digest("hex");
}

export function sha256Equals(actual: string, expected: string): boolean {
  const actualNormalized = normalizeSha256Hex(actual);
  const expectedNormalized = normalizeSha256Hex(expected);
  if (!actualNormalized || !expectedNormalized) {
    return false;
  }
  const actualBytes = Buffer.from(actualNormalized, "hex");
  const expectedBytes = Buffer.from(expectedNormalized, "hex");
  return actualBytes.length === expectedBytes.length && crypto.timingSafeEqual(actualBytes, expectedBytes);
}

export function verifySha256(buffer: string | NodeJS.ArrayBufferView, expected: string, archiveName: string): string {
  const actual = sha256(buffer);
  const expectedNormalized = expected.toLowerCase();
  if (!sha256Equals(actual, expected)) {
    throw new ChecksumError(
      `Checksum mismatch for ${archiveName}: expected ${expectedNormalized}, got ${actual}`,
      {
        code: "ERR_ZIGARS_CHECKSUM_MISMATCH",
        archiveName,
      },
    );
  }
  return actual;
}

function normalizeSha256Hex(value: string): string | null {
  const normalized = value.toLowerCase();
  return /^[a-f0-9]{64}$/.test(normalized) ? normalized : null;
}
