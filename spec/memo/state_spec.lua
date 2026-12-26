---@diagnostic disable: undefined-global

require "spec.mocks.wezterm"

local state = require "memo.state"
local wt = require "wezterm"

-- ─────────────────────────────────────────────────────────────────────────
-- Helpers
-- ─────────────────────────────────────────────────────────────────────────

---Stub `io.open` to intercept file reads/writes in memory.
---Returns a controller table with `.files`, `.reset()`, `.restore()`.
local function stub_io()
  local real_open = io.open
  local ctrl = { files = {}, open_calls = 0 }

  local real_rename, real_remove = os.rename, os.remove

  function ctrl.install()
    -- write_atomic writes a temp file, then renames it over the target.
    os.rename = function(from, to)
      if ctrl.files[from] == nil then
        return nil, from .. ": No such file or directory"
      end
      ctrl.files[to], ctrl.files[from] = ctrl.files[from], nil
      return true
    end
    os.remove = function(path)
      if ctrl.files[path] == nil then
        return real_remove(path)
      end
      ctrl.files[path] = nil
      return true
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    io.open = function(path, mode)
      ctrl.open_calls = ctrl.open_calls + 1
      mode = mode or "r"
      if mode:find "r" then
        local content = ctrl.files[path]
        if not content then
          return nil, path .. ": No such file or directory", 2
        end
        local pos = 1
        return {
          read = function(_, what)
            if what == "*a" then
              local c = content:sub(pos)
              pos = #content + 1
              return c
            end
            return nil
          end,
          close = function() end,
        }
      end
      if mode:find "w" then
        ctrl.writes = ctrl.writes or {}
        ctrl.writes[#ctrl.writes + 1] = path
        local buf = {}
        return {
          write = function(self, data)
            buf[#buf + 1] = data
            return self
          end,
          close = function()
            ctrl.files[path] = table.concat(buf)
            return true
          end,
        }
      end
      return real_open(path, mode)
    end
  end

  function ctrl.reset()
    ctrl.files = {}
    ctrl.open_calls = 0
  end

  function ctrl.restore()
    io.open = real_open
    os.rename, os.remove = real_rename, real_remove
  end

  return ctrl
end

describe("memo.state", function()
  local io_ctrl

  before_each(function()
    wt._reset()
    -- Wipe all GLOBAL state slots.
    for k in pairs(wt.GLOBAL) do
      wt.GLOBAL[k] = nil
    end
    io_ctrl = stub_io()
    io_ctrl.install()

    -- Install a working json_decode mock with no code execution.
    wt.serde.json_decode = function(s)
      local result = {}
      -- Match "key":"value" pairs. String values are enough for these tests.
      for k, v in s:gmatch '"([%w_]+)"%s*:%s*"([^"]*)"' do
        result[k] = v
      end
      -- Match "key":number pairs.
      for k, v in s:gmatch '"([%w_]+)"%s*:%s*(%d+%.?%d*)' do
        result[k] = tonumber(v)
      end
      return result
    end
  end)

  after_each(function()
    io_ctrl.restore()
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Factory
  -- ─────────────────────────────────────────────────────────────────────

  describe("new", function()
    it("requires opts.path", function()
      assert.has_error(function()
        state.new {}
      end)
    end)

    it("creates an instance with defaults", function()
      local store = state.new { path = "/tmp/test.json" }
      assert.is_not_nil(store)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Basic CRUD
  -- ─────────────────────────────────────────────────────────────────────

  describe("get / set / has / delete", function()
    it("stores and retrieves values", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      store:set("answer", 42)
      assert.are.equal(42, store:get "answer")
    end)

    it("has returns true for existing keys", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      store:set("k", "v")
      assert.is_true(store:has "k")
    end)

    it("has returns false for missing keys", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      assert.is_false(store:has "missing")
    end)

    it("delete removes a key", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      store:set("k", "v")
      store:delete "k"
      assert.is_nil(store:get "k")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Function guard
  -- ─────────────────────────────────────────────────────────────────────

  describe("function storage guard", function()
    it("rejects function values", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      store:set("bad", function() end)
      assert.is_nil(store:get "bad")
      assert.is_true(#wt._calls > 0)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- clear / restore
  -- ─────────────────────────────────────────────────────────────────────

  describe("clear", function()
    it("removes all entries", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      store:set("a", 1)
      store:set("b", 2)
      store:clear()
      assert.is_nil(store:get "a")
      assert.is_nil(store:get "b")
    end)
  end)

  describe("restore", function()
    it("returns a shallow copy of all data", function()
      local store = state.new { path = "/tmp/test.json", auto_save = false }
      store:set("x", 10)
      store:set("y", 20)
      local copy = store:restore()
      assert.are.equal(10, copy.x)
      assert.are.equal(20, copy.y)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Persistence: save / load
  -- ─────────────────────────────────────────────────────────────────────

  describe("save / load", function()
    it("writes through a temp file by default, never in place", function()
      local path = "/tmp/atomic-default.json"
      io_ctrl.writes = {}
      local s = state.new { path = path, auto_save = false, async = false }
      s:set("k", "v")
      s:save()
      assert.is_not_nil(io_ctrl.files[path])
      for _, written in ipairs(io_ctrl.writes) do
        assert.are_not.equal(path, written)
      end
      for name in pairs(io_ctrl.files) do
        assert.is_nil(name:find "%.tmp$", name)
      end
    end)

    it("round-trips data through JSON", function()
      local path = "/tmp/roundtrip.json"
      local s1 = state.new { path = path, auto_save = false, async = false }
      s1:set("name", "test")
      s1:save()

      -- Verify file was written.
      assert.is_not_nil(io_ctrl.files[path])

      -- Create a new instance pointing at the same path, force a fresh load.
      for k in pairs(wt.GLOBAL) do
        wt.GLOBAL[k] = nil
      end
      local s2 = state.new { path = path, auto_load = false, async = false }
      s2:load()
      assert.are.equal("test", s2:get "name")
    end)

    it("auto_save writes on every set", function()
      local path = "/tmp/autosave.json"
      local store = state.new { path = path, async = false }
      store:set("k", "v")
      assert.is_not_nil(io_ctrl.files[path])
    end)

    it("auto_save=false does not write on set", function()
      local path = "/tmp/no_autosave.json"
      local store = state.new { path = path, auto_save = false, async = false }
      store:set("k", "v")
      assert.is_nil(io_ctrl.files[path])
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Load guard
  -- ─────────────────────────────────────────────────────────────────────

  describe("load guard", function()
    it("reads from disk only once", function()
      local path = "/tmp/guard.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_save = false, async = false }
      -- First access triggers auto_load.
      store:get "k"
      local calls_after_first = io_ctrl.open_calls
      -- Later accesses do not re-read.
      store:get "k"
      store:get "k"
      assert.are.equal(calls_after_first, io_ctrl.open_calls)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- auto_load=false
  -- ─────────────────────────────────────────────────────────────────────

  describe("auto_load=false", function()
    it("does not read from disk on first access", function()
      local path = "/tmp/noauto.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_load = false, async = false }
      assert.is_nil(store:get "k") -- not loaded yet
      assert.are.equal(0, io_ctrl.open_calls)
    end)

    it("allows explicit load()", function()
      local path = "/tmp/noauto2.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_load = false, async = false }
      store:load()
      assert.are.equal("loaded", store:get "k")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Independent instances
  -- ─────────────────────────────────────────────────────────────────────

  describe("independent instances", function()
    it("stores are isolated by path", function()
      local s1 = state.new { path = "/tmp/s1.json", auto_save = false }
      local s2 = state.new { path = "/tmp/s2.json", auto_save = false }
      s1:set("k", "from_s1")
      s2:set("k", "from_s2")
      assert.are.equal("from_s1", s1:get "k")
      assert.are.equal("from_s2", s2:get "k")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Table values (deep copy)
  -- ─────────────────────────────────────────────────────────────────────

  describe("table values", function()
    it("stores table values via deep copy", function()
      local store = state.new { path = "/tmp/tbl.json", auto_save = false }
      store:set("cfg", { theme = "dark", font_size = 14 })
      local v = store:get "cfg"
      assert.are.equal("dark", v.theme)
      assert.are.equal(14, v.font_size)
    end)

    it("merges into existing table on re-set", function()
      local store = state.new { path = "/tmp/merge.json", auto_save = false }
      store:set("t", { a = 1, b = 2 })
      store:set("t", { b = 3, c = 4 })
      local v = store:get "t"
      assert.are.equal(1, v.a)
      assert.are.equal(3, v.b)
      assert.are.equal(4, v.c)
    end)

    it("overwrites non-table value with table without crashing", function()
      local store = state.new { path = "/tmp/overwrite.json", auto_save = false }
      store:set("k", "hello")
      store:set("k", { a = 1 })
      local v = store:get "k"
      assert.are.equal(1, v.a)
    end)

    it("overwrites nested non-table with table via merge", function()
      local store = state.new { path = "/tmp/nested_ow.json", auto_save = false }
      store:set("cfg", { theme = "dark" })
      store:set("cfg", { theme = { name = "dark", variant = "hc" } })
      local v = store:get "cfg"
      assert.are.equal("dark", v.theme.name)
      assert.are.equal("hc", v.theme.variant)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- load edge cases
  -- ─────────────────────────────────────────────────────────────────────

  describe("load edge cases", function()
    it("handles empty file gracefully", function()
      local path = "/tmp/empty.json"
      io_ctrl.files[path] = ""
      local store = state.new { path = path, auto_load = false, async = false }
      store:load()
      -- No error; the store stays empty.
      assert.is_nil(store:get "anything")
    end)

    it("handles invalid JSON gracefully", function()
      local path = "/tmp/bad.json"
      io_ctrl.files[path] = "not valid json {{{"
      local store = state.new { path = path, auto_load = false, async = false }
      -- json_decode errors; load catches it and logs a warning.
      wt.serde.json_decode = function(s)
        error("invalid JSON: " .. s)
      end
      store:load()
      assert.is_nil(store:get "anything")
      -- Verify a warning was logged.
      local found_warn = false
      for _, call in ipairs(wt._calls) do
        if call.fn == "log_warn" then
          found_warn = true
          break
        end
      end
      assert.is_true(found_warn)
    end)

    it("handles missing file without error", function()
      local store = state.new { path = "/tmp/nonexistent.json", auto_load = false, async = false }
      store:load()
      assert.is_nil(store:get "anything")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- serde usage
  -- ─────────────────────────────────────────────────────────────────────

  describe("serde usage", function()
    it("save calls json_encode", function()
      local encode_called = false
      local orig = wt.serde.json_encode
      wt.serde.json_encode = function(v)
        encode_called = true
        return orig(v)
      end
      local store = state.new { path = "/tmp/serde_enc.json", auto_save = false, async = false }
      store:set("k", "v")
      store:save()
      assert.is_true(encode_called)
      wt.serde.json_encode = orig
    end)

    it("load calls json_decode", function()
      local decode_called = false
      local orig = wt.serde.json_decode
      wt.serde.json_decode = function(s)
        decode_called = true
        return orig(s)
      end
      io_ctrl.files["/tmp/serde_dec.json"] = '{"k":"v"}'
      local store = state.new { path = "/tmp/serde_dec.json", auto_load = false, async = false }
      store:load()
      assert.is_true(decode_called)
      wt.serde.json_decode = orig
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- auto_save on delete and clear
  -- ─────────────────────────────────────────────────────────────────────

  describe("auto_save on mutations", function()
    it("auto_save flushes on delete", function()
      local path = "/tmp/autodel.json"
      local store = state.new { path = path, async = false }
      store:set("k", "v")
      io_ctrl.files[path] = nil -- reset to detect the next write
      store:delete "k"
      assert.is_not_nil(io_ctrl.files[path])
    end)

    it("auto_save flushes on clear", function()
      local path = "/tmp/autoclear.json"
      local store = state.new { path = path, async = false }
      store:set("k", "v")
      io_ctrl.files[path] = nil
      store:clear()
      assert.is_not_nil(io_ctrl.files[path])
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- restore edge cases
  -- ─────────────────────────────────────────────────────────────────────

  describe("restore edge cases", function()
    it("returns empty table for empty store", function()
      local store = state.new { path = "/tmp/empty_restore.json", auto_save = false }
      local copy = store:restore()
      assert.are.same({}, copy)
    end)

    it("returned copy is independent from store", function()
      local store = state.new { path = "/tmp/independent.json", auto_save = false }
      store:set("k", "original")
      local copy = store:restore()
      copy.k = "modified"
      assert.are.equal("original", store:get "k")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- save and slots
  -- ─────────────────────────────────────────────────────────────────────

  describe("save", function()
    it("writes synchronously", function()
      local path = "/tmp/sync_save.json"
      local store = state.new { path = path, auto_save = false }
      store:set("k", "v")
      store:save()
      assert.is_not_nil(io_ctrl.files[path])
    end)

    it("gives paths that escape alike their own slots", function()
      local a = state.new { path = "/tmp/a_b.json", auto_save = false, auto_load = false }
      local b = state.new { path = "/tmp/a/b.json", auto_save = false, auto_load = false }
      a:set("k", "from a")
      assert.is_nil(b:get "k")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Non-string key guard
  -- ─────────────────────────────────────────────────────────────────────

  describe("non-string key guard", function()
    it("rejects numeric keys with an error log", function()
      local store = state.new { path = "/tmp/numkey.json", auto_save = false }
      store:set(42, "value")
      -- The value was not stored.
      assert.is_nil(store:get "42")
      -- Verify an error was logged.
      local found_err = false
      for _, call in ipairs(wt._calls) do
        if call.fn == "log_error" and call.args[1]:find "keys must be strings" then
          found_err = true
          break
        end
      end
      assert.is_true(found_err)
    end)

    it("rejects table keys with an error log", function()
      local store = state.new { path = "/tmp/tblkey.json", auto_save = false }
      store:set({}, "value")
      local found_err = false
      for _, call in ipairs(wt._calls) do
        if call.fn == "log_error" and call.args[1]:find "keys must be strings" then
          found_err = true
          break
        end
      end
      assert.is_true(found_err)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- Write failure path
  -- ─────────────────────────────────────────────────────────────────────

  describe("write failure", function()
    it("logs a warning and returns false when io.open fails for writing", function()
      -- Override io.open to always fail for writes.
      local real_open = io.open
      ---@diagnostic disable-next-line: duplicate-set-field
      io.open = function(path, mode)
        if mode and mode:find "w" then
          return nil, path .. ": Permission denied"
        end
        return io_ctrl.install() -- Unexpected path; fall through safely.
      end
      -- Re-install the stub but override write mode.
      io_ctrl.install()
      local orig_open = io.open
      ---@diagnostic disable-next-line: duplicate-set-field
      io.open = function(path, mode)
        if mode and mode:find "w" then
          return nil, path .. ": Permission denied"
        end
        return orig_open(path, mode)
      end

      local store = state.new { path = "/tmp/write_fail.json", auto_save = false, async = false }
      store:set("k", "v")
      store:save()

      -- Verify a warning was logged about the write failure.
      local found_warn = false
      for _, call in ipairs(wt._calls) do
        if call.fn == "log_warn" and call.args[1]:find "unable to write" then
          found_warn = true
          break
        end
      end
      assert.is_true(found_warn)
      io.open = real_open
      io_ctrl.install()
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- delete / clear / has edge cases
  -- ─────────────────────────────────────────────────────────────────────

  describe("delete edge cases", function()
    it("delete on non-existent key is a no-op", function()
      local store = state.new { path = "/tmp/del_noop.json", auto_save = false }
      -- No error.
      store:delete "nonexistent"
      assert.is_nil(store:get "nonexistent")
    end)

    it("has returns false after delete", function()
      local store = state.new { path = "/tmp/has_del.json", auto_save = false }
      store:set("k", "v")
      assert.is_true(store:has "k")
      store:delete "k"
      assert.is_false(store:has "k")
    end)
  end)

  describe("clear edge cases", function()
    it("clear on empty store is a no-op", function()
      local store = state.new { path = "/tmp/clear_empty.json", auto_save = false }
      -- No error.
      store:clear()
      assert.are.same({}, store:restore())
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- auto_load triggered by has / delete / clear / restore
  -- ─────────────────────────────────────────────────────────────────────

  describe("auto_load triggered by various methods", function()
    it("has triggers auto_load", function()
      local path = "/tmp/autoload_has.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_save = false, async = false }
      -- The first has() call triggers auto_load.
      assert.is_true(store:has "k")
    end)

    it("delete triggers auto_load", function()
      local path = "/tmp/autoload_del.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_save = false, async = false }
      store:delete "k"
      -- After auto_load and delete, the key is gone.
      assert.is_false(store:has "k")
    end)

    it("clear triggers auto_load before clearing", function()
      local path = "/tmp/autoload_clear.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_save = false, async = false }
      store:clear()
      -- Loaded data was cleared.
      assert.is_nil(store:get "k")
    end)

    it("restore triggers auto_load", function()
      local path = "/tmp/autoload_restore.json"
      io_ctrl.files[path] = '{"k":"loaded"}'
      local store = state.new { path = path, auto_save = false, async = false }
      local copy = store:restore()
      assert.are.equal("loaded", copy.k)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- auto_save triggered by delete and clear
  -- ─────────────────────────────────────────────────────────────────────

  describe("auto_save on delete and clear", function()
    it("auto_save flushes on delete", function()
      local path = "/tmp/as_del.json"
      local store = state.new { path = path, async = false }
      store:set("k", "v")
      io_ctrl.files[path] = nil -- reset to detect the next write
      store:delete "k"
      assert.is_not_nil(io_ctrl.files[path])
    end)

    it("auto_save flushes on clear", function()
      local path = "/tmp/as_clear.json"
      local store = state.new { path = path, async = false }
      store:set("k", "v")
      io_ctrl.files[path] = nil
      store:clear()
      assert.is_not_nil(io_ctrl.files[path])
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- load: non-table decoded value is silently ignored
  -- ─────────────────────────────────────────────────────────────────────

  describe("load non-table JSON", function()
    it("ignores decoded value when it is not a table", function()
      local path = "/tmp/non_table.json"
      io_ctrl.files[path] = '"just a string"'
      wt.serde.json_decode = function()
        return "just a string"
      end
      local store = state.new { path = path, auto_load = false, async = false }
      store:load()
      -- The store remains empty because non-table decoded results are ignored.
      assert.are.same({}, store:restore())
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- load: read error (not "No such file") logs warning
  -- ─────────────────────────────────────────────────────────────────────

  describe("load read error", function()
    it("logs warning for non-missing-file errors", function()
      io_ctrl.install()
      local real = io.open
      ---@diagnostic disable-next-line: duplicate-set-field
      io.open = function(path, mode)
        if mode == nil or mode:find "r" then
          return nil, path .. ": Permission denied"
        end
        return real(path, mode)
      end

      local store = state.new { path = "/tmp/perm_denied.json", auto_load = false, async = false }
      store:load()
      local found_warn = false
      for _, call in ipairs(wt._calls) do
        if call.fn == "log_warn" and call.args[1]:find "unable to read" then
          found_warn = true
          break
        end
      end
      assert.is_true(found_warn)
      io.open = real
      io_ctrl.install()
    end)

    it("does not save over a file it could not read", function()
      io_ctrl.install()
      local path
      local real, failure = io.open, nil
      ---@diagnostic disable-next-line: duplicate-set-field
      io.open = function(p, mode)
        if failure and p == path and (mode == nil or mode:find "r") then
          return failure()
        end
        return real(p, mode)
      end

      local failures = {
        open = function()
          return nil, path .. ": Permission denied", 13
        end,
        read = function()
          return {
            read = function()
              return nil, "Input/output error", 5
            end,
            close = function() end,
          }
        end,
      }
      for name, fail in pairs(failures) do
        path = "/tmp/unreadable_" .. name .. ".json"
        io_ctrl.files[path] = '{"old":1}'
        failure = fail
        local store = state.new { path = path, auto_save = true }
        store:set("new", 2)
        assert.are.equal('{"old":1}', io_ctrl.files[path], name)

        failure = nil
        store:load()
        store:set("new", 2)
        assert.are.equal(1, store:get "old")
        assert.is_truthy(io_ctrl.files[path]:find "new", name)
      end
      io.open = real
      io_ctrl.install()
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- serde unavailable: save and load are no-ops
  -- ─────────────────────────────────────────────────────────────────────

  describe("serde unavailable", function()
    -- memo.state captures _has_serde at module load time, so we cannot
    -- dynamically toggle it. However, we can verify that when serde IS
    -- available, it is actually used (already tested above). This test
    -- documents the contract: if serde were nil, save/load return early.
    -- The module-level `_has_serde` is `wt.serde ~= nil`, always true
    -- in our mock, so we test the next-best thing: json_encode returning
    -- empty string still writes (it doesn't short-circuit).
    it("save writes even when json_encode returns empty string", function()
      local orig = wt.serde.json_encode
      wt.serde.json_encode = function()
        return ""
      end
      local path = "/tmp/empty_enc.json"
      local store = state.new { path = path, auto_save = false, async = false }
      store:set("k", "v")
      store:save()
      assert.are.equal("", io_ctrl.files[path])
      wt.serde.json_encode = orig
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- restore: shallow copy leaks nested table references
  -- ─────────────────────────────────────────────────────────────────────

  describe("restore shallow copy semantics", function()
    it("nested table in copy is the same reference as internal", function()
      local store = state.new { path = "/tmp/shallow.json", auto_save = false }
      store:set("cfg", { theme = "dark" })
      local copy = store:restore()
      -- Shallow copy: top-level keys are copied, but nested tables are shared.
      copy.cfg.theme = "light"
      -- This modification leaks back into the store's internal data.
      assert.are.equal("light", store:get("cfg").theme)
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- new: same path shares GLOBAL slot
  -- ─────────────────────────────────────────────────────────────────────

  describe("same path shares GLOBAL slot", function()
    it("two instances with same path see each other's mutations", function()
      local path = "/tmp/shared.json"
      local s1 = state.new { path = path, auto_save = false }
      local s2 = state.new { path = path, auto_save = false }
      s1:set("k", "from_s1")
      assert.are.equal("from_s1", s2:get "k")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- set: edge cases for value types
  -- ─────────────────────────────────────────────────────────────────────

  describe("set value edge cases", function()
    it("stores nil value (effectively deletes)", function()
      local store = state.new { path = "/tmp/nil_val.json", auto_save = false }
      store:set("k", "v")
      store:set("k", nil)
      -- In Lua, tbl["k"] = nil removes the key.
      assert.is_nil(store:get "k")
      assert.is_false(store:has "k")
    end)

    it("stores empty string key", function()
      local store = state.new { path = "/tmp/empty_key.json", auto_save = false }
      store:set("", "value")
      assert.are.equal("value", store:get "")
      assert.is_true(store:has "")
    end)

    it("stores boolean values", function()
      local store = state.new { path = "/tmp/bools.json", auto_save = false }
      store:set("flag_true", true)
      store:set("flag_false", false)
      assert.is_true(store:get "flag_true")
      assert.is_false(store:get "flag_false")
      -- has() treats false as non-nil, so has returns false for false value!
      -- This documents the quirk: `false ~= nil`, so has() returns true.
      assert.is_true(store:has "flag_false")
    end)
  end)

  -- ─────────────────────────────────────────────────────────────────────
  -- load replaces existing in-memory data
  -- ─────────────────────────────────────────────────────────────────────

  describe("load replaces in-memory data", function()
    it("load wipes old data and replaces with file content", function()
      local path = "/tmp/replace.json"
      local store = state.new { path = path, auto_save = false, auto_load = false, async = false }
      store:set("inmemory", "old")

      io_ctrl.files[path] = '{"ondisk":"new"}'
      store:load()
      -- Old data is gone; new data from disk is present.
      assert.is_nil(store:get "inmemory")
      assert.are.equal("new", store:get "ondisk")
    end)
  end)
end)
