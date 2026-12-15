import std/[algorithm, asyncdispatch, asyncfile, json, options, os, osproc, sets, strformat, strutils, tables, times]
import minlsp/[ntagger, logger, textpos]
import compiler/[options, idents]
import minlsp/baseprotocol

# Types
type
  MinLSP* = ref object
    ctagsCache*: Table[string, seq[Tag]]
    openFiles*: Table[string, string]
    pendingUpdates: Table[string, int]
    rootPath*: string
    initialized*: bool
    shutdownRequested*: bool
    shutdownReceived: bool
    exitRequested: bool
    projectScanned: bool
    formatTempCounter: int
    conf: ConfigRef
    cache: IdentCache
    tagIndex: Table[string, seq[Tag]]   # maps tag.name -> all tags with that name
    depFiles: HashSet[string]           # tracks files indexed from nimble deps
    externalFiles: HashSet[string]      # tracks stdlib/dependency files excluded from workspace edits
    importsCache: Table[string, seq[string]]
    nimbleFile: string                  # path to project .nimble file
    nimbleMtime: Time                   # last known mtime of .nimble file

  Position* = object
    line*: int
    character*: int

  Range* = object
    startPos*: Position
    endPos*: Position

  Location* = object
    uri*: string
    range*: Range

  MarkupKind* = enum
    PlainText = "plaintext"
    Markdown = "markdown"

  MarkupContent* = object
    kind*: MarkupKind
    value*: string

  Hover* = object
    contents*: seq[string]

  CompletionItemKind* = enum
    Text = 1
    Method = 2
    Function = 3
    Constructor = 4
    Field = 5
    Variable = 6
    Class = 7
    Interface = 8
    Module = 9
    Property = 10
    Unit = 11
    Value = 12
    Enum = 13
    Keyword = 14
    Snippet = 15
    Color = 16
    File = 17
    Reference = 18

  CompletionItem* = object
    label*: string
    kind*: CompletionItemKind
    detail*: string
    documentation*: string

  SymbolKind* = enum
    File = 1
    Module = 2
    Namespace = 3
    Package = 4
    Class = 5
    Method = 6
    Property = 7
    Field = 8
    Constructor = 9
    Enum = 10
    Interface = 11
    Function = 12
    Variable = 13
    Constant = 14
    String = 15
    Number = 16
    Boolean = 17
    Array = 18
    Object = 19
    Key = 20
    Null = 21
    EnumMember = 22
    Struct = 23
    Event = 24
    Operator = 25
    TypeParameter = 26

  DocumentSymbol* = object
    name*: string
    kind*: SymbolKind
    range*: Range
    selectionRange*: Range
    detail*: string
    uri*: string

  LSPMessage* = object
    jsonrpc*: string
    id*: Option[JsonNode]
    lspMethod*: Option[string]
    params*: Option[JsonNode]
    result*: Option[JsonNode]
    error*: Option[JsonNode]

  SignatureInformation* = object
    label*: string
    documentation*: string
    parameters*: seq[ParameterInformation]

  ParameterInformation* = object
    label*: string
    documentation*: string

  SignatureHelp* = object
    signatures*: seq[SignatureInformation]
    activeSignature*: int
    activeParameter*: int

const definitionKinds = {tkProc, tkFunc, tkMethod, tkIterator, tkConverter,
                         tkMacro, tkTemplate, tkType, tkVar, tkLet, tkConst, tkModule}

# Helper functions
# MinLSP implementation
proc initMinLSP*(): MinLSP =
  let conf = newConfigRef()
  conf.errorMax = high(int)
  result = MinLSP(
    ctagsCache: initTable[string, seq[Tag]](),
    openFiles: initTable[string, string](),
    pendingUpdates: initTable[string, int](),
    rootPath: "",
    initialized: false,
    shutdownRequested: false,
    shutdownReceived: false,
    exitRequested: false,
    projectScanned: false,
    formatTempCounter: 0,
    conf: conf,
    cache: newIdentCache(),
    tagIndex: initTable[string, seq[Tag]](),
    depFiles: initHashSet[string](),
    externalFiles: initHashSet[string](),
    importsCache: initTable[string, seq[string]](),
    nimbleFile: "",
    nimbleMtime: initTime(0, 0)
  )

proc rebuildTagIndex(lsp: MinLSP) =
  lsp.tagIndex.clear()
  for filePath, tags in lsp.ctagsCache:
    for tag in tags:
      let normName = tag.normName
      if not lsp.tagIndex.hasKey(normName):
        lsp.tagIndex[normName] = @[]
      lsp.tagIndex[normName].add(tag)

proc removeFileTagsFromIndex(lsp: MinLSP, filePath: string) =
  ## Remove one file's tags from the name index without rebuilding the
  ## entire index for every edit.
  let oldTags = lsp.ctagsCache.getOrDefault(filePath)
  if oldTags.len == 0:
    return
  for old in oldTags:
    let key = old.normName
    if lsp.tagIndex.hasKey(key):
      var remaining: seq[Tag] = @[]
      for candidate in lsp.tagIndex[key]:
        if candidate.file != old.file or candidate.line != old.line or
            candidate.col != old.col or candidate.kind != old.kind or
            candidate.name != old.name:
          remaining.add candidate
      if remaining.len == 0:
        lsp.tagIndex.del(key)
      else:
        lsp.tagIndex[key] = remaining

proc setFileTags(lsp: MinLSP, filePath: string, tags: seq[Tag]) =
  lsp.removeFileTagsFromIndex(filePath)
  lsp.ctagsCache[filePath] = tags
  for tag in tags:
    let normName = tag.normName
    if not lsp.tagIndex.hasKey(normName):
      lsp.tagIndex[normName] = @[]
    lsp.tagIndex[normName].add(tag)

proc ensureUpToDate(lsp: MinLSP)
proc scanProjectAsync*(lsp: MinLSP)

proc generateCtagsForContent*(lsp: MinLSP, filePath, content: string): seq[Tag] =
  try:
    let info = collectFileInfoForString(lsp.conf, lsp.cache, filePath, content,
                                        includePrivate = true)
    result = info.tags
    lsp.importsCache[filePath] = info.imports
    lsp.setFileTags(filePath, result)
    debugLog("Generated ", $result.len, " tags for ", filePath)
  except ValueError, IOError, OSError:
    errorLog("Failed to generate ctags for ", filePath, ": ", getCurrentExceptionMsg())
    result = @[]

proc generateCtagsForFile*(lsp: MinLSP, filePath: string): seq[Tag] =
  var content: string
  try:
    content = readFile(filePath)
  except IOError, OSError:
    errorLog("Failed to read ", filePath, ": ", getCurrentExceptionMsg())
    return @[]
  result = lsp.generateCtagsForContent(filePath, content)

proc getFileContent*(lsp: MinLSP, filePath: string): string =
  ## Prefer the in-memory editor buffer; fall back to disk for unopened files.
  if lsp.openFiles.hasKey(filePath):
    return lsp.openFiles[filePath]
  try:
    result = readFile(filePath)
  except IOError, OSError:
    result = ""

proc moduleNameOfPath(path: string): string =
  let normalized = path.replace('\\', '/')
  let parts = normalized.split('/')
  let base = if parts.len > 0: parts[^1] else: normalized
  result = splitFile(base).name

proc importedModuleStems(lsp: MinLSP, filePath, content: string): HashSet[string] =
  var imports: seq[string]
  if lsp.importsCache.hasKey(filePath):
    imports = lsp.importsCache[filePath]
  else:
    imports = collectImportsForString(lsp.conf, lsp.cache, filePath, content)
    lsp.importsCache[filePath] = imports
  result = initHashSet[string]()
  for imp in imports:
    let stem = moduleNameOfPath(imp)
    if stem.len > 0:
      result.incl(nimIdentNormalize(stem))

proc orderTagsByRelevance(tags: seq[Tag], filePath: string,
                          imports: HashSet[string]): seq[Tag] =
  var sameFile: seq[Tag] = @[]
  var imported: seq[Tag] = @[]
  var other: seq[Tag] = @[]
  for tag in tags:
    if tag.file == filePath:
      sameFile.add tag
    else:
      let stem = nimIdentNormalize(moduleNameOfPath(tag.file))
      if imports.contains(stem):
        imported.add tag
      else:
        other.add tag
  result = sameFile & imported & other

proc extractLine(content: string, line: int): string =
  ## Extract a single line from `content` without splitting the whole file.
  var currLine = 0
  var i = 0
  let n = content.len
  while i < n and currLine < line:
    if content[i] == '\n':
      inc(currLine)
    inc(i)
  var start = i
  while i < n and content[i] != '\n':
    inc(i)
  result = content[start ..< i]

proc extractWordAtPosition(content: string, line, character: int): tuple[word: string, lineStart, colStart, lineEnd, colEnd: int] =
  let currentLine = extractLine(content, line)
  if currentLine.len == 0:
    return ("", 0, 0, 0, 0)
  let logicalLine =
    if currentLine.len > 0 and currentLine[^1] == '\r':
      currentLine[0 ..< currentLine.len - 1]
    else:
      currentLine
  let lineUnits = utf16Length(logicalLine)
  if character < 0 or character > lineUnits:
    return ("", 0, 0, 0, 0)
  let byteCol = utf16ColToByteCol(logicalLine, character)
  var start = byteCol
  var wordEnd = byteCol
  while start > 0 and logicalLine[start-1] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
    dec(start)
  while wordEnd < logicalLine.len and logicalLine[wordEnd] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
    inc(wordEnd)
  if start >= wordEnd:
    return ("", 0, 0, 0, 0)
  result.word = logicalLine[start..<wordEnd]
  result.lineStart = line
  result.colStart = byteColToUtf16Col(logicalLine, start)
  result.lineEnd = line
  result.colEnd = byteColToUtf16Col(logicalLine, wordEnd)

proc tagRange(tag: Tag): Range =
  let line = max(0, tag.line - 1)
  let startCol = max(0, tag.col)
  let endCol = startCol + max(utf16Length(tag.name), 1)
  result = Range(
    startPos: Position(line: line, character: startCol),
    endPos: Position(line: line, character: endCol)
  )

proc findDefinition*(lsp: MinLSP, fileUri: string, line: int, character: int): seq[Location] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  let content = getFileContent(lsp, filePath)
  let (word, _, _, _, _) = extractWordAtPosition(content, line, character)
  if word.len == 0:
    return @[]

  let normWord = nimIdentNormalize(word)
  let candidates = lsp.tagIndex.getOrDefault(normWord)
  if candidates.len == 0:
    debugLog("findDefinition: no tagIndex entries for '", word, "'")
    return @[]

  # Return all definition candidates with matching name, ranked by
  # same-file, imported modules, then everything else.
  var filtered: seq[Tag] = @[]
  for tag in candidates:
    if tag.kind in definitionKinds:
      filtered.add tag
  let imports = importedModuleStems(lsp, filePath, content)
  for tag in orderTagsByRelevance(filtered, filePath, imports):
    result.add(Location(uri: pathToUri(tag.file), range: tagRange(tag)))
  debugLog("findDefinition: ", $result.len, "/", $candidates.len,
           " locations for '", word, "'")

proc tagToCompletionKind(k: TagKind): CompletionItemKind =
  case k
  of tkProc, tkFunc, tkIterator, tkConverter, tkMacro: CompletionItemKind.Function
  of tkMethod: CompletionItemKind.Method
  of tkType: CompletionItemKind.Class
  of tkVar: CompletionItemKind.Variable
  of tkLet, tkConst: CompletionItemKind.Value
  of tkTemplate: CompletionItemKind.Snippet
  of tkModule: CompletionItemKind.Module

proc tagToSymbolKind(k: TagKind): SymbolKind =
  case k
  of tkModule: SymbolKind.Module
  of tkProc, tkFunc, tkIterator, tkConverter: SymbolKind.Function
  of tkMethod: SymbolKind.Method
  of tkType: SymbolKind.Class
  of tkVar: SymbolKind.Variable
  of tkLet, tkConst: SymbolKind.Constant
  of tkMacro, tkTemplate: SymbolKind.Function

type RankedCompletion = tuple[item: CompletionItem, priority: int]

proc getCompletions*(lsp: MinLSP, fileUri: string, line: int, character: int): seq[CompletionItem] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  let content = getFileContent(lsp, filePath)
  let (word, _, _, _, _) = extractWordAtPosition(content, line, character)
  let normWord = nimIdentNormalize(word)
  let imports = importedModuleStems(lsp, filePath, content)

  const maxResults = 100
  var seen = initHashSet[string]()
  var ranked: seq[RankedCompletion] = @[]

  for pass in 0..2:
    for file, tags in lsp.ctagsCache:
      let moduleStem = nimIdentNormalize(moduleNameOfPath(file))
      let priority =
        if file == filePath: 0
        elif imports.contains(moduleStem): 1
        else: 2
      if priority != pass:
        continue
      for tag in tags:
        if normWord.len == 0 or tag.normName.startsWith(normWord):
          if seen.contains(tag.normName):
            continue
          seen.incl(tag.normName)
          ranked.add((
            item: CompletionItem(
              label: tag.name,
              kind: tagToCompletionKind(tag.kind),
              detail: tag.signature,
              documentation: tag.docComment.strip()
            ),
            priority: priority
          ))

  ranked.sort(proc (a, b: RankedCompletion): int =
    if a.priority != b.priority:
      return cmp(a.priority, b.priority)
    result = cmpIgnoreCase(a.item.label, b.item.label)
    if result == 0:
      result = cmp(a.item.label, b.item.label)
    if result == 0:
      result = cmp(a.item.detail, b.item.detail)
  )
  let limit = min(maxResults, ranked.len)
  result = newSeqOfCap[CompletionItem](limit)
  for i in 0 ..< limit:
    result.add ranked[i].item

proc buildHoverText(tag: Tag): string =
  let kindStr = tagKindName(tag.kind)
  var displayLen = kindStr.len + 1 + tag.name.len
  if tag.signature.len > 0:
    displayLen += tag.signature.len
  var docLen = 0
  if tag.docComment.len > 0:
    docLen = 2 + tag.docComment.len
  var totalLen = 7 + displayLen + 3 + docLen
  result = newStringOfCap(totalLen)
  result.add("```nim\n")
  result.add(kindStr)
  result.add(' ')
  result.add(tag.name)
  if tag.signature.len > 0:
    result.add(tag.signature)
  result.add("\n```")
  if docLen > 0:
    result.add("\n\n")
    result.add(tag.docComment.strip())

proc getHover*(lsp: MinLSP, fileUri: string, line: int, character: int): Option[Hover] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  let content = getFileContent(lsp, filePath)
  let (word, _, _, _, _) = extractWordAtPosition(content, line, character)
  if word.len == 0:
    return none(Hover)

  let normWord = nimIdentNormalize(word)
  let candidates = lsp.tagIndex.getOrDefault(normWord)
  let imports = importedModuleStems(lsp, filePath, content)
  var matches: seq[Tag] = orderTagsByRelevance(candidates, filePath, imports)

  # Deduplicate matches (same symbol may appear from multiple sources)
  var seen = initHashSet[string]()
  var uniqueMatches: seq[Tag] = @[]
  for tag in matches:
    let key = tag.file & ":" & $tag.line & ":" & tag.signature & ":" & tag.docComment
    if not seen.contains(key):
      seen.incl(key)
      uniqueMatches.add(tag)
  matches = uniqueMatches

  if matches.len == 0:
    return none(Hover)
  var contents = newSeqOfCap[string](matches.len)
  for tag in matches:
    contents.add(buildHoverText(tag))
  return some(Hover(contents: contents))

const identChars = {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc positionToOffset(content: string, line, character: int): int =
  var currLine = 0
  var i = 0
  let n = content.len
  while i < n and currLine < line:
    if content[i] == '\n':
      inc currLine
    inc i
  if currLine < line:
    return content.len
  let lineStart = i
  while i < n and content[i] != '\n':
    inc i
  var lineEnd = i
  if lineEnd > lineStart and content[lineEnd - 1] == '\r':
    dec lineEnd
  let logicalLine = content[lineStart ..< lineEnd]
  result = lineStart + utf16ColToByteCol(logicalLine, max(0, character))

proc findOpenParenBefore(content: string, cursorOffset: int): int =
  var pos = cursorOffset
  if pos >= content.len or content[pos] != '(':
    pos = min(cursorOffset - 1, content.len - 1)
  var depth = 0
  while pos >= 0:
    let c = content[pos]
    if c == ')':
      inc depth
    elif c == '(':
      if depth == 0:
        return pos
      dec depth
    dec pos
  result = -1

proc calleeBeforeParen(content: string, openParen: int): string =
  var pos = openParen - 1
  while pos >= 0 and content[pos] in {' ', '\t', '\r', '\n'}:
    dec pos
  let endPos = pos
  while pos >= 0 and content[pos] in identChars:
    dec pos
  if pos >= endPos:
    return ""
  result = content[pos + 1 .. endPos]

proc splitTopLevelParams(inner: string): seq[string] =
  var depth = 0
  var quote = '\0'
  var start = 0
  var i = 0
  while i < inner.len:
    let c = inner[i]
    if quote != '\0':
      if c == '\\' and i + 1 < inner.len:
        inc i
      elif c == quote:
        quote = '\0'
    else:
      case c
      of '"', '\'':
        quote = c
      of '(', '[', '{':
        inc depth
      of ')', ']', '}':
        if depth > 0: dec depth
      of ',':
        if depth == 0:
          let p = inner[start ..< i].strip()
          if p.len > 0:
            result.add p
          start = i + 1
      else:
        discard
    inc i
  let lastParam = inner[start .. ^1].strip()
  if lastParam.len > 0:
    result.add lastParam

proc extractSignatureParams(signature: string): seq[ParameterInformation] =
  var start = 0
  if signature.startsWith("["):
    var depth = 0
    var i = 0
    while i < signature.len:
      if signature[i] == '[':
        inc depth
      elif signature[i] == ']':
        dec depth
        if depth == 0:
          start = i + 1
          break
      inc i
  while start < signature.len and signature[start] in {' ', '\t'}:
    inc start
  if start >= signature.len or signature[start] != '(':
    return
  var depth = 0
  var endIdx = -1
  var i = start
  while i < signature.len:
    if signature[i] == '(':
      inc depth
    elif signature[i] == ')':
      dec depth
      if depth == 0:
        endIdx = i
        break
    inc i
  if endIdx <= start:
    return
  let inner = signature[start + 1 ..< endIdx]
  for p in splitTopLevelParams(inner):
    result.add(ParameterInformation(label: p, documentation: ""))

proc activeParameterIndex(content: string, openParen, cursorOffset: int): int =
  let scanEnd = min(max(cursorOffset, openParen + 1), content.len)
  var depth = 0
  var quote = '\0'
  var i = openParen + 1
  while i < scanEnd:
    let c = content[i]
    if quote != '\0':
      if c == '\\' and i + 1 < scanEnd:
        inc i
      elif c == quote:
        quote = '\0'
    else:
      case c
      of '"', '\'':
        quote = c
      of '(', '[', '{':
        inc depth
      of ')', ']', '}':
        if depth > 0: dec depth
      of ',':
        if depth == 0:
          inc result
      else:
        discard
    inc i

proc getSignatureHelp*(lsp: MinLSP, fileUri: string, line: int, character: int): Option[SignatureHelp] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  let content = getFileContent(lsp, filePath)
  if content.len == 0:
    return none(SignatureHelp)

  let cursorOffset = positionToOffset(content, line, character)
  let openParen = findOpenParenBefore(content, cursorOffset)
  if openParen < 0:
    return none(SignatureHelp)
  let word = calleeBeforeParen(content, openParen)
  if word.len == 0:
    return none(SignatureHelp)

  let sigKinds = {tkProc, tkFunc, tkMethod, tkMacro, tkTemplate, tkConverter, tkIterator}
  let normWord = nimIdentNormalize(word)
  let candidates = lsp.tagIndex.getOrDefault(normWord)
  var filtered: seq[Tag] = @[]
  for tag in candidates:
    if tag.kind in sigKinds:
      filtered.add(tag)
  if filtered.len == 0:
    return none(SignatureHelp)

  let imports = importedModuleStems(lsp, filePath, content)
  let matches = orderTagsByRelevance(filtered, filePath, imports)

  # Deduplicate matches (same symbol may appear from multiple sources)
  var seen = initHashSet[string]()
  var uniqueMatches: seq[Tag] = @[]
  for tag in matches:
    let key = tag.file & ":" & $tag.line & ":" & tag.signature & ":" & tag.docComment
    if not seen.contains(key):
      seen.incl(key)
      uniqueMatches.add(tag)
  let orderedMatches = uniqueMatches

  let activeParam = activeParameterIndex(content, openParen, cursorOffset)
  var signatures: seq[SignatureInformation] = @[]
  for tag in orderedMatches:
    var label = tag.name
    if tag.signature.len > 0:
      label = tag.name & tag.signature
    else:
      label = tagKindName(tag.kind) & " " & tag.name & "()"
    signatures.add(SignatureInformation(
      label: label,
      documentation: tag.docComment,
      parameters: extractSignatureParams(tag.signature)
    ))

  let clampedParam =
    if signatures.len > 0 and signatures[0].parameters.len > 0:
      min(activeParam, signatures[0].parameters.len - 1)
    else:
      0
  return some(SignatureHelp(
    signatures: signatures,
    activeSignature: 0,
    activeParameter: clampedParam
  ))

type WordOccurrence = tuple[line, col, length: int]

proc advanceScanPosition(text: string, stop: int, i: var int, line: var int,
                         col: var int) =
  let limit = min(max(stop, i), text.len)
  while i < limit:
    if text[i] == '\n':
      inc line
      col = 0
      inc i
    else:
      let step = utf8Step(text, i)
      if step.bytes <= 0:
        inc i
        inc col
      else:
        i += step.bytes
        col += step.units

proc skipLineComment(text: string, start: int): int =
  var i = start
  while i < text.len and text[i] notin {'\n', '\r'}:
    inc i
  result = i

proc skipNimBlockComment(text: string, start: int): int =
  var depth = 1
  var i = start + 2
  while i < text.len and depth > 0:
    if i + 1 < text.len and text[i] == '#' and text[i + 1] == '[':
      inc depth
      i += 2
    elif i + 1 < text.len and text[i] == ']' and text[i + 1] == '#':
      dec depth
      i += 2
    else:
      inc i
  result = i

proc skipDocBlockComment(text: string, start: int): int =
  var depth = 1
  var i = start + 3
  while i < text.len and depth > 0:
    if i + 2 < text.len and text[i] == '#' and text[i + 1] == '#' and
        text[i + 2] == '[':
      inc depth
      i += 3
    elif i + 2 < text.len and text[i] == ']' and text[i + 1] == '#' and
        text[i + 2] == '#':
      dec depth
      i += 3
    else:
      inc i
  result = i

proc skipQuotedString(text: string, start: int, isRaw: bool): int =
  if start + 2 < text.len and text[start] == '"' and text[start + 1] == '"' and
      text[start + 2] == '"':
    var i = start + 3
    while i + 2 < text.len:
      if text[i] == '"' and text[i + 1] == '"' and text[i + 2] == '"':
        return i + 3
      inc i
    return text.len
  var i = start + 1
  if isRaw:
    while i < text.len:
      if text[i] == '"':
        if i + 1 < text.len and text[i + 1] == '"':
          i += 2
        else:
          return i + 1
      elif text[i] == '\n':
        return i
      else:
        inc i
    return i
  while i < text.len:
    if text[i] == '\\' and i + 1 < text.len:
      i += 2
    elif text[i] == '"':
      return i + 1
    elif text[i] == '\n':
      return i
    else:
      inc i
  result = i

proc skipCharLiteral(text: string, start: int): int =
  var i = start + 1
  while i < text.len:
    if text[i] == '\\' and i + 1 < text.len:
      i += 2
    elif text[i] == '\'':
      return i + 1
    elif text[i] == '\n':
      return i
    else:
      inc i
  result = i

proc skipQuotedIdentifier(text: string, start: int): int =
  var i = start + 1
  while i < text.len:
    if text[i] == '`':
      return i + 1
    elif text[i] == '\n':
      return i
    else:
      inc i
  result = i

proc scanWordOccurrences(text, normWord: string): seq[WordOccurrence] =
  var i = 0
  var line = 0
  var col = 0
  while i < text.len:
    let c = text[i]
    if c in identChars:
      let start = i
      while i < text.len and text[i] in identChars:
        inc i
      let tokenLen = i - start
      let isRawStringPrefix = i < text.len and text[i] == '"'
      if not isRawStringPrefix and nimIdentNormalize(text[start ..< i]) == normWord:
        result.add((line: line, col: col, length: tokenLen))
      col += tokenLen
    elif c == '#':
      if i + 2 < text.len and text[i + 1] == '#' and text[i + 2] == '[':
        let stop = skipDocBlockComment(text, i)
        advanceScanPosition(text, stop, i, line, col)
      elif i + 1 < text.len and text[i + 1] == '[':
        let stop = skipNimBlockComment(text, i)
        advanceScanPosition(text, stop, i, line, col)
      else:
        let stop = skipLineComment(text, i)
        advanceScanPosition(text, stop, i, line, col)
    elif c == '"':
      let isRaw = i > 0 and text[i - 1] in identChars
      let stop = skipQuotedString(text, i, isRaw)
      advanceScanPosition(text, stop, i, line, col)
    elif c == '\'':
      let stop = skipCharLiteral(text, i)
      advanceScanPosition(text, stop, i, line, col)
    elif c == '`':
      let stop = skipQuotedIdentifier(text, i)
      advanceScanPosition(text, stop, i, line, col)
    elif c == '\n':
      inc line
      col = 0
      inc i
    else:
      let step = utf8Step(text, i)
      if step.bytes <= 0:
        inc i
        inc col
      else:
        i += step.bytes
        col += step.units

proc findWordInWorkspace(lsp: MinLSP, word: string): seq[tuple[path: string, occ: WordOccurrence]] =
  let normWord = nimIdentNormalize(word)
  var processed = initHashSet[string]()
  for path in lsp.ctagsCache.keys:
    processed.incl(path)
    if path in lsp.externalFiles and not lsp.openFiles.hasKey(path):
      continue
    let text = try:
      if lsp.openFiles.hasKey(path): lsp.openFiles[path] else: readFile(path)
    except IOError, OSError:
      continue
    for occ in scanWordOccurrences(text, normWord):
      result.add((path: path, occ: occ))
  for path in lsp.openFiles.keys:
    if path in processed:
      continue
    let text = lsp.openFiles[path]
    for occ in scanWordOccurrences(text, normWord):
      result.add((path: path, occ: occ))

proc getReferences*(lsp: MinLSP, fileUri: string, line: int, character: int, includeDeclaration: bool): seq[Location] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  let content = getFileContent(lsp, filePath)
  let (word, _, _, _, _) = extractWordAtPosition(content, line, character)
  if word.len == 0:
    return
  let normWord = nimIdentNormalize(word)
  var declarationLocations = initHashSet[string]()
  if not includeDeclaration:
    for tag in lsp.tagIndex.getOrDefault(normWord):
      if tag.kind in definitionKinds:
        declarationLocations.incl(tag.file & ":" & $max(0, tag.line - 1) &
                                  ":" & $max(0, tag.col))
  let matches = lsp.findWordInWorkspace(word)
  for m in matches:
    if not includeDeclaration and
        (m.path & ":" & $m.occ.line & ":" & $m.occ.col) in declarationLocations:
      continue
    result.add(Location(
      uri: pathToUri(m.path),
      range: Range(
        startPos: Position(line: m.occ.line, character: m.occ.col),
        endPos: Position(line: m.occ.line, character: m.occ.col + m.occ.length)
      )
    ))

proc getWorkspaceSymbols*(lsp: MinLSP, query: string): seq[DocumentSymbol] =
  ensureUpToDate(lsp)
  let lowerQuery = query.toLowerAscii()
  var symbols: seq[DocumentSymbol] = @[]
  for file, tags in lsp.ctagsCache:
    for tag in tags:
      if query.len == 0 or tag.name.toLowerAscii().contains(lowerQuery):
        let r = tagRange(tag)
        symbols.add(DocumentSymbol(
          name: tag.name,
          kind: tagToSymbolKind(tag.kind),
          range: r,
          selectionRange: r,
          detail: tag.signature,
          uri: pathToUri(file)
        ))
  symbols.sort(proc (a, b: DocumentSymbol): int =
    result = cmpIgnoreCase(a.name, b.name)
    if result == 0:
      result = cmp(a.name, b.name)
    if result == 0:
      result = cmp(a.uri, b.uri)
    if result == 0:
      result = cmp(a.range.startPos.line, b.range.startPos.line)
  )
  const maxWorkspaceSymbols = 500
  if symbols.len > maxWorkspaceSymbols:
    symbols.setLen(maxWorkspaceSymbols)
  result = symbols

proc getDiagnostics*(lsp: MinLSP, fileUri: string): seq[tuple[message: string, line, col: int, severity: int]] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  if not lsp.openFiles.hasKey(filePath) and not fileExists(filePath):
    return
  let content = getFileContent(lsp, filePath)
  for diagnostic in collectSyntaxDiagnostics(lsp.conf, lsp.cache, filePath, content):
    result.add((
      message: diagnostic.message,
      line: diagnostic.line,
      col: diagnostic.col,
      severity: 1
    ))

proc formatDocument*(lsp: MinLSP, fileUri: string): Option[string] =
  let filePath = uriToPath(fileUri)
  if not lsp.openFiles.hasKey(filePath) and not fileExists(filePath):
    return none(string)
  let nimpretty = findExe("nimpretty")
  if nimpretty.len == 0:
    return none(string)
  let content = getFileContent(lsp, filePath)
  inc lsp.formatTempCounter
  let tmpFile = getTempDir() / ("minlsp_format_" & $getCurrentProcessId() &
                                "_" & $lsp.formatTempCounter & ".nim")
  result = none(string)
  try:
    writeFile(tmpFile, content)
    let (_, exitCode) = execCmdEx(nimpretty & " " & quoteShell(tmpFile))
    if exitCode == 0:
      result = some(readFile(tmpFile))
  except IOError, OSError:
    result = none(string)
  finally:
    if fileExists(tmpFile):
      try:
        removeFile(tmpFile)
      except IOError, OSError:
        discard

proc isValidIdentifier(name: string): bool =
  if name.len == 0:
    return false
  if name[0] notin {'a'..'z', 'A'..'Z', '_'}:
    return false
  for ch in name:
    if ch notin identChars:
      return false
  result = true

proc renameSymbol*(lsp: MinLSP, fileUri: string, line: int, character: int, newName: string): seq[tuple[uri: string, startLine, startCol, endLine, endCol: int]] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  let content = getFileContent(lsp, filePath)
  let (word, _, _, _, _) = extractWordAtPosition(content, line, character)
  if word.len == 0 or not isValidIdentifier(newName):
    return
  let matches = lsp.findWordInWorkspace(word)
  for m in matches:
    result.add((
      uri: pathToUri(m.path),
      startLine: m.occ.line,
      startCol: m.occ.col,
      endLine: m.occ.line,
      endCol: m.occ.col + m.occ.length
    ))

proc getDocumentSymbols*(lsp: MinLSP, fileUri: string): seq[DocumentSymbol] =
  ensureUpToDate(lsp)
  let filePath = uriToPath(fileUri)
  if not lsp.ctagsCache.hasKey(filePath) and
      (lsp.openFiles.hasKey(filePath) or fileExists(filePath)):
    discard lsp.generateCtagsForContent(filePath, getFileContent(lsp, filePath))
  if lsp.ctagsCache.hasKey(filePath):
    for tag in lsp.ctagsCache[filePath]:
      let r = tagRange(tag)
      result.add(DocumentSymbol(
        name: tag.name,
        kind: tagToSymbolKind(tag.kind),
        range: r,
        selectionRange: r,
        detail: tag.signature,
        uri: fileUri
      ))

proc debouncedGenerateCtags(lsp: MinLSP, filePath: string, expectedTick: int) {.async.} =
  await sleepAsync(300)
  if lsp.pendingUpdates.getOrDefault(filePath, 0) == expectedTick:
    lsp.pendingUpdates.del(filePath)
    let content = lsp.openFiles.getOrDefault(filePath, "")
    discard lsp.generateCtagsForContent(filePath, content)

proc updateFile*(lsp: MinLSP, fileUri: string, content: string, immediate: bool = false) =
  let filePath = uriToPath(fileUri)
  lsp.openFiles[filePath] = content
  lsp.importsCache.del(filePath)
  if immediate:
    lsp.pendingUpdates.del(filePath)
    discard lsp.generateCtagsForContent(filePath, content)
  else:
    let tick = lsp.pendingUpdates.getOrDefault(filePath, 0) + 1
    lsp.pendingUpdates[filePath] = tick
    asyncCheck lsp.debouncedGenerateCtags(filePath, tick)

proc removeFile*(lsp: MinLSP, fileUri: string) =
  let filePath = uriToPath(fileUri)
  lsp.openFiles.del(filePath)
  lsp.removeFileTagsFromIndex(filePath)
  lsp.ctagsCache.del(filePath)
  lsp.importsCache.del(filePath)
  lsp.pendingUpdates.del(filePath)

# LSP Protocol - using baseprotocol from nimlsp

# Global LSP instance
var lspInstance: MinLSP

proc initLSP() =
  lspInstance = initMinLSP()

proc mergeDirectoryTags(lsp: MinLSP, tags: seq[Tag], trackDeps = false,
                        trackExternal = false) =
  var grouped = initTable[string, seq[Tag]]()
  for tag in tags:
    grouped.mgetOrPut(tag.file, @[]).add tag
  for file, fileTags in grouped:
    # Keep the in-memory buffer authoritative for open documents.
    if lsp.openFiles.hasKey(file):
      continue
    lsp.ctagsCache[file] = fileTags
    lsp.importsCache.del(file)
    if trackDeps:
      lsp.depFiles.incl(file)
    if trackExternal:
      lsp.externalFiles.incl(file)
  lsp.rebuildTagIndex()

proc scanDependencies(lsp: MinLSP) =
  ## Scan nimble dependencies and track them separately so they can
  ## be removed later when the `.nimble` file changes.
  let (_, _, depRoots) = discoverScanRoots(lsp.rootPath)

  # Remove old dependency tags
  for file in lsp.depFiles:
    lsp.ctagsCache.del(file)
    lsp.importsCache.del(file)
    lsp.externalFiles.excl(file)
  lsp.depFiles.clear()

  if depRoots.len > 0:
    infoLog("Scanning dependencies...")
    let depTags = generateCtagsForDir(depRoots, excludes = ["tests"], includePrivate = false)
    lsp.mergeDirectoryTags(depTags, trackDeps = true, trackExternal = true)
    infoLog("Scanned dependencies, found ", $depTags.len, " tags")
  else:
    lsp.rebuildTagIndex()

proc updateNimbleTracking(lsp: MinLSP) =
  ## Record the project's .nimble file path and mtime for change detection.
  lsp.nimbleFile = ""
  lsp.nimbleMtime = initTime(0, 0)
  if lsp.rootPath.len > 0 and dirExists(lsp.rootPath):
    for kind, path in walkDir(lsp.rootPath):
      if kind == pcFile and path.endsWith(".nimble"):
        lsp.nimbleFile = path
        try:
          lsp.nimbleMtime = getFileInfo(path).lastWriteTime
        except OSError:
          discard
        break

proc checkNimbleChanged(lsp: MinLSP) =
  ## If the project's `.nimble` file has been modified, created or deleted
  ## since the last scan, rescan dependencies.
  if lsp.rootPath.len == 0:
    return
  if lsp.nimbleFile.len == 0:
    updateNimbleTracking(lsp)
    if lsp.nimbleFile.len > 0:
      scanDependencies(lsp)
    return
  if not fileExists(lsp.nimbleFile):
    lsp.nimbleFile = ""
    lsp.nimbleMtime = initTime(0, 0)
    scanDependencies(lsp)
    return
  let currentMtime =
    try:
      getFileInfo(lsp.nimbleFile).lastWriteTime
    except OSError:
      return
  if currentMtime != lsp.nimbleMtime:
    lsp.nimbleMtime = currentMtime
    scanDependencies(lsp)

proc ensureUpToDate(lsp: MinLSP) =
  ## Check for an unfinished initial scan and external changes (e.g.
  ## `.nimble` file edited) before serving a lookup request.
  if lsp.rootPath.len > 0 and not lsp.projectScanned:
    scanProjectAsync(lsp)
  checkNimbleChanged(lsp)

proc scanProjectAsync*(lsp: MinLSP) =
  if lsp.rootPath.len > 0 and dirExists(lsp.rootPath):
    let (projectRoots, stdlibRoots, _) = discoverScanRoots(lsp.rootPath)

    if projectRoots.len > 0:
      infoLog("Scanning project...")
      let tags = generateCtagsForDir(projectRoots, excludes = ["tests"], includePrivate = true)
      lsp.mergeDirectoryTags(tags)
      infoLog("Scanned project, found ", $tags.len, " tags")

    if stdlibRoots.len > 0:
      infoLog("Scanning standard library...")
      let stdTags = generateCtagsForDir(stdlibRoots, excludes = ["tests"], includePrivate = false)
      lsp.mergeDirectoryTags(stdTags, trackExternal = true)
      infoLog("Scanned stdlib, found ", $stdTags.len, " tags")

    scanDependencies(lsp)
    updateNimbleTracking(lsp)
  lsp.projectScanned = true

proc handleInitialize(lsp: MinLSP, params: JsonNode): JsonNode =
  # Extract root path from initialize params
  if params.hasKey("rootPath") and params["rootPath"].kind == JString:
    lsp.rootPath = params["rootPath"].getStr
  elif params.hasKey("rootUri") and params["rootUri"].kind == JString:
    let rootUri = params["rootUri"].getStr
    if rootUri.len > 0:
      lsp.rootPath = uriToPath(rootUri)
  elif params.hasKey("workspaceFolders") and params["workspaceFolders"].kind == JArray and
      params["workspaceFolders"].len > 0 and
      params["workspaceFolders"][0].hasKey("uri"):
    lsp.rootPath = uriToPath(params["workspaceFolders"][0]["uri"].getStr)
  
  infoLog("Project root: ", lsp.rootPath)
  
  lsp.initialized = true
  
  result = %*{
    "capabilities": {
      "textDocumentSync": {
        "openClose": true,
        "change": 1,
        "willSave": false,
        "willSaveWaitUntil": false,
        "save": {
          "includeText": false
        }
      },
      "completionProvider": {
        "resolveProvider": false,
        "triggerCharacters": ["."]
      },
      "hoverProvider": true,
      "definitionProvider": true,
      "documentSymbolProvider": true,
      "referencesProvider": true,
      "signatureHelpProvider": {
        "triggerCharacters": ["(", ","]
      },
      "renameProvider": true,
      "workspaceSymbolProvider": true,
      "documentFormattingProvider": true,
      "documentRangeFormattingProvider": false,
      "diagnosticProvider": {
        "interFileDependencies": false,
        "workspaceDiagnostics": false
      }
    },
    "serverInfo": {
      "name": "minlsp",
      "version": "0.1.0"
    }
  }

proc handleShutdown(lsp: MinLSP): JsonNode =
  lsp.shutdownRequested = true
  lsp.shutdownReceived = true
  result = newJNull()

proc handleTextDocumentDidOpen(lsp: MinLSP, params: JsonNode) =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let text = textDocument["text"].getStr
  lsp.updateFile(uri, text, immediate = true)

proc handleTextDocumentDidChange(lsp: MinLSP, params: JsonNode) =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let contentChanges = params["contentChanges"]
  if contentChanges.len > 0:
    let newText = contentChanges[^1]["text"].getStr
    lsp.updateFile(uri, newText)

proc handleTextDocumentDidClose(lsp: MinLSP, params: JsonNode) =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  lsp.removeFile(uri)

proc handleTextDocumentCompletion(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let position = params["position"]
  let line = position["line"].getInt
  let character = position["character"].getInt
  
  let completions = lsp.getCompletions(uri, line, character)
  
  var items: seq[JsonNode]
  for completion in completions:
    items.add(%*{
      "label": completion.label,
      "kind": ord(completion.kind),
      "detail": completion.detail,
      "documentation": completion.documentation
    })
  
  result = %items

proc handleTextDocumentHover(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let position = params["position"]
  let line = position["line"].getInt
  let character = position["character"].getInt

  let hoverOpt = lsp.getHover(uri, line, character)

  if hoverOpt.isSome:
    let hover = hoverOpt.get()
    result = %*{
      "contents": {
        "kind": "markdown",
        "value": hover.contents.join("\n\n")
      }
    }
  else:
    result = newJNull()

proc handleTextDocumentDefinition(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let position = params["position"]
  let line = position["line"].getInt
  let character = position["character"].getInt

  let definitions = lsp.findDefinition(uri, line, character)

  if definitions.len == 0:
    result = newJNull()
  elif definitions.len == 1:
    let definition = definitions[0]
    result = %*{
      "uri": definition.uri,
      "range": {
        "start": {
          "line": definition.range.startPos.line,
          "character": definition.range.startPos.character
        },
        "end": {
          "line": definition.range.endPos.line,
          "character": definition.range.endPos.character
        }
      }
    }
  else:
    result = newJArray()
    for definition in definitions:
      result.add(%*{
        "uri": definition.uri,
        "range": {
          "start": {
            "line": definition.range.startPos.line,
            "character": definition.range.startPos.character
          },
          "end": {
            "line": definition.range.endPos.line,
            "character": definition.range.endPos.character
          }
        }
      })

proc handleTextDocumentSignatureHelp(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let position = params["position"]
  let line = position["line"].getInt
  let character = position["character"].getInt

  let sigOpt = lsp.getSignatureHelp(uri, line, character)
  if sigOpt.isSome:
    let sig = sigOpt.get()
    var sigs: seq[JsonNode] = @[]
    for s in sig.signatures:
      var paramsJson: seq[JsonNode] = @[]
      for p in s.parameters:
        paramsJson.add(%*{"label": p.label, "documentation": p.documentation})
      sigs.add(%*{
        "label": s.label,
        "documentation": s.documentation,
        "parameters": paramsJson
      })
    result = %*{
      "signatures": sigs,
      "activeSignature": sig.activeSignature,
      "activeParameter": sig.activeParameter
    }
  else:
    result = newJNull()

proc handleTextDocumentReferences(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let position = params["position"]
  let line = position["line"].getInt
  let character = position["character"].getInt
  let includeDecl = if params.hasKey("context") and params["context"].hasKey("includeDeclaration"):
                      params["context"]["includeDeclaration"].getBool
                    else:
                      true

  let refs = lsp.getReferences(uri, line, character, includeDecl)
  var items: seq[JsonNode] = @[]
  for loc in refs:
    items.add(%*{
      "uri": loc.uri,
      "range": {
        "start": {"line": loc.range.startPos.line, "character": loc.range.startPos.character},
        "end": {"line": loc.range.endPos.line, "character": loc.range.endPos.character}
      }
    })
  result = %items

proc handleTextDocumentRename(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let position = params["position"]
  let line = position["line"].getInt
  let character = position["character"].getInt
  let newName = params["newName"].getStr

  let edits = lsp.renameSymbol(uri, line, character, newName)
  if edits.len == 0:
    return newJNull()
  var editsByUri = initOrderedTable[string, seq[JsonNode]]()
  for e in edits:
    let edit = %*{
      "range": {
        "start": {"line": e.startLine, "character": e.startCol},
        "end": {"line": e.endLine, "character": e.endCol}
      },
      "newText": newName
    }
    editsByUri.mgetOrPut(e.uri, @[]).add edit
  var changes = newJObject()
  for editUri, uriEdits in editsByUri:
    var arr = newJArray()
    for edit in uriEdits:
      arr.add edit
    changes[editUri] = arr
  result = %*{"changes": changes}

proc handleWorkspaceSymbol(lsp: MinLSP, params: JsonNode): JsonNode =
  let query = if params.hasKey("query"): params["query"].getStr else: ""
  let symbols = lsp.getWorkspaceSymbols(query)
  var items: seq[JsonNode] = @[]
  for s in symbols:
    items.add(%*{
      "name": s.name,
      "kind": ord(s.kind),
      "location": {
        "uri": s.uri,
        "range": {
          "start": {"line": s.range.startPos.line, "character": s.range.startPos.character},
          "end": {"line": s.range.endPos.line, "character": s.range.endPos.character}
        }
      }
    })
  result = %items

proc documentEndPosition(content: string): tuple[line, character: int] =
  var line = 0
  var lastLineStart = 0
  for i, ch in content:
    if ch == '\n':
      inc line
      lastLineStart = i + 1
  var lastEnd = content.len
  if lastEnd > lastLineStart and content[lastEnd - 1] == '\r':
    dec lastEnd
  let lastLine = content[lastLineStart ..< lastEnd]
  result = (line: line, character: utf16Length(lastLine))

proc handleTextDocumentFormatting(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let filePath = uriToPath(uri)
  let formattedOpt = lsp.formatDocument(uri)
  if formattedOpt.isSome:
    let endPos = documentEndPosition(getFileContent(lsp, filePath))
    result = %*[{
      "range": {
        "start": {"line": 0, "character": 0},
        "end": {"line": endPos.line, "character": endPos.character}
      },
      "newText": formattedOpt.get()
    }]
  else:
    result = newJArray()

proc handleTextDocumentDiagnostic(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  let diags = lsp.getDiagnostics(uri)
  var items: seq[JsonNode] = @[]
  for d in diags:
    items.add(%*{
      "range": {
        "start": {"line": d.line, "character": d.col},
        "end": {"line": d.line, "character": d.col + 1}
      },
      "severity": d.severity,
      "message": d.message
    })
  result = %*{
    "kind": "full",
    "items": items
  }

proc handleTextDocumentDocumentSymbol(lsp: MinLSP, params: JsonNode): JsonNode =
  let textDocument = params["textDocument"]
  let uri = textDocument["uri"].getStr
  
  let symbols = lsp.getDocumentSymbols(uri)
  
  var items: seq[JsonNode]
  for symbol in symbols:
    items.add(%*{
      "name": symbol.name,
      "kind": ord(symbol.kind),
      "range": {
        "start": {
          "line": symbol.range.startPos.line,
          "character": symbol.range.startPos.character
        },
        "end": {
          "line": symbol.range.endPos.line,
          "character": symbol.range.endPos.character
        }
      },
      "selectionRange": {
        "start": {
          "line": symbol.selectionRange.startPos.line,
          "character": symbol.selectionRange.startPos.character
        },
        "end": {
          "line": symbol.selectionRange.endPos.line,
          "character": symbol.selectionRange.endPos.character
        }
      },
      "detail": symbol.detail
    })
  
  result = %items

proc scheduleProjectScan(lsp: MinLSP) {.async.} =
  ## Defer the initial scan so the initialize response is sent immediately.
  await sleepAsync(10)
  if not lsp.shutdownRequested and not lsp.projectScanned:
    scanProjectAsync(lsp)

proc handleMessage(lsp: MinLSP, message: LSPMessage, outs: AsyncFile) {.async.} =
  if message.lspMethod.isNone:
    debugLog("Message has no method, ignoring")
    return

  let lspMethod = message.lspMethod.get()
  let id = message.id
  let params = if message.params.isSome: message.params.get() else: newJNull()

  # Branch 1: Notifications (no id field)
  if id.isNone:
    debugLog("Handling notification: ", lspMethod)

    if lsp.shutdownReceived and lspMethod != "exit":
      debugLog("Ignoring notification after shutdown: ", lspMethod)
      return

    try:
      case lspMethod
      of "initialized":
        debugLog("Client initialized notification received")

      of "textDocument/didOpen":
        handleTextDocumentDidOpen(lsp, params)

      of "textDocument/didChange":
        handleTextDocumentDidChange(lsp, params)

      of "textDocument/didClose":
        handleTextDocumentDidClose(lsp, params)

      of "exit":
        debugLog("Exit notification received")
        lsp.exitRequested = true
        lsp.shutdownRequested = true

      else:
        warnLog("Unknown notification: ", lspMethod)
    except CatchableError as e:
      errorLog("Error handling notification ", lspMethod, ": ", e.msg)

    return

  # Branch 2: Requests (has id field - must send response)
  debugLog("Handling request: ", lspMethod, " (id: ", $id.get(), ")")
  let requestId = id.get()

  if lsp.shutdownReceived:
    await outs.sendJson(createErrorResponse(requestId, -32600,
      "Invalid Request: server is shutting down"))
    return

  var responseResult: JsonNode = newJNull()
  try:
    case lspMethod
    of "initialize":
      debugLog("Processing initialize request...")
      responseResult = handleInitialize(lsp, params)
      debugLog("Initialize handled")

    of "shutdown":
      responseResult = handleShutdown(lsp)

    of "textDocument/completion":
      responseResult = handleTextDocumentCompletion(lsp, params)

    of "textDocument/hover":
      responseResult = handleTextDocumentHover(lsp, params)

    of "textDocument/definition":
      responseResult = handleTextDocumentDefinition(lsp, params)

    of "textDocument/documentSymbol":
      responseResult = handleTextDocumentDocumentSymbol(lsp, params)

    of "textDocument/signatureHelp":
      responseResult = handleTextDocumentSignatureHelp(lsp, params)

    of "textDocument/references":
      responseResult = handleTextDocumentReferences(lsp, params)

    of "textDocument/rename":
      responseResult = handleTextDocumentRename(lsp, params)

    of "workspace/symbol":
      responseResult = handleWorkspaceSymbol(lsp, params)

    of "textDocument/formatting":
      responseResult = handleTextDocumentFormatting(lsp, params)

    of "textDocument/diagnostic":
      responseResult = handleTextDocumentDiagnostic(lsp, params)

    else:
      await outs.sendJson(createErrorResponse(requestId, -32601,
        fmt"Method not found: {lspMethod}"))
      return
  except KeyError, JsonKindError, ValueError:
    await outs.sendJson(createErrorResponse(requestId, -32602,
      "Invalid params: " & getCurrentExceptionMsg()))
    return
  except CatchableError as e:
    errorLog("Error handling request ", lspMethod, ": ", e.msg)
    await outs.sendJson(createErrorResponse(requestId, -32603,
      "Internal error: " & e.msg))
    return

  await outs.sendJson(createResponse(requestId, responseResult))
  if lspMethod == "initialize":
    asyncCheck scheduleProjectScan(lsp)

proc main(ins: AsyncFile, outs: AsyncFile): Future[int] {.async.} =
  ## Main server loop using async streams like nimlsp
  initLSP()

  infoLog("minlsp server started")

  var consecutiveErrors = 0
  const maxConsecutiveErrors = 5

  while not lspInstance.exitRequested:
    var frame: string
    try:
      debugLog("Waiting for LSP message...")
      frame = await ins.readFrame()
      debugLog("Got frame")
    except IOError, OSError:
      let msg = getCurrentExceptionMsg()
      if msg.contains("EOF"):
        infoLog("Client disconnected (EOF)")
      else:
        infoLog("Client disconnected: ", msg)
      break
    except BaseProtocolError as e:
      errorLog("Malformed LSP frame: ", e.msg)
      break

    var jsonNode: JsonNode
    try:
      jsonNode = parseJson(frame)
    except JsonParsingError as e:
      errorLog("JSON parse error: ", e.msg)
      await outs.sendJson(createErrorResponse(newJNull(), -32700,
        "Parse error: " & e.msg))
      consecutiveErrors += 1
      if consecutiveErrors >= maxConsecutiveErrors:
        errorLog("Too many consecutive errors, stopping server")
        break
      continue

    if jsonNode.kind != JObject:
      await outs.sendJson(createErrorResponse(newJNull(), -32600,
        "Invalid Request"))
      continue

    let jsonrpc =
      if jsonNode.hasKey("jsonrpc") and jsonNode["jsonrpc"].kind == JString:
        jsonNode["jsonrpc"].getStr
      else:
        ""
    if jsonrpc != "2.0":
      let reqId = if jsonNode.hasKey("id"): jsonNode["id"] else: newJNull()
      await outs.sendJson(createErrorResponse(reqId, -32600,
        "Invalid Request: missing or invalid jsonrpc version"))
      continue

    var methodOpt = none(string)
    if jsonNode.hasKey("method") and jsonNode["method"].kind == JString:
      methodOpt = some(jsonNode["method"].getStr)
    let message = LSPMessage(
      jsonrpc: jsonrpc,
      id: if jsonNode.hasKey("id"): some(jsonNode["id"]) else: none(JsonNode),
      lspMethod: methodOpt,
      params: if jsonNode.hasKey("params"): some(jsonNode["params"]) else: none(JsonNode),
      result: if jsonNode.hasKey("result"): some(jsonNode["result"]) else: none(JsonNode),
      error: if jsonNode.hasKey("error"): some(jsonNode["error"]) else: none(JsonNode)
    )

    consecutiveErrors = 0
    debugLog("Received message, method: ", message.lspMethod.get("<none>"))
    try:
      await handleMessage(lspInstance, message, outs)
      debugLog("Message handled successfully")
    except CatchableError as e:
      errorLog("Error processing message: ", e.msg)
      if message.id.isSome:
        try:
          await outs.sendJson(createErrorResponse(message.id.get(), -32603,
            "Internal error: " & e.msg))
        except IOError, OSError:
          break
      consecutiveErrors += 1
      if consecutiveErrors >= maxConsecutiveErrors:
        errorLog("Too many consecutive errors, stopping server")
        break

  var exitCode = 0
  if lspInstance.exitRequested and not lspInstance.shutdownReceived:
    exitCode = 1
  infoLog("minlsp server stopped")
  return exitCode

when isMainModule:
  import std/parseopt

  proc showScanPaths(projectRoot: string) =
    ## Print the directories that would be scanned for a given project root.
    let roots = discoverScanRoots(projectRoot)

    echo "Project roots (", roots.projectRoots.len, "):"
    for r in roots.projectRoots:
      echo "  ", r

    echo ""
    echo "Stdlib roots (", roots.stdlibRoots.len, "):"
    for r in roots.stdlibRoots:
      echo "  ", r

    echo ""
    echo "Dependency roots (", roots.depRoots.len, "):"
    for r in roots.depRoots:
      echo "  ", r

  var
    showScanPathsDir = ""

  var p = initOptParser(commandLineParams())
  while true:
    p.next()
    case p.kind
    of cmdEnd: break
    of cmdShortOption, cmdLongOption:
      case p.key
      of "show-scan-paths":
        showScanPathsDir = p.val
      else:
        stderr.writeLine "Unknown option: --", p.key
        quit(1)
    of cmdArgument:
      stderr.writeLine "Unknown argument: ", p.key
      quit(1)

  if showScanPathsDir.len > 0:
    showScanPaths(showScanPathsDir)
  else:
    var
      ins = newAsyncFile(stdin.getOsFileHandle().AsyncFD)
      outs = newAsyncFile(stdout.getOsFileHandle().AsyncFD)
    quit(waitFor main(ins, outs))
