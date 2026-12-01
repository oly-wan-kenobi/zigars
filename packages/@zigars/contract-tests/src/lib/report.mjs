// Runs named checks, prints each result as it finishes, and summarizes.

export class CheckContext {
  constructor() {
    this.notes = [];
    this.problems = [];
    this.skipReason = null;
    this.data = {};
  }

  note(message) {
    this.notes.push(message);
  }

  fail(message) {
    this.problems.push(message);
  }

  skip(reason) {
    this.skipReason = reason;
  }
}

function withTimeout(promise, ms, label) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${label} did not finish within ${Math.round(ms / 1000)} s`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

export class Report {
  constructor({ log = console.log } = {}) {
    this.results = [];
    this.log = log;
  }

  /** Runs `fn(ctx)`; a thrown error or a timeout fails the check. */
  async run(id, title, fn, { timeoutMs = 10 * 60 * 1000 } = {}) {
    const ctx = new CheckContext();
    const started = Date.now();
    try {
      await withTimeout(Promise.resolve().then(() => fn(ctx)), timeoutMs, `check ${id}`);
    } catch (error) {
      ctx.fail(`unexpected error: ${error?.stack ?? error}`);
    }
    const status = ctx.problems.length > 0 ? "fail" : ctx.skipReason ? "skip" : "pass";
    const result = { id, title, status, seconds: (Date.now() - started) / 1000, notes: ctx.notes, problems: ctx.problems, skipReason: ctx.skipReason, data: ctx.data };
    this.results.push(result);
    this.print(result);
    return result;
  }

  print(result) {
    this.log(`[${result.id}] ${result.status.toUpperCase()} ${result.title} (${result.seconds.toFixed(1)} s)`);
    if (result.skipReason) this.log(`    skipped: ${result.skipReason}`);
    for (const note of result.notes) this.log(`    ${note}`);
    for (const problem of result.problems) this.log(`    FAIL: ${problem.replaceAll("\n", "\n          ")}`);
  }

  get failed() {
    return this.results.filter((r) => r.status === "fail");
  }

  summary() {
    const count = (status) => this.results.filter((r) => r.status === status).length;
    return `${count("pass")} passed, ${count("fail")} failed, ${count("skip")} skipped`;
  }
}
