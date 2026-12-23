import std/options
import std/os
import std/sequtils
from std/algorithm import sort, reversed

import pkg/asynctest/chronos/unittest2
import pkg/chronos
import pkg/stew/byteutils

import pkg/datastore/sql/sqliteds

import ../dscommontests
import ../modifycommontests
import ../querycommontests
import ../typeddscommontests
import ../blobcommontests

suite "Test Blob SQLiteDatastore":
  let
    ds = SQLiteDatastore.new(Memory, chunkBytes = 16).tryGet()
    key = Key.init("a:b/c/d:e").tryGet()

  teardownAll:
    (await ds.close()).tryGet()

  blobTests(ds, key)

suite "Test Reopened Blob SQLiteDatastore":
  let tempDir = getTempDir() / "testsqlitedsblobreopen"

  setupAll:
    removeDir(tempDir)
    createDir(tempDir)

  teardownAll:
    removeDir(tempDir)

  proc openStore(chunkBytes: uint64): Datastore =
    let path = getTempDir() / "testsqlitedsblobreopen" / "blobs"
    SQLiteDatastore.new(path, chunkBytes = chunkBytes).tryGet()

  blobReopenTests(openStore, Key.init("/a/b").tryGet())

suite "Test Basic SQLiteDatastore":
  let
    ds = SQLiteDatastore.new(Memory).tryGet()
    key = Key.init("a:b/c/d:e").tryGet()
    bytes = "some bytes".toBytes
    otherBytes = "some other bytes".toBytes

  teardownAll:
    (await ds.close()).tryGet()

  basicStoreTests(ds, key, bytes, otherBytes)
  modifyTests(ds, key)
  typedDsTests(ds, key)

suite "Test Read Only SQLiteDatastore":
  let
    path = currentSourcePath() # get this file's name
    basePath = "tests_data"
    basePathAbs = path.parentDir / basePath
    filename = "test_store" & DbExt
    dbPathAbs = basePathAbs / filename
    key = Key.init("a:b/c/d:e").tryGet()
    bytes = "some bytes".toBytes

  var
    dsDb: SQLiteDatastore
    readOnlyDb: SQLiteDatastore

  setupAll:
    removeDir(basePathAbs)
    require(not dirExists(basePathAbs))
    createDir(basePathAbs)

    dsDb = SQLiteDatastore.new(path = dbPathAbs).tryGet()
    readOnlyDb = SQLiteDatastore.new(path = dbPathAbs, readOnly = true).tryGet()

  teardownAll:
    (await dsDb.close()).tryGet()
    (await readOnlyDb.close()).tryGet()

    removeDir(basePathAbs)
    require(not dirExists(basePathAbs))

  test "put":
    check:
      (await readOnlyDb.put(key, bytes)).isErr

    (await dsDb.put(key, bytes)).tryGet()

  test "get":
    check:
      (await readOnlyDb.get(key)).tryGet() == bytes
      (await dsDb.get(key)).tryGet() == bytes

  test "delete":
    check:
      (await readOnlyDb.delete(key)).isErr

    (await dsDb.delete(key)).tryGet()

  test "contains":
    check:
      not (await readOnlyDb.has(key)).tryGet()
      not (await dsDb.has(key)).tryGet()

suite "Test Query":
  var
    ds: SQLiteDatastore

  setup:
    ds = SQLiteDatastore.new(Memory).tryGet()

  teardown:
    (await ds.close()).tryGet

  queryTests(ds,
    testLimitsAndOffsets = true,
    testSortOrder = true
  )

suite "Test Typed Query":
  let
    ds = SQLiteDatastore.new(Memory).tryGet()

  teardownAll:
    (await ds.close()).tryGet

  typedDsQueryTests(ds)
