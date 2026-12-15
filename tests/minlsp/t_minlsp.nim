discard """
  exitcode: 0
"""

import std/[os, strutils, tables, options]
import minlsp
import minlsp/ntagger
import minlsp/logger

# Suppress log output during tests
quietMode = true

const testdataDir = currentSourcePath.parentDir.parentDir / "testdata"

# Test helper for temporary files (for tests that need them)
proc createTempTestFile(content: string): string =
  let testDir = getTempDir() / "minlsp_test"
  createDir(testDir)
  let testFile = testDir / "test.nim"
  writeFile(testFile, content)
  return testFile

proc cleanupTempFiles() =
  let testDir = getTempDir() / "minlsp_test"
  if dirExists(testDir):
    removeDir(testDir)

# MinLSP Initialization Tests

block initialize_minlsp:
  let lsp = initMinLSP()
  doAssert lsp.rootPath == ""
  doAssert lsp.initialized == false
  doAssert lsp.shutdownRequested == false
  doAssert lsp.ctagsCache.len == 0
  doAssert lsp.openFiles.len == 0

# MinLSP File Operations Tests (use temp files)

block update_file_adds_to_open_files:
  let lsp = initMinLSP()
  let testFile = createTempTestFile("proc test() = discard")
  let uri = "file://" & testFile
  
  lsp.updateFile(uri, "proc test() = discard")
  doAssert lsp.openFiles.hasKey(testFile)
  doAssert lsp.openFiles[testFile] == "proc test() = discard"

cleanupTempFiles()

block remove_file_deletes_from_open_files_and_cache:
  let lsp = initMinLSP()
  let testFile = createTempTestFile("proc test() = discard")
  let uri = "file://" & testFile
  
  lsp.updateFile(uri, "proc test() = discard")
  doAssert lsp.openFiles.hasKey(testFile)
  
  lsp.removeFile(uri)
  doAssert not lsp.openFiles.hasKey(testFile)
  doAssert not lsp.ctagsCache.hasKey(testFile)

cleanupTempFiles()

# MinLSP Tag Generation Tests (use sample projects)

block generate_ctags_for_simple_nim_file:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  let tags = lsp.generateCtagsForFile(testFile)
  
  doAssert tags.len > 0
  
  var foundGreet = false
  var foundPerson = false
  var foundAdd = false
  
  for tag in tags:
    case tag.name
    of "greet":
      foundGreet = true
      doAssert tag.kind == tkProc
    of "Person":
      foundPerson = true
      doAssert tag.kind == tkType
    of "add":
      foundAdd = true
      doAssert tag.kind == tkProc
    else:
      discard
  
  doAssert foundGreet
  doAssert foundPerson
  doAssert foundAdd

block generate_ctags_for_multi_module:
  let modelsFile = testdataDir / "multi_module" / "src" / "models.nim"
  let servicesFile = testdataDir / "multi_module" / "src" / "services.nim"
  let lsp = initMinLSP()
  
  let modelsTags = lsp.generateCtagsForFile(modelsFile)
  let servicesTags = lsp.generateCtagsForFile(servicesFile)
  
  # Check models
  var foundUser = false
  var foundPost = false
  for tag in modelsTags:
    if tag.name == "User":
      foundUser = true
      doAssert tag.kind == tkType
    if tag.name == "Post":
      foundPost = true
      doAssert tag.kind == tkType
  
  doAssert foundUser
  doAssert foundPost
  
  # Check services
  var foundGetUserById = false
  for tag in servicesTags:
    if tag.name == "getUserById":
      foundGetUserById = true
      doAssert tag.kind == tkProc
  
  doAssert foundGetUserById

block ctags_are_cached:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  
  # First call should populate cache
  discard lsp.generateCtagsForFile(testFile)
  doAssert lsp.ctagsCache.hasKey(testFile)
  
  # Second call should use cached value
  let cachedTags = lsp.generateCtagsForFile(testFile)
  doAssert lsp.ctagsCache[testFile].len == cachedTags.len

block generate_ctags_for_generic_types:
  let testFile = testdataDir / "generic_types" / "src" / "containers.nim"
  let lsp = initMinLSP()
  let tags = lsp.generateCtagsForFile(testFile)
  
  var foundNewBox = false
  var foundGetValue = false
  var foundOkResult = false
  
  for tag in tags:
    case tag.name
    of "newBox":
      foundNewBox = true
      doAssert tag.kind == tkProc
    of "getValue":
      foundGetValue = true
      doAssert tag.kind == tkProc
    of "okResult":
      foundOkResult = true
      doAssert tag.kind == tkProc
    else: discard
  
  doAssert foundNewBox
  doAssert foundGetValue
  doAssert foundOkResult

# MinLSP Completion Tests (use sample projects)

block get_completions_returns_symbols:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  
  let completions = lsp.getCompletions("file://" & testFile, 0, 0)
  
  doAssert completions.len > 0
  
  var foundGreet = false
  var foundPerson = false
  
  for completion in completions:
    case completion.label
    of "greet":
      foundGreet = true
      doAssert completion.kind == CompletionItemKind.Function
    of "Person":
      foundPerson = true
      doAssert completion.kind == CompletionItemKind.Class
    else:
      discard
  
  doAssert foundGreet
  doAssert foundPerson

block completions_include_signatures:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  
  let completions = lsp.getCompletions("file://" & testFile, 0, 0)
  
  var foundGreet = false
  for completion in completions:
    if completion.label == "greet":
      foundGreet = true
      doAssert completion.detail.contains("name")
      break
  
  doAssert foundGreet

block completions_from_multi_module:
  let testFile = testdataDir / "multi_module" / "src" / "services.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  
  let completions = lsp.getCompletions("file://" & testFile, 0, 0)
  
  var foundGetUserById = false
  for completion in completions:
    if completion.label == "getUserById":
      foundGetUserById = true
      break
  
  doAssert foundGetUserById

# MinLSP Definition Tests (use sample projects)

block find_definition_returns_location:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)
  
  # Try to find definition of "greet" proc (line 2: "proc greet*(name: string): string =")
  # Looking for "greet" at column 6 (0-indexed: after "proc ")
  let defLocation = lsp.findDefinition("file://" & testFile, 2, 6)

  doAssert defLocation.len > 0
  let loc = defLocation[0]
  doAssert loc.uri == "file://" & testFile

cleanupTempFiles()

block find_definition_returns_none_for_unknown_word:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  lsp.updateFile("file://" & testFile, content)
  
  # Looking for a word that doesn't exist
  let defLocation = lsp.findDefinition("file://" & testFile, 0, 500)
  doAssert defLocation.len == 0

block find_definition_returns_none_for_out_of_bounds_line:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  lsp.updateFile("file://" & testFile, content)
  
  let defLocation = lsp.findDefinition("file://" & testFile, 1000, 0)
  doAssert defLocation.len == 0

# MinLSP Hover Tests (use sample projects)

block get_hover_returns_hover_info:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)
  
  # Try to get hover for "greet" at the definition line
  let hoverOpt = lsp.getHover("file://" & testFile, 2, 6)
  
  doAssert hoverOpt.isSome
  let hover = hoverOpt.get()
  doAssert hover.contents.len > 0
  doAssert hover.contents[0].contains("greet")

block get_hover_returns_none_for_unknown_word:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  lsp.updateFile("file://" & testFile, content)
  
  # Looking for hover on non-existent word
  let hoverOpt = lsp.getHover("file://" & testFile, 0, 500)
  doAssert not hoverOpt.isSome

block get_hover_returns_all_overloads:
  let testFile = createTempTestFile("proc foo(x: int): int =\n  x + 1\n\nproc foo(x: string): string =\n  x & \"!\"\n")
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  let content = readFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  let hover1 = lsp.getHover("file://" & testFile, 0, 6)
  doAssert hover1.isSome
  let hover1Text = hover1.get().contents.join("")
  doAssert hover1Text.contains("foo(x: int): int")
  doAssert hover1Text.contains("foo(x: string): string")

cleanupTempFiles()

block get_hover_returns_all_overloads_at_call_site:
  let testFile = createTempTestFile("proc foo(x: int): int =\n  x + 1\n\nproc foo(x: string): string =\n  x & \"!\"\n\nproc bar(): int =\n  foo(1)\n")
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  let content = readFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  let hover = lsp.getHover("file://" & testFile, 7, 2)
  doAssert hover.isSome
  let hoverText = hover.get().contents.join("")
  doAssert hoverText.contains("foo(x: int): int")
  doAssert hoverText.contains("foo(x: string): string")

cleanupTempFiles()

block find_definition_returns_all_matching_definitions:
  let testFile = createTempTestFile("proc foo(x: int): int =\n  x + 1\n\nproc foo(x: string): string =\n  x & \"!\"\n")
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  let content = readFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  let def1 = lsp.findDefinition("file://" & testFile, 0, 6)
  doAssert def1.len == 2
  doAssert def1[0].range.startPos.line == 0
  doAssert def1[1].range.startPos.line == 3

  let def2 = lsp.findDefinition("file://" & testFile, 3, 6)
  doAssert def2.len == 2
  doAssert def2[0].range.startPos.line == 0
  doAssert def2[1].range.startPos.line == 3

cleanupTempFiles()

# MinLSP Document Symbol Tests (use sample projects)

block get_document_symbols_returns_symbols:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  
  let symbols = lsp.getDocumentSymbols("file://" & testFile)
  
  doAssert symbols.len >= 3
  
  var foundGreet = false
  var foundAdd = false
  var foundPerson = false
  
  for symbol in symbols:
    case symbol.name
    of "greet":
      foundGreet = true
      doAssert symbol.kind == SymbolKind.Function
    of "add":
      foundAdd = true
      doAssert symbol.kind == SymbolKind.Function
    of "Person":
      foundPerson = true
      doAssert symbol.kind == SymbolKind.Class
    else:
      discard
  
  doAssert foundGreet
  doAssert foundAdd
  doAssert foundPerson

block get_document_symbols_from_models:
  let testFile = testdataDir / "multi_module" / "src" / "models.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  
  let symbols = lsp.getDocumentSymbols("file://" & testFile)
  
  var foundUser = false
  var foundPost = false
  
  for symbol in symbols:
    if symbol.name == "User":
      foundUser = true
      doAssert symbol.kind == SymbolKind.Class
    if symbol.name == "Post":
      foundPost = true
      doAssert symbol.kind == SymbolKind.Class
  
  doAssert foundUser
  doAssert foundPost

# MinLSP Position and Range Tests

block position_object_creation:
  let pos = Position(line: 10, character: 5)
  doAssert pos.line == 10
  doAssert pos.character == 5

block range_object_creation:
  let range = Range(
    startPos: Position(line: 0, character: 0),
    endPos: Position(line: 10, character: 5)
  )
  doAssert range.startPos.line == 0
  doAssert range.endPos.line == 10

block location_object_creation:
  let loc = Location(
    uri: "file:///test.nim",
    range: Range(
      startPos: Position(line: 0, character: 0),
      endPos: Position(line: 1, character: 0)
    )
  )
  doAssert loc.uri == "file:///test.nim"
  doAssert loc.range.startPos.line == 0

# Object field and enum member tests

block get_hover_returns_hover_info_for_object_field:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  # Hover on "name" field at line 12, col 4
  let hoverOpt = lsp.getHover("file://" & testFile, 12, 4)
  doAssert hoverOpt.isSome
  let hover = hoverOpt.get()
  doAssert hover.contents.len > 0
  doAssert hover.contents[0].contains("name")

block get_hover_returns_hover_info_for_enum_member:
  let testFile = testdataDir / "language_constructs" / "src" / "all_constructs.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  # Hover on "Active" enum member at line 40, col 4
  let hoverOpt = lsp.getHover("file://" & testFile, 40, 4)
  doAssert hoverOpt.isSome
  let hover = hoverOpt.get()
  doAssert hover.contents.len > 0
  doAssert hover.contents[0].contains("Active")

block find_definition_returns_location_for_object_field:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  let defLocation = lsp.findDefinition("file://" & testFile, 12, 4)
  doAssert defLocation.len > 0
  let loc = defLocation[0]
  doAssert loc.uri == "file://" & testFile

block find_definition_returns_location_for_enum_member:
  let testFile = testdataDir / "language_constructs" / "src" / "all_constructs.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  let defLocation = lsp.findDefinition("file://" & testFile, 40, 4)
  doAssert defLocation.len > 0
  let loc = defLocation[0]
  doAssert loc.uri == "file://" & testFile

# New LSP capability tests

block get_signature_help_returns_signature_info:
  let testFile = testdataDir / "simple_project" / "src" / "main.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  let utilsFile = testdataDir / "simple_project" / "src" / "utils.nim"
  discard lsp.generateCtagsForFile(utilsFile)
  lsp.updateFile("file://" & testFile, content)

  # Signature help on "greet(" at line 5, col 12 (the opening paren)
  let sigOpt = lsp.getSignatureHelp("file://" & testFile, 5, 12)
  doAssert sigOpt.isSome
  let sig = sigOpt.get()
  doAssert sig.signatures.len > 0
  doAssert sig.signatures[0].label.contains("greet")

block get_signature_help_returns_all_overloads:
  let testFile = createTempTestFile("proc foo(x: int): int =\n  x + 1\n\nproc foo(x: string): string =\n  x & \"!\"\n\nproc bar(): int =\n  foo(1)\n")
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  let content = readFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  # Signature help inside foo(1) call at line 7, col 6 (the opening paren)
  let sigOpt = lsp.getSignatureHelp("file://" & testFile, 7, 6)
  doAssert sigOpt.isSome
  let sig = sigOpt.get()
  doAssert sig.signatures.len == 2
  var foundInt = false
  var foundString = false
  for s in sig.signatures:
    if s.label.contains("int"): foundInt = true
    if s.label.contains("string"): foundString = true
  doAssert foundInt
  doAssert foundString

cleanupTempFiles()

block get_references_returns_locations:
  let testFile = testdataDir / "simple_project" / "src" / "main.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  let utilsFile = testdataDir / "simple_project" / "src" / "utils.nim"
  discard lsp.generateCtagsForFile(utilsFile)
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  # References for "greet" proc at line 5, col 8 in main.nim
  let refs = lsp.getReferences("file://" & testFile, 5, 8, true)
  doAssert refs.len >= 2
  var foundMain = false
  var foundUtils = false
  for r in refs:
    if r.uri == "file://" & testFile:
      foundMain = true
    if r.uri == "file://" & utilsFile:
      foundUtils = true
  doAssert foundMain
  doAssert foundUtils

block rename_symbol_returns_edits:
  let testFile = testdataDir / "simple_project" / "src" / "main.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  let utilsFile = testdataDir / "simple_project" / "src" / "utils.nim"
  discard lsp.generateCtagsForFile(utilsFile)
  discard lsp.generateCtagsForFile(testFile)
  lsp.updateFile("file://" & testFile, content)

  # Rename "greet" at line 5, col 8 in main.nim
  let edits = lsp.renameSymbol("file://" & testFile, 5, 8, "newGreet")
  doAssert edits.len >= 2
  var foundMain = false
  var foundUtils = false
  for e in edits:
    if e.uri == "file://" & testFile:
      foundMain = true
    if e.uri == "file://" & utilsFile:
      foundUtils = true
  doAssert foundMain
  doAssert foundUtils

block get_workspace_symbols_returns_matching_symbols:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)

  let symbols = lsp.getWorkspaceSymbols("greet")
  doAssert symbols.len > 0
  doAssert symbols[0].name == "greet"

block get_diagnostics_returns_empty_for_valid_file:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let content = readFile(testFile)
  let lsp = initMinLSP()
  lsp.updateFile("file://" & testFile, content)

  let diags = lsp.getDiagnostics("file://" & testFile)
  doAssert diags.len == 0

block definition_normalizes_nim_identifier_styles:
  let testFile = createTempTestFile("proc fooBar*() = discard\nproc call() = foo_bar()\n")
  let lsp = initMinLSP()
  lsp.updateFile("file://" & testFile, readFile(testFile), immediate = true)

  let defs = lsp.findDefinition("file://" & testFile, 1, 16)
  doAssert defs.len == 1
  doAssert defs[0].range.startPos.line == 0
  doAssert defs[0].range.startPos.character == 5

cleanupTempFiles()

block update_file_uses_in_memory_content:
  let testFile = createTempTestFile("proc oldName() = discard\n")
  let lsp = initMinLSP()
  let newContent = "proc freshName() = discard\nproc use() = freshName()\n"
  lsp.updateFile("file://" & testFile, newContent, immediate = true)

  let defs = lsp.findDefinition("file://" & testFile, 1, 20)
  doAssert defs.len == 1
  doAssert defs[0].range.startPos.line == 0
  doAssert not lsp.getHover("file://" & testFile, 1, 3).isSome

cleanupTempFiles()

block remove_file_invalidates_tag_index:
  let testFile = createTempTestFile("proc removable() = discard\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)
  doAssert lsp.getHover(uri, 0, 8).isSome
  lsp.removeFile(uri)
  doAssert not lsp.getHover(uri, 0, 8).isSome
  doAssert lsp.findDefinition(uri, 0, 8).len == 0

cleanupTempFiles()

block references_respect_include_declaration:
  let testFile = createTempTestFile("proc greet() = discard\nproc main() = greet()\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)

  let withDecl = lsp.getReferences(uri, 0, 7, true)
  let withoutDecl = lsp.getReferences(uri, 0, 7, false)
  doAssert withDecl.len == 2
  doAssert withoutDecl.len == 1
  doAssert withoutDecl[0].range.startPos.line == 1

cleanupTempFiles()

block signature_help_tracks_arguments_and_multiline_calls:
  let testFile = createTempTestFile(
    "proc greet(name: string, count: int): string =\n" &
    "  name\n\n" &
    "proc main() =\n" &
    "  greet(\n" &
    "    \"hi\",\n" &
    "    2\n" &
    "  )\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)

  let sigOpt = lsp.getSignatureHelp(uri, 6, 5)
  doAssert sigOpt.isSome
  let sig = sigOpt.get()
  doAssert sig.signatures.len == 1
  doAssert sig.activeParameter == 1
  doAssert sig.signatures[0].parameters.len == 2

cleanupTempFiles()

block diagnostics_report_syntax_errors:
  let testFile = createTempTestFile("proc broken( =\n  discard\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)
  doAssert lsp.getDiagnostics(uri).len > 0

  lsp.updateFile(uri, "proc valid() = discard\n", immediate = true)
  doAssert lsp.getDiagnostics(uri).len == 0

cleanupTempFiles()

block definition_supports_iterator_and_converter:
  let testFile = createTempTestFile(
    "iterator countTo(n: int): int =\n  yield n\n\n" &
    "converter toString(x: int): string =\n  $x\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)

  doAssert lsp.findDefinition(uri, 0, 10).len == 1
  doAssert lsp.findDefinition(uri, 3, 11).len == 1

cleanupTempFiles()

block workspace_symbols_empty_query_returns_results:
  let testFile = testdataDir / "simple_project" / "src" / "utils.nim"
  let lsp = initMinLSP()
  discard lsp.generateCtagsForFile(testFile)
  let symbols = lsp.getWorkspaceSymbols("")
  doAssert symbols.len > 0

block utf16_positions_and_tag_columns:
  let testFile = createTempTestFile(
    "let s = \"😀é\"; proc greet(name: string): string =\n" &
    "  name\n" &
    "let t = \"😀\"; proc call() = greet(\"hi\")\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)

  var greetTag: Tag
  var foundGreet = false
  for tag in lsp.ctagsCache[testFile]:
    if tag.name == "greet":
      greetTag = tag
      foundGreet = true
  doAssert foundGreet
  doAssert greetTag.col == 20

  let defs = lsp.findDefinition(uri, 2, 30)
  doAssert defs.len == 1
  doAssert defs[0].range.startPos.line == 0
  doAssert defs[0].range.startPos.character == 20
  doAssert defs[0].range.endPos.character == 25
  doAssert lsp.getHover(uri, 2, 30).isSome

cleanupTempFiles()

block unopened_files_fall_back_to_disk:
  let testFile = createTempTestFile(
    "proc diskOnly(x: int): int =\n" &
    "  x\n" &
    "proc call() = diskOnly(1)\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  discard lsp.generateCtagsForFile(testFile)
  doAssert not lsp.openFiles.hasKey(testFile)

  let defs = lsp.findDefinition(uri, 2, 18)
  doAssert defs.len == 1
  doAssert defs[0].range.startPos.line == 0
  doAssert lsp.getHover(uri, 2, 18).isSome
  doAssert lsp.getCompletions(uri, 2, 18).len > 0
  doAssert lsp.getSignatureHelp(uri, 2, 23).isSome
  let edits = lsp.renameSymbol(uri, 2, 18, "renamedDiskOnly")
  doAssert edits.len == 2

cleanupTempFiles()

block references_and_rename_skip_comments_and_strings:
  let testFile = createTempTestFile(
    "# greet line comment\n" &
    "#[ greet block\n" &
    "greet inside block ]#\n" &
    "let a = \"greet string\"\n" &
    "let b = \"\"\"\n" &
    "greet triple\n" &
    "\"\"\"\n" &
    "let r = r\"greet raw\"\n" &
    "proc greet() = discard\n" &
    "proc call() = greet()\n")
  let lsp = initMinLSP()
  let uri = "file://" & testFile
  lsp.updateFile(uri, readFile(testFile), immediate = true)

  let refs = lsp.getReferences(uri, 8, 7, true)
  doAssert refs.len == 2
  doAssert refs[0].range.startPos.line == 8
  doAssert refs[1].range.startPos.line == 9
  doAssert refs[1].range.startPos.character == 14

  let withoutDecl = lsp.getReferences(uri, 8, 7, false)
  doAssert withoutDecl.len == 1
  doAssert withoutDecl[0].range.startPos.line == 9

  let edits = lsp.renameSymbol(uri, 8, 7, "welcome")
  doAssert edits.len == 2
  doAssert edits[0].startLine == 8
  doAssert edits[1].startLine == 9

cleanupTempFiles()

block definition_hover_and_completion_rank_imported_modules:
  let testDir = getTempDir() / "minlsp_import_rank_test"
  createDir(testDir)
  let utilsFile = testDir / "utils.nim"
  let otherFile = testDir / "other.nim"
  let mainFile = testDir / "main.nim"
  writeFile(utilsFile, "proc target(x: int): int =\n  x\n")
  writeFile(otherFile, "proc target(y: string): string =\n  y\n")
  writeFile(mainFile, "import utils\nproc use() = target(1)\n")

  let lsp = initMinLSP()
  # Insert the non-imported module first to make ranking observable.
  discard lsp.generateCtagsForFile(otherFile)
  discard lsp.generateCtagsForFile(utilsFile)
  discard lsp.generateCtagsForFile(mainFile)
  let uri = "file://" & mainFile

  let defs = lsp.findDefinition(uri, 1, 15)
  doAssert defs.len == 2
  doAssert defs[0].uri == "file://" & utilsFile
  doAssert defs[1].uri == "file://" & otherFile

  let hover = lsp.getHover(uri, 1, 15)
  doAssert hover.isSome
  doAssert hover.get().contents[0].contains("x: int")

  let comps = lsp.getCompletions(uri, 1, 15)
  doAssert comps.len > 0
  doAssert comps[0].label == "target"
  doAssert comps[0].detail.contains("x: int")

  removeDir(testDir)

# Tests pass silently - only output on failure
