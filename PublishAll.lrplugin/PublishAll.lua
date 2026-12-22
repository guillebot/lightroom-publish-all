--[[
  Publish All Pending Collections

  Opens a floating window listing every published collection across all
  publish services, checks what is pending in each one, and publishes the
  collections that have work. Publishing starts as soon as the first
  collection with pending items is found; discovery of the rest continues
  while that publish runs. Collections with nothing pending are skipped.

  Lightroom only uploads what it already considers pending (new / modified /
  to-remove); nothing is marked for republish here.

  The run is driven from a background task and reported through Lightroom's
  own progress area as well as the window, so closing the window does not
  stop it. A publish service that hangs or raises its own error dialog is
  skipped after a timeout instead of stalling the whole run.
]]

local LrApplication = import "LrApplication"
local LrBinding = import "LrBinding"
local LrDate = import "LrDate"
local LrDialogs = import "LrDialogs"
local LrFunctionContext = import "LrFunctionContext"
local LrPrefs = import "LrPrefs"
local LrProgressScope = import "LrProgressScope"
local LrShell = import "LrShell"
local LrTasks = import "LrTasks"
local LrView = import "LrView"

local PublishLog = require "PublishLog"
local PublishStatus = require "PublishStatus"

local bind = LrView.bind

local BAR_WIDTH = 30
local POLL_SECONDS = 0.25
local DEFAULT_STALL_MINUTES = 15
local RUN_LOCK_KEY = "PublishAll.running"

-- How often a publishing collection is re-counted to see whether it is still
-- making progress, and the collection size above which that probe is skipped
-- because walking the photo list is too expensive to repeat.
local LIVENESS_PROBE_SECONDS = 20
local LIVENESS_MAX_PHOTOS = 20000

-- If publishNow never invokes its completion callback and we cannot probe
-- pending counts (status was unreadable), give up after this many seconds
-- even when the stall popup is set to "no limit".
local CALLBACK_FALLBACK_SECONDS = 120

local function progressBar(done, total)
  local fraction = 0
  if total and total > 0 then
    fraction = done / total
  end
  if fraction < 0 then
    fraction = 0
  elseif fraction > 1 then
    fraction = 1
  end

  local filled = math.floor(fraction * BAR_WIDTH + 0.5)
  return string.format(
    "[%s%s]  %d%%  (%d/%d)",
    string.rep("=", filled),
    string.rep("-", BAR_WIDTH - filled),
    math.floor(fraction * 100 + 0.5),
    done,
    total or 0
  )
end

local function elapsedText(seconds)
  if seconds < 60 then
    return string.format("%ds", math.floor(seconds))
  end
  return string.format("%dm %02ds", math.floor(seconds / 60), math.floor(seconds % 60))
end

local function collectTargets()
  local targets = {}
  local catalog = LrApplication.activeCatalog()

  local function addCollection(collection, serviceName, path)
    targets[#targets + 1] = {
      collection = collection,
      label = serviceName .. "  >  " .. path,
    }
  end

  local function walkSet(set, serviceName, prefix)
    local setName = set:getName() or "(set)"
    local nested = prefix .. setName .. " / "
    for _, collection in ipairs(set:getChildCollections()) do
      addCollection(collection, serviceName, nested .. (collection:getName() or "(unnamed)"))
    end
    for _, childSet in ipairs(set:getChildCollectionSets()) do
      walkSet(childSet, serviceName, nested)
    end
  end

  for _, service in ipairs(catalog:getPublishServices()) do
    local serviceName = service:getName() or service:getPluginId() or "(service)"
    for _, collection in ipairs(service:getChildCollections()) do
      addCollection(collection, serviceName, collection:getName() or "(unnamed)")
    end
    for _, set in ipairs(service:getChildCollectionSets()) do
      walkSet(set, serviceName, "")
    end
  end

  return targets
end

local function buildContents(props, targets, state)
  local f = LrView.osFactory()

  local listArgs = {
    fill_horizontal = 1,
    spacing = 2,
  }
  for i, target in ipairs(targets) do
    listArgs[#listArgs + 1] = f:row {
      fill_horizontal = 1,
      spacing = f:label_spacing(),
      f:static_text {
        title = bind("status_" .. i),
        width_in_chars = 12,
      },
      f:static_text {
        title = target.label,
        fill_horizontal = 1,
        truncation = "middle",
      },
      f:static_text {
        title = bind("detail_" .. i),
        width_in_chars = 34,
        truncation = "tail",
      },
    }
  end

  return f:column {
    bind_to_object = props,
    fill_horizontal = 1,
    spacing = f:control_spacing(),

    f:static_text {
      title = bind("headline"),
      font = "<system/bold>",
      fill_horizontal = 1,
    },
    f:static_text {
      title = bind("bar"),
      fill_horizontal = 1,
    },
    f:static_text {
      title = bind("counters"),
      fill_horizontal = 1,
    },

    f:separator { fill_horizontal = 1 },

    f:scrolled_view {
      fill_horizontal = 1,
      width = 920,
      height = 360,
      horizontal_scroller = false,
      f:column(listArgs),
    },

    f:row {
      fill_horizontal = 1,
      spacing = f:control_spacing(),
      f:push_button {
        title = "Skip current",
        enabled = bind("running"),
        action = function()
          props.skipRequested = true
        end,
      },
      f:push_button {
        title = "Stop after current",
        enabled = bind("running"),
        action = function()
          props.stopRequested = true
          props.footer = "Stopping after the collection in progress."
        end,
      },
      f:push_button {
        title = "Close window",
        action = function()
          if state.closeDialog then
            state.closeDialog()
          end
        end,
      },
      f:push_button {
        title = "Reveal log",
        action = function()
          if state.logPath then
            LrShell.revealInShell(state.logPath)
          end
        end,
      },
      f:static_text { title = "Give up if nothing happens for" },
      f:popup_menu {
        value = bind("stallMinutes"),
        width_in_chars = 12,
        items = {
          { title = "no limit", value = 0 },
          { title = "5 minutes", value = 5 },
          { title = "15 minutes", value = 15 },
          { title = "30 minutes", value = 30 },
          { title = "60 minutes", value = 60 },
        },
      },
    },

    f:static_text {
      title = bind("footer"),
      fill_horizontal = 1,
      truncation = "middle",
    },
  }
end

-- Discovers pending collections and publishes them one at a time, starting
-- the first publish as soon as anything is queued (discovery keeps going).
local function runPublishPass(props, targets, state, progress, log)
  local function setProp(key, value)
    pcall(function()
      props[key] = value
    end)
  end

  local stats = {
    queued = 0,
    upToDate = 0,
    published = 0,
    incomplete = 0,
    skipped = 0,
    failed = 0,
  }

  local issues = {}
  local queue = {}
  local nextIndex = 1
  local checked = 0
  local discoveryDone = false
  local current = nil

  local function publishFinishedCount()
    return stats.published + stats.incomplete + stats.skipped + stats.failed
  end

  local function refreshCounters()
    local waiting = #queue
    if current then
      waiting = waiting + 1
    end
    local scanPart
    if discoveryDone then
      scanPart = string.format("Checked %d/%d", checked, #targets)
    else
      scanPart = string.format("Checking %d/%d", checked, #targets)
    end
    setProp("counters", string.format(
      "Published %d   Incomplete %d   Skipped %d   Failed %d      |      Pending %d   Up to date %d      |      %s",
      stats.published,
      stats.incomplete,
      stats.skipped,
      stats.failed,
      waiting,
      stats.upToDate,
      scanPart
    ))
  end

  local function stopping()
    return props.stopRequested == true or progress:isCanceled()
  end

  local function updateProgressUi()
    local total = #targets
    local finished = publishFinishedCount()

    if current then
      local label = current.entry.target.label
      if discoveryDone then
        setProp("headline", string.format(
          "Publishing %d of %d: %s",
          finished + 1,
          stats.queued,
          label
        ))
      else
        setProp("headline", string.format(
          "Publishing: %s  ·  Checking %d of %d",
          label, math.min(checked + 1, total), total
        ))
      end
      progress:setCaption("Publishing: " .. label)
    elseif not discoveryDone then
      setProp("headline", string.format("Checking %d of %d collections", math.min(nextIndex, total), total))
      progress:setCaption(string.format("Checking %d of %d", checked, total))
    end

    if discoveryDone and stats.queued > 0 then
      setProp("bar", progressBar(finished, stats.queued))
      progress:setPortionComplete(finished, stats.queued)
    else
      setProp("bar", progressBar(checked, total))
      progress:setPortionComplete(checked, total)
    end

    refreshCounters()
  end

  local function discoverOne()
    if discoveryDone or nextIndex > #targets then
      discoveryDone = true
      return false
    end
    if stopping() then
      discoveryDone = true
      return false
    end

    local i = nextIndex
    local target = targets[i]
    nextIndex = nextIndex + 1
    checked = checked + 1

    setProp("status_" .. i, "checking")
    if not current then
      progress:setCaption(string.format("Checking %d of %d", i, #targets))
    end

    local counts = PublishStatus.pendingCounts(target.collection)
    setProp("detail_" .. i, PublishStatus.describe(counts))

    if counts.unknown or counts.total > 0 then
      setProp("status_" .. i, "pending")
      stats.queued = stats.queued + 1
      queue[#queue + 1] = { index = i, target = target, counts = counts }
      if counts.unknown and counts.message then
        log:write(string.format(
          "queued   %s (%s: %s)",
          target.label, PublishStatus.describe(counts), counts.message
        ))
      else
        log:write(string.format("queued   %s (%s)", target.label, PublishStatus.describe(counts)))
      end
    else
      setProp("status_" .. i, "up to date")
      stats.upToDate = stats.upToDate + 1
    end

    if nextIndex > #targets then
      discoveryDone = true
    end
    return true
  end

  local function settleOutcome(entry, outcome, startedAt)
    local i = entry.index
    local target = entry.target
    local elapsed = LrDate.currentTime() - startedAt

    if outcome == "done" then
      local after = PublishStatus.pendingCounts(target.collection)
      if not after.unknown and after.total > 0 then
        stats.incomplete = stats.incomplete + 1
        issues[#issues + 1] = target.label .. " -- still " .. PublishStatus.describe(after)
        setProp("status_" .. i, "incomplete")
        setProp("detail_" .. i, "still " .. PublishStatus.describe(after))
        log:write(string.format(
          "PARTIAL  %s -- finished in %s but still %s (the publish service probably reported an error)",
          target.label, elapsedText(elapsed), PublishStatus.describe(after)
        ))
      else
        stats.published = stats.published + 1
        setProp("status_" .. i, "published")
        setProp("detail_" .. i, "done in " .. elapsedText(elapsed))
        log:write(string.format("done     %s in %s", target.label, elapsedText(elapsed)))
      end
    elseif outcome == "skipped" then
      stats.skipped = stats.skipped + 1
      issues[#issues + 1] = target.label .. " -- skipped by user"
      setProp("status_" .. i, "skipped")
      setProp("detail_" .. i, "skipped after " .. elapsedText(elapsed))
      log:write(string.format("skipped  %s after %s", target.label, elapsedText(elapsed)))
    elseif outcome == "stalled" then
      stats.skipped = stats.skipped + 1
      issues[#issues + 1] = target.label .. " -- stalled after " .. elapsedText(elapsed)
      setProp("status_" .. i, "stalled")
      setProp("detail_" .. i, "no progress; moved on after " .. elapsedText(elapsed))
      log:write(string.format(
        "STALLED  %s -- no progress for the configured limit, moved on after %s",
        target.label, elapsedText(elapsed)
      ))
    elseif outcome == "cancelled" then
      setProp("status_" .. i, "cancelled")
      setProp("detail_" .. i, "cancelled after " .. elapsedText(elapsed))
      log:write("cancel   " .. target.label)
    elseif outcome == "failed" then
      -- failure fields already set by startPublish
    end
  end

  local function startPublish()
    if current ~= nil or #queue == 0 or stopping() then
      return false
    end

    local entry = table.remove(queue, 1)
    local i = entry.index
    local target = entry.target

    setProp("skipRequested", false)
    setProp("status_" .. i, "publishing")
    log:write("publish  " .. target.label)

    local startedAt = LrDate.currentTime()
    local publishState = { done = false }

    -- publishNow (and many catalog APIs) may yield. Must use LrTasks.pcall,
    -- not Lua's bare pcall, or Lightroom aborts with "yielding is not allowed".
    local started, err = LrTasks.pcall(function()
      target.collection:publishNow(function()
        publishState.done = true
      end)
    end)

    if not started then
      stats.failed = stats.failed + 1
      issues[#issues + 1] = target.label .. " -- " .. tostring(err)
      setProp("status_" .. i, "FAILED")
      setProp("detail_" .. i, tostring(err))
      log:write("FAILED   " .. target.label .. " -- " .. tostring(err))
      return true
    end

    local canProbe = entry.counts ~= nil
      and not entry.counts.unknown
      and (entry.counts.memberCount or 0) <= LIVENESS_MAX_PHOTOS
    local remaining = entry.counts and entry.counts.total or nil

    current = {
      entry = entry,
      startedAt = startedAt,
      publishState = publishState,
      canProbe = canProbe,
      remaining = remaining,
      lastProgressAt = startedAt,
      nextProbeAt = startedAt + LIVENESS_PROBE_SECONDS,
    }
    return true
  end

  local function pollPublish()
    if not current then
      return
    end

    local entry = current.entry
    local i = entry.index
    local target = entry.target
    local now = LrDate.currentTime()
    local outcome = nil

    if current.publishState.done then
      outcome = "done"
    elseif progress:isCanceled() then
      outcome = "cancelled"
    elseif props.skipRequested then
      outcome = "skipped"
    else
      local detail = "publishing... " .. elapsedText(now - current.startedAt)

      if current.canProbe and now >= current.nextProbeAt then
        current.nextProbeAt = now + LIVENESS_PROBE_SECONDS
        local snapshot = PublishStatus.pendingCounts(target.collection)
        if not snapshot.unknown then
          if current.remaining == nil or snapshot.total < current.remaining then
            current.remaining = snapshot.total
            current.lastProgressAt = now
          end
        end
      end

      if current.remaining then
        detail = detail .. "  (" .. current.remaining .. " left)"
      end
      setProp("detail_" .. i, detail)

      local stallSeconds = (tonumber(props.stallMinutes) or 0) * 60
      if current.canProbe then
        if stallSeconds > 0 and (now - current.lastProgressAt) > stallSeconds then
          outcome = "stalled"
        end
      else
        local hardLimit = stallSeconds
        if hardLimit <= 0 or hardLimit > CALLBACK_FALLBACK_SECONDS then
          hardLimit = CALLBACK_FALLBACK_SECONDS
        end
        if (now - current.startedAt) > hardLimit then
          outcome = "stalled"
        end
      end
    end

    if outcome then
      settleOutcome(entry, outcome, current.startedAt)
      current = nil
    end
  end

  refreshCounters()
  updateProgressUi()

  -- Interleaved discovery + sequential publish: start the first publish as
  -- soon as anything is queued; keep scanning while a publish is in flight.
  while true do
    if not current and #queue > 0 and not stopping() then
      startPublish()
      updateProgressUi()
    end

    if not discoveryDone and not stopping() then
      if not current then
        while not discoveryDone and #queue == 0 and not stopping() do
          discoverOne()
          updateProgressUi()
          LrTasks.yield()
        end
      else
        discoverOne()
        updateProgressUi()
      end
    elseif stopping() and not discoveryDone then
      discoveryDone = true
    end

    if current then
      pollPublish()
      updateProgressUi()
      if current then
        LrTasks.sleep(POLL_SECONDS)
      end
    elseif discoveryDone and #queue == 0 then
      break
    elseif stopping() then
      break
    else
      LrTasks.yield()
    end
  end

  if stats.queued == 0 then
    local headline
    if stopping() then
      headline = "Stopped before publishing."
    else
      headline = string.format("Nothing to publish - checked %d collection(s).", #targets)
    end
    setProp("headline", headline)
    setProp("bar", progressBar(1, 1))
    setProp("footer", "")
    setProp("running", false)
    refreshCounters()
    return headline
  end

  setProp("bar", progressBar(publishFinishedCount(), stats.queued))
  setProp("running", false)

  local headline
  if progress:isCanceled() then
    headline = string.format("Cancelled. Published %d of %d queued collection(s).", stats.published, stats.queued)
  elseif props.stopRequested then
    headline = string.format("Stopped. Published %d of %d queued collection(s).", stats.published, stats.queued)
  else
    headline = string.format("Finished. Published %d of %d queued collection(s).", stats.published, stats.queued)
  end
  setProp("headline", headline)
  log:write(headline)

  if #issues > 0 then
    setProp("footer", string.format(
      "%d collection(s) need attention: %s", #issues, table.concat(issues, " | ")
    ))
  else
    setProp("footer", "No errors. Log: " .. log.path)
  end

  refreshCounters()
  return headline
end

-- postAsyncTaskWithContext starts a real async task that may yield, and
-- supplies a function context for property bindings / progress scopes.
LrFunctionContext.postAsyncTaskWithContext("PublishAllPending", function(context)
  if package.loaded[RUN_LOCK_KEY] then
    LrDialogs.message(
      "Publish All Pending",
      "A publish run is already in progress.",
      "info"
    )
    return
  end

  package.loaded[RUN_LOCK_KEY] = true
  context:addCleanupHandler(function()
    package.loaded[RUN_LOCK_KEY] = nil
  end)

  local targets = collectTargets()

  if #targets == 0 then
    LrDialogs.message(
      "Publish All Pending",
      "No published collections were found in this catalog.",
      "info"
    )
    return
  end

  local log = PublishLog.create()
  log:write(string.format("found %d published collection(s)", #targets))

  local prefs = LrPrefs.prefsForPlugin()
  local props = LrBinding.makePropertyTable(context)
  props.headline = string.format("Found %d published collection(s).", #targets)
  props.bar = progressBar(0, #targets)
  props.counters = ""
  props.footer = "Closing this window does not stop the run. Log: " .. log.path
  props.running = true
  props.stopRequested = false
  props.skipRequested = false
  props.stallMinutes = prefs.stallMinutes or DEFAULT_STALL_MINUTES

  props:addObserver("stallMinutes", function()
    prefs.stallMinutes = props.stallMinutes
  end)

  for i = 1, #targets do
    props["status_" .. i] = "waiting"
    props["detail_" .. i] = ""
  end

  local state = { closed = false, finished = false, logPath = log.path }
  local contents = buildContents(props, targets, state)

  -- Lightroom's progress area is the only part of this that survives the
  -- window being closed, and it carries the cancel control.
  local progress = LrProgressScope({
    title = "Publish All Pending",
    functionContext = context,
  })
  progress:setCancelable(true)

  -- Non-blocking so this task can keep yielding through the publish pass.
  LrDialogs.presentFloatingDialog(_PLUGIN, {
    title = "Publish All Pending",
    contents = contents,
    blockTask = false,
    save_frame = "publishAllWindowPosition",
    onShow = function(dialog)
      state.closeDialog = dialog.close
    end,
    windowWillClose = function()
      state.closed = true
    end,
  })

  -- Let the floating window paint before the first catalog walk.
  LrTasks.yield()

  -- Lua's bare pcall forbids yielding inside the protected call. The previous
  -- hang at "pending / 0%" after the first collection was exactly that:
  -- runPublishPass called LrTasks.yield() under pcall. LrTasks.pcall allows it.
  local ok, result = LrTasks.pcall(runPublishPass, props, targets, state, progress, log)

  if not ok then
    pcall(function()
      props.running = false
      props.headline = "Stopped by an unexpected error."
      props.footer = tostring(result)
    end)
    log:write("ERROR    " .. tostring(result))
    result = "Publish All Pending stopped: " .. tostring(result)
  end

  state.finished = true
  package.loaded[RUN_LOCK_KEY] = nil
  progress:done()

  if state.closed then
    LrDialogs.showBezel(tostring(result), 4)
  end

  -- Hold the function context open while the window is still visible so the
  -- bound UI keeps working after the run ends.
  while not state.closed do
    LrTasks.sleep(0.5)
  end
end)
