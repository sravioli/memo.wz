--- Minimal wezterm mock for testing outside WezTerm.
--- Loaded before test files through `helper` or package preloading.

-- Reuse the installed mock when another spec has already loaded it.
if package.loaded["wezterm"] then
  return package.loaded["wezterm"]
end

local M = {}

-- Keep emitted log calls available for assertions.
M._calls = {}

local function record(name)
  return function(...)
    table.insert(M._calls, { fn = name, args = { ... } })
  end
end

M.log_info = record "log_info"
M.log_warn = record "log_warn"
M.log_error = record "log_error"

-- warp.wz is a real sibling checkout; memo's atomic writes go through it.
-- selene: allow(incorrect_standard_library_use)
local sep = package.config:sub(1, 1)
package.path = "../warp.wz/plugin/?.lua;../warp.wz/plugin/?/init.lua;" .. package.path
M.target_triple = sep == "\\" and "x86_64-pc-windows-msvc" or "x86_64-unknown-linux-gnu"
M.home_dir = os.getenv "HOME" or os.getenv "USERPROFILE"
M.column_width = function(s)
  return utf8.len(s) or #s
end

-- wezterm.to_string fallback.
function M.to_string(v)
  return tostring(v)
end

-- wezterm.serde stub
M.serde = {
  json_encode = function(value)
    -- Minimal JSON encoder for flat tables
    if type(value) == "string" then
      return '"' .. value:gsub('"', '\\"') .. '"'
    end
    if type(value) == "number" then
      -- Like wezterm.serde: JSON has no NaN or infinity.
      if value ~= value or value == math.huge or value == -math.huge then
        error("number " .. tostring(value) .. " cannot be represented in json")
      end
      return tostring(value)
    end
    if type(value) == "boolean" then
      return tostring(value)
    end
    if type(value) == "nil" then
      return "null"
    end
    if type(value) == "table" then
      local parts = {}
      for k, v in pairs(value) do
        local kk = '"' .. tostring(k) .. '"'
        local vv = M.serde.json_encode(v)
        parts[#parts + 1] = kk .. ":" .. vv
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
    return tostring(value)
  end,
  json_decode = function(text)
    return M._json_decode(text)
  end,
}

---Small strict JSON decoder: raises on invalid input, like wezterm.serde.
---@param text string
---@return any
function M._json_decode(text)
  local pos = 1
  local function fail(what)
    error(("invalid JSON at %d: %s"):format(pos, what))
  end
  local function skip()
    pos = text:find("[^ \t\r\n]", pos) or #text + 1
  end
  local escapes =
    { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
  local function str()
    local out = {}
    pos = pos + 1
    while true do
      local c = text:sub(pos, pos)
      if c == "" then
        fail "unterminated string"
      elseif c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        local e = text:sub(pos + 1, pos + 1)
        if e == "u" then
          out[#out + 1] = utf8.char(tonumber(text:sub(pos + 2, pos + 5), 16) or fail "bad \\u")
          pos = pos + 6
        else
          out[#out + 1] = escapes[e] or fail "bad escape"
          pos = pos + 2
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
  end
  local value
  local function items(close, item)
    pos = pos + 1
    skip()
    if text:sub(pos, pos) == close then
      pos = pos + 1
      return
    end
    while true do
      item()
      skip()
      local c = text:sub(pos, pos)
      pos = pos + 1
      if c == close then
        return
      elseif c ~= "," then
        fail("expected , or " .. close)
      end
    end
  end
  function value()
    skip()
    local c = text:sub(pos, pos)
    if c == "{" then
      local t = {}
      items("}", function()
        skip()
        if text:sub(pos, pos) ~= '"' then
          fail "expected key"
        end
        local k = str()
        skip()
        if text:sub(pos, pos) ~= ":" then
          fail "expected :"
        end
        pos = pos + 1
        t[k] = value()
      end)
      return t
    elseif c == "[" then
      local t, n = {}, 0
      items("]", function()
        n = n + 1
        t[n] = value()
      end)
      return t
    elseif c == '"' then
      return str()
    end
    for word, v in pairs { ["true"] = true, ["false"] = false, ["null"] = M } do
      if text:sub(pos, pos + #word - 1) == word then
        pos = pos + #word
        if v == M then
          return nil
        end
        return v
      end
    end
    local num = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
    if not num or num == "" then
      fail "unexpected character"
    end
    pos = pos + #num
    return tonumber(num) or fail "bad number"
  end
  local result = value()
  skip()
  if pos <= #text then
    fail "trailing characters"
  end
  return result
end

-- wezterm.time stub
M.time = {
  now = function()
    local ts = os.time()
    return setmetatable({}, {
      __index = {
        format = function(_, fmt)
          if fmt == "%s" then
            return tostring(ts)
          end
          return os.date(fmt:gsub("%%.3f", ".000"), ts)
        end,
      },
    })
  end,
}

-- wezterm.config_dir is not a temp dir, so file-sink tests that write to
-- %TEMP% keep using their explicit paths.
-- selene: allow(incorrect_standard_library_use)
local sep = package.config:sub(1, 1)
M.config_dir = sep == "\\" and "C:\\wezterm_mock_config_dir" or "/wezterm_mock_config_dir"

-- wezterm.GLOBAL stub: survives config reloads, wiped on process exit.
M.GLOBAL = {}

-- wezterm.plugin stub
M.plugin = {
  list = function()
    return {}
  end,
}

-- Reset captured calls and GLOBAL state.
function M._reset()
  M._calls = {}
  M.GLOBAL = {}
end

-- Install the mock so require("wezterm") returns this table.
package.loaded["wezterm"] = M

return M
