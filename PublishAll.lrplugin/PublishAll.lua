--[[
  Publish All Pending Collections

  Opens a floating window listing every published collection across all
  publish services, checks what is pending in each one, and publishes the
  collections that have work. Only one publishNow runs at a time; the next
  collection is not started until Lightroom's completion callback fires
  until Lightroom's completion callback fires (Skip / Cancel wait for that
  callback too, with a last-resort abandon timer). Discovery can optionally
  keep scanning while a publish runs (off by default).

  Lightroom only uploads what it already considers pending (new / modified /
  to-remove); nothing is marked for republish here.

  The run is driven from a background task and reported through Lightroom's
  own progress area as well as the window, so closing the window does not
  stop it. A failed publishNow is recorded and the run continues with the
  next collection.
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
-- Hour-long Hard Drive exports are normal; do not time them out by default.
-- Pending counts often do not drop until the whole publish finishes, so
-- "no progress" probes are only shown in the UI — they never abandon a run.
local DEFAULT_STALL_MINUTES = 0
local DEFAULT_PAUSE_BETWEEN_SECONDS = 0
-- Scanning the catalog while an export is rendering fights for CPU/disk.
-- Off by default so a publish run stays lighter on the machine.
local DEFAULT_SCAN_WHILE_PUBLISHING = false

-- After Skip / Cancel we still wait for Lightroom's done callback so the next
-- publishNow does not overlap. If that callback never arrives, abandon after
-- this many seconds so a hung service cannot block the whole run forever.
local ABANDON_AFTER_SECONDS = 180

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
    },

    f:row {
      fill_horizontal = 1,
      spacing = f:control_spacing(),
      f:static_text { title = "Give up after" },
      f:popup_menu {
        value = bind("stallMinutes"),
        width_in_chars = 14,
        items = {
          { title = "no limit", value = 0 },
          { title = "30 minutes", value = 30 },
          { title = "1 hour", value = 60 },
          { title = "2 hours", value = 120 },
          { title = "4 hours", value = 240 },
          { title = "8 hours", value = 480 },
        },
      },
      f:static_text { title = "Pause between collections" },
      f:popup_menu {
        value = bind("pauseBetweenSeconds"),
        width_in_chars = 12,
        items = {
          { title = "none", value = 0 },
          { title = "5 seconds", value = 5 },
          { title = "15 seconds", value = 15 },
          { title = "30 seconds", value = 30 },
          { title = "60 seconds", value = 60 },
        },
      },
      f:checkbox {
        title = "Scan while publishing",
        value = bind("scanWhilePublishing"),
      },
    },

    f:static_text {
      title = bind("footer"),
      fill_horizontal = 1,
      truncation = "middle",
    },
  }
end

-- Discovers pending collections and publishes them one at a time. Never
-- starts the next publishNow until Lightroom finishes the current one.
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
    setProp("detail_" .. i, "scanning photos…")
    progress:setCaption(string.format("Checking %d of %d", i, #targets))
    updateProgressUi()
    LrTasks.yield()

    local function countProgress(phase, done, total)
      if total and total > 0 then
        local labels = {
          members = "members",
          published = "publication records",
          ["members-new"] = "new vs published",
        }
        setProp("detail_" .. i, string.format(
          "checking… %s %d/%d",
          labels[phase] or phase,
          done,
          total
        ))
      else
        setProp("detail_" .. i, "checking…")
      end
    end

    local counts = PublishStatus.pendingCounts(target.collection, countProgress)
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

    -- Optional wall-clock ceiling for the whole publish (0 = wait forever for
    -- Lightroom's callback). Not based on pending-count "progress" — many
    -- services only update those records when the export finishes.
    local stallSeconds = (tonumber(props.stallMinutes) or 0) * 60
    -- Pending counts usually do not drop until publishNow finishes; re-walking
    -- the catalog during export is expensive and can freeze the status UI.
    local pendingAtStart = entry.counts and entry.counts.total or nil

    current = {
      entry = entry,
      startedAt = startedAt,
      publishState = publishState,
      pendingAtStart = pendingAtStart,
      stallSeconds = stallSeconds,
      timeLimitWarned = false,
      pendingOutcome = nil,
      abandonAfter = nil,
    }
    return true
  end

  local function pauseBetweenCollections()
    local seconds = tonumber(props.pauseBetweenSeconds) or 0
    if seconds <= 0 or stopping() or progress:isCanceled() then
      return
    end
    local untilAt = LrDate.currentTime() + seconds
    while LrDate.currentTime() < untilAt do
      if stopping() or progress:isCanceled() then
        return
      end
      local left = math.ceil(untilAt - LrDate.currentTime())
      setProp("headline", string.format("Pausing %ds before next collection…", left))
      setProp("footer", "Letting the machine catch up before the next publish.")
      LrTasks.sleep(POLL_SECONDS)
    end
    setProp("footer", "Closing this window does not stop the run. Log: " .. log.path)
  end

  -- Only one publishNow may be in flight. Skip / cancel set pendingOutcome
  -- but we still wait for Lightroom's completion callback (then abandon only
  -- after ABANDON_AFTER_SECONDS). Optional wall-clock limit is UI-only. A
  -- successful done callback always counts as done (or incomplete).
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
      if current.pendingOutcome == "skipped" or current.pendingOutcome == "cancelled" then
        outcome = current.pendingOutcome
      elseif progress:isCanceled() then
        outcome = "cancelled"
      else
        -- Successful callback wins over an earlier wall-clock warning.
        outcome = "done"
      end
    elseif progress:isCanceled() then
      if current.pendingOutcome ~= "cancelled" then
        current.pendingOutcome = "cancelled"
        current.abandonAfter = now + ABANDON_AFTER_SECONDS
        setProp("detail_" .. i, "cancelled; waiting for Lightroom to finish…")
        log:write("cancel   waiting for Lightroom callback on " .. target.label)
      elseif current.abandonAfter and now > current.abandonAfter then
        outcome = "cancelled"
        log:write("cancel   abandoned wait for " .. target.label)
      end
    elseif props.skipRequested and current.pendingOutcome ~= "skipped" and current.pendingOutcome ~= "cancelled" then
      current.pendingOutcome = "skipped"
      current.abandonAfter = now + ABANDON_AFTER_SECONDS
      setProp("detail_" .. i, "skip requested; waiting for Lightroom to finish…")
      setProp("footer", "Waiting for the current export to finish before starting the next.")
      log:write("skip     waiting for Lightroom callback on " .. target.label)
    elseif current.pendingOutcome then
      setProp("detail_" .. i, string.format(
        "waiting for Lightroom to finish… %s",
        elapsedText(now - current.startedAt)
      ))
      if current.abandonAfter and now > current.abandonAfter then
        outcome = current.pendingOutcome
        log:write(string.format(
          "ABANDON  %s -- Lightroom never signalled done; moving on (a leftover export may still be running)",
          target.label
        ))
      end
    else
      local detail = "publishing... " .. elapsedText(now - current.startedAt)
      if current.pendingAtStart then
        detail = detail .. "  (" .. current.pendingAtStart .. " pending at start)"
      end
      setProp("detail_" .. i, detail)

      -- Optional wall-clock warning only (no auto-abandon). Pending-count
      -- stagnation is not used — slow exports often show no count change for hours.
      if current.stallSeconds > 0 and not current.timeLimitWarned
          and (now - current.startedAt) > current.stallSeconds then
        current.timeLimitWarned = true
        setProp("detail_" .. i, "time limit reached; waiting for Lightroom to finish…")
        setProp("footer", "Time limit reached; still waiting for Lightroom. Skip to move on.")
        log:write(string.format(
          "limit    wall-clock limit reached on %s after %s; still waiting for callback",
          target.label, elapsedText(now - current.startedAt)
        ))
      end
    end

    if outcome then
      settleOutcome(entry, outcome, current.startedAt)
      current = nil
      if outcome ~= "cancelled" and not stopping() and not progress:isCanceled() then
        pauseBetweenCollections()
      end
    end
  end

  refreshCounters()
  updateProgressUi()

  -- Sequential publish (never more than one publishNow in flight). Discovery
  -- can optionally keep scanning while a publish runs; off by default so
  -- rendering does not compete with catalog walks.
  local function maybeStartPublish()
    if not current and #queue > 0 and not stopping() then
      startPublish()
      updateProgressUi()
    end
  end

  while true do
    maybeStartPublish()

    -- Poll before catalog discovery so a long pendingCounts walk cannot hide
    -- elapsed time, skip/cancel handling, or the abandon timer.
    if current then
      pollPublish()
      updateProgressUi()
    end

    local scanWhilePublishing = props.scanWhilePublishing == true
    if not discoveryDone and not stopping() then
      if not current then
        -- Scan up-to-date collections until the first pending one is found, or
        -- finish the list. When a pending collection appears, publish it before
        -- scanning more unless scanWhilePublishing is enabled.
        while not discoveryDone and #queue == 0 and not stopping() do
          discoverOne()
          updateProgressUi()
          LrTasks.yield()
          maybeStartPublish()
        end
      elseif scanWhilePublishing then
        discoverOne()
        updateProgressUi()
      end
    elseif stopping() and not discoveryDone then
      discoveryDone = true
    end

    maybeStartPublish()

    if current then
      LrTasks.sleep(POLL_SECONDS)
    elseif discoveryDone and #queue == 0 then
      break
    elseif stopping() then
      break
    else
      -- More catalog to scan after a publish finished (queue drained, discovery
      -- not done). Do not scan ahead when pending work is already queued and
      -- scanWhilePublishing is off — startPublish runs above on the next lines.
      if not discoveryDone and (scanWhilePublishing or #queue == 0) then
        discoverOne()
        updateProgressUi()
        LrTasks.yield()
        maybeStartPublish()
      else
        LrTasks.yield()
      end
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
  -- Older builds used short "no pending-count change" timeouts (5 / 15 min) that
  -- false-triggered on hour-long exports. Promote those to no limit once.
  local stallPref = prefs.stallMinutes
  if stallPref == nil then
    stallPref = DEFAULT_STALL_MINUTES
  elseif stallPref == 5 or stallPref == 15 then
    stallPref = 0
    prefs.stallMinutes = 0
  end
  props.stallMinutes = stallPref
  props.pauseBetweenSeconds = prefs.pauseBetweenSeconds or DEFAULT_PAUSE_BETWEEN_SECONDS
  if prefs.scanWhilePublishing == nil then
    props.scanWhilePublishing = DEFAULT_SCAN_WHILE_PUBLISHING
  else
    props.scanWhilePublishing = prefs.scanWhilePublishing and true or false
  end

  props:addObserver("stallMinutes", function()
    prefs.stallMinutes = props.stallMinutes
  end)
  props:addObserver("pauseBetweenSeconds", function()
    prefs.pauseBetweenSeconds = props.pauseBetweenSeconds
  end)
  props:addObserver("scanWhilePublishing", function()
    prefs.scanWhilePublishing = props.scanWhilePublishing and true or false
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
