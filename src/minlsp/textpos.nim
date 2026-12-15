## Conversions between UTF-8 byte offsets and LSP UTF-16 code-unit columns.

proc isContinuationByte(b: int): bool {.inline.} =
  (b and 0xC0) == 0x80

proc utf8Step*(s: string, i: int): tuple[units, bytes: int] =
  ## Returns the UTF-16 code-unit width and UTF-8 byte width of the character
  ## starting at byte offset `i`. Invalid UTF-8 is treated as one byte/unit.
  if i < 0 or i >= s.len:
    return (1, 0)
  let b = ord(s[i])
  if b < 0x80:
    return (1, 1)
  if b >= 0xC2 and b <= 0xDF and i + 1 < s.len and
      isContinuationByte(ord(s[i + 1])):
    return (1, 2)
  if b >= 0xE0 and b <= 0xEF and i + 2 < s.len and
      isContinuationByte(ord(s[i + 1])) and
      isContinuationByte(ord(s[i + 2])):
    return (1, 3)
  if b >= 0xF0 and b <= 0xF4 and i + 3 < s.len and
      isContinuationByte(ord(s[i + 1])) and
      isContinuationByte(ord(s[i + 2])) and
      isContinuationByte(ord(s[i + 3])):
    return (2, 4)
  result = (1, 1)

proc utf16Length*(s: string): int =
  var i = 0
  while i < s.len:
    let step = utf8Step(s, i)
    result += step.units
    i += step.bytes

proc byteColToUtf16Col*(line: string, byteCol: int): int =
  let limit = min(max(byteCol, 0), line.len)
  var i = 0
  while i < limit:
    let step = utf8Step(line, i)
    if i + step.bytes > limit:
      break
    result += step.units
    i += step.bytes

proc utf16ColToByteCol*(line: string, character: int): int =
  if character <= 0:
    return 0
  var units = 0
  var i = 0
  while i < line.len and units < character:
    let step = utf8Step(line, i)
    if step.bytes <= 0 or units + step.units > character:
      break
    units += step.units
    i += step.bytes
  result = i
