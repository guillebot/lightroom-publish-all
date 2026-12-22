--[[
  Text formatting for the status window.
]]

local PublishFormat = {}

PublishFormat.BAR_WIDTH = 30

function PublishFormat.progressBar(done, total)
  local fraction = 0
  if total and total > 0 then
    fraction = done / total
  end
  if fraction < 0 then
    fraction = 0
  elseif fraction > 1 then
    fraction = 1
  end

  local width = PublishFormat.BAR_WIDTH
  local filled = math.floor(fraction * width + 0.5)
  return string.format(
    "[%s%s]  %d%%  (%d/%d)",
    string.rep("=", filled),
    string.rep("-", width - filled),
    math.floor(fraction * 100 + 0.5),
    done,
    total or 0
  )
end

function PublishFormat.elapsedText(seconds)
  if seconds < 60 then
    return string.format("%ds", math.floor(seconds))
  end
  return string.format("%dm %02ds", math.floor(seconds / 60), math.floor(seconds % 60))
end

return PublishFormat
