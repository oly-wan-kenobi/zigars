import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import packageJson from "../package.json";
import { VALUE_TAKING_FLAGS } from "../src/args";

// The MCP Registry entry (server.json at the repository root) points at this
// package. Skipped when the package runs outside a repository checkout.
const repoRoot = path.resolve(process.cwd(), "..", "..", "..");
const serverJsonPath = path.join(repoRoot, "server.json");

interface RegistryArgument {
  type: string;
  name?: string;
  isRequired?: boolean;
  format?: string;
  default?: string;
  choices?: string[];
}

interface RegistryPackage {
  registryType: string;
  registryBaseUrl?: string;
  identifier: string;
  version?: string;
  runtimeHint?: string;
  transport: { type: string };
  packageArguments?: RegistryArgument[];
  runtimeArguments?: RegistryArgument[];
}

interface ServerJson {
  $schema: string;
  name: string;
  title?: string;
  description: string;
  version: string;
  repository?: { url: string; source: string };
  packages: RegistryPackage[];
}

function readServerJson(): ServerJson | null {
  if (!fs.existsSync(serverJsonPath)) {
    return null;
  }
  return JSON.parse(fs.readFileSync(serverJsonPath, "utf8")) as ServerJson;
}

test("server.json names this package and matches its registry ownership metadata", (t) => {
  const server = readServerJson();
  if (!server) {
    t.skip("server.json is not available outside the repository checkout");
    return;
  }
  assert.match(server.$schema, /^https:\/\/static\.modelcontextprotocol\.io\/schemas\/\d{4}-\d{2}-\d{2}\/server\.schema\.json$/);
  assert.equal(server.name, packageJson.mcpName);
  assert.equal(server.version, packageJson.version);
  assert.ok(server.description.length >= 1 && server.description.length <= 100, "registry descriptions are 1-100 characters");
  assert.equal(server.repository?.url, "https://github.com/oly-wan-kenobi/zigars");

  const npmPackages = server.packages.filter((entry) => entry.registryType === "npm");
  assert.equal(npmPackages.length, 1);
  const [npm] = npmPackages;
  assert.equal(npm.identifier, packageJson.name);
  assert.equal(npm.version, packageJson.version);
  assert.equal(npm.registryBaseUrl, "https://registry.npmjs.org");
  assert.equal(npm.transport.type, "stdio");
  assert.equal(npm.runtimeHint, "npx");
  // Server flags go to the zigars-mcp binary. As runtimeArguments they would be
  // handed to npx, where --workspace selects an npm workspace instead.
  assert.equal(npm.runtimeArguments, undefined);
});

test("server.json package arguments are server flags the launcher forwards", (t) => {
  const server = readServerJson();
  if (!server) {
    t.skip("server.json is not available outside the repository checkout");
    return;
  }
  const args = server.packages[0].packageArguments ?? [];
  for (const arg of args) {
    assert.equal(arg.type, "named");
    assert.ok(arg.name && VALUE_TAKING_FLAGS.has(arg.name), `${arg.name} is not a value-taking zigars flag`);
  }

  const workspace = args.find((arg) => arg.name === "--workspace");
  assert.ok(workspace, "--workspace must be declared");
  assert.equal(workspace.isRequired, true);
  assert.equal(workspace.format, "filepath");
  assert.equal(workspace.default, undefined, "a workspace default could expose an unintended directory");

  const profile = args.find((arg) => arg.name === "--profile");
  assert.ok(profile, "--profile must be declared");
  assert.deepEqual(profile.choices, ["core", "standard", "full"]);
  assert.equal(profile.default, "core");
});
