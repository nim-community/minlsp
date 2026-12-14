# minlsp

[![Test](https://github.com/nim-community/minlsp/actions/workflows/test.yml/badge.svg)](https://github.com/nim-community/minlsp/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Nim](https://img.shields.io/badge/nim-%3E%3D2.0.16-orange.svg)](https://nim-lang.org)

A lightweight Language Server Protocol (LSP) implementation for Nim, powered by ctags via [ntagger](https://github.com/j-crag/ntagger).

## Overview

minlsp provides IDE-like features for Nim code by leveraging ctags for fast and accurate symbol indexing. Unlike traditional LSP servers that require complex AST analysis, minlsp uses a tag-based approach for quick symbol lookup and navigation.

## Features

### Implemented LSP Features

- **Lifecycle Management**
  - Initialize/Shutdown/Exit

- **Text Document Synchronization**
  - Open/Close/Change notifications

- **Language Features**
  - ✅ Code Completion - Get completion suggestions based on ctags
  - ✅ Hover Information - View symbol documentation on hover
  - ✅ Go to Definition - Navigate to symbol definitions
  - ✅ Find References - Find all references to a symbol
  - ✅ Signature Help - Show function signatures while typing
  - ✅ Document Symbols - List all symbols in a document
  - ✅ Rename - Text-based workspace rename
  - ✅ Workspace Symbols - Search symbols across the workspace
  - ✅ Document Formatting - Format with `nimpretty` when available
  - ✅ Diagnostics - Syntax errors from the Nim parser

### Supported Symbol Types

- Procedures (`proc`)
- Functions (`func`)
- Methods (`method`)
- Iterators (`iterator`)
- Converters (`converter`)
- Macros (`macro`)
- Templates (`template`)
- Types (`type`)
- Variables (`var`)
- Constants (`let`, `const`)
- Modules (`module`)

## Requirements

- Nim >= 2.0.16
- compiler package (comes with Nim)

## Installation

### From Source

```bash
git clone <repository-url>
cd minlsp
nimble build
```

### Using Nimble

```bash
nimble install minlsp
```

## Usage

### Starting the Server

```bash
# Start the LSP server
./minlsp

# Or with nimble
nimble run minlsp
```

### Log File

minlsp writes debug logs to `~/.minlsp/minlsp.log` in your home directory. This is useful for troubleshooting issues with the language server.

## Architecture

minlsp consists of:

1. **LSP Protocol Handler** (`baseprotocol.nim`, `minlsp.nim`) - Handles JSON-RPC framing and requests
2. **ntagger Integration** (`ntagger.nim`) - Parses Nim files and extracts symbol tags
3. **Symbol Cache** - Caches tags in a name index for fast lookups
4. **File Manager** - Tracks open files and parses in-memory buffer contents
5. **Logger** (`logger.nim`) - Writes debug logs to `~/.minlsp/minlsp.log`

## How It Works

1. When a file is opened, minlsp uses ntagger to parse the Nim AST and extract symbols
2. Symbols are cached for fast access
3. LSP requests (completion, hover, definition, references, signature help) query the cached tags
4. When files change, the cache is updated incrementally

## Development

### Running Tests

```bash
# Run all tests
nimble test
```

### Project Structure

```
minlsp/
├── src/
│   ├── minlsp.nim           # Main LSP server implementation
│   └── minlsp/
│       ├── baseprotocol.nim # JSON-RPC framing and URI helpers
│       ├── logger.nim       # File/stderr logging
│       └── ntagger.nim      # ctags generator integration
├── tests/
│   ├── minlsp/              # Core LSP tests
│   ├── protocol/            # Protocol tests
│   ├── integration/         # Integration tests
│   └── ntagger/             # ntagger tests
├── minlsp.nimble            # Nimble configuration
└── README.md                # This file
```

## Comparison with Other Nim LSP Servers

| Feature | minlsp | nimlsp | nimlangserver |
|---------|--------|--------|---------------|
| Completion | ✅ | ✅ | ✅ |
| Hover | ✅ | ✅ | ✅ |
| Go to Definition | ✅ | ✅ | ✅ |
| Document Symbols | ✅ | ✅ | ✅ |
| Find References | ✅ | ✅ | ✅ |
| Signature Help | ✅ | ✅ | ✅ |
| Rename | ✅ (text-based) | ❌ | ✅ |
| Formatting | ✅ (requires `nimpretty`) | ✅ | ✅ |
| Diagnostics | ✅ (syntax only) | ✅ | ✅ |
| Memory Usage | Low | Medium | Low |
| Startup Time | Fast | Medium | Medium |

minlsp trades some advanced features for speed and simplicity.

## Limitations

- No semantic analysis or type checking; diagnostics are limited to parser syntax errors
- Formatting requires `nimpretty` on `PATH`
- Rename and Find References are project-wide text-based, not semantic (may match unrelated identifiers in comments/strings)
- Completion uses tag-based prefix matching rather than type-aware member resolution
- Standard library and dependency files are indexed for navigation but excluded from workspace-wide edits

## Contributing

Contributions are welcome! Please feel free to submit issues or pull requests.

## License

MIT License - see LICENSE file for details

## Acknowledgments

- [ntagger](https://github.com/j-crag/ntagger) - The ctags generator for Nim
- [nimlsp](https://github.com/PMunch/nimlsp) - Inspiration for this project
- [LSP Specification](https://microsoft.github.io/language-server-protocol/) - LSP protocol reference
