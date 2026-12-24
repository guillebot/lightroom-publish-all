--[[
  In-process run lock for Publish All Pending.

  Lightroom Classic's Lua sandbox strips the standard `package` global and
  enforces strict global access on `_G`, so a lock cannot live in
  `package.loaded` or an undeclared global. Modules loaded through `require`
  are cached per plug-in session, so storing the lock state in a module table
  persists across menu invocations without touching `package` or `_G`.
]]

local PublishLock = {}

local activeToken = nil

function PublishLock.isLocked()
  return activeToken ~= nil
end

function PublishLock.acquire()
  if activeToken ~= nil then
    return nil
  end
  local token = {}
  activeToken = token
  return token
end

function PublishLock.release(token)
  if activeToken == nil then
    return false
  end
  if token ~= nil and token ~= activeToken then
    return false
  end
  activeToken = nil
  return true
end

return PublishLock
