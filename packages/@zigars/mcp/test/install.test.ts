import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { sha256 } from "../src/checksums";
import {
  DEFAULT_DOWNLOAD_TIMEOUTS,
  assertContainedRegularFile,
  installZigars,
  isContainedWithin,
  resolveDownloadTimeouts,
  tarCommand,
  userCacheRoot,
  verifiedCachedExecutable,
} from "../src/install";
import { resolveHostTarget } from "../src/targets";

const target = resolveHostTarget({ platform: "linux", arch: "x64" });

function response(body: string | Buffer, options: { ok?: boolean; status?: number } = {}) {
  const buffer = Buffer.isBuffer(body) ? body : Buffer.from(body);
  return {
    ok: options.ok ?? true,
    status: options.status ?? 200,
    async text() {
      return buffer.toString("utf8");
    },
    async arrayBuffer() {
      return buffer.buffer.slice(buffer.byteOffset, buffer.byteOffset + buffer.byteLength);
    },
  };
}

async function withTempDir<T>(fn: (dir: string) => Promise<T>): Promise<T> {
  const dir = await fs.promises.mkdtemp(path.join(os.tmpdir(), "zigars-mcp-test-"));
  try {
    return await fn(dir);
  } finally {
    await fs.promises.rm(dir, { recursive: true, force: true });
  }
}

test("reuses verified cached executable without downloading", async () => {
  await withTempDir(async (cacheRoot) => {
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    await fs.promises.mkdir(installDir, { recursive: true });
    await fs.promises.writeFile(path.join(installDir, "zigars"), "binary");
    await fs.promises.writeFile(path.join(installDir, "install.json"), JSON.stringify({
      version: "0.2.0",
      archiveName: target.archiveName,
      executableName: target.executableName,
      sha256: sha256(Buffer.from("binary")),
    }));

    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: async () => {
        throw new Error("fetch should not be called");
      },
    });

    assert.equal(executablePath, path.join(installDir, "zigars"));
  });
});

test("rejects cached executable when marker checksum is missing or mismatched", async () => {
  await withTempDir(async (cacheRoot) => {
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    const executablePath = path.join(installDir, "zigars");
    await fs.promises.mkdir(installDir, { recursive: true });
    await fs.promises.writeFile(executablePath, "poisoned");
    await fs.promises.writeFile(path.join(installDir, "install.json"), JSON.stringify({
      version: "0.2.0",
      archiveName: target.archiveName,
      executableName: target.executableName,
      sha256: sha256(Buffer.from("expected")),
    }));

    assert.equal(await verifiedCachedExecutable(installDir, "0.2.0", target), null);

    await fs.promises.writeFile(path.join(installDir, "install.json"), JSON.stringify({
      version: "0.2.0",
      archiveName: target.archiveName,
      executableName: target.executableName,
    }));

    assert.equal(await verifiedCachedExecutable(installDir, "0.2.0", target), null);
  });
});

test("downloads, verifies, extracts, and caches executable", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    const requestedUrls: string[] = [];
    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: async (url) => {
        requestedUrls.push(url);
        if (url.endsWith("zigars-checksums.txt")) {
          return response(`${sha256(archive)}  ${target.archiveName}\n`);
        }
        return response(archive);
      },
      spawnSync: (command, args, options) => {
        assert.equal(command, "tar");
        assert.deepEqual(args.slice(0, 2), ["-xzf", args[1]]);
        assert.equal(options.shell, false);
        const destination = args[3];
        fs.mkdirSync(destination, { recursive: true });
        fs.writeFileSync(path.join(destination, "zigars"), "executable");
        return { status: 0, stderr: "" };
      },
    });

    assert.equal(executablePath, path.join(cacheRoot, "0.2.0", "linux-x64", "zigars"));
    assert.deepEqual(requestedUrls, [
      "https://github.com/oly-wan-kenobi/zigars/releases/download/v0.2.0/zigars-checksums.txt",
      "https://github.com/oly-wan-kenobi/zigars/releases/download/v0.2.0/zigars-x86_64-linux-musl.tar.gz",
    ]);
    assert.equal(await fs.promises.readFile(executablePath, "utf8"), "executable");
  });
});

test("second install reuses the freshly written cache without invoking fetch", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    let fetchCount = 0;
    const fetchImpl = async (url: string) => {
      fetchCount += 1;
      if (url.endsWith("zigars-checksums.txt")) {
        return response(`${sha256(archive)}  ${target.archiveName}\n`);
      }
      return response(archive);
    };
    const spawnSync = (command: string, args: string[]) => {
      assert.equal(command, "tar");
      const destination = args[3];
      fs.mkdirSync(destination, { recursive: true });
      fs.writeFileSync(path.join(destination, "zigars"), "executable");
      return { status: 0, stderr: "" };
    };

    const first = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: fetchImpl,
      spawnSync,
    });
    assert.equal(fetchCount, 2);
    assert.equal(await fs.promises.readFile(first, "utf8"), "executable");

    const second = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: fetchImpl,
      spawnSync,
    });
    assert.equal(fetchCount, 2);
    assert.equal(second, first);
  });
});

function captureStderr() {
  const lines: string[] = [];
  return {
    lines,
    sink: { write: (chunk: string | Uint8Array) => { lines.push(chunk.toString()); return true; } },
  };
}

function checksumAndArchiveFetch(archive: Buffer) {
  return async (url: string) => {
    if (url.endsWith("zigars-checksums.txt")) {
      return response(`${sha256(archive)}  ${target.archiveName}\n`);
    }
    return response(archive);
  };
}

function writeInstallSync(installDir: string, executable: string) {
  fs.mkdirSync(installDir, { recursive: true });
  fs.writeFileSync(path.join(installDir, "zigars"), executable);
  fs.writeFileSync(path.join(installDir, "install.json"), JSON.stringify({
    version: "0.2.0",
    archiveName: target.archiveName,
    executableName: target.executableName,
    sha256: sha256(Buffer.from(executable)),
  }));
}

// Renaming a directory that holds a running executable fails on Windows.
function renameRefusingInstallDir(installDir: string, onFirstStagedRename?: () => void) {
  let stagedRenames = 0;
  return {
    ...fs.promises,
    rename: async (from: fs.PathLike, to: fs.PathLike) => {
      if (String(from) === installDir) {
        throw Object.assign(new Error(`EPERM: operation not permitted, rename '${from}'`), { code: "EPERM" });
      }
      if (String(to) === installDir && stagedRenames++ === 0) {
        onFirstStagedRename?.();
      }
      return fs.promises.rename(from, to);
    },
  } as typeof fs.promises;
}

test("a first install does not warn about the missing install marker", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    const stderr = captureStderr();
    await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: checksumAndArchiveFetch(archive),
      spawnSync: (_command, args) => {
        writeInstallSync(args[3], "executable");
        return { status: 0, stderr: "" };
      },
      stderr: stderr.sink,
    });
    assert.deepEqual(stderr.lines, []);
  });
});

test("verifiedCachedExecutable warns about a corrupt marker but not a missing one", async () => {
  await withTempDir(async (cacheRoot) => {
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    const missing = captureStderr();
    assert.equal(await verifiedCachedExecutable(installDir, "0.2.0", target, fs.promises, missing.sink), null);
    assert.deepEqual(missing.lines, []);

    await fs.promises.mkdir(installDir, { recursive: true });
    await fs.promises.writeFile(path.join(installDir, "zigars"), "binary");
    await fs.promises.writeFile(path.join(installDir, "install.json"), "{not json");
    const corrupt = captureStderr();
    assert.equal(await verifiedCachedExecutable(installDir, "0.2.0", target, fs.promises, corrupt.sink), null);
    assert.equal(corrupt.lines.length, 1);
    assert.match(corrupt.lines[0], /re-downloading/);
  });
});

test("keeps the install a concurrent launcher finished during the download", async () => {
  await withTempDir(async (cacheRoot) => {
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    const archive = Buffer.from("archive bytes");
    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: checksumAndArchiveFetch(archive),
      fsPromises: renameRefusingInstallDir(installDir),
      spawnSync: (_command, args) => {
        writeInstallSync(args[3], "ours");
        // The other launcher completes while this one extracts.
        writeInstallSync(installDir, "theirs");
        return { status: 0, stderr: "" };
      },
    });
    assert.equal(executablePath, path.join(installDir, "zigars"));
    assert.equal(await fs.promises.readFile(executablePath, "utf8"), "theirs");
  });
});

test("keeps the concurrent install when it appears just before the staged install is moved in", async () => {
  await withTempDir(async (cacheRoot) => {
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    const archive = Buffer.from("archive bytes");
    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: checksumAndArchiveFetch(archive),
      fsPromises: renameRefusingInstallDir(installDir, () => writeInstallSync(installDir, "theirs")),
      spawnSync: (_command, args) => {
        writeInstallSync(args[3], "ours");
        return { status: 0, stderr: "" };
      },
    });
    assert.equal(executablePath, path.join(installDir, "zigars"));
    assert.equal(await fs.promises.readFile(executablePath, "utf8"), "theirs");
  });
});

test("marker written by install stores the executable sha256 (not the archive sha256)", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    const executableBytes = Buffer.from("executable");
    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: async (url) => {
        if (url.endsWith("zigars-checksums.txt")) {
          return response(`${sha256(archive)}  ${target.archiveName}\n`);
        }
        return response(archive);
      },
      spawnSync: (command, args) => {
        const destination = args[3];
        fs.mkdirSync(destination, { recursive: true });
        fs.writeFileSync(path.join(destination, "zigars"), executableBytes);
        return { status: 0, stderr: "" };
      },
    });

    const installDir = path.dirname(executablePath);
    const marker = JSON.parse(await fs.promises.readFile(path.join(installDir, "install.json"), "utf8")) as { sha256: string };
    assert.equal(marker.sha256, sha256(executableBytes));
    assert.notEqual(marker.sha256, sha256(archive));
  });
});

test("retries transient 5xx failures and surfaces 404 without retry", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    let checksumAttempts = 0;
    let archiveAttempts = 0;

    await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: async (url) => {
        if (url.endsWith("zigars-checksums.txt")) {
          checksumAttempts += 1;
          if (checksumAttempts === 1) {
            return response("server exploding", { ok: false, status: 503 });
          }
          return response(`${sha256(archive)}  ${target.archiveName}\n`);
        }
        archiveAttempts += 1;
        if (archiveAttempts === 1) {
          return response("gateway hiccup", { ok: false, status: 502 });
        }
        return response(archive);
      },
      spawnSync: (command, args) => {
        const destination = args[3];
        fs.mkdirSync(destination, { recursive: true });
        fs.writeFileSync(path.join(destination, "zigars"), "executable");
        return { status: 0, stderr: "" };
      },
    });

    assert.equal(checksumAttempts, 2);
    assert.equal(archiveAttempts, 2);
  });
});

test("does not retry a 404 and propagates the download error", async () => {
  await withTempDir(async (cacheRoot) => {
    let checksumAttempts = 0;
    await assert.rejects(
      () => installZigars(target, {
        version: "0.2.0",
        cacheRoot,
        fetch: async (url) => {
          if (url.endsWith("zigars-checksums.txt")) {
            checksumAttempts += 1;
            return response("not found", { ok: false, status: 404 });
          }
          throw new Error("archive fetch should not be reached");
        },
      }),
      { name: "InstallError", code: "ERR_ZIGARS_DOWNLOAD" },
    );
    assert.equal(checksumAttempts, 1);
  });
});

test("rejects checksum mismatch before extraction", async () => {
  await withTempDir(async (cacheRoot) => {
    let extracted = false;
    await assert.rejects(
      () => installZigars(target, {
        version: "0.2.0",
        cacheRoot,
        fetch: async (url) => {
          if (url.endsWith("zigars-checksums.txt")) {
            return response(`${sha256(Buffer.from("expected"))}  ${target.archiveName}\n`);
          }
          return response(Buffer.from("actual"));
        },
        spawnSync: () => {
          extracted = true;
          return { status: 0, stderr: "" };
        },
      }),
      {
        name: "ChecksumError",
        code: "ERR_ZIGARS_CHECKSUM_MISMATCH",
      },
    );
    assert.equal(extracted, false);
  });
});

test("rejects a malicious archive that extracts the executable as a symlink and writes nothing into the cache", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    await assert.rejects(
      () => installZigars(target, {
        version: "0.2.0",
        cacheRoot,
        fetch: async (url) => {
          if (url.endsWith("zigars-checksums.txt")) {
            return response(`${sha256(archive)}  ${target.archiveName}\n`);
          }
          return response(archive);
        },
        spawnSync: (command, args) => {
          // Simulate tar dropping a symlink named like the executable instead of a file.
          const destination = args[3];
          fs.mkdirSync(destination, { recursive: true });
          fs.symlinkSync("/etc/passwd", path.join(destination, "zigars"));
          return { status: 0, stderr: "" };
        },
      }),
      {
        name: "InstallError",
        code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
      },
    );
    // The install dir must not exist: a rejected archive never produces a cached binary.
    assert.equal(fs.existsSync(installDir), false);
  });
});

test("rejects a malicious archive that writes outside the extraction directory", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    let escapedPath: string | undefined;
    await assert.rejects(
      () => installZigars(target, {
        version: "0.2.0",
        cacheRoot,
        fetch: async (url) => {
          if (url.endsWith("zigars-checksums.txt")) {
            return response(`${sha256(archive)}  ${target.archiveName}\n`);
          }
          return response(archive);
        },
        spawnSync: (command, args) => {
          // Simulate a "../escape" tar member writing a sibling of extractedDir,
          // while never placing the real executable inside extractedDir.
          const destination = args[3];
          fs.mkdirSync(destination, { recursive: true });
          escapedPath = path.join(path.dirname(destination), "escaped");
          fs.writeFileSync(escapedPath, "escaped payload");
          return { status: 0, stderr: "" };
        },
      }),
      {
        name: "InstallError",
        code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
      },
    );
    // The escape artifact lives only in the throwaway temp tree; it is never staged into installDir.
    assert.equal(fs.existsSync(installDir), false);
    assert.ok(escapedPath !== undefined);
  });
});

test("assertContainedRegularFile rejects symlinks and path escapes but accepts a contained regular file", async () => {
  await withTempDir(async (dir) => {
    const containerDir = path.join(dir, "extracted");
    await fs.promises.mkdir(containerDir, { recursive: true });

    // A symlink inside the container is rejected even though it resolves to a real file.
    const realTarget = path.join(dir, "outside-target");
    await fs.promises.writeFile(realTarget, "payload");
    const symlinkPath = path.join(containerDir, "zigars");
    await fs.promises.symlink(realTarget, symlinkPath);
    await assert.rejects(
      () => assertContainedRegularFile(symlinkPath, containerDir),
      { name: "InstallError", code: "ERR_ZIGARS_ARCHIVE_CONTENTS" },
    );

    // A path that escapes the container via ".." is rejected.
    await assert.rejects(
      () => assertContainedRegularFile(path.join(containerDir, "..", "outside-target"), containerDir),
      { name: "InstallError", code: "ERR_ZIGARS_ARCHIVE_CONTENTS" },
    );

    // The container directory itself is not a valid contained executable.
    assert.equal(isContainedWithin(containerDir, containerDir), false);

    // A genuine regular file inside the container is accepted.
    const goodPath = path.join(containerDir, "real-zigars");
    await fs.promises.writeFile(goodPath, "executable");
    await assert.doesNotReject(() => assertContainedRegularFile(goodPath, containerDir));
    assert.equal(isContainedWithin(goodPath, containerDir), true);
  });
});

test("re-downloads when a cached binary is byte-tampered despite a matching marker shape", async () => {
  await withTempDir(async (cacheRoot) => {
    const installDir = path.join(cacheRoot, "0.2.0", "linux-x64");
    await fs.promises.mkdir(installDir, { recursive: true });

    // Write a correct marker for the ORIGINAL bytes, then tamper the binary on disk.
    const originalBytes = Buffer.from("original binary");
    await fs.promises.writeFile(path.join(installDir, "install.json"), JSON.stringify({
      version: "0.2.0",
      archiveName: target.archiveName,
      executableName: target.executableName,
      sha256: sha256(originalBytes),
    }));
    await fs.promises.writeFile(path.join(installDir, "zigars"), "tampered binary");

    // The re-hash must reject the cache, so verifiedCachedExecutable returns null.
    assert.equal(await verifiedCachedExecutable(installDir, "0.2.0", target), null);

    // A full install must therefore re-download and re-extract a fresh, verified binary.
    const archive = Buffer.from("fresh archive bytes");
    let fetchedArchive = false;
    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: async (url) => {
        if (url.endsWith("zigars-checksums.txt")) {
          return response(`${sha256(archive)}  ${target.archiveName}\n`);
        }
        fetchedArchive = true;
        return response(archive);
      },
      spawnSync: (command, args) => {
        const destination = args[3];
        fs.mkdirSync(destination, { recursive: true });
        fs.writeFileSync(path.join(destination, "zigars"), "fresh executable");
        return { status: 0, stderr: "" };
      },
    });

    assert.equal(fetchedArchive, true);
    assert.equal(executablePath, path.join(installDir, "zigars"));
    // The tampered bytes are gone; the cache now holds the freshly verified executable.
    assert.equal(await fs.promises.readFile(executablePath, "utf8"), "fresh executable");
  });
});

test("userCacheRoot accepts absolute cache env paths", () => {
  assert.equal(
    userCacheRoot({ ZIGARS_MCP_CACHE_DIR: "/custom/cache" }, "linux"),
    "/custom/cache",
  );
  assert.equal(
    userCacheRoot({ XDG_CACHE_HOME: "/custom/xdg" }, "linux"),
    path.join("/custom/xdg", "zigars-mcp"),
  );
});

test("userCacheRoot ignores relative cache env paths and warns on stderr", () => {
  const warnings: string[] = [];
  const stderr = { write: (chunk: string | Uint8Array) => { warnings.push(chunk.toString()); return true; } };

  const linuxDefault = path.join(os.homedir(), ".cache", "zigars-mcp");
  assert.equal(userCacheRoot({ ZIGARS_MCP_CACHE_DIR: "relative/cache" }, "linux", stderr), linuxDefault);
  assert.equal(userCacheRoot({ XDG_CACHE_HOME: "relative/xdg" }, "linux", stderr), linuxDefault);
  assert.equal(warnings.length, 2);
  assert.match(warnings[0], /ZIGARS_MCP_CACHE_DIR must be an absolute path/);
  assert.match(warnings[1], /XDG_CACHE_HOME must be an absolute path/);
});

function writeExecutable(destination: string, name = "zigars") {
  fs.mkdirSync(destination, { recursive: true });
  fs.writeFileSync(path.join(destination, name), "executable");
  return { status: 0, stderr: "" };
}

test("tarCommand uses the absolute System32 tar.exe on Windows and PATH tar elsewhere", () => {
  assert.equal(tarCommand("linux", {}), "tar");
  assert.equal(tarCommand("darwin", { SystemRoot: "D:\\Windows" }), "tar");
  assert.equal(tarCommand("win32", { SystemRoot: "D:\\Windows" }), "D:\\Windows\\System32\\tar.exe");
  assert.equal(tarCommand("win32", { windir: "E:\\WINNT" }), "E:\\WINNT\\System32\\tar.exe");
  // Missing, relative, drive-relative, and UNC roots never let a bare or
  // attacker-chosen tar run; they fall back to the default system root.
  for (const env of [{}, { SystemRoot: "Windows" }, { SystemRoot: "C:Windows" }, { SystemRoot: "\\\\server\\share" }]) {
    assert.equal(tarCommand("win32", env), "C:\\Windows\\System32\\tar.exe");
  }
});

test("extracts with absolute System32 tar on Windows from inside the private temp dir", async () => {
  await withTempDir(async (cacheRoot) => {
    const winTarget = resolveHostTarget({ platform: "win32", arch: "x64" });
    const archive = Buffer.from("archive bytes");
    let tarCall: { command: string; cwd: unknown; destination: string } | undefined;
    const executablePath = await installZigars(winTarget, {
      version: "0.2.0",
      cacheRoot,
      env: { SystemRoot: "C:\\Windows" },
      fetch: async (url) => {
        if (url.endsWith("zigars-checksums.txt")) {
          return response(`${sha256(archive)}  ${winTarget.archiveName}\n`);
        }
        return response(archive);
      },
      spawnSync: (command, args, options) => {
        tarCall = { command, cwd: options.cwd, destination: args[3] };
        assert.equal(options.shell, false);
        return writeExecutable(args[3], "zigars.exe");
      },
    });

    assert.ok(tarCall);
    assert.equal(tarCall.command, "C:\\Windows\\System32\\tar.exe");
    // cwd is the install temp root that holds the extraction dir, never the client's cwd.
    assert.equal(tarCall.cwd, path.dirname(tarCall.destination));
    assert.notEqual(tarCall.cwd, process.cwd());
    assert.equal(path.basename(executablePath), "zigars.exe");
  });
});

test("runs tar from the private temp dir on POSIX hosts", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    let cwd: unknown;
    await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      fetch: async (url) => (url.endsWith("zigars-checksums.txt")
        ? response(`${sha256(archive)}  ${target.archiveName}\n`)
        : response(archive)),
      spawnSync: (command, args, options) => {
        assert.equal(command, "tar");
        cwd = options.cwd;
        return writeExecutable(args[3]);
      },
    });

    assert.equal(typeof cwd, "string");
    assert.equal(path.dirname(cwd as string), cacheRoot);
    assert.match(path.basename(cwd as string), /^\.install-/);
  });
});

test("passes an abort signal to every download and times out a stalled checksum fetch", async () => {
  await withTempDir(async (cacheRoot) => {
    const signals: (AbortSignal | undefined)[] = [];
    const started = Date.now();
    await assert.rejects(
      () => installZigars(target, {
        version: "0.2.0",
        cacheRoot,
        downloadTimeouts: { checksumMs: 25 },
        fetch: (url, init) => {
          signals.push(init?.signal);
          // Honors the signal the way the global fetch does.
          return new Promise((_resolve, reject) => {
            init?.signal?.addEventListener("abort", () => reject(init.signal?.reason));
          });
        },
      }),
      (error: Error & { code?: string }) => {
        assert.equal(error.name, "InstallError");
        assert.equal(error.code, "ERR_ZIGARS_DOWNLOAD_TIMEOUT");
        assert.match(error.message, /Timed out after 25 ms downloading .*zigars-checksums\.txt/);
        return true;
      },
    );
    assert.equal(signals.length, 3, "each attempt gets its own timeout");
    for (const signal of signals) {
      assert.ok(signal instanceof AbortSignal);
      assert.equal(signal.aborted, true);
    }
    assert.ok(Date.now() - started < 10_000);
  });
});

test("times out a fetch implementation that ignores its abort signal", async () => {
  await withTempDir(async (cacheRoot) => {
    let attempts = 0;
    await assert.rejects(
      () => installZigars(target, {
        version: "0.2.0",
        cacheRoot,
        downloadTimeouts: { checksumMs: 20 },
        fetch: () => {
          attempts += 1;
          return new Promise(() => {});
        },
      }),
      { name: "InstallError", code: "ERR_ZIGARS_DOWNLOAD_TIMEOUT" },
    );
    assert.equal(attempts, 3);
  });
});

test("retries an archive whose body read stalls past the archive timeout", async () => {
  await withTempDir(async (cacheRoot) => {
    const archive = Buffer.from("archive bytes");
    let archiveAttempts = 0;
    const executablePath = await installZigars(target, {
      version: "0.2.0",
      cacheRoot,
      downloadTimeouts: { archiveMs: 30 },
      fetch: async (url) => {
        if (url.endsWith("zigars-checksums.txt")) {
          return response(`${sha256(archive)}  ${target.archiveName}\n`);
        }
        archiveAttempts += 1;
        if (archiveAttempts === 1) {
          return {
            ok: true,
            status: 200,
            text: async () => "",
            arrayBuffer: () => new Promise<ArrayBuffer>(() => {}),
          };
        }
        return response(archive);
      },
      spawnSync: (command, args) => writeExecutable(args[3]),
    });

    assert.equal(archiveAttempts, 2);
    assert.equal(await fs.promises.readFile(executablePath, "utf8"), "executable");
  });
});

// The README states the per-attempt download deadlines; keep it in step
// with DEFAULT_DOWNLOAD_TIMEOUTS. The README ships in the package, so this
// runs inside and outside a repository checkout.
test("README states the default download deadlines", () => {
  const readme = fs.readFileSync(path.resolve(process.cwd(), "README.md"), "utf8").replace(/\s+/g, " ");
  const checksumSeconds = DEFAULT_DOWNLOAD_TIMEOUTS.checksumMs / 1000;
  const archiveSeconds = DEFAULT_DOWNLOAD_TIMEOUTS.archiveMs / 1000;
  const sentence = `${checksumSeconds} seconds for \`zigars-checksums.txt\` and ${archiveSeconds} seconds for the archive`;
  assert.ok(readme.includes(sentence), `README.md must say: ${sentence}`);
});

test("resolveDownloadTimeouts honors explicit limits, then the archive env override", () => {
  assert.deepEqual(resolveDownloadTimeouts({}, {}), { ...DEFAULT_DOWNLOAD_TIMEOUTS });
  assert.deepEqual(
    resolveDownloadTimeouts({}, { ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS: "600000" }),
    { checksumMs: DEFAULT_DOWNLOAD_TIMEOUTS.checksumMs, archiveMs: 600_000 },
  );
  assert.deepEqual(
    resolveDownloadTimeouts({ archiveMs: 5, checksumMs: 7 }, { ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS: "600000" }),
    { checksumMs: 7, archiveMs: 5 },
  );

  const warnings: string[] = [];
  const stderr = { write: (chunk: string | Uint8Array) => { warnings.push(chunk.toString()); return true; } };
  for (const bad of ["0", "-5", "1.5", "soon", "99999999999999999999"]) {
    assert.deepEqual(
      resolveDownloadTimeouts({}, { ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS: bad }, stderr),
      { ...DEFAULT_DOWNLOAD_TIMEOUTS },
    );
  }
  assert.equal(warnings.length, 5);
  assert.match(warnings[0], /ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS must be a positive integer/);
});
