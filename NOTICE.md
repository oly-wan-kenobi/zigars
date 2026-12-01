# Notices

zigars has no Zig package dependencies.

## mcp.zig

zigars vendors a trimmed subset of [`mcp.zig`](https://github.com/muhammad-fiaz/mcp.zig)
0.0.5 under `src/adapters/mcp/protocol/`, which `build.zig` wires as the named
module `mcp`. The vendored files keep the JSON-RPC message model and serializer,
the MCP protocol types and version constants, the tool, resource, and prompt
value types, and the transport interface with its stdio transport. Declarations
zigars does not use were removed: the upstream server, client, builders, HTTP
transport, schema builder, and utilities, plus unused methods and constants such
as the `format` methods. Two parse/serialize helpers became file-private and doc
comments were added; the kept code is otherwise unchanged. zigars' own
first-party adapter in `src/adapters/mcp/server.zig` owns request routing and
result lifetimes.

- Upstream project: <https://github.com/muhammad-fiaz/mcp.zig>
- Vendored version: tag `0.0.5`
- License: MIT (copy in `src/adapters/mcp/protocol/LICENSE`)

```text
MIT License

Copyright (c) 2025 Muhammad Fiaz

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

`zig-pkg/` is treated as a local cache/artifact directory and is not intended to
be committed.
