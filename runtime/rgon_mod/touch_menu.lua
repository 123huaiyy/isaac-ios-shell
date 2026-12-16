-- touch_menu.lua -- Stardew-style direct tap & swipe support for Mod Config Menu / Dead Sea Scrolls.
local T = ...
local B = T and T.B
if not B or not B.set_menu_open or not B.pop_canvas_tap then return end

local rawget, type, pcall = rawget, type, pcall
local last_open = false
local err_logged = false

local VK_LEFT   = 0x25
local VK_UP     = 0x26
local VK_RIGHT  = 0x27
local VK_DOWN   = 0x28
local VK_RETURN = 0x0D
local VK_ESCAPE = 0x1B

local function pulse_many(vk, count)
  if count <= 0 then return end
  if count > 8 then count = 8 end
  if B.schedule_steps then
    B.schedule_steps(vk, count)
  elseif B.pulse_key then
    B.pulse_key(vk)
  end
end

local function is_mcm_open()
  local mcm = rawget(_G, "ModConfigMenu")
  if type(mcm) ~= "table" then return false, nil end
  if mcm.IsVisible == true or mcm.Visible == true or mcm.MenuOpen == true then
    return true, mcm
  end
  return false, nil
end

local function is_dss_open()
  local dss = rawget(_G, "DeadSeaScrollsMenu")
  if type(dss) ~= "table" then return false, nil end
  if type(dss.IsOpen) == "function" then
    local ok, res = pcall(dss.IsOpen)
    if ok and res == true then return true, dss end
  end
  if dss.OpenedMenu ~= nil or dss.Open == true then
    return true, dss
  end
  return false, nil
end

local function handle_mcm_tap(mcm, nx, ny)
  local sw = Isaac.GetScreenWidth()
  local sh = Isaac.GetScreenHeight()
  if not sw or sw <= 0 then sw = 480 end
  if not sh or sh <= 0 then sh = 270 end
  local dx = nx * sw - sw * 0.5
  local dy = ny * sh - sh * 0.5

  -- Outside the centered MCM notepad -> close/back (Esc)
  if dx < -225 or dx > 225 or dy < -122 or dy > 122 then
    B.pulse_key(VK_ESCAPE)
    return
  end

  -- Top category tab strip: left/right cycles categories or toggles tabs
  if dy <= -76 then
    if dx < -150 and dy < -92 then
      B.pulse_key(VK_ESCAPE)
    elseif dx < 0 then
      B.pulse_key(VK_LEFT)
    else
      B.pulse_key(VK_RIGHT)
    end
    return
  end

  -- Left column (category / subcategory pane or quick decrease/back)
  if dx < -90 then
    if dx < -165 and dy > 85 then
      B.pulse_key(VK_ESCAPE)
    elseif dy < -10 then
      B.pulse_key(VK_UP)
    elseif dy > 35 then
      B.pulse_key(VK_DOWN)
    else
      B.pulse_key(VK_RETURN)
    end
    return
  end

  -- Option list / right pane: intuitive tap zones for navigate / left-right adjust / toggle
  local curIdx = (type(mcm) == "table" and type(mcm.OptionIndex) == "number") and mcm.OptionIndex or nil
  if curIdx and type(mcm.MenuData) == "table" then
    local catIdx = type(mcm.CategoryIndex) == "number" and mcm.CategoryIndex or nil
    local subIdx = type(mcm.SubcategoryIndex) == "number" and mcm.SubcategoryIndex or 1
    local cat = catIdx and mcm.MenuData[catIdx] or nil
    local subs = cat and cat.Subcategories or nil
    local sub = subs and subs[subIdx] or nil
    local opts = (sub and sub.Options) or (cat and cat.Options) or nil
    if type(opts) == "table" and #opts > 0 and dy >= -68 and dy <= 96 then
      local approxRow = math.floor((dy + 64) / 22) + 1
      if approxRow < 1 then approxRow = 1 end
      if approxRow > #opts then approxRow = #opts end
      if approxRow == curIdx then
        if dx < 20 then B.pulse_key(VK_LEFT)
        elseif dx > 95 then B.pulse_key(VK_RIGHT)
        else B.pulse_key(VK_RETURN) end
        return
      else
        local diff = approxRow - curIdx
        pulse_many(diff > 0 and VK_DOWN or VK_UP, math.abs(diff))
        return
      end
    end
  end

  -- Fallback Stardew-style directional zone click inside option pane
  if dy < -28 then
    B.pulse_key(VK_UP)
  elseif dy > 42 then
    B.pulse_key(VK_DOWN)
  elseif dx < 10 then
    B.pulse_key(VK_LEFT)
  elseif dx > 95 then
    B.pulse_key(VK_RIGHT)
  else
    B.pulse_key(VK_RETURN)
  end
end

local function handle_dss_tap(nx, ny)
  local sw = Isaac.GetScreenWidth()
  local sh = Isaac.GetScreenHeight()
  if not sw or sw <= 0 then sw = 480 end
  if not sh or sh <= 0 then sh = 270 end
  local dx = nx * sw - sw * 0.5
  local dy = ny * sh - sh * 0.5

  if dx < -215 or dx > 215 or dy < -118 or dy > 118 then
    B.pulse_key(VK_ESCAPE)
  elseif dy < -30 then
    B.pulse_key(VK_UP)
  elseif dy > 40 then
    B.pulse_key(VK_DOWN)
  elseif dx < -45 then
    B.pulse_key(VK_LEFT)
  elseif dx > 45 then
    B.pulse_key(VK_RIGHT)
  else
    B.pulse_key(VK_RETURN)
  end
end

local function touch_tick()
  local mcmOpen, mcm = is_mcm_open()
  local dssOpen = false
  if not mcmOpen then dssOpen = is_dss_open() end
  local open = mcmOpen or dssOpen
  if open ~= last_open then
    last_open = open
    B.set_menu_open(open)
    if not open then B.pop_canvas_tap() end
  else
    if open then B.set_menu_open(true) end
  end

  if open then
    local nx, ny = B.pop_canvas_tap()
    if nx ~= nil and ny ~= nil then
      if mcmOpen then
        handle_mcm_tap(mcm, nx, ny)
      else
        handle_dss_tap(nx, ny)
      end
    end
  end
end

if T.engine_callback and ModCallbacks and ModCallbacks.MC_POST_RENDER then
  local id = ModCallbacks.MC_POST_RENDER
  local prev = T.engine_callback[id]
  T.engine_callback[id] = function(run, cb_id, param, ...)
    local ok, err = pcall(touch_tick)
    if not ok and not err_logged then
      err_logged = true
      B.log("touch_menu error: " .. tostring(err))
    end
    if prev then return prev(run, cb_id, param, ...) end
    return run(cb_id, param, ...)
  end
  B.log("touch_menu.lua: armed MCM/DSS direct screen tap controller")
end
