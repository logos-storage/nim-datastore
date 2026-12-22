## Blob layout in LevelDB and SQLite:
##
##   <key>/size     size and chunk size, uint64 little-endian each
##   <key>/<index>  chunk `index`, as 16 hex digits

{.push raises: [].}

import std/strutils

import pkg/questionable/results
import pkg/stew/endians2

import ./key

const DefaultChunkBytes* = 64'u64 * 1024

type Blob* = object
  size*: uint64
  chunkBytes*: uint64

func sizeKey*(key: Key): string =
  key.id & "/size"

func chunkKey*(key: Key, index: uint64): string =
  key.id & "/" & index.toHex().toLowerAscii()

func encode*(blob: Blob): seq[byte] =
  @(blob.size.toBytesLE()) & @(blob.chunkBytes.toBytesLE())

func decodeBlob*(bytes: openArray[byte]): ?!Blob =
  if bytes.len != 2 * sizeof(uint64):
    return failure(
      "Invalid blob size entry, " & $bytes.len & " bytes instead of " &
        $(2 * sizeof(uint64))
    )

  let blob = Blob(
    size: uint64.fromBytesLE(bytes.toOpenArray(0, sizeof(uint64) - 1)),
    chunkBytes: uint64.fromBytesLE(bytes.toOpenArray(sizeof(uint64), bytes.len - 1)),
  )

  if blob.chunkBytes == 0:
    return failure("Invalid blob size entry, chunk size is 0")

  success(blob)

func chunkCount*(blob: Blob): uint64 =
  (blob.size + blob.chunkBytes - 1) div blob.chunkBytes

func lastChunk*(blob: Blob): uint64 =
  blob.size div blob.chunkBytes

func isPartial*(blob: Blob): bool =
  blob.size mod blob.chunkBytes != 0

func fill*(
    blob: Blob, last: seq[byte], data: openArray[byte]
): seq[(uint64, seq[byte])] =
  var
    index = blob.lastChunk()
    chunk = last
    pos = 0

  while pos < data.len:
    let take = min((blob.chunkBytes - chunk.len.uint64).int, data.len - pos)

    chunk.add(data.toOpenArray(pos, pos + take - 1))
    pos += take

    if chunk.len.uint64 == blob.chunkBytes or pos == data.len:
      result.add((index, chunk))
      chunk = @[]
      inc index

func rangeEnd*(size, offset, length: uint64): uint64 =
  if offset >= size:
    return offset

  if length > size - offset:
    return size

  offset + length

func chunkSlice*(
    chunk: openArray[byte], index, chunkBytes, offset, last: uint64
): seq[byte] =
  let
    start = index * chunkBytes
    first = max(offset, start) - start
    stop = min(last, start + chunk.len.uint64) - start

  if first >= stop:
    return @[]

  @(chunk.toOpenArray(first.int, stop.int - 1))
