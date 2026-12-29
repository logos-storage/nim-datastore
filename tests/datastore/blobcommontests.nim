import std/sequtils

import pkg/asynctest/chronos/unittest2
import pkg/chronos
import pkg/stew/byteutils

import pkg/datastore

proc blobTests*(ds: Datastore, key: Key) =
  let pieces = @[1, 1, 1, 13, 16, 5, 40, 1]

  proc appendPieces(k: Key): Future[seq[byte]] {.async.} =
    var bytes: seq[byte]

    for length in pieces:
      let piece = toSeq(bytes.len ..< bytes.len + length).mapIt(byte(it mod 251))
      (await ds.appendBlob(k, piece)).tryGet()
      bytes.add(piece)

    return bytes

  test "append pieces of any size to a blob":
    let
      k = (key / "pieces").tryGet()
      expected = await appendPieces(k)

    check:
      (await ds.blobSize(k)).tryGet() == expected.len.uint64
      (await ds.readBlob(k, 0, expected.len.uint64)).tryGet() == expected

  test "read a range of a blob, across chunks and past the end":
    let
      k = (key / "ranges").tryGet()
      expected = await appendPieces(k)
      ranges = @[
        (0, 78),
        (0, 1),
        (15, 2),
        (16, 16),
        (10, 50),
        (77, 1),
        (70, 100),
        (78, 5),
        (100, 1),
        (5, 0),
      ]

    for (offset, length) in ranges:
      let
        first = min(offset, expected.len)
        last = min(offset + length, expected.len)

      check (await ds.readBlob(k, offset.uint64, length.uint64)).tryGet() ==
        expected[first ..< last]

  test "an empty append to a blob is refused":
    check (await ds.appendBlob((key / "empty").tryGet(), @[])).isErr

  test "a key holds a value that is put and a blob, apart":
    let k = (key / "both").tryGet()

    (await ds.put(k, "some bytes".toBytes)).tryGet()
    (await ds.appendBlob(k, "more".toBytes)).tryGet()

    check:
      (await ds.get(k)).tryGet() == "some bytes".toBytes
      (await ds.blobSize(k)).tryGet() == 4
      (await ds.readBlob(k, 0, 100)).tryGet() == "more".toBytes

    (await ds.delete(k)).tryGet()

    check:
      not (await ds.has(k)).tryGet()
      (await ds.readBlob(k, 0, 100)).tryGet() == "more".toBytes

    (await ds.put(k, "some bytes".toBytes)).tryGet()
    (await ds.deleteBlob(k)).tryGet()

    check:
      (await ds.get(k)).tryGet() == "some bytes".toBytes
      (await ds.blobSize(k)).isErr

  test "a value that is put has no blob":
    let k = (key / "put").tryGet()

    (await ds.put(k, "some bytes".toBytes)).tryGet()

    let size = await ds.blobSize(k)

    check:
      not (await ds.hasBlob(k)).tryGet()
      size.isErr and size.error of DatastoreKeyNotFound
      (await ds.readBlob(k, 0, 1)).isErr

  test "a blob is there from its first append, and is no value that is put":
    let k = (key / "has").tryGet()

    check not (await ds.hasBlob(k)).tryGet()

    (await ds.appendBlob(k, "a".toBytes)).tryGet()

    check:
      (await ds.hasBlob(k)).tryGet()
      not (await ds.has(k)).tryGet()

  test "a deleted blob is gone, and appends start it again":
    let k = (key / "deleted").tryGet()

    discard await appendPieces(k)
    (await ds.deleteBlob(k)).tryGet()

    let size = await ds.blobSize(k)

    check:
      not (await ds.hasBlob(k)).tryGet()
      size.isErr and size.error of DatastoreKeyNotFound
      (await ds.readBlob(k, 0, 1)).isErr

    (await ds.appendBlob(k, "ab".toBytes)).tryGet()
    check (await ds.readBlob(k, 0, 100)).tryGet() == "ab".toBytes

  test "deleting a missing blob succeeds":
    (await ds.deleteBlob((key / "missing").tryGet())).tryGet()

  test "a writer appends to a blob piece by piece":
    let
      k = (key / "writer").tryGet()
      expected = toSeq(0 ..< 78).mapIt(byte(it))
      writer = (await ds.openBlobWriter(k)).tryGet()

    check not (await ds.hasBlob(k)).tryGet()

    var written = 0

    for length in pieces:
      (await writer.write(expected[written ..< written + length])).tryGet()
      written += length

    check:
      (await writer.write(@[])).isErr
      (await ds.readBlob(k, 0, 100)).tryGet() == expected

    (await writer.close()).tryGet()
    check (await writer.write(@[1'u8])).isErr

    let again = (await ds.openBlobWriter(k)).tryGet()
    (await again.write(@[1'u8])).tryGet()
    (await again.close()).tryGet()

    check (await ds.readBlob(k, 0, 100)).tryGet() == expected & @[1'u8]

  test "a reader reads a blob piece by piece, and what is appended after its end":
    let
      k = (key / "reader").tryGet()
      expected = await appendPieces(k)
      reader = (await ds.openBlobReader(k)).tryGet()

    var bytes: seq[byte]

    while not reader.atEof:
      bytes.add((await reader.read(7)).tryGet())

    check:
      bytes == expected
      (await reader.read(0)).isErr

    (await ds.appendBlob(k, "ab".toBytes)).tryGet()
    check:
      (await reader.read(7)).tryGet() == "ab".toBytes
      reader.atEof

    (await reader.close()).tryGet()
    check (await reader.read(7)).isErr

  test "a reader starts at its offset, up to the end of the blob":
    let
      k = (key / "offset").tryGet()
      expected = await appendPieces(k)
      reader = (await ds.openBlobReader(k, offset = 70)).tryGet()
      atEnd = (await ds.openBlobReader(k, offset = expected.len.uint64)).tryGet()

    check:
      (await reader.read(100)).tryGet() == expected[70 ..< expected.len]
      reader.atEof
      (await ds.openBlobReader(k, offset = expected.len.uint64 + 1)).isErr

    (await reader.close()).tryGet()
    (await atEnd.close()).tryGet()

  test "appends to a blob are synced":
    let
      k = (key / "synced").tryGet()
      writer = (await ds.openBlobWriter(k)).tryGet()

    (await writer.sync()).tryGet()
    (await writer.write("ab".toBytes)).tryGet()
    (await writer.sync()).tryGet()
    (await writer.close()).tryGet()
    check (await writer.sync()).isErr

    (await ds.appendBlob(k, "cd".toBytes, sync = true)).tryGet()
    check (await ds.readBlob(k, 0, 100)).tryGet() == "abcd".toBytes

  test "a writer syncs its blob when it closes":
    let
      k = (key / "syncedclose").tryGet()
      writer = (await ds.openBlobWriter(k)).tryGet()

    (await writer.write("ab".toBytes)).tryGet()
    (await writer.write("cd".toBytes)).tryGet()
    (await writer.close(sync = true)).tryGet()

    check:
      (await ds.readBlob(k, 0, 100)).tryGet() == "abcd".toBytes
      (await writer.write("ef".toBytes)).isErr
      (await writer.close(sync = true)).isErr

    (await writer.close()).tryGet()

  test "blobs are synced by key after their writers close":
    let
      keys = @["bykey1", "bykey2", "bykey3"].mapIt((key / it).tryGet())
      missing = (key / "missing").tryGet()

    for k in keys:
      let writer = (await ds.openBlobWriter(k)).tryGet()
      (await writer.write("ab".toBytes)).tryGet()
      (await writer.close()).tryGet()

    (await ds.syncBlob(keys[0])).tryGet()
    (await ds.syncBlobs(keys)).tryGet()
    (await ds.syncBlobs(@[])).tryGet()

    for k in keys:
      check (await ds.readBlob(k, 0, 100)).tryGet() == "ab".toBytes

    let
      one = await ds.syncBlob(missing)
      many = await ds.syncBlobs(@[keys[0], missing])

    check:
      one.isErr and one.error of DatastoreKeyNotFound
      many.isErr and many.error of DatastoreKeyNotFound
      not (await ds.hasBlob(missing)).tryGet()

  test "a missing blob has no reader":
    let reader = await ds.openBlobReader((key / "missing").tryGet())

    check reader.isErr and reader.error of DatastoreKeyNotFound

proc blobReopenTests*(
    open: proc(chunkBytes: uint64): Datastore {.gcsafe, raises: [CatchableError].},
    key: Key,
) =
  test "a blob keeps its bytes and its chunk size when the store is reopened":
    let first = toSeq(0 ..< 40).mapIt(byte(it))
    var ds = open(16)

    (await ds.appendBlob(key, first)).tryGet()
    (await ds.close()).tryGet()

    ds = open(32)

    let more = toSeq(40 ..< 50).mapIt(byte(it))
    (await ds.appendBlob(key, more)).tryGet()

    let expected = first & more

    check:
      (await ds.blobSize(key)).tryGet() == 50
      (await ds.readBlob(key, 0, 100)).tryGet() == expected
      (await ds.readBlob(key, 14, 20)).tryGet() == expected[14 ..< 34]

    (await ds.close()).tryGet()
