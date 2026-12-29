{.push raises: [].}

import std/options
import std/tables
import std/os
import std/strformat
import std/strutils
import std/sets
import std/sequtils

import pkg/leveldbstatic
import pkg/chronos
import pkg/questionable
import pkg/questionable/results
import pkg/stew/byteutils

import ../datastore
import ../defaultimpl
import ../chunks

type
  LevelDbDatastore* = ref object of Datastore
    db: LevelDb
    locks: TableRef[Key, AsyncLock]
    openIterators: HashSet[QueryIter]
    blobDb: LevelDb
    chunkBytes: uint64

proc hash(iter: QueryIter): Hash =
  hash(addr iter[])

proc blob(self: LevelDbDatastore, key: Key): ?!Option[Blob] =
  try:
    let bytes = self.blobDb.get(sizeKey(key))

    if bytes.isNone:
      return success(none(Blob))

    let blob = decodeBlob(bytes.get().toBytes())

    if blob.isErr:
      return failure(blob.error)

    return success(some(blob.get()))
  except LevelDbException as e:
    return failure("LevelDbDatastore exception: " & e.msg)

proc readChunks(
    self: LevelDbDatastore, key: Key, blob: Blob, offset, length: uint64
): ?!seq[byte] =
  let last = rangeEnd(blob.size, offset, length)
  var bytes: seq[byte]

  if offset >= last:
    return success(bytes)

  try:
    for index in offset div blob.chunkBytes .. (last - 1) div blob.chunkBytes:
      let chunk = self.blobDb.get(chunkKey(key, index))

      if chunk.isNone:
        return failure("Chunk " & $index & " of " & $key & " is missing")

      bytes.add(chunkSlice(chunk.get().toBytes(), index, blob.chunkBytes, offset, last))
  except LevelDbException as e:
    return failure("LevelDbDatastore exception: " & e.msg)

  return success(bytes)

method has*(self: LevelDbDatastore, key: Key): Future[?!bool] {.async: (raises: [CancelledError]).} =
  try:
    let str = self.db.get($key)
    return success(str.isSome)
  except LevelDbException as e:
    return failure("LevelDbDatastore.has exception: " & e.msg)

method delete*(self: LevelDbDatastore, key: Key, sync = false): Future[?!void] {.async: (raises: [CancelledError]).} =
  try:
    self.db.delete($key, sync)
    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.delete exception: " & e.msg)

method delete*(self: LevelDbDatastore, keys: seq[Key]): Future[?!void] {.async: (raises: [CancelledError]).} =
  if keys.len == 0:
    return success()

  try:
    let b = newBatch()
    for key in keys:
      b.delete($key)
    self.db.write(b)
    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.delete (batch) exception: " & e.msg)

method get*(self: LevelDbDatastore, key: Key): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  try:
    let str = self.db.get($key)
    if not str.isSome:
      return failure(newException(DatastoreKeyNotFound, "LevelDbDatastore.get: key not found " & $key))
    let bytes = str.get().toBytes()
    return success(bytes)
  except LevelDbException as e:
    return failure("LevelDbDatastore.get exception: " & $e.msg)

method put*(self: LevelDbDatastore, key: Key, data: seq[byte]): Future[?!void] {.async: (raises: [CancelledError]).} =
  try:
    let str = string.fromBytes(data)
    self.db.put($key, str)
    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.put exception: " & $e.msg)

method put*(self: LevelDbDatastore, batch: seq[BatchEntry]): Future[?!void] {.async: (raises: [CancelledError]).} =
  try:
    let b = newBatch()
    for entry in batch:
      b.put($(entry.key), string.fromBytes(entry.data))
    self.db.write(b)
    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.put (batch) exception: " & $e.msg)

method appendBlob*(
    self: LevelDbDatastore, key: Key, data: seq[byte], sync = false
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let current = self.blob(key)

  if current.isErr:
    return failure(current.error)

  if data.len == 0:
    return failure("Cannot append 0 bytes")

  var blob = Blob(chunkBytes: self.chunkBytes)

  if current.get().isSome:
    blob = current.get().get()

  # cnanakos: The chunks and the new size should go in one write.
  try:
    var last: seq[byte]

    if blob.isPartial():
      let chunk = self.blobDb.get(chunkKey(key, blob.lastChunk()))

      if chunk.isNone:
        return failure("The last chunk of " & $key & " is missing")

      last = chunk.get().toBytes()

    let b = newBatch()

    for (index, chunk) in blob.fill(last, data):
      b.put(chunkKey(key, index), string.fromBytes(chunk))

    blob.size += data.len.uint64
    b.put(sizeKey(key), string.fromBytes(blob.encode()))
    self.blobDb.write(b)
    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.appendBlob exception: " & e.msg)

method readBlob*(
    self: LevelDbDatastore, key: Key, offset, length: uint64
): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  let current = self.blob(key)

  if current.isErr:
    return failure(current.error)

  if current.get().isNone:
    return failure(
      newException(
        DatastoreKeyNotFound, "LevelDbDatastore.readBlob: key not found " & $key
      )
    )

  return self.readChunks(key, current.get().get(), offset, length)

method hasBlob*(
    self: LevelDbDatastore, key: Key
): Future[?!bool] {.async: (raises: [CancelledError]).} =
  let current = self.blob(key)

  if current.isErr:
    return failure(current.error)

  return success(current.get().isSome)

method blobSize*(
    self: LevelDbDatastore, key: Key
): Future[?!uint64] {.async: (raises: [CancelledError]).} =
  let current = self.blob(key)

  if current.isErr:
    return failure(current.error)

  if current.get().isNone:
    return failure(
      newException(
        DatastoreKeyNotFound, "LevelDbDatastore.blobSize: key not found " & $key
      )
    )

  return success(current.get().get().size)

method deleteBlob*(
    self: LevelDbDatastore, key: Key
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let current = self.blob(key)

  if current.isErr:
    return failure(current.error)

  if current.get().isNone:
    return success()

  try:
    let b = newBatch()

    for index in 0'u64 ..< current.get().get().chunkCount():
      b.delete(chunkKey(key, index))

    b.delete(sizeKey(key))
    self.blobDb.write(b)
    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.deleteBlob exception: " & e.msg)

method close*(self: LevelDbDatastore): Future[?!void] {.async: (raises: [CancelledError]).} =
  try:
    for iter in self.openIterators.toSeq:
      if err =? (await iter.dispose()).errorOption:
        return failure(err.msg)
    self.openIterators.clear()

    try:
      self.db.close()
    finally:
      self.blobDb.close()

    return success()
  except LevelDbException as e:
    return failure("LevelDbDatastore.close exception: " & $e.msg)

proc getQueryString(query: Query): string =
  result = $(query.key)
  let toTrim = ["/*", "\\*"]
  for trim in toTrim:
    if result.endsWith(trim):
      result = result[0 ..< ^(trim.len)]

method query*(
  self: LevelDbDatastore,
  query: Query): Future[?!QueryIter] {.async: (raises: [CancelledError]), gcsafe.} =

  if not (query.sort == SortOrder.Assending):
    return failure("LevelDbDatastore.query: query.sort is not SortOrder.Ascending. Unsupported.")

  var
    iter = QueryIter()
    dbIter = self.db.queryIter(
      prefix = getQueryString(query),
      keysOnly = not query.value,
      skip = query.offset,
      limit = query.limit
    )

  proc dispose(): Future[?!void] {.async: (raises: [CancelledError]).} =
    dbIter.dispose()
    iter.disposed = true
    self.openIterators.excl(iter)

    return success()

  proc next(): Future[?!QueryResponse] {.async: (raises: [CancelledError]).} =
    if iter.finished:
      return failure(newException(QueryEndedError, "Calling next on a finished query!"))

    try:
      let (keyStr, valueStr) = dbIter.next()

      if dbIter.finished:
        iter.finished = true
        if err =? (await dispose()).errorOption:
          return failure(err)

        return success (Key.none, EmptyBytes)
      else:
        let key = Key.init(keyStr).expect("LevelDbDatastore.query (next) Failed to create key.")
        return success (key.some, valueStr.toBytes())
    except LevelDbException as e:
      return failure("LevelDbDatastore.query -> next exception: " & $e.msg)

  iter.next = next
  iter.dispose = dispose
  self.openIterators.incl(iter)

  return success iter

method modifyGet*(
  self: LevelDbDatastore,
  key: Key,
  fn: ModifyGet): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  var lock: AsyncLock
  try:
    lock = self.locks.mgetOrPut(key, newAsyncLock())
    return await defaultModifyGetImpl(self, lock, key, fn)
  finally:
    if not lock.locked:
      self.locks.del(key)

method modify*(
  self: LevelDbDatastore,
  key: Key,
  fn: Modify): Future[?!void] {.async: (raises: [CancelledError]).} =
  var lock: AsyncLock
  try:
    lock = self.locks.mgetOrPut(key, newAsyncLock())
    return await defaultModifyImpl(self, lock, key, fn)
  finally:
    if not lock.locked:
      self.locks.del(key)

proc openIteratorCount*(self: LevelDbDatastore): int =
  self.openIterators.len

proc new*(
  T: type LevelDbDatastore, dbName: string, chunkBytes = DefaultChunkBytes): ?!T =
  if chunkBytes == 0:
    return failure("Cannot use a chunk size of 0")

  try:
    let db = leveldbstatic.open(dbName)

    let blobDb =
      try:
        leveldbstatic.open(dbName / "blobs")
      except LevelDbException as e:
        db.close()
        raise e

    success T(
      db: db,
      locks: newTable[Key, AsyncLock](),
      blobDb: blobDb,
      chunkBytes: chunkBytes
    )
  except LevelDbException as e:
    return failure("LevelDbDatastore.new exception: " & $e.msg)
