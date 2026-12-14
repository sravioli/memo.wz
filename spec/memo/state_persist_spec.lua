---@diagnostic disable: undefined-global

-- Store load/save against real files and the mock's strict JSON decoder.

require "spec.mocks.wezterm"

local state = require "memo.state"
local wt = require "wezterm"

local function read(p)
  local fh = io.open(p, "rb")
  if not fh then
    return nil
  end
  local c = fh:read "*a"
  fh:close()
  return c
end

local function write(p, c)
  local fh = assert(io.open(p, "wb"))
  fh:write(c)
  fh:close()
end

describe("memo.state persistence", function()
  local path, decode

  before_each(function()
    wt._reset()
    -- Other specs install a lenient decoder; use the strict one here.
    decode = wt.serde.json_decode
    wt.serde.json_decode = wt._json_decode
    path = os.tmpname()
    os.remove(path)
  end)

  after_each(function()
    wt.serde.json_decode = decode
    for _, p in ipairs { path, path .. ".bak", path .. ".corrupt" } do
      os.remove(p)
    end
  end)

  it("save on a never-loaded store keeps the file's data", function()
    write(path, '{"keep":"me"}')
    local store = state.new { path = path, auto_save = false }
    store:save()
    assert.is_truthy(read(path):find('"keep":"me"', 1, true))
  end)

  it("moves a corrupt file aside instead of overwriting it and its backup", function()
    write(path .. ".bak", '{"good":"backup"}')
    write(path, '{"a":1,"b":2')
    local store = state.new { path = path, backup = true }
    store:set("c", 3)
    assert.are.equal('{"a":1,"b":2', read(path .. ".corrupt"))
    assert.are.equal('{"good":"backup"}', read(path .. ".bak"))
    assert.are.equal('{"c":3}', read(path))
  end)

  it("refuses values JSON cannot hold and keeps saving", function()
    local store = state.new { path = path }
    store:set("ok", "yes")
    store:set("nan", 0 / 0)
    store:set("inf", { n = math.huge })
    assert.is_nil(store:get "nan")
    assert.is_nil(store:get "inf")
    store:set("later", "1")
    assert.is_truthy(read(path):find('"later":"1"', 1, true))
  end)

  it("load rereads changes written by another process", function()
    local store = state.new { path = path }
    store:set("a", "1")
    write(path, '{"b":"2"}')
    store:load()
    assert.is_nil(store:get "a")
    assert.are.equal("2", store:get "b")
    os.remove(path)
    store:load()
    assert.is_nil(store:get "b")
  end)

  it("loads nested lists and objects from disk", function()
    write(path, '{"hist":[{"id":"a","at":1},{"id":"b","at":2}],"m":{"x":true}}')
    local store = state.new { path = path }
    assert.are.equal("b", store:get("hist")[2].id)
    assert.is_true(store:get("m").x)
  end)
end)
