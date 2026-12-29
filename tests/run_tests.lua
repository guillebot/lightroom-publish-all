--[[
  Unit and sandbox tests for the plug-in modules that do not need a running Lightroom.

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

local allowMove = true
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
    if not allowMove then
      return false
    end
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
      if spec.editedError then
        error("edited flag failed")
      end
      return spec.edited == true
    end,
  }
end

local function collection(members, records, opts)
  opts = opts or {}
  return {
    getName = function()
      return opts.name
    end,
    getPhotos = function()
      if opts.photosError then
        error(opts.photosError)
      end
      return members
    end,
    getPublishedPhotos = function()
      if opts.publishedError then
        error(opts.publishedError)
      end
      return records
    end,
    publishNow = function(_, doneCallback)
      if opts.onPublish then
        opts.onPublish(doneCallback)
      elseif doneCallback then
        doneCallback()
      end
    end,
  }
end

-- PublishLock ----------------------------------------------------------------

local PublishLock = require "PublishLock"

test("lock: starts unlocked, acquires once, rejects concurrent acquire", function()
  PublishLock.release()
  eq(PublishLock.isLocked(), false)

  local token = PublishLock.acquire()
  assert(token ~= nil, "first acquire returns a token")
  eq(PublishLock.isLocked(), true)
  eq(PublishLock.acquire(), nil, "second acquire fails while locked")

  eq(PublishLock.release(token), true, "release with owner token succeeds")
  eq(PublishLock.isLocked(), false)
end)

test("lock: wrong token cannot release an active lock", function()
  PublishLock.release()
  local token1 = assert(PublishLock.acquire())
  local bogus = {}

  eq(PublishLock.release(bogus), false, "foreign token is rejected")
  eq(PublishLock.isLocked(), true, "lock remains held")

  eq(PublishLock.release(token1), true)
  eq(PublishLock.isLocked(), false)
end)

test("lock: re-acquire after release yields a distinct token", function()
  PublishLock.release()
  local token1 = assert(PublishLock.acquire())
  eq(PublishLock.release(token1), true)

  local token2 = assert(PublishLock.acquire())
  assert(token1 ~= token2, "tokens must be distinct")
  eq(PublishLock.release(token1), false, "stale token cannot release new lock")
  eq(PublishLock.isLocked(), true)

  eq(PublishLock.release(token2), true)
  eq(PublishLock.isLocked(), false)
end)

test("lock: release when already unlocked is a safe no-op", function()
  PublishLock.release()
  eq(PublishLock.release(), false)
  eq(PublishLock.release({}), false)
  eq(PublishLock.isLocked(), false)
end)

test("lock: cleanup-on-error releases the lock for the next run", function()
  PublishLock.release()
  local token = assert(PublishLock.acquire())
  local ok = pcall(function()
    error("boom")
  end)
  eq(ok, false)
  eq(PublishLock.release(token), true)
  eq(PublishLock.isLocked(), false)

  local nextToken = assert(PublishLock.acquire())
  eq(PublishLock.release(nextToken), true)
end)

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

test("status: empty collection has nothing pending and memberCount 0", function()
  local counts = PublishStatus.pendingCounts(collection({}, {}))
  eq(counts.unknown, false)
  eq(counts.total, 0)
  eq(counts.memberCount, 0)
  eq(PublishStatus.describe(counts), "nothing pending")
end)

test("status: member without a publication record is new", function()
  local a, b = photo(1), photo(2)
  local counts = PublishStatus.pendingCounts(collection({ a, b }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
  }))
  eq(counts.newCount, 1)
  eq(counts.total, 1)
  eq(PublishStatus.describe(counts), "1 new")
end)

test("status: record without a remote id (empty or nil) is new", function()
  local a, b = photo(1), photo(2)
  local counts = PublishStatus.pendingCounts(collection({ a, b }, {
    publishedPhoto { photo = a, remoteId = "", publishCount = 1 },
    publishedPhoto { photo = b, remoteId = nil, publishCount = 2 },
  }))
  eq(counts.newCount, 2)
  eq(counts.modifiedCount, 0)
  eq(PublishStatus.describe(counts), "2 new")
end)

test("status: record with publish count 0 is new", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 0 },
  }))
  eq(counts.newCount, 1)
end)

test("status: record with nil publish count and valid remoteId is treated as published", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = nil, edited = false },
  }))
  eq(counts.newCount, 0)
  eq(counts.total, 0)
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
  eq(PublishStatus.describe(counts), "1 to remove")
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

test("status: member without localIdentifier is ignored safely", function()
  local a = photo(1)
  local counts = PublishStatus.pendingCounts(collection({ a, photo(nil) }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1 },
  }))
  eq(counts.unknown, false)
  eq(counts.memberCount, 2)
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

test("status: describe handles two-part combinations", function()
  eq(PublishStatus.describe({ newCount = 2, modifiedCount = 0, removedCount = 1, total = 3 }), "2 new, 1 to remove")
  eq(PublishStatus.describe({ newCount = 0, modifiedCount = 1, removedCount = 2, total = 3 }), "1 modified, 2 to remove")
  eq(PublishStatus.describe({ newCount = 3, modifiedCount = 4, removedCount = 0, total = 7 }), "3 new, 4 modified")
end)

test("status: SDK error in getPhotos reports the collection as unknown", function()
  local broken = collection({}, {}, { photosError = "catalog busy" })
  local counts = PublishStatus.pendingCounts(broken)
  eq(counts.unknown, true)
  eq(counts.total, 0)
  assert(counts.message:find("catalog busy", 1, true), "error message is kept")
  eq(PublishStatus.describe(counts), "status unreadable")
end)

test("status: SDK error in getPublishedPhotos reports the collection as unknown", function()
  local broken = collection({ photo(1) }, {}, { publishedError = "db locked" })
  local counts = PublishStatus.pendingCounts(broken)
  eq(counts.unknown, true)
  assert(counts.message:find("db locked", 1, true), "error message is kept")
end)

test("status: SDK error in getEditedFlag reports the collection as unknown", function()
  local a = photo(1)
  local broken = collection({ a }, {
    publishedPhoto { photo = a, remoteId = "r1", publishCount = 1, editedError = true },
  })
  local counts = PublishStatus.pendingCounts(broken)
  eq(counts.unknown, true)
  assert(counts.message:find("edited flag failed", 1, true))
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

test("format: progress bar rounding at fractional values", function()
  eq(PublishFormat.progressBar(1, 3), "[" .. string.rep("=", 10) .. string.rep("-", 20) .. "]  33%  (1/3)")
  eq(PublishFormat.progressBar(2, 3), "[" .. string.rep("=", 20) .. string.rep("-", 10) .. "]  67%  (2/3)")
end)

test("format: progress bar clamps and tolerates missing or negative total", function()
  local width = PublishFormat.BAR_WIDTH
  eq(PublishFormat.progressBar(15, 10), "[" .. string.rep("=", width) .. "]  100%  (15/10)")
  eq(PublishFormat.progressBar(-1, 10), "[" .. string.rep("-", width) .. "]  0%  (-1/10)")
  eq(PublishFormat.progressBar(3, nil), "[" .. string.rep("-", width) .. "]  0%  (3/0)")
  eq(PublishFormat.progressBar(0, 0), "[" .. string.rep("-", width) .. "]  0%  (0/0)")
  eq(PublishFormat.progressBar(2, -5), "[" .. string.rep("-", width) .. "]  0%  (2/-5)")
end)

test("format: elapsed time", function()
  eq(PublishFormat.elapsedText(0), "0s")
  eq(PublishFormat.elapsedText(0.9), "0s")
  eq(PublishFormat.elapsedText(59.9), "59s")
  eq(PublishFormat.elapsedText(60), "1m 00s")
  eq(PublishFormat.elapsedText(120), "2m 00s")
  eq(PublishFormat.elapsedText(902), "15m 02s")
  eq(PublishFormat.elapsedText(3725), "62m 05s")
end)

-- PublishLog -----------------------------------------------------------------

local PublishLog = require "PublishLog"
local logFile = tempDir .. "/PublishAllPending.log"

local function resetLogFiles()
  allowMove = true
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

test("log: empty line is bare newline and non-strings are coerced", function()
  resetLogFiles()
  fakeNow = 7
  local log = PublishLog.create()
  log:write("")
  log:write(123)
  log:write(nil)
  local text = readFile(logFile)
  assert(text:find("\n\nT7  123\nT7  nil\n", 1, true), "unexpected log content: " .. text)
end)

test("log: runs append to the existing file", function()
  resetLogFiles()
  fakeNow = 1
  PublishLog.create():write("first")
  fakeNow = 2
  PublishLog.create():write("second")
  local content = readFile(logFile)
  assert(content:find("T1  first", 1, true))
  assert(content:find("T2  second", 1, true))
end)

test("log: exact 2 MiB boundary is not rotated, 2 MiB + 1 byte is rotated", function()
  resetLogFiles()
  local exact = assert(io.open(logFile, "wb"))
  exact:write(string.rep("a", 2 * 1024 * 1024))
  exact:close()

  PublishLog.create():write("still-same")
  eq(io.open(logFile .. ".1", "rb"), nil, "exact MAX_BYTES should not rotate")

  -- Now the file exceeds 2 MiB, so the next create() must rotate it.
  PublishLog.create():write("after-rotate")
  local backup = readFile(logFile .. ".1")
  assert(backup:find("still-same", 1, true), "previous content moved to .1")
  local current = readFile(logFile)
  assert(current:find("after-rotate", 1, true), "new run written to primary log")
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

test("log: failed rotation move falls back to truncating primary log", function()
  resetLogFiles()
  local file = assert(io.open(logFile, "wb"))
  file:write("OLD_BIG\n" .. string.rep("x", 2 * 1024 * 1024))
  file:close()

  allowMove = false
  PublishLog.create():write("truncated-ok")
  allowMove = true

  eq(io.open(logFile .. ".1", "rb"), nil, "no backup when move fails")
  local current = readFile(logFile)
  eq(current:find("OLD_BIG", 1, true), nil, "old content truncated")
  assert(current:find("truncated-ok", 1, true), "new run written")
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

-- Lightroom Classic strict sandbox & PublishAll.lua end-to-end ---------------

-- Mirrors Lightroom Classic's plug-in Lua sandbox:
--   * No `package`, `dofile`, `loadfile`, `loadstring`, `debug`, `setfenv`, `getfenv`, or `os`.
--   * Strict `_G` metatable (like AgStrict): reading or writing any undeclared global errors.
--   * `require` loads from PublishAll.lrplugin and caches per plug-in session.
local function createLrSandbox(opts)
  opts = opts or {}
  local messages = {}
  local bezels = {}
  local publishedNames = {}
  local prefsStore = opts.prefs or {}
  local progressDoneCount = 0
  local openDialogs = {}
  local now = 1000

  local function makeViewFactory()
    local factory = {}
    setmetatable(factory, {
      __index = function(_, widgetName)
        -- Called with colon syntax (f:row { ... }), so the spec is the 2nd arg.
        return function(_, spec)
          return { widget = widgetName, spec = spec }
        end
      end,
    })
    return factory
  end

  local sdk = {
    LrApplication = {
      activeCatalog = function()
        return {
          getPublishServices = function()
            if opts.servicesError then
              error(opts.servicesError)
            end
            return opts.services or {}
          end,
        }
      end,
    },
    LrBinding = {
      makePropertyTable = function()
        local observers = {}
        local data = {}
        local tbl = {}
        function tbl:addObserver(key, fn)
          observers[key] = observers[key] or {}
          observers[key][#observers[key] + 1] = fn
        end
        return setmetatable(tbl, {
          __index = data,
          __newindex = function(_, k, v)
            data[k] = v
            if observers[k] then
              for _, fn in ipairs(observers[k]) do
                fn()
              end
            end
          end,
        })
      end,
    },
    LrDate = {
      currentTime = function()
        return now
      end,
      timeToUserFormat = function(t)
        return "T" .. tostring(t)
      end,
    },
    LrDialogs = {
      message = function(title, body, style)
        messages[#messages + 1] = { title = title, body = body, style = style }
      end,
      showBezel = function(text, seconds)
        bezels[#bezels + 1] = { text = text, seconds = seconds }
      end,
      presentFloatingDialog = function(_, spec)
        local dialog = {
          spec = spec,
          closed = false,
          close = function()
            if spec.windowWillClose then
              spec.windowWillClose()
            end
          end,
        }
        openDialogs[#openDialogs + 1] = dialog
        if spec.onShow then
          spec.onShow(dialog)
        end
        if opts.autoCloseDialog ~= false then
          -- Close immediately when the run enters its wait loop unless a test
          -- wants to control window closing manually.
          dialog.autoClose = true
        end
      end,
    },
    LrFileUtils = fakes.LrFileUtils,
    LrFunctionContext = {
      postAsyncTaskWithContext = function(_, fn)
        local cleanups = {}
        local context = {
          addCleanupHandler = function(_, handler)
            cleanups[#cleanups + 1] = handler
          end,
        }
        local ok, err = pcall(fn, context)
        for i = #cleanups, 1, -1 do
          pcall(cleanups[i])
        end
        if not ok then
          error(err, 0)
        end
      end,
    },
    LrPathUtils = fakes.LrPathUtils,
    LrPrefs = {
      prefsForPlugin = function()
        return prefsStore
      end,
    },
    LrProgressScope = function()
      local canceled = false
      return {
        setCancelable = function() end,
        setCaption = function() end,
        setPortionComplete = function() end,
        isCanceled = function()
          if opts.isCanceled and opts.isCanceled(now) then
            canceled = true
          end
          return canceled
        end,
        done = function()
          progressDoneCount = progressDoneCount + 1
          if opts.onProgressDone then
            opts.onProgressDone()
          end
        end,
      }
    end,
    LrShell = {
      revealInShell = function() end,
    },
    LrTasks = {
      pcall = pcall,
      yield = function() end,
      sleep = function(seconds)
        now = now + (seconds or 0)
        if opts.onSleep then
          opts.onSleep(openDialogs, now)
        end
        for _, d in ipairs(openDialogs) do
          if d.autoClose and not d.closed then
            d.closed = true
            d.close()
          end
        end
      end,
    },
    LrView = {
      bind = function(key)
        return { bound = key }
      end,
      osFactory = makeViewFactory,
    },
  }

  local loaded = {}
  local env = {
    assert = assert,
    error = error,
    ipairs = ipairs,
    next = next,
    pairs = pairs,
    pcall = pcall,
    xpcall = xpcall,
    select = select,
    setmetatable = setmetatable,
    getmetatable = getmetatable,
    tonumber = tonumber,
    tostring = tostring,
    type = type,
    unpack = unpack,
    rawget = rawget,
    rawset = rawset,
    rawequal = rawequal,
    math = math,
    string = string,
    table = table,
    io = io,
    _PLUGIN = { id = "com.gschimmel.publishall" },
    import = function(name)
      local mod = sdk[name]
      if not mod then
        error("no fake Lightroom SDK module: " .. tostring(name), 2)
      end
      return mod
    end,
  }

  env.require = function(name)
    if loaded[name] ~= nil then
      return loaded[name]
    end
    local path = pluginDir .. "/" .. name .. ".lua"
    local chunk, err = loadfile(path)
    if not chunk then
      error("sandbox require failed for " .. tostring(name) .. ": " .. tostring(err), 2)
    end
    setfenv(chunk, env)
    local result = chunk()
    if result == nil then
      result = true
    end
    loaded[name] = result
    return result
  end

  env._G = env
  setmetatable(env, {
    __index = function(_, key)
      error("Lightroom sandbox: attempt to read undeclared global '" .. tostring(key) .. "'", 2)
    end,
    __newindex = function(_, key)
      error("Lightroom sandbox: attempt to write undeclared global '" .. tostring(key) .. "'", 2)
    end,
  })

  local function runScript(filename)
    local chunk, err = loadfile(pluginDir .. "/" .. filename)
    if not chunk then
      error("sandbox loadfile failed for " .. filename .. ": " .. tostring(err), 2)
    end
    setfenv(chunk, env)
    return chunk()
  end

  return {
    env = env,
    loaded = loaded,
    messages = messages,
    bezels = bezels,
    publishedNames = publishedNames,
    openDialogs = openDialogs,
    progressDoneCount = function() return progressDoneCount end,
    runScript = runScript,
  }
end

test("sandbox: strict environment rejects package and undeclared globals", function()
  local sb = createLrSandbox()
  local ok1, err1 = pcall(function()
    local chunk = assert(loadstring("return package.loaded"))
    setfenv(chunk, sb.env)
    return chunk()
  end)
  eq(ok1, false)
  assert(tostring(err1):find("package", 1, true), "expected package error, got: " .. tostring(err1))

  local ok2, err2 = pcall(function()
    local chunk = assert(loadstring("undeclaredGlobal = 1"))
    setfenv(chunk, sb.env)
    return chunk()
  end)
  eq(ok2, false)
  assert(tostring(err2):find("undeclaredGlobal", 1, true))
end)

test("sandbox: all plugin modules load and run with package=nil and strict _G", function()
  resetLogFiles()
  local sb = createLrSandbox()
  local info = sb.runScript("Info.lua")
  eq(info.LrToolkitIdentifier, "com.gschimmel.publishall")

  local lock = sb.env.require("PublishLock")
  local fmt = sb.env.require("PublishFormat")
  local status = sb.env.require("PublishStatus")
  local logMod = sb.env.require("PublishLog")

  local tok = assert(lock.acquire())
  eq(lock.release(tok), true)
  eq(fmt.elapsedText(65), "1m 05s")
  eq(status.describe(status.pendingCounts(collection({}, {}))), "nothing pending")
  logMod.create():write("sandbox ok")
end)

test("sandbox e2e: PublishAll.lua handles empty catalog and releases lock", function()
  resetLogFiles()
  local sb = createLrSandbox({ services = {} })
  sb.runScript("PublishAll.lua")

  eq(#sb.messages, 1)
  eq(sb.messages[1].body, "No published collections were found in this catalog.")
  eq(sb.env.require("PublishLock").isLocked(), false)
end)

test("sandbox e2e: PublishAll.lua rejects concurrent run without disturbing active lock", function()
  resetLogFiles()
  local sb = createLrSandbox({ services = {} })
  local lock = sb.env.require("PublishLock")
  local activeToken = assert(lock.acquire())

  sb.runScript("PublishAll.lua")

  eq(#sb.messages, 1)
  eq(sb.messages[1].body, "A publish run is already in progress.")
  eq(lock.isLocked(), true, "rejected run must not release the active lock")
  eq(lock.release(activeToken), true)
end)

test("sandbox e2e: PublishAll.lua discovers nested sets, skips clean, publishes pending", function()
  resetLogFiles()
  local published = {}
  local cleanCol = collection({ photo(1) }, {
    publishedPhoto { photo = photo(1), remoteId = "r1", publishCount = 1 },
  }, {
    name = "Clean",
    onPublish = function(done)
      published[#published + 1] = "Clean"
      done()
    end,
  })
  local pendingCol = collection({ photo(1), photo(2) }, {
    publishedPhoto { photo = photo(1), remoteId = "r1", publishCount = 1 },
  }, {
    name = "Pending",
    onPublish = function(done)
      published[#published + 1] = "Pending"
      done()
    end,
  })

  local service = {
    getName = function() return "NAS" end,
    getPluginId = function() return "com.example.nas" end,
    getChildCollections = function() return { cleanCol } end,
    getChildCollectionSets = function()
      return {
        {
          getName = function() return "2026" end,
          getChildCollections = function() return { pendingCol } end,
          getChildCollectionSets = function() return {} end,
        },
      }
    end,
  }

  local sb = createLrSandbox({ services = { service } })
  sb.runScript("PublishAll.lua")

  eq(#published, 1, "only pending collection should be published")
  eq(published[1], "Pending")
  eq(sb.progressDoneCount(), 1)
  eq(sb.env.require("PublishLock").isLocked(), false)

  local logText = readFile(logFile)
  assert(logText:find("found 2 published collection(s)", 1, true), "log records discovery count")
  assert(logText:find("NAS  >  2026 / Pending", 1, true), "log records nested collection path")
end)

test("sandbox e2e: cleanup handler releases lock when catalog walk throws", function()
  resetLogFiles()
  local sb = createLrSandbox({ servicesError = "catalog unavailable" })
  local ok, err = pcall(function()
    sb.runScript("PublishAll.lua")
  end)
  eq(ok, false)
  assert(tostring(err):find("catalog unavailable", 1, true))
  eq(sb.env.require("PublishLock").isLocked(), false, "cleanup handler must release lock on error")
end)

test("sandbox e2e: closing a finished window does not steal a second run's lock", function()
  resetLogFiles()
  local sb
  local triggeredSecondRun = false
  local secondRunLockedDuringFirstClose = nil

  local pendingCol = collection({ photo(1) }, {}, {
    name = "Album",
    onPublish = function(done)
      done()
    end,
  })
  local service = {
    getName = function() return "Svc" end,
    getPluginId = function() return "svc" end,
    getChildCollections = function() return { pendingCol } end,
    getChildCollectionSets = function() return {} end,
  }

  sb = createLrSandbox({
    services = { service },
    autoCloseDialog = false,
    onSleep = function(dialogs)
      if not triggeredSecondRun then
        triggeredSecondRun = true
        -- Simulate Run 2 acquiring the lock while Run 1's finished window is still open.
        local lock = sb.env.require("PublishLock")
        local run2Token = assert(lock.acquire(), "Run 2 should acquire lock once Run 1 finishes")
        -- Now close Run 1's window; its cleanup handler will run when Run 1 exits.
        dialogs[1].close()
        secondRunLockedDuringFirstClose = run2Token
      end
    end,
  })

  sb.runScript("PublishAll.lua")

  local lock = sb.env.require("PublishLock")
  assert(secondRunLockedDuringFirstClose ~= nil, "second run acquired token")
  eq(lock.isLocked(), true, "Run 1 cleanup must not release Run 2's lock")
  eq(lock.release(secondRunLockedDuringFirstClose), true)
  eq(lock.isLocked(), false)
end)

-- No-stacking scheduler tests ------------------------------------------------
--
-- A fake Lightroom publish queue: publishNow only enqueues a job, Lightroom
-- works on one job at a time as the fake clock advances, and maxDepth records
-- how many plug-in publishes were ever handed to Lightroom at once.

local function fakeLightroomQueue()
  local lr = { jobs = {}, maxDepth = 0, order = {} }

  function lr.publishNow(spec, done)
    lr.jobs[#lr.jobs + 1] = { spec = spec, done = done }
    lr.order[#lr.order + 1] = spec.name
    if #lr.jobs > lr.maxDepth then
      lr.maxDepth = #lr.jobs
    end
  end

  local function publishUpTo(spec, target)
    while spec.publishedCount < target do
      spec.publishedCount = spec.publishedCount + 1
      local p = spec.members[spec.publishedCount]
      spec.records[#spec.records + 1] = publishedPhoto { photo = p, remoteId = "r" .. p.localIdentifier, publishCount = 1 }
    end
  end

  function lr.tick(now)
    local job = lr.jobs[1]
    if not job then
      return
    end
    local spec = job.spec
    job.startedAt = job.startedAt or now
    if spec.hang then
      return
    end
    local frac = 1
    if spec.duration > 0 then
      frac = math.min(1, (now - job.startedAt) / spec.duration)
    end
    if spec.incremental ~= false then
      local todo = #spec.members - spec.initialPublished
      publishUpTo(spec, spec.initialPublished + math.floor(todo * frac))
    end
    if frac >= 1 then
      publishUpTo(spec, #spec.members)
      table.remove(lr.jobs, 1)
      if spec.callback ~= false then
        job.done()
      end
    end
  end

  return lr
end

local function lrCollection(lr, name, memberCount, alreadyPublished, spec)
  local members = {}
  for n = 1, memberCount do
    members[n] = photo(n)
  end
  local records = {}
  spec.name = name
  spec.members = members
  spec.records = records
  spec.publishedCount = 0
  spec.initialPublished = alreadyPublished
  for n = 1, alreadyPublished do
    records[n] = publishedPhoto { photo = members[n], remoteId = "r" .. n, publishCount = 1 }
  end
  spec.publishedCount = alreadyPublished
  return collection(members, records, {
    name = spec.photosError and nil or name,
    photosError = spec.photosError,
    onPublish = function(done)
      lr.publishNow(spec, done)
    end,
  })
end

local function oneService(collections)
  return {
    getName = function() return "Svc" end,
    getPluginId = function() return "svc" end,
    getChildCollections = function() return collections end,
    getChildCollectionSets = function() return {} end,
  }
end

local function findButton(node, boundKey)
  if type(node) ~= "table" then
    return nil
  end
  if node.widget == "push_button" and type(node.spec) == "table"
    and type(node.spec.title) == "table" and node.spec.title.bound == boundKey then
    return node
  end
  local children = node.spec or node
  if type(children) == "table" then
    for _, child in ipairs(children) do
      local found = findButton(child, boundKey)
      if found then
        return found
      end
    end
  end
  return nil
end

local function runWithLightroom(lr, collections, opts)
  opts = opts or {}
  local startedAt = nil
  local sb
  sb = createLrSandbox({
    services = { oneService(collections) },
    prefs = opts.prefs,
    isCanceled = opts.isCanceled,
    onSleep = function(dialogs, now)
      startedAt = startedAt or now
      assert(now - startedAt < 6 * 3600, "runaway run: fake clock passed 6 hours")
      lr.tick(now)
      if opts.onTick then
        opts.onTick(now - startedAt, dialogs)
      end
    end,
  })
  sb.runScript("PublishAll.lua")
  return sb
end

test("no-stack: >20k photo collection waits for Lightroom, then the next one starts", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  local big = lrCollection(lr, "Big", 22700, 18000, { duration = 600 })
  local small = lrCollection(lr, "Small", 50, 0, { duration = 30 })
  runWithLightroom(lr, { big, small })

  eq(lr.maxDepth, 1, "never more than one publish handed to Lightroom")
  eq(#lr.order, 2)
  eq(lr.order[1], "Big")
  eq(lr.order[2], "Small")
  local logText = readFile(logFile)
  assert(logText:find("done     Svc  >  Big in 10m", 1, true), "big collection finished after its real 10 minutes")
  assert(not logText:find("STALLED", 1, true), "no timeout-based move-on")
  assert(not logText:find("WAITING", 1, true), "steady progress is not flagged")
  assert(logText:find("Finished. Published 2 of 2", 1, true))
end)

test("no-stack: no visible progress past the stall limit is flagged but never moved on", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  -- Catalog only updated at the very end (like a service that commits once).
  local slow = lrCollection(lr, "Slow", 400, 0, { duration = 40 * 60, incremental = false })
  local next1 = lrCollection(lr, "Next", 10, 0, { duration = 10 })
  local startsBeforeSlowDone = nil
  runWithLightroom(lr, { slow, next1 }, {
    prefs = { stallMinutes = 15 },
    onTick = function(elapsed)
      if elapsed > 39 * 60 and startsBeforeSlowDone == nil then
        startsBeforeSlowDone = #lr.order
      end
    end,
  })

  eq(startsBeforeSlowDone, 1, "next collection not started while Slow is still publishing")
  eq(lr.maxDepth, 1)
  eq(lr.order[2], "Next")
  local logText = readFile(logFile)
  local _, warnings = logText:gsub("WAITING  Svc  >  Slow", "")
  eq(warnings, 1, "one no-progress warning")
  assert(logText:find("done     Svc  >  Slow in 40m", 1, true))
  assert(logText:find("Published 2 of 2", 1, true))
end)

test("no-stack: 'no limit' and unreadable status still wait for the callback", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  local unknown = lrCollection(lr, "Unknown", 30000, 0, { duration = 25 * 60, photosError = "status boom" })
  local after = lrCollection(lr, "After", 5, 0, { duration = 5 })
  runWithLightroom(lr, { unknown, after }, { prefs = { stallMinutes = 0 } })

  eq(lr.maxDepth, 1)
  eq(#lr.order, 2)
  local logText = readFile(logFile)
  assert(not logText:find("STALLED", 1, true))
  assert(logText:find("done     Svc  >  After", 1, true))
end)

test("no-stack: publish that never calls back is done once nothing is pending", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  local silent = lrCollection(lr, "Silent", 100, 0, { duration = 90, callback = false })
  local next1 = lrCollection(lr, "Next", 10, 0, { duration = 10 })
  runWithLightroom(lr, { silent, next1 })

  eq(lr.maxDepth, 1)
  eq(lr.order[2], "Next")
  local logText = readFile(logFile)
  assert(logText:find("Silent in .- %(nothing left pending; Lightroom never called back%)"), "silent publish settled by pending count")
  assert(logText:find("Published 2 of 2", 1, true))
end)

test("no-stack: Skip waits for Lightroom; only a second press forces the next publish", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  local stuck = lrCollection(lr, "Stuck", 20, 0, { hang = true })
  local next1 = lrCollection(lr, "Next", 10, 0, { duration = 10 })
  local skipButton = nil
  local orderAfterFirstSkip = nil
  runWithLightroom(lr, { stuck, next1 }, {
    onTick = function(elapsed, dialogs)
      skipButton = skipButton or findButton(dialogs[1].spec.contents, "skipTitle")
      if elapsed >= 60 and elapsed < 60.25 then
        skipButton.spec.action()
      elseif elapsed >= 600 and elapsed < 600.25 then
        orderAfterFirstSkip = #lr.order
        skipButton.spec.action()
      end
    end,
  })

  eq(orderAfterFirstSkip, 1, "first Skip must not start another publish")
  eq(lr.order[2], "Next", "second press forces the next one")
  local logText = readFile(logFile)
  assert(logText:find("skip     Svc  >  Stuck", 1, true))
  assert(logText:find("FORCED   Svc  >  Stuck", 1, true))
end)

test("no-stack: Skip then Lightroom-side cancel continues without stacking", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  local stuckSpec = { hang = true }
  local stuck = lrCollection(lr, "Stuck", 20, 0, stuckSpec)
  local next1 = lrCollection(lr, "Next", 10, 0, { duration = 10 })
  local skipButton = nil
  runWithLightroom(lr, { stuck, next1 }, {
    onTick = function(elapsed, dialogs)
      skipButton = skipButton or findButton(dialogs[1].spec.contents, "skipTitle")
      if elapsed >= 60 and elapsed < 60.25 then
        skipButton.spec.action()
      elseif elapsed >= 300 and elapsed < 300.25 then
        -- User cancels the publish in Lightroom's activity area.
        local job = table.remove(lr.jobs, 1)
        job.done()
      end
    end,
  })

  eq(lr.maxDepth, 1)
  eq(lr.order[2], "Next")
  local logText = readFile(logFile)
  assert(not logText:find("FORCED", 1, true))
  assert(logText:find("PARTIAL  Svc  >  Stuck", 1, true), "cancelled publish shows as incomplete")
end)

test("no-stack: cancelling the run never starts another publish", function()
  resetLogFiles()
  local lr = fakeLightroomQueue()
  local stuck = lrCollection(lr, "Stuck", 20, 0, { hang = true })
  local next1 = lrCollection(lr, "Next", 10, 0, { duration = 10 })
  local t0 = nil
  runWithLightroom(lr, { stuck, next1 }, {
    isCanceled = function(now)
      t0 = t0 or now
      return now - t0 > 45 * 60
    end,
  })

  eq(#lr.order, 1)
  local logText = readFile(logFile)
  assert(logText:find("cancel   Svc  >  Stuck", 1, true))
  assert(logText:find("Cancelled. Published 0 of 2", 1, true))
end)

-- Info.lua & plugin file syntax ----------------------------------------------

test("info: manifest declares the menu item and an existing script", function()
  local info = dofile(pluginDir .. "/Info.lua")
  eq(info.LrToolkitIdentifier, "com.gschimmel.publishall")
  eq(info.LrPluginName, "Publish All Pending")
  assert(info.LrSdkMinimumVersion <= info.LrSdkVersion, "minimum SDK <= target SDK")
  local item = info.LrLibraryMenuItems[1]
  assert(item and item.title ~= "", "menu item present")
  assert(io.open(pluginDir .. "/" .. item.file, "rb"), "menu script exists")
  assert(type(info.VERSION.major) == "number", "numeric version")
end)

test("plugin: every lua file in PublishAll.lrplugin compiles cleanly", function()
  local files = {
    "Info.lua",
    "PublishAll.lua",
    "PublishFormat.lua",
    "PublishLock.lua",
    "PublishLog.lua",
    "PublishStatus.lua",
  }
  for _, name in ipairs(files) do
    local chunk, err = loadfile(pluginDir .. "/" .. name)
    assert(chunk ~= nil, name .. " failed to compile: " .. tostring(err))
  end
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
