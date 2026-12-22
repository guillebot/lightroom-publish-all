--[[
  Unit tests for the plug-in modules that do not need a running Lightroom.

  The Lightroom SDK is replaced by small fakes registered through the global
  `import` function. Run with a Lua 5.1-compatible interpreter (LuaJIT or
  lua5.1) from the repository root:

    luajit tests/run_tests.lua
]]

local scriptDir = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
local pluginDir = scriptDir .. "/../PublishAll.lrplugin"
package.path = pluginDir .. "/?.lua;" .. package.path

local fakes = {}

function import(name)
  local module = fakes[name]
  if not module then
    error("no fake for Lightroom module " .. tostring(name), 2)
  end
  return module
end

fakes.LrTasks = { pcall = pcall }

local fakeNow = 0
fakes.LrDate = {
  currentTime = function()
    return fakeNow
  end,
  timeToUserFormat = function(time)
    return "T" .. tostring(time)
  end,
}

local tempDir = os.tmpname()
os.remove(tempDir)
assert(os.execute('mkdir -p "' .. tempDir .. '"'))

fakes.LrPathUtils = {
  child = function(parent, name)
    return parent .. "/" .. name
  end,
  getStandardFilePath = function()
    return tempDir
  end,
}

local function fileSize(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local size = file:seek("end")
  file:close()
  return size
end

fakes.LrFileUtils = {
  fileAttributes = function(path)
    local size = fileSize(path)
    if size == nil then
      return nil
    end
    return { fileSize = size }
  end,
  exists = function(path)
    return fileSize(path) ~= nil and "file" or false
  end,
  delete = function(path)
    return os.remove(path) ~= nil
  end,
  move = function(from, to)
    return os.rename(from, to) ~= nil
  end,
}

-- Minimal test harness -------------------------------------------------------

local tests = {}
local function test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error(string.format("%sexpected %q, got %q",
      label and (label .. ": ") or "", tostring(expected), tostring(actual)), 2)
  end
end

local function readFile(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

-- Fake catalog objects -------------------------------------------------------

local function photo(id)
  return { localIdentifier = id }
end

-- spec: { photo = <photo|nil>, remoteId = <string|nil>, publishCount = n, edited = bool }
local function publishedPhoto(spec)
  return {
    getPhoto = function()
      if spec.photoError then
        error("photo lookup failed")
      end
      return spec.photo
    end,
    getRemoteId = function()
      return spec.remoteId
    end,
    getPublishCount = function()
      return spec.publishCount
    end,
    getEditedFlag = function()
      return spec.edited == true
    end,
  }
end

local function collection(members, records)
  return {
    getPhotos = function()
      return members
    end,
    getPublishedPhotos = function()
      return records
    end,
  }
end

-- PublishStatus --------------------------------------------------------------

local PublishStatus = require "PublishStatus"

test("status: fully published collection has nothing pending", function()
  local a, b = photo(1), photo(2)
  local counts = PublishStatus.pendingCounts(collection({ a, b }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
    publishedPhoto { photo = b, remoteId = "r2", publishCount = 3 },
  }))
  eq(counts.unknown, false)
  eq(counts.total, 0)
  eq(counts.memberCount, 2)
  eq(PublishStatus.describe(counts), "nothing pending")
end)

test("status: member without a publication record is new", function()
  local a, b = photo(1), photo(2)
  local counts = PublishStatus.pendingCounts(collection({ a, b }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
  }))
  eq(counts.newCount, 1)
  eq(counts.total, 1)
end)

test("status: record without a remote id is new", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "", publishCount = 1 },
  }))
  eq(counts.newCount, 1)
  eq(counts.modifiedCount, 0)
end)

test("status: record with publish count 0 is new", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 0 },
  }))
  eq(counts.newCount, 1)
end)

test("status: edited record is modified", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1, edited = true },
  }))
  eq(counts.modifiedCount, 1)
  eq(counts.newCount, 0)
  eq(PublishStatus.describe(counts), "1 modified")
end)

test("status: published record no longer in the collection is to remove", function()
  local a, gone = photo(1), photo(99)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
    publishedPhoto { photo = gone, remoteId = "r99", publishCount = 1 },
  }))
  eq(counts.removedCount, 1)
  eq(counts.total, 1)
end)

test("status: published record whose photo was deleted is to remove", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
    publishedPhoto { photo = nil, remoteId = "r2", publishCount = 1, edited = true },
  }))
  eq(counts.removedCount, 1)
  eq(counts.modifiedCount, 0)
end)

test("status: failing photo lookup on a published record counts as removal", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
    publishedPhoto { photoError = true, remoteId = "r2", publishCount = 1 },
  }))
  eq(counts.unknown, false)
  eq(counts.removedCount, 1)
end)

test("status: never-published record for a missing photo is ignored", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
    publishedPhoto { photo = nil, remoteId = nil, publishCount = 0 },
  }))
  eq(counts.total, 0)
end)

test("status: mixed pending work is described in order", function()
  local a, b, c, gone = photo(1), photo(2), photo(3), photo(4)
  local counts = PublishStatus.pendingCounts(collection({ a, b, c }, {
    publishedPhoto { photo = b, remoteId = "r2", publishCount = 1, edited = true },
    publishedPhoto { photo = c, remoteId = "r3", publishCount = 1 },
    publishedPhoto { photo = gone, remoteId = "r4", publishCount = 2 },
  }))
  eq(counts.total, 3)
  eq(PublishStatus.describe(counts), "1 new, 1 modified, 1 to remove")
end)

test("status: SDK error reports the collection as unknown", function()
  local broken = {
    getPhotos = function()
      error("catalog busy")
    end,
    getPublishedPhotos = function()
      return {}
    end,
  }
  local counts = PublishStatus.pendingCounts(broken)
  eq(counts.unknown, true)
  eq(counts.total, 0)
  assert(counts.message:find("catalog busy"), "error message is kept")
  eq(PublishStatus.describe(counts), "status unreadable")
end)

test("status: nil photo lists are treated as empty", function()
  local counts = PublishStatus.pendingCounts(collection(nil, nil))
  eq(counts.unknown, false)
  eq(counts.total, 0)
end)

-- PublishFormat --------------------------------------------------------------

local PublishFormat = require "PublishFormat"

test("format: progress bar at 0, 50 and 100 percent", function()
  local width = PublishFormat.BAR_WIDTH
  eq(PublishFormat.progressBar(0, 10), "[" .. string.rep("-", width) .. "]  0%  (0/10)")
  eq(PublishFormat.progressBar(5, 10),
    "[" .. string.rep("=", width / 2) .. string.rep("-", width / 2) .. "]  50%  (5/10)")
  eq(PublishFormat.progressBar(10, 10), "[" .. string.rep("=", width) .. "]  100%  (10/10)")
end)

test("format: progress bar clamps and tolerates a missing total", function()
  local width = PublishFormat.BAR_WIDTH
  eq(PublishFormat.progressBar(15, 10), "[" .. string.rep("=", width) .. "]  100%  (15/10)")
  eq(PublishFormat.progressBar(-1, 10), "[" .. string.rep("-", width) .. "]  0%  (-1/10)")
  eq(PublishFormat.progressBar(3, nil), "[" .. string.rep("-", width) .. "]  0%  (3/0)")
  eq(PublishFormat.progressBar(0, 0), "[" .. string.rep("-", width) .. "]  0%  (0/0)")
end)

test("format: elapsed time", function()
  eq(PublishFormat.elapsedText(0), "0s")
  eq(PublishFormat.elapsedText(59.9), "59s")
  eq(PublishFormat.elapsedText(60), "1m 00s")
  eq(PublishFormat.elapsedText(902), "15m 02s")
  eq(PublishFormat.elapsedText(3725), "62m 05s")
end)

-- PublishLog -----------------------------------------------------------------

local PublishLog = require "PublishLog"
local logFile = tempDir .. "/PublishAllPending.log"

local function resetLogFiles()
  os.remove(logFile)
  os.remove(logFile .. ".1")
end

test("log: create writes a run header and lines are timestamped", function()
  resetLogFiles()
  fakeNow = 42
  local log = PublishLog.create()
  eq(log.path, logFile)
  log:write("hello")
  eq(readFile(logFile), "\nT42  === Publish All Pending run started ===\nT42  hello\n")
end)

test("log: runs append to the existing file", function()
  resetLogFiles()
  PublishLog.create():write("first")
  PublishLog.create():write("second")
  local content = readFile(logFile)
  assert(content:find("first", 1, true), "first run kept")
  assert(content:find("second", 1, true), "second run appended")
end)

test("log: oversized log is rotated to .1", function()
  resetLogFiles()
  local file = assert(io.open(logFile, "wb"))
  file:write("OLD-RUN\n")
  file:write(string.rep("x", 2 * 1024 * 1024))
  file:close()

  PublishLog.create():write("fresh")

  local rotated = readFile(logFile .. ".1")
  eq(rotated:sub(1, 8), "OLD-RUN\n", "previous log moved to .1")
  local current = readFile(logFile)
  assert(not current:find("OLD-RUN", 1, true), "current log starts fresh")
  assert(current:find("fresh", 1, true), "new run written")
end)

test("log: rotation replaces an older .1 backup", function()
  resetLogFiles()
  local backup = assert(io.open(logFile .. ".1", "wb"))
  backup:write("ANCIENT\n")
  backup:close()
  local file = assert(io.open(logFile, "wb"))
  file:write("RECENT\n" .. string.rep("x", 2 * 1024 * 1024))
  file:close()

  PublishLog.create()

  eq(readFile(logFile .. ".1"):sub(1, 7), "RECENT\n")
end)

test("log: small log is not rotated", function()
  resetLogFiles()
  PublishLog.create():write("keep me")
  PublishLog.create()
  eq(io.open(logFile .. ".1", "rb"), nil, "no backup created")
  assert(readFile(logFile):find("keep me", 1, true))
end)

test("log: write failures are swallowed", function()
  local log = setmetatable({ path = tempDir .. "/missing-dir/x.log" }, PublishLog)
  log:write("ignored")
end)

-- Info.lua -------------------------------------------------------------------

test("info: manifest declares the menu item and an existing script", function()
  local info = dofile(pluginDir .. "/Info.lua")
  eq(info.LrToolkitIdentifier, "com.gschimmel.publishall")
  assert(info.LrSdkMinimumVersion <= info.LrSdkVersion, "minimum SDK <= target SDK")
  local item = info.LrLibraryMenuItems[1]
  assert(item and item.title ~= "", "menu item present")
  assert(io.open(pluginDir .. "/" .. item.file, "rb"), "menu script exists")
  assert(type(info.VERSION.major) == "number", "numeric version")
end)

-- Run ------------------------------------------------------------------------

local failures = 0
for _, case in ipairs(tests) do
  local ok, err = pcall(case.fn)
  if ok then
    print("ok   " .. case.name)
  else
    failures = failures + 1
    print("FAIL " .. case.name)
    print("     " .. tostring(err))
  end
end

resetLogFiles()
os.remove(tempDir)

print(string.format("\n%d passed, %d failed", #tests - failures, failures))
os.exit(failures == 0 and 0 or 1)
