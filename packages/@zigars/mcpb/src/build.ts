#!/usr/bin/env node

import { spawnSync, type SpawnSyncOptionsWithStringEncoding, type SpawnSyncReturns } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const packageRoot = path.resolve(path.dirname(__filename), "..");
const repoRoot = path.resolve(packageRoot, "..", "..", "..");
// The MCPB CLI is a pinned devDependency resolved through the committed
// lockfiles (npm ci / bun install --frozen-lockfile), never fetched at run time.
const mcpbPackageName = "@anthropic-ai/mcpb";

type Platform = "darwin" | "linux" | "win32";
type TargetName = "darwin-universal" | "linux-x64" | "win32-x64";

interface ArchiveInput {
  name: string;
  exe: string;
}

interface TargetConfig {
  stageName: string;
  artifactName: string;
  platforms: Platform[];
  entryPoint: string;
  command: string;
  archives: ArchiveInput[];
  universal?: boolean;
}

interface BuildOptions {
  target: string;
  assetsDir: string;
  stageRoot: string;
  outDir: string;
  pack: boolean;
  info: boolean;
  sha256: boolean;
  signDev: boolean;
  stageOnly: boolean;
  validateOnly: boolean;
  printManifest: boolean;
}

type UserConfigType = "string" | "number" | "boolean" | "directory" | "file";

interface UserConfigEntry {
  type: UserConfigType;
  title: string;
  description: string;
  required?: boolean;
  default?: string | number | boolean | string[];
}

interface ManifestTool {
  name: string;
  description: string;
}

interface Manifest {
  manifest_version: string;
  name: string;
  version: string;
  server: {
    type: string;
    entry_point: string;
    mcp_config: {
      command: string;
      args: string[];
      env: Record<string, string>;
    };
  };
  user_config: Record<string, UserConfigEntry>;
  tools: ManifestTool[];
  [key: string]: unknown;
}

interface PackageJson {
  version?: string;
  bin?: string | Record<string, string>;
  devDependencies?: Record<string, string>;
}

interface ChecksumEntry {
  hash: string;
  file: string;
}

const targets: Record<TargetName, TargetConfig> = {
  "darwin-universal": {
    stageName: "zigars-darwin-universal",
    artifactName: "zigars-darwin-universal.mcpb",
    platforms: ["darwin"],
    entryPoint: "server/zigars",
    command: "${__dirname}/server/zigars",
    archives: [
      { name: "zigars-x86_64-macos.tar.gz", exe: "zigars" },
      { name: "zigars-aarch64-macos.tar.gz", exe: "zigars" },
    ],
    universal: true,
  },
  "linux-x64": {
    stageName: "zigars-linux-x64",
    artifactName: "zigars-linux-x64.mcpb",
    platforms: ["linux"],
    entryPoint: "server/zigars",
    command: "${__dirname}/server/zigars",
    archives: [{ name: "zigars-x86_64-linux-musl.tar.gz", exe: "zigars" }],
  },
  "win32-x64": {
    stageName: "zigars-windows-x64",
    artifactName: "zigars-windows-x64.mcpb",
    platforms: ["win32"],
    entryPoint: "server/zigars.exe",
    command: "${__dirname}/server/zigars.exe",
    archives: [{ name: "zigars-x86_64-windows-gnu.tar.gz", exe: "zigars.exe" }],
  },
};

function requireValue(argv: string[], index: number, flag: string): string {
  const value = argv[index];
  if (!value) throw new Error(`Missing value for ${flag}`);
  return value;
}

function parseArgs(argv: string[]): BuildOptions {
  const options: BuildOptions = {
    target: "all",
    assetsDir: path.join(repoRoot, "dist", "assets"),
    stageRoot: path.join(repoRoot, "dist", "mcpb-stage"),
    outDir: path.join(repoRoot, "dist", "assets"),
    pack: false,
    info: false,
    sha256: false,
    signDev: false,
    stageOnly: false,
    validateOnly: false,
    printManifest: false,
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--target") {
      options.target = requireValue(argv, ++i, arg);
    } else if (arg === "--assets-dir") {
      options.assetsDir = path.resolve(requireValue(argv, ++i, arg));
    } else if (arg === "--stage-root") {
      options.stageRoot = path.resolve(requireValue(argv, ++i, arg));
    } else if (arg === "--out-dir") {
      options.outDir = path.resolve(requireValue(argv, ++i, arg));
    } else if (arg === "--pack") {
      options.pack = true;
    } else if (arg === "--info") {
      options.info = true;
    } else if (arg === "--sha256") {
      options.sha256 = true;
    } else if (arg === "--sign-dev") {
      options.signDev = true;
    } else if (arg === "--stage-only") {
      options.stageOnly = true;
    } else if (arg === "--validate-only") {
      options.validateOnly = true;
    } else if (arg === "--print-manifest") {
      options.printManifest = true;
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return options;
}

async function readJson<T>(filePath: string): Promise<T> {
  return JSON.parse(await fs.readFile(filePath, "utf8")) as T;
}

async function readZonVersion(): Promise<string> {
  const zon = await fs.readFile(path.join(repoRoot, "build.zig.zon"), "utf8");
  const match = zon.match(/\.version\s*=\s*"([^"]+)"/);
  if (!match) throw new Error("Could not read version from build.zig.zon");
  return match[1];
}

async function resolveVersion(): Promise<string> {
  const zonVersion = await readZonVersion();
  const npmPackage = await readJson<PackageJson>(path.join(repoRoot, "packages", "@zigars", "mcp", "package.json"));
  const mcpbPackageJson = await readJson<PackageJson>(path.join(packageRoot, "package.json"));
  if (npmPackage.version !== zonVersion) {
    throw new Error(`Version mismatch: build.zig.zon=${zonVersion}, @zigars/mcp=${npmPackage.version ?? "unknown"}`);
  }
  if (mcpbPackageJson.version !== zonVersion) {
    throw new Error(`Version mismatch: build.zig.zon=${zonVersion}, @zigars/mcpb=${mcpbPackageJson.version ?? "unknown"}`);
  }
  return zonVersion;
}

function selectedTargets(name: string): Array<[TargetName, TargetConfig]> {
  if (name === "all") return Object.entries(targets) as Array<[TargetName, TargetConfig]>;
  if (!Object.hasOwn(targets, name)) throw new Error(`Unknown target ${name}; expected all, ${Object.keys(targets).join(", ")}`);
  return [[name as TargetName, targets[name as TargetName]]];
}

function run(command: string, args: string[], options: Partial<SpawnSyncOptionsWithStringEncoding> = {}): SpawnSyncReturns<string> {
  const result = spawnSync(command, args, {
    cwd: options.cwd ?? repoRoot,
    stdio: options.stdio ?? "inherit",
    encoding: "utf8",
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(`${command} ${args.join(" ")} failed with exit ${result.status ?? "unknown"}`);
  }
  return result;
}

function findTool(names: string[]): string | null {
  const pathEntries = (process.env.PATH ?? "").split(path.delimiter).filter((entry) => entry.length > 0);
  const pathExtensions = process.platform === "win32"
    ? (process.env.PATHEXT ?? ".COM;.EXE;.BAT;.CMD").split(";").filter((ext) => ext.length > 0)
    : [""];
  for (const name of names) {
    // Absolute or relative paths are probed directly; bare names are resolved against PATH.
    const candidateDirs = path.basename(name) === name ? pathEntries : [path.dirname(name)];
    const baseName = path.basename(name);
    for (const dir of candidateDirs) {
      for (const ext of pathExtensions) {
        const candidate = path.join(dir, `${baseName}${ext}`);
        if (existsSync(candidate)) return candidate;
      }
    }
  }
  return null;
}

async function resetDir(dir: string): Promise<void> {
  await fs.rm(dir, { recursive: true, force: true });
  await fs.mkdir(dir, { recursive: true });
}

async function copyIfExists(from: string, to: string): Promise<void> {
  if (!existsSync(from)) return;
  await fs.mkdir(path.dirname(to), { recursive: true });
  await fs.copyFile(from, to);
}

async function walkFiles(root: string): Promise<string[]> {
  const entries = await fs.readdir(root, { withFileTypes: true });
  const files: string[] = [];
  for (const entry of entries) {
    const full = path.join(root, entry.name);
    if (entry.isDirectory()) {
      files.push(...await walkFiles(full));
    } else if (entry.isFile()) {
      files.push(full);
    }
  }
  return files;
}

async function extractArchive(assetsDir: string, archive: ArchiveInput, tempRoot: string): Promise<string> {
  const archivePath = path.join(assetsDir, archive.name);
  if (!existsSync(archivePath)) throw new Error(`Missing release archive: ${archivePath}`);
  const outDir = path.join(tempRoot, archive.name.replace(/\.tar\.gz$/, ""));
  await resetDir(outDir);
  run("tar", ["-xzf", archivePath, "-C", outDir]);
  const files = await walkFiles(outDir);
  const executable = files.find((file) => path.basename(file) === archive.exe);
  if (!executable) throw new Error(`Could not find ${archive.exe} inside ${archivePath}`);
  return executable;
}

async function stageBinary(target: TargetConfig, assetsDir: string, serverDir: string, tempRoot: string): Promise<void> {
  if (target.universal) {
    const inputs: string[] = [];
    for (const archive of target.archives) {
      inputs.push(await extractArchive(assetsDir, archive, tempRoot));
    }
    const lipo = findTool(["lipo", "llvm-lipo", "llvm-lipo-18", "llvm-lipo-17", "llvm-lipo-16", "llvm-lipo-15", "llvm-lipo-14"]);
    if (!lipo) {
      throw new Error("Building zigars-darwin-universal.mcpb requires lipo or llvm-lipo on PATH");
    }
    const output = path.join(serverDir, "zigars");
    run(lipo, ["-create", ...inputs, "-output", output]);
    await fs.chmod(output, 0o755);
    return;
  }

  const [archive] = target.archives;
  if (!archive) throw new Error(`Target ${target.stageName} has no release archive`);
  const executable = await extractArchive(assetsDir, archive, tempRoot);
  const output = path.join(serverDir, archive.exe);
  await fs.copyFile(executable, output);
  await fs.chmod(output, archive.exe.endsWith(".exe") ? 0o644 : 0o755);
}

/** Tool profiles `zigars --profile` accepts; `core` is the bundle and server default. */
const toolProfiles = ["core", "standard", "full"] as const;

/**
 * Tools the bundle lists for Claude Desktop's extension page. Every entry must
 * be registered under the default `core` profile; `checkManifestTools` enforces
 * that against the generated tool index.
 */
const manifestTools: ManifestTool[] = [
  { name: "zigars_capabilities", description: "Describe zigars tool groups, discovery keywords, and, on request, argument schemas, risk, planning, and backend setup metadata." },
  { name: "zigars_workspace_info", description: "Report the configured workspace, cache directory, toolchain paths, and server settings." },
  { name: "zigars_doctor", description: "Check Zig, ZLS, optional backend, workspace, transport, and timeout health." },
  { name: "zig_build", description: "Run an explicit Zig build command in the configured workspace." },
  { name: "zig_test", description: "Run Zig tests in the configured workspace." },
  { name: "zig_check", description: "Run zig ast-check on a workspace Zig file." },
  { name: "zig_format", description: "Preview or apply Zig formatting for workspace files." },
  { name: "zig_diagnostics", description: "Return ZLS-backed diagnostics for a workspace file when ZLS is configured." },
  { name: "zig_std_search", description: "Search the local Zig standard library sources." },
];

function manifestFor(target: TargetConfig, version: string): Manifest {
  return {
    manifest_version: "0.3",
    name: "zigars-mcp",
    display_name: "zigars MCP",
    version,
    description: "Deterministic local MCP server for Zig development.",
    long_description: "zigars runs as a local stdio MCP server for Zig workspaces. It exposes compiler commands, formatting, ZLS-backed code intelligence, local docs lookup, static analysis, release evidence helpers, and optional backend workflows. Source writes require apply=true.",
    author: {
      name: "oly-wan-kenobi",
      url: "https://github.com/oly-wan-kenobi",
    },
    repository: {
      type: "git",
      url: "https://github.com/oly-wan-kenobi/zigars.git",
    },
    homepage: "https://github.com/oly-wan-kenobi/zigars#readme",
    documentation: "https://github.com/oly-wan-kenobi/zigars/blob/main/README.md",
    support: "https://github.com/oly-wan-kenobi/zigars/issues",
    license: "MIT",
    keywords: ["zig", "mcp", "model-context-protocol", "claude-desktop", "zigars"],
    server: {
      type: "binary",
      entry_point: target.entryPoint,
      mcp_config: {
        command: target.command,
        // Every ${user_config.*} here must resolve to a non-empty value: the
        // MCPB host keeps an unset placeholder verbatim, and zigars rejects
        // empty and unsubstituted flag values at startup (checkManifestSafety).
        args: [
          "--transport", "stdio",
          "--workspace", "${user_config.workspace}",
          "--zig-path", "${user_config.zig_path}",
          "--profile", "${user_config.profile}",
        ],
        env: {},
      },
    },
    compatibility: {
      platforms: target.platforms,
    },
    user_config: {
      workspace: {
        type: "directory",
        title: "Zig workspace",
        description: "The Zig project directory zigars may inspect, and modify when apply=true is explicitly requested. Choose the project itself: zigars refuses to start on your home directory, a directory that contains it, or a drive root.",
        required: true,
      },
      zig_path: {
        type: "file",
        title: "Zig executable",
        description: "Path to the zig executable (Zig 0.17.1 recommended; projects on Zig 0.16.x are also supported), for example /opt/homebrew/bin/zig, /usr/local/bin/zig, or C:\\zig\\zig.exe. Claude Desktop started from the Dock, Finder, or Start menu usually does not see your shell PATH, so choose the binary here. Keep the default `zig` only if zig is on the PATH Claude Desktop sees.",
        required: false,
        default: "zig",
      },
      profile: {
        type: "string",
        title: "Tool profile",
        description: `Which zigars tools to register: \`core\` (default) for the everyday build, test, format, ZLS, docs, and agent workflow tools; \`standard\` adds static analysis, linting, API review, CI-report, and trust tools; \`full\` registers every tool, including profiling, release, and dependency tools. Every profile can find any tool with zigars_tool_search and run read-only ones with zigars_tool_call. Allowed values: ${toolProfiles.join(", ")}.`,
        required: false,
        default: "core",
      },
    },
    tools: manifestTools,
    tools_generated: true,
    prompts_generated: true,
  };
}

/** `${user_config.<key>}` references in a string, by key. */
function userConfigRefs(value: string): string[] {
  return [...value.matchAll(/\$\{user_config\.([^}]+)\}/g)].map((match) => match[1]);
}

/**
 * Throws when a manifest could make zigars serve a broader directory than the
 * user chose or start with a flag value it rejects:
 * - the workspace must be required and have no default (a `${HOME}` default
 *   would make the whole home directory the sandbox);
 * - every user_config key the args reference must exist and be required or
 *   carry a non-empty default, because an MCPB host passes an unset key as the
 *   literal `${user_config.key}` and zigars refuses empty or placeholder values;
 * - the profile default must be a profile zigars accepts.
 */
function checkManifestSafety(manifest: Manifest): void {
  const workspace = manifest.user_config.workspace;
  if (!workspace || workspace.type !== "directory" || workspace.required !== true) {
    throw new Error("manifest user_config.workspace must be a required directory");
  }
  if (Object.hasOwn(workspace, "default")) {
    throw new Error("manifest user_config.workspace must not have a default; the user chooses the project directory");
  }
  const args = manifest.server.mcp_config.args;
  for (let i = 0; i < args.length; i += 1) {
    for (const key of userConfigRefs(args[i])) {
      const entry = manifest.user_config[key];
      if (!entry) throw new Error(`manifest args reference undefined user_config.${key}`);
      const hasDefault = typeof entry.default === "string" ? entry.default.length > 0 : entry.default !== undefined;
      if (entry.required !== true && !hasDefault) {
        throw new Error(`manifest user_config.${key} is optional without a default; an unset value would reach zigars as a literal placeholder`);
      }
    }
  }
  const profile = manifest.user_config.profile;
  if (profile && !toolProfiles.includes(String(profile.default) as (typeof toolProfiles)[number])) {
    throw new Error(`manifest user_config.profile default must be one of ${toolProfiles.join(", ")}`);
  }
}

/** Parses `const core_groups = [_]ToolGroup{ .a, .b };` from src/manifest/profiles.zig. */
function parseCoreGroups(profilesZig: string): Set<string> {
  const match = profilesZig.match(/const core_groups = \[_\]ToolGroup\{([^}]*)\};/);
  if (!match) throw new Error("Could not find core_groups in src/manifest/profiles.zig");
  const groups = [...match[1].matchAll(/\.([a-z_]+)/g)].map((group) => group[1]);
  if (groups.length === 0) throw new Error("core_groups in src/manifest/profiles.zig is empty");
  return new Set(groups);
}

/** Maps each `### <group>` in docs/tool-index.generated.md to its `Tools:` line. */
function parseToolIndexGroups(toolIndex: string): Map<string, Set<string>> {
  const groups = new Map<string, Set<string>>();
  for (const match of toolIndex.matchAll(/^### ([a-z_]+)\n\nTools: (.+)$/gm)) {
    groups.set(match[1], new Set([...match[2].matchAll(/`([^`]+)`/g)].map((tool) => tool[1])));
  }
  if (groups.size === 0) throw new Error("Could not read tool groups from docs/tool-index.generated.md");
  return groups;
}

/**
 * Throws when a listed tool is missing from the generated tool index or is not
 * registered under the bundle's default `core` profile, so a tool rename or a
 * profile change cannot silently leave the bundle advertising absent tools.
 */
async function checkManifestTools(manifest: Manifest): Promise<void> {
  const coreGroups = parseCoreGroups(await fs.readFile(path.join(repoRoot, "src", "manifest", "profiles.zig"), "utf8"));
  const groups = parseToolIndexGroups(await fs.readFile(path.join(repoRoot, "docs", "tool-index.generated.md"), "utf8"));
  for (const tool of manifest.tools) {
    const group = [...groups].find(([, tools]) => tools.has(tool.name))?.[0];
    if (!group) throw new Error(`manifest tool ${tool.name} is not in docs/tool-index.generated.md`);
    if (!coreGroups.has(group)) {
      throw new Error(`manifest tool ${tool.name} (group ${group}) is not registered under the default core profile`);
    }
  }
}

async function checkedManifest(target: TargetConfig, version: string): Promise<Manifest> {
  const manifest = manifestFor(target, version);
  checkManifestSafety(manifest);
  await checkManifestTools(manifest);
  return manifest;
}

async function writeStageFiles(stageDir: string, target: TargetConfig, version: string): Promise<void> {
  const manifest = await checkedManifest(target, version);
  await fs.writeFile(path.join(stageDir, "manifest.json"), `${JSON.stringify(manifest, null, 2)}\n`);
  await fs.writeFile(path.join(stageDir, ".mcpbignore"), [
    "# Exclude local build and verification junk from MCPB packages.",
    "*.log",
    "tmp/",
    "coverage/",
    "node_modules/",
    ".DS_Store",
    "",
  ].join("\n"));
  await fs.writeFile(path.join(stageDir, "README.md"), [
    "# zigars MCP",
    "",
    "This MCPB bundle installs zigars as a local stdio MCP server for Claude Desktop.",
    "During installation, choose the Zig project directory that zigars should serve.",
    "zigars refuses to start on your home directory, a directory that contains it, or a drive root.",
    "",
    "Zig 0.17.1 is recommended, and projects on Zig 0.16.x are also supported. Claude Desktop launched from the Dock, Finder, or Start menu usually does not inherit your shell PATH, so set \"Zig executable\" to the full path of zig (for example /opt/homebrew/bin/zig or C:\\zig\\zig.exe) unless zig is on the PATH Claude Desktop sees.",
    "",
    "\"Tool profile\" selects core (default: build, test, format, ZLS, docs, and agent workflow tools) or full (every zigars tool).",
    "",
    "ZLS and other analysis/profiling backends are optional and can be configured through direct binary or npm-shim installs when needed.",
    "",
  ].join("\n"));
  await copyIfExists(path.join(repoRoot, "LICENSE"), path.join(stageDir, "LICENSE"));
}

async function stageTarget(name: TargetName, target: TargetConfig, options: BuildOptions, version: string): Promise<string> {
  const stageDir = path.join(options.stageRoot, target.stageName);
  const serverDir = path.join(stageDir, "server");
  const tempRoot = path.join(options.stageRoot, ".tmp", target.stageName);
  await resetDir(stageDir);
  await fs.mkdir(serverDir, { recursive: true });
  await resetDir(tempRoot);
  await stageBinary(target, options.assetsDir, serverDir, tempRoot);
  await writeStageFiles(stageDir, target, version);
  console.log(`staged ${name}: ${path.relative(repoRoot, stageDir)}`);
  return stageDir;
}

let mcpbCliPathCache: string | null = null;

/**
 * Resolves the locally installed MCPB CLI entry point and checks that its
 * version is exactly the pinned devDependency, so a stale node_modules cannot
 * pack the release bundles with a different CLI.
 */
async function mcpbCliPath(): Promise<string> {
  if (mcpbCliPathCache) return mcpbCliPathCache;
  const ownPackage = await readJson<PackageJson>(path.join(packageRoot, "package.json"));
  const pinned = ownPackage.devDependencies?.[mcpbPackageName];
  if (!pinned || !/^\d+\.\d+\.\d+$/.test(pinned)) {
    throw new Error(`${mcpbPackageName} must be an exact-version devDependency of @zigars/mcpb`);
  }
  const cliRoot = path.join(packageRoot, "node_modules", ...mcpbPackageName.split("/"));
  let cliPackage: PackageJson;
  try {
    cliPackage = await readJson<PackageJson>(path.join(cliRoot, "package.json"));
  } catch {
    throw new Error(`${mcpbPackageName} is not installed; run npm ci --ignore-scripts (or bun install --frozen-lockfile) in packages/@zigars/mcpb`);
  }
  if (cliPackage.version !== pinned) {
    throw new Error(`Installed ${mcpbPackageName} is ${cliPackage.version ?? "unknown"}, expected ${pinned}; reinstall from the lockfile`);
  }
  const bin = typeof cliPackage.bin === "string" ? cliPackage.bin : cliPackage.bin?.mcpb;
  if (!bin) throw new Error(`${mcpbPackageName} does not declare an mcpb bin entry`);
  mcpbCliPathCache = path.join(cliRoot, bin);
  return mcpbCliPathCache;
}

async function runMcpb(args: string[]): Promise<SpawnSyncReturns<string>> {
  // process.execPath is node or bun, whichever runs this script.
  return run(process.execPath, [await mcpbCliPath(), ...args]);
}

async function sha256(filePath: string): Promise<string> {
  const bytes = await fs.readFile(filePath);
  return createHash("sha256").update(bytes).digest("hex");
}

async function writeChecksumFile(entries: ChecksumEntry[], outDir: string): Promise<void> {
  if (entries.length === 0) return;
  await fs.mkdir(outDir, { recursive: true });
  const lines: string[] = [];
  for (const entry of entries.sort((a, b) => a.file.localeCompare(b.file))) {
    lines.push(`${entry.hash}  ${entry.file}`);
  }
  await fs.writeFile(path.join(outDir, "zigars-mcpb-checksums.txt"), `${lines.join("\n")}\n`);
}

async function main(): Promise<void> {
  const options = parseArgs(process.argv.slice(2));
  const version = await resolveVersion();
  const chosen = selectedTargets(options.target);
  if (options.printManifest) {
    // Dry mode: check and print the manifests without release archives or the MCPB CLI.
    const manifests: Record<string, Manifest> = {};
    for (const [name, target] of chosen) manifests[name] = await checkedManifest(target, version);
    console.log(JSON.stringify(manifests, null, 2));
    return;
  }
  await fs.mkdir(options.outDir, { recursive: true });
  await fs.mkdir(options.stageRoot, { recursive: true });

  const checksumEntries: ChecksumEntry[] = [];
  for (const [name, target] of chosen) {
    const stageDir = await stageTarget(name, target, options, version);
    await runMcpb(["validate", stageDir]);
    if (options.validateOnly || options.stageOnly) continue;
    if (!options.pack && !options.info && !options.sha256 && !options.signDev) continue;

    const artifactPath = path.join(options.outDir, target.artifactName);
    await fs.rm(artifactPath, { force: true });
    await runMcpb(["pack", stageDir, artifactPath]);
    if (options.signDev) await runMcpb(["sign", artifactPath, "--self-signed"]);
    if (options.info) await runMcpb(["info", artifactPath]);
    if (options.sha256 || options.signDev) {
      const hash = await sha256(artifactPath);
      checksumEntries.push({ hash, file: target.artifactName });
      console.log(`${hash}  ${target.artifactName}`);
    }
  }

  await writeChecksumFile(checksumEntries, options.outDir);
}

main().catch((error: unknown) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
});
