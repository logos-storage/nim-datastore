{.push raises: [].}

import std/os
import std/options
import std/tables
import std/strutils

import pkg/chronos
import pkg/questionable
import pkg/questionable/results
from pkg/stew/io2 import IoHandle, fsync, ioErrorMsg

import ./defaultimpl
import ./datastore

export datastore

type
  FSDatastore* = ref object of Datastore
    root*: string
    blobRoot*: string
    ignoreProtected: bool
    depth: int
    locks: TableRef[Key, AsyncLock]

  FSBlobWriter = ref object of BlobWriter
    path: string
    file: File

  FSBlobReader = ref object of BlobReader
    file: File

proc validDepth*(self: FSDatastore, key: Key): bool =
  key.len <= self.depth

proc isRootSubdir*(self: FSDatastore, path: string): bool =
  path.startsWith(self.root)

proc path*(self: FSDatastore, key: Key): ?!string =
  ## Return filename corresponding to the key
  ## or failure if the key doesn't correspond to a valid filename
  ##

  if not self.validDepth(key):
    return failure "Path has invalid depth!"

  var
    segments: seq[string]

  for ns in key:
    let basename = ns.value.extractFilename
    if basename == "" or not basename.isValidFilename:
      return failure "Filename contains invalid chars!"

    if ns.field == "":
      segments.add(ns.value)
    else:
      let basename = ns.field.extractFilename
      if basename == "" or not basename.isValidFilename:
        return failure "Filename contains invalid chars!"

      # `:` are replaced with `/`
      segments.add(ns.field / ns.value)

  let
    fullname = (self.root / segments.joinPath())
      .absolutePath()
      .catch()
      .get()
      .addFileExt(FileExt)

  if not self.isRootSubdir(fullname):
    return failure "Path is outside of `root` directory!"

  return success fullname

proc blobPath(self: FSDatastore, key: Key): ?!string =
  let path = self.path(key)

  if path.isErr:
    return failure(path.error)

  try:
    return success(self.blobRoot / path.get().relativePath(self.root))
  except CatchableError as e:
    return failure(e)

method has*(self: FSDatastore, key: Key): Future[?!bool] {.async: (raises: [CancelledError]).} =
  let path = self.path(key)

  if path.isErr:
    return failure(path.error)

  return success(path.get().fileExists())

method delete*(self: FSDatastore, key: Key, sync = false): Future[?!void] {.async: (raises: [CancelledError]).} =
  without path =? self.path(key), error:
    return failure error

  if not path.fileExists():
    return success()

  try:
    removeFile(path)
  except OSError as e:
    return failure e

  return success()

method delete*(self: FSDatastore, keys: seq[Key]): Future[?!void] {.async: (raises: [CancelledError]).} =
  for key in keys:
    if err =? (await self.delete(key)).errorOption:
      return failure err

  return success()

proc readFile*(self: FSDatastore, path: string): ?!seq[byte] =
  var
    file: File

  defer:
    file.close

  if not file.open(path):
    return failure "unable to open file!"

  try:
    let
      size = file.getFileSize

    var
      bytes = newSeq[byte](size)
      read = 0

    while read < size:
      read += file.readBytes(bytes, read, size)

    if read < size:
      return failure $read & " bytes were read from " & path &
        " but " & $size & " bytes were expected"

    return success bytes

  except CatchableError as e:
    return failure e

method get*(self: FSDatastore, key: Key): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  without path =? self.path(key), error:
    return failure error

  if not path.fileExists():
    return failure(
      newException(DatastoreKeyNotFound, "Key doesn't exist"))

  return self.readFile(path)

method put*(
  self: FSDatastore,
  key: Key,
  data: seq[byte]): Future[?!void] {.async: (raises: [CancelledError]).} =

  without path =? self.path(key), error:
    return failure error

  try:
    createDir(parentDir(path))
    writeFile(path, data)
  except CatchableError as e:
    return failure e

  return success()

method put*(
  self: FSDatastore,
  batch: seq[BatchEntry]): Future[?!void] {.async: (raises: [CancelledError]).} =

  for entry in batch:
    if err =? (await self.put(entry.key, entry.data)).errorOption:
      return failure err

  return success()

proc openAppend(path: string): ?!File =
  var file: File

  try:
    createDir(parentDir(path))
  except CatchableError as e:
    return failure(e)

  if not file.open(path, fmAppend, bufSize = 0):
    return failure("Unable to open " & path)

  return success(file)

proc appendBytes(file: File, data: openArray[byte]): ?!void =
  try:
    if file.writeBytes(data, 0, data.len) < data.len:
      return failure("Not every byte was written")
  except CatchableError as e:
    return failure(e)

  return success()

proc syncBlob(file: File, path: string): ?!void =
  let handle =
    when defined(windows):
      IoHandle(cast[uint](file.getOsFileHandle()))
    else:
      IoHandle(file.getOsFileHandle())

  let synced = fsync(handle)

  if synced.isErr:
    return failure("Unable to sync " & path & ": " & ioErrorMsg(synced.error))

  return success()

proc openRead(path: string): ?!File =
  var file: File

  if not file.open(path):
    return failure(newException(DatastoreKeyNotFound, "Key doesn't exist"))

  return success(file)

proc readRange(file: File, offset, length: uint64): ?!seq[byte] =
  try:
    let size = file.getFileSize().uint64

    if offset >= size:
      return success(newSeq[byte]())

    var
      bytes = newSeq[byte](min(length, size - offset).int)
      read = 0

    file.setFilePos(offset.int64)

    while read < bytes.len:
      let n = file.readBytes(bytes, read, bytes.len - read)

      if n == 0:
        return
          failure($read & " bytes were read but " & $bytes.len & " bytes were expected")

      read += n

    return success(bytes)
  except CatchableError as e:
    return failure(e)

method appendBlob*(
    self: FSDatastore, key: Key, data: seq[byte], sync = false
): Future[?!void] {.async: (raises: [CancelledError]).} =
  if data.len == 0:
    return failure("Cannot append 0 bytes")

  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  let file = openAppend(path.get())

  if file.isErr:
    return failure(file.error)

  var appended = appendBytes(file.get(), data)

  if sync and appended.isOk:
    appended = syncBlob(file.get(), path.get())

  file.get().close()
  return appended

method readBlob*(
    self: FSDatastore, key: Key, offset, length: uint64
): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  let file = openRead(path.get())

  if file.isErr:
    return failure(file.error)

  let bytes = readRange(file.get(), offset, length)
  file.get().close()
  return bytes

method hasBlob*(
    self: FSDatastore, key: Key
): Future[?!bool] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  return success(path.get().fileExists())

method blobSize*(
    self: FSDatastore, key: Key
): Future[?!uint64] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  if not path.get().fileExists():
    return failure(newException(DatastoreKeyNotFound, "Key doesn't exist"))

  try:
    return success(getFileSize(path.get()).uint64)
  except CatchableError as e:
    return failure(e)

method deleteBlob*(
    self: FSDatastore, key: Key
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  if not path.get().fileExists():
    return success()

  try:
    removeFile(path.get())
  except OSError as e:
    return failure(e)

  return success()

method syncBlob*(
    self: FSDatastore, key: Key
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  if not path.get().fileExists():
    return failure(newException(DatastoreKeyNotFound, "Key doesn't exist"))

  let file = openAppend(path.get())

  if file.isErr:
    return failure(file.error)

  let synced = syncBlob(file.get(), path.get())
  file.get().close()
  return synced

method openBlobWriter*(
    self: FSDatastore, key: Key
): Future[?!BlobWriter] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  return success(BlobWriter(FSBlobWriter(path: path.get())))

method openBlobReader*(
    self: FSDatastore, key: Key, offset = 0'u64
): Future[?!BlobReader] {.async: (raises: [CancelledError]).} =
  let path = self.blobPath(key)

  if path.isErr:
    return failure(path.error)

  let file = openRead(path.get())

  if file.isErr:
    return failure(file.error)

  var size: uint64

  try:
    size = file.get().getFileSize().uint64
  except CatchableError as e:
    file.get().close()
    return failure(e)

  if offset > size:
    file.get().close()
    return failure("The offset " & $offset & " is past the end of the blob")

  return success(BlobReader(FSBlobReader(file: file.get(), offset: offset)))

method write*(
    self: FSBlobWriter, data: seq[byte]
): Future[?!void] {.async: (raises: [CancelledError]).} =
  if self.closed:
    return failure("The blob writer is closed")

  if data.len == 0:
    return failure("Cannot append 0 bytes")

  if self.file.isNil:
    let file = openAppend(self.path)

    if file.isErr:
      return failure(file.error)

    self.file = file.get()

  return appendBytes(self.file, data)

method sync*(self: FSBlobWriter): Future[?!void] {.async: (raises: [CancelledError]).} =
  if self.closed:
    return failure("The blob writer is closed")

  if self.file.isNil:
    return success()

  return syncBlob(self.file, self.path)

method close*(
    self: FSBlobWriter, sync = false
): Future[?!void] {.async: (raises: [CancelledError]).} =
  if sync and self.closed:
    return failure("The blob writer is closed")

  self.closed = true

  if self.file.isNil:
    return success()

  var synced = success()

  if sync:
    synced = syncBlob(self.file, self.path)

  self.file.close()
  self.file = nil
  return synced

method read*(
    self: FSBlobReader, length: uint64
): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  if self.closed:
    return failure("The blob reader is closed")

  if length == 0:
    return failure("Cannot read 0 bytes")

  let bytes = readRange(self.file, self.offset, length)

  if bytes.isErr:
    return failure(bytes.error)

  let count = bytes.get().len.uint64
  self.offset += count
  self.atEof = count < length
  return success(bytes.get())

method close*(
    self: FSBlobReader
): Future[?!void] {.async: (raises: [CancelledError]).} =
  self.closed = true

  if not self.file.isNil:
    self.file.close()
    self.file = nil

  return success()

proc dirWalker(path: string): (iterator: string {.raises: [Defect], gcsafe.}) =
  return iterator(): string =
    try:
      for p in path.walkDirRec(yieldFilter = {pcFile}, relative = true):
        yield p
    except CatchableError as exc:
      raise newException(Defect, exc.msg)

method close*(self: FSDatastore): Future[?!void] {.async: (raises: [CancelledError]).} =
  return success()

method query*(
  self: FSDatastore,
  query: Query): Future[?!QueryIter] {.async: (raises: [CancelledError]).} =

  without path =? self.path(query.key), error:
    return failure error

  let basePath =
    # it there is a file in the directory
    # with the same name then list the contents
    # of the directory, otherwise recurse
    # into subdirectories
    if path.fileExists:
      path.parentDir
    else:
      path.changeFileExt("")

  let
    walker = dirWalker(basePath)

  var
    iter = QueryIter.new()

  proc next(): Future[?!QueryResponse] {.async: (raises: [CancelledError]).} =
    let
      path = walker()

    if finished(walker):
      iter.finished = true
      return success (Key.none, EmptyBytes)

    var
      keyPath = basePath

    keyPath.removePrefix(self.root)
    keyPath = keyPath / path.changeFileExt("")
    keyPath = keyPath.replace("\\", "/")

    let
      key = Key.init(keyPath).expect("should not fail")
      data =
        if query.value:
          try:
            self.readFile((basePath / path).absolutePath)
              .expect("Should read file")
          except ValueError as err:
            return failure err
          except OSError as err:
            return failure err
        else:
          @[]

    return success (key.some, data)

  iter.next = next
  return success iter

method modifyGet*(
  self: FSDatastore,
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
  self: FSDatastore,
  key: Key,
  fn: Modify): Future[?!void] {.async: (raises: [CancelledError]).} =
  var lock: AsyncLock

  try:
    lock = self.locks.mgetOrPut(key, newAsyncLock())
    return await defaultModifyImpl(self, lock, key, fn)
  finally:
    if not lock.locked:
      self.locks.del(key)

proc new*(
  T: type FSDatastore,
  root: string,
  depth = 2,
  caseSensitive = true,
  ignoreProtected = false,
  blobRoot = ""): ?!T =

  let root = ? (
    block:
      if root.isAbsolute: root
      else: getCurrentDir() / root).catch

  if not dirExists(root):
    return failure "directory does not exist: " & root

  let blobs =
    if blobRoot == "":
      root.normalizePathEnd() & ".blobs"
    elif blobRoot.isAbsolute:
      blobRoot
    else:
      try:
        getCurrentDir() / blobRoot
      except OSError as e:
        return failure(e)

  success T(
    root: root,
    blobRoot: blobs,
    ignoreProtected: ignoreProtected,
    depth: depth,
    locks: newTable[Key, AsyncLock]()
    )
