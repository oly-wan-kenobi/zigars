#!/usr/bin/env node

"use strict";

const { main } = require("../dist/src/cli");

main(process.argv.slice(2), {
  stderr: process.stderr,
  platform: process.platform,
  arch: process.arch,
});
