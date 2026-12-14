import std/[asyncdispatch, asyncfile, json, parseutils, streams, strformat,
            strutils, uri]


type
  BaseProtocolError* = object of CatchableError

  MalformedFrame* = object of BaseProtocolError
  UnsupportedEncoding* = object of BaseProtocolError

proc decodePercentPath(s: string): string =
  ## Decode percent-escaped bytes in a file URI path without treating '+'
  ## as a space (which is only meaningful in query strings).
  result = decodeUrl(s, decodePlus = false)

proc encodeUriPath(path: string): string =
  ## Percent-encode a filesystem path for a `file:` URI, keeping path
  ## separators and Windows drive-letter colons intact.
  const hexDigits = "0123456789ABCDEF"
  for ch in path:
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '~', '/', ':'}:
      result.add ch
    else:
      let b = ord(ch)
      result.add '%'
      result.add hexDigits[(b shr 4) and 0xF]
      result.add hexDigits[b and 0xF]

proc uriToPath*(uri: string): string =
  result = uri
  if result.startsWith("file://"):
    result = result[7..^1]
    # Accept file://localhost/path as well as file:///path.
    if result.startsWith("localhost/"):
      result = result[9..^1]
    result = decodePercentPath(result)

  when defined(windows):
    if result.startsWith("/"):
      result = result[1..^1]
    result = result.replace('/', DirSep)
  else:
    discard

proc pathToUri*(path: string): string =
  var encodedPath = path
  when defined(windows):
    encodedPath = encodedPath.replace(DirSep, '/')
    if not encodedPath.startsWith("/"):
      encodedPath = "/" & encodedPath
  result = "file://" & encodeUriPath(encodedPath)

proc skipWhitespace(x: string, pos: int): int =
  result = pos
  while result < x.len and x[result] in Whitespace:
    inc result

proc sendFrame*(s: Stream | AsyncFile, frame: string) {.multisync} =

  when s is Stream:
    s.write frame
    s.flush
  else:
    await s.write frame

proc formFrame*(data: JsonNode): string =
  var frame = newStringOfCap(1024)
  toUgly(frame, data)
  result = &"Content-Length: {frame.len}\r\n\r\n{frame}"

proc sendJson*(s: Stream | AsyncFile, data: JsonNode) {.multisync.} =
  let frame = formFrame(data)
  await s.sendFrame(frame)

type HeaderLine = object
  line: string
  eof: bool

proc readHeaderLineAsync(s: AsyncFile): Future[HeaderLine] {.async.} =
  ## Read one CRLF/LF-terminated header line while distinguishing a blank
  ## line from EOF. `AsyncFile.readLine` returns "" in both cases.
  result.line = ""
  result.eof = false
  while true:
    let chunk = await s.read(1)
    if chunk.len == 0:
      result.eof = true
      return
    if chunk[0] == '\r':
      let lf = await s.read(1)
      if lf.len == 0:
        result.eof = true
      return
    if chunk[0] == '\n':
      return
    result.line.add chunk[0]

proc readFrame*(s: Stream | AsyncFile): Future[string] {.multisync.} =
  var contentLen = -1
  var headerStarted = false
  var ln: string
  while true:
    when s is Stream:
      if s.atEnd:
        raise newException(IOError, "EOF while reading LSP frame")
      ln = s.readLine()
    else:
      let headerLine = await readHeaderLineAsync(s)
      if headerLine.eof:
        raise newException(IOError, "EOF while reading LSP frame")
      ln = headerLine.line

    if ln.len != 0:
      headerStarted = true
      let sep = ln.find(':')
      if sep == -1:
        raise newException(MalformedFrame, "invalid header line: " & ln)

      let valueStart = ln.skipWhitespace(sep + 1)
      let headerName = ln[0 ..< sep].strip().toLowerAscii()

      case headerName
      of "content-type":
        let value = ln[valueStart .. ^1].toLowerAscii()
        if value.find("utf-8") == -1 and value.find("utf8") == -1:
          raise newException(UnsupportedEncoding, "only utf-8 is supported")
      of "content-length":
        let value = ln[valueStart .. ^1].strip()
        let parsed = if value.len > 0: parseInt(value, contentLen, 0) else: 0
        if parsed == 0 or parsed != value.len or contentLen < 0:
          raise newException(MalformedFrame, "invalid Content-Length: " &
                                              ln.substr(valueStart))
      else:
        # Unrecognized headers are ignored.
        discard

    elif not headerStarted:
      continue
    else:

      if contentLen != -1:
        when s is Stream:
          var buf = newString(contentLen)
          var head = 0
          var remaining = contentLen
          while remaining > 0:
            let bytesRead = s.readData(buf[head].addr, remaining)
            if bytesRead == 0:
              raise newException(MalformedFrame, "Unexpected EOF")
            remaining -= bytesRead
            head += bytesRead
        else:
          var
            buf = newString(contentLen)
            head = 0
          while contentLen > 0:
            let bytesRead = await s.readBuffer(buf[head].addr, contentLen)
            if bytesRead == 0:
              raise newException(MalformedFrame, "Unexpected EOF")
            contentLen -= bytesRead
            head += bytesRead

        return buf
      else:
        raise newException(MalformedFrame, "missing Content-Length header")

proc createResponse*(id: JsonNode, responseResult: JsonNode): JsonNode =
  result = %*{
    "jsonrpc": "2.0",
    "id": id,
    "result": responseResult
  }

proc createErrorResponse*(id: JsonNode, code: int, message: string): JsonNode =
  result = %*{
    "jsonrpc": "2.0",
    "id": id,
    "error": {
      "code": code,
      "message": message
    }
  }
