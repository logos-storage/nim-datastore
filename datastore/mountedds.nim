{.push raises: [].}

import std/tables

import pkg/chronos
import pkg/questionable
import pkg/questionable/results

import ./key
import ./query
import ./datastore

export key, query

type
  MountedStore* = object
    store*: Datastore
    key*: Key

  MountedDatastore* = ref object of Datastore
    stores*: Table[Key, MountedStore]

method mount*(self: MountedDatastore, key: Key, store: Datastore): ?!void {.base, gcsafe.} =
  ## Mount a store on a namespace - namespaces are only `/`
  ##

  if key in self.stores:
    return failure("Key already has store mounted!")

  self.stores[key] = MountedStore(store: store, key: key)

  return success()

func findStore*(self: MountedDatastore, key: Key): ?!MountedStore =
  ## Find a store mounted under a particular key
  ##

  for (k, v) in self.stores.pairs:
    var
      mounted = key

    while mounted.len > 0:
      if ?k.path == ?mounted.path:
        return success v

      if mounted.parent.isErr:
        break

      mounted = mounted.parent.get

  failure newException(DatastoreKeyNotFound, "No datastore found for key")

proc dispatch(
  self: MountedDatastore,
  key: Key): ?!tuple[store: MountedStore, relative: Key] =
  ## Helper to retrieve the store and corresponding relative key
  ##

  let
    mounted = ?self.findStore(key)

  return success (store: mounted, relative: ?key.relative(mounted.key))

method has*(
  self: MountedDatastore,
  key: Key): Future[?!bool] {.async: (raises: [CancelledError]).} =

  without mounted =? self.dispatch(key):
    return failure "No mounted datastore found"

  return (await mounted.store.store.has(mounted.relative))

method delete*(
  self: MountedDatastore,
  key: Key, sync = false): Future[?!void] {.async: (raises: [CancelledError]).} =

  without mounted =? self.dispatch(key), error:
    return failure(error)

  return (await mounted.store.store.delete(mounted.relative, sync))

method delete*(
  self: MountedDatastore,
  keys: seq[Key]): Future[?!void] {.async: (raises: [CancelledError]).} =

  for key in keys:
    if err =? (await self.delete(key)).errorOption:
      return failure err

  return success()

method get*(
  self: MountedDatastore,
  key: Key): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =

  without mounted =? self.dispatch(key), error:
    return failure(error)

  return await mounted.store.store.get(mounted.relative)

method put*(
  self: MountedDatastore,
  key: Key,
  data: seq[byte]): Future[?!void] {.async: (raises: [CancelledError]).} =

  without mounted =? self.dispatch(key), error:
    return failure(error)

  return (await mounted.store.store.put(mounted.relative, data))

method put*(
  self: MountedDatastore,
  batch: seq[BatchEntry]): Future[?!void] {.async: (raises: [CancelledError]).} =

  for entry in batch:
    if err =? (await self.put(entry.key, entry.data)).errorOption:
      return failure err

  return success()

method appendBlob*(
    self: MountedDatastore, key: Key, data: seq[byte], sync = false
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.appendBlob(mounted.get().relative, data, sync)

method readBlob*(
    self: MountedDatastore, key: Key, offset, length: uint64
): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return
    await mounted.get().store.store.readBlob(mounted.get().relative, offset, length)

method hasBlob*(
    self: MountedDatastore, key: Key
): Future[?!bool] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.hasBlob(mounted.get().relative)

method blobSize*(
    self: MountedDatastore, key: Key
): Future[?!uint64] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.blobSize(mounted.get().relative)

method deleteBlob*(
    self: MountedDatastore, key: Key
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.deleteBlob(mounted.get().relative)

method syncBlob*(
    self: MountedDatastore, key: Key
): Future[?!void] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.syncBlob(mounted.get().relative)

method openBlobWriter*(
    self: MountedDatastore, key: Key
): Future[?!BlobWriter] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.openBlobWriter(mounted.get().relative)

method openBlobReader*(
    self: MountedDatastore, key: Key, offset = 0'u64
): Future[?!BlobReader] {.async: (raises: [CancelledError]).} =
  let mounted = self.dispatch(key)

  if mounted.isErr:
    return failure(mounted.error)

  return await mounted.get().store.store.openBlobReader(mounted.get().relative, offset)

method modifyGet*(
  self: MountedDatastore,
  key: Key,
  fn: ModifyGet): Future[?!seq[byte]] {.async: (raises: [CancelledError]).} =

  without mounted =? self.dispatch(key), error:
    return failure(error)

  return await mounted.store.store.modifyGet(mounted.relative, fn)

method modify*(
  self: MountedDatastore,
  key: Key,
  fn: Modify): Future[?!void] {.async: (raises: [CancelledError]).} =

  without mounted =? self.dispatch(key), error:
    return failure(error)

  return await mounted.store.store.modify(mounted.relative, fn)

method close*(self: MountedDatastore): Future[?!void] {.async: (raises: [CancelledError]).} =
  for s in self.stores.values:
    discard await s.store.close()

  # TODO: how to handle failed close?
  return success()

func new*(
  T: type MountedDatastore,
  stores: Table[Key, Datastore] = initTable[Key, Datastore]()): ?!T =

  var self = T()
  for (k, v) in stores.pairs:
    self.stores[?k.path] = MountedStore(store: v, key: k)

  success self
