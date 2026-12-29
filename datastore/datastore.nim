{.push raises: [].}

import pkg/chronos
import pkg/questionable
import pkg/questionable/results

import ./key
import ./query
import ./types

export key, query, types

type
  BatchEntry* = tuple[key: Key, data: seq[byte]]
  Function*[T, U] = proc(value: T): U {.raises: [CatchableError], gcsafe, closure.}
  Modify* = Function[?seq[byte], Future[?seq[byte]]]
  ModifyGet* = Function[?seq[byte], Future[(?seq[byte], seq[byte])]]

  BlobWriter* = ref object of RootObj
    store: Datastore
    key: Key
    closed*: bool

  BlobReader* = ref object of RootObj
    store: Datastore
    key: Key
    offset*: uint64
    atEof*: bool
    closed*: bool

method has*(self: Datastore, key: Key): Future[?!bool] {.base, gcsafe, async: (raises: [CancelledError]).} =
  raiseAssert("Not implemented!")

method delete*(self: Datastore, key: Key, sync = false): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  ## Deletes the value stored under the `key`.
  ##
  ## When `sync` is true, LevelDB waits until the delete is written to the disk.
  ## This blocks the event loop.
  ##
  ## Warning: `FSDatastore` ignores `sync`, so the delete can be lost if the
  ## machine crashes. `SQLiteDatastore` ignores it too, because SQLite already
  ## syncs each delete by default.
  ##

  raiseAssert("Not implemented!")

method delete*(self: Datastore, keys: seq[Key]): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  raiseAssert("Not implemented!")

method get*(self: Datastore, key: Key): Future[?!seq[byte]] {.base, gcsafe, async: (raises: [CancelledError]).} =
  raiseAssert("Not implemented!")

method put*(self: Datastore, key: Key, data: seq[byte]): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  raiseAssert("Not implemented!")

method put*(self: Datastore, batch: seq[BatchEntry]): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  raiseAssert("Not implemented!")

method appendBlob*(
    self: Datastore, key: Key, data: seq[byte], sync = false
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  return failure("This datastore has no blobs")

method hasBlob*(
    self: Datastore, key: Key
): Future[?!bool] {.base, gcsafe, async: (raises: [CancelledError]).} =
  return failure("This datastore has no blobs")

method readBlob*(
    self: Datastore, key: Key, offset, length: uint64
): Future[?!seq[byte]] {.base, gcsafe, async: (raises: [CancelledError]).} =
  return failure("This datastore has no blobs")

method blobSize*(
    self: Datastore, key: Key
): Future[?!uint64] {.base, gcsafe, async: (raises: [CancelledError]).} =
  return failure("This datastore has no blobs")

method deleteBlob*(
    self: Datastore, key: Key
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  return failure("This datastore has no blobs")

method syncBlob*(
    self: Datastore, key: Key
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  let size = await self.blobSize(key)

  if size.isErr:
    return failure(size.error)

  return success()

method syncBlobs*(
    self: Datastore, keys: seq[Key]
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  for key in keys:
    let synced = await self.syncBlob(key)

    if synced.isErr:
      return failure(synced.error)

  return success()

method openBlobWriter*(
    self: Datastore, key: Key
): Future[?!BlobWriter] {.base, gcsafe, async: (raises: [CancelledError]).} =
  return success(BlobWriter(store: self, key: key))

method openBlobReader*(
    self: Datastore, key: Key, offset = 0'u64
): Future[?!BlobReader] {.base, gcsafe, async: (raises: [CancelledError]).} =
  let size = await self.blobSize(key)

  if size.isErr:
    return failure(size.error)

  if offset > size.get():
    return failure("The offset " & $offset & " is past the end of the blob")

  return success(BlobReader(store: self, key: key, offset: offset))

method write*(
    self: BlobWriter, data: seq[byte]
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  if self.closed:
    return failure("The blob writer is closed")

  return await self.store.appendBlob(self.key, data)

method sync*(
    self: BlobWriter
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  if self.closed:
    return failure("The blob writer is closed")

  return success()

method close*(
    self: BlobWriter, sync = false
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  if sync and self.closed:
    return failure("The blob writer is closed")

  self.closed = true
  return success()

method read*(
    self: BlobReader, length: uint64
): Future[?!seq[byte]] {.base, gcsafe, async: (raises: [CancelledError]).} =
  if self.closed:
    return failure("The blob reader is closed")

  if length == 0:
    return failure("Cannot read 0 bytes")

  let bytes = await self.store.readBlob(self.key, self.offset, length)

  if bytes.isErr:
    return failure(bytes.error)

  let count = bytes.get().len.uint64
  self.offset += count
  self.atEof = count < length
  return success(bytes.get())

method close*(
    self: BlobReader
): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  self.closed = true
  return success()

method close*(self: Datastore): Future[?!void] {.base, async: (raises: [CancelledError]).} =
  raiseAssert("Not implemented!")

method query*(
  self: Datastore,
  query: Query): Future[?!QueryIter] {.base, gcsafe, async: (raises: [CancelledError]).} =

  raiseAssert("Not implemented!")

proc contains*(self: Datastore, key: Key): Future[bool] {.async: (raises: [CancelledError]).} =
  return (await self.has(key)) |? false

method modify*(self: Datastore, key: Key, fn: Modify): Future[?!void] {.base, gcsafe, async: (raises: [CancelledError]).} =
  ## Concurrently safe way of modifying the value associated with the `key`.
  ##
  ## Same as `modifyGet`, but this takes `fn` that doesn't produce any auxillary value.
  ##

  raiseAssert("Not implemented!")

method modifyGet*(self: Datastore, key: Key, fn: ModifyGet): Future[?!seq[byte]] {.base, gcsafe, async: (raises: [CancelledError]).} =
  ## Concurrently safe way of updating value associated with the `key`. Returns auxillary value on
  ## successful update.
  ##
  ## This method first reads a value stored under the `key`, if such value exists it's wrapped into `some`
  ## and passed as the only arg to the `fn`, otherwise `none` is passed.
  ##
  ## Table below presents four possibilities of execution. `curr` represents a value passed to `fn`,
  ## while `fn(curr)` represents a value returned by calling `fn` (auxillary value is omitted for clarity).
  ##
  ## | curr    | fn(curr) | action                       |
  ## |---------|----------|------------------------------|
  ## | none    | none     | no action                    |
  ## | none    | some(v)  | insert v                     |
  ## | some(u) | none     | delete u                     |
  ## | some(u) | some(v)  | replace u with v (if u != v) |
  ##
  ## Note that `fn` can be called multiple times (when concurrent modification was detected). In such case
  ## only the last auxillary value is returned.
  ##

  raiseAssert("Not implemented!")
