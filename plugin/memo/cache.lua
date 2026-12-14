---@module "memo.cache"

---Session-scoped memoization cache backed by `wezterm.GLOBAL`.
---
---TTL and stats are opt-in; when disabled the cache stores bare values with
---zero bookkeeping overhead. Keys are generated via `memo.key` (serialized
---concatenation) so that complex arguments produce deterministic cache keys.

local wt = require "wezterm" ---@class Wezterm

local make_cache_key = require("memo.key").make_cache_key

-- ───────────────────────────────────────────────────────────────────────────
-- GLOBAL initialization
-- ───────────────────────────────────────────────────────────────────────────

---Ensure a key in `wt.GLOBAL` is a table and recursively fill defaults.
---@param key      string
---@param template table
---@return table
local function ensure_global_tbl(key, template)
  wt.GLOBAL[key] = wt.GLOBAL[key] or {}
  local tgt = wt.GLOBAL[key]

  local function fill(target, tpl)
    for k, v in pairs(tpl) do
      if type(v) == "table" then
        target[k] = target[k] or {}
        fill(target[k], v)
      else
        target[k] = target[k] or v
      end
    end
  end

  fill(tgt, template)
  return tgt
end

---Recursively assign data into a `wt.GLOBAL`-backed table.
---@param target table
---@param source table
local function sync_to_global(target, source)
  for k, v in pairs(source) do
    if type(v) == "table" then
      if type(target[k]) ~= "table" then
        target[k] = {}
      end
      sync_to_global(target[k], v)
    else
      target[k] = v
    end
  end
end

-- ───────────────────────────────────────────────────────────────────────────
-- GLOBAL key constants
-- ───────────────────────────────────────────────────────────────────────────

local SLOT_KEY = "__memo_cache"
local STATS_KEY = "__memo_stats"
local STATS_DEFAULT = { hits = 0, misses = 0, evictions = 0 }

-- ───────────────────────────────────────────────────────────────────────────
-- Configuration (singleton)
-- ───────────────────────────────────────────────────────────────────────────

---@class memo.cache.Config
---@field max_entries integer|nil  Max number of cache entries (nil = unlimited).
---@field eviction    string       Eviction policy when max_entries reached ("expire-first").
---@field ttl         table|nil    TTL configuration; nil = disabled.
---@field stats       boolean      Whether to track hit/miss statistics.
---@field debug       boolean      Whether to log debug messages.
---@field clock       fun(): number  Clock function for TTL (injectable).

---@type memo.cache.Config
local _cfg = {
  max_entries = nil,
  eviction = "expire-first",
  ttl = nil,
  stats = false,
  debug = false,
  clock = os.time,
}

-- Set of valid config keys (needed because some defaults are nil).
local _cfg_keys = {}
for k in pairs {
  max_entries = true,
  eviction = true,
  ttl = true,
  stats = true,
  debug = true,
  clock = true,
} do
  _cfg_keys[k] = true
end

ensure_global_tbl(SLOT_KEY, {})

---Get the live cache slot from GLOBAL (survives reconfigure / clear).
---@return table
local function SLOT()
  if not wt.GLOBAL[SLOT_KEY] then
    wt.GLOBAL[SLOT_KEY] = {}
  end
  return wt.GLOBAL[SLOT_KEY]
end

-- GLOBAL keeps a key set to nil as a null, so deleted keys pile up and every
-- scan walks them. Count deletions and rebuild the slot once nulls dominate.
local deleted = 0

---Delete `key` from the slot and count it for `compact`.
---@param slot table
---@param key  string
local function forget(slot, key)
  slot[key] = nil
  deleted = deleted + 1
end

local plain

---Rebuild the slot without nulls when they outnumber live entries.
local function compact()
  if deleted < 32 then
    return
  end
  deleted = 0
  local slot = SLOT()
  local live, total = {}, 0
  for k in pairs(slot) do
    total = total + 1
    local v = slot[k]
    if v ~= nil then
      live[k] = plain(v)
    end
  end
  local n = 0
  for _ in pairs(live) do
    n = n + 1
  end
  if total - n > n then
    wt.GLOBAL[SLOT_KEY] = live
  end
end

-- ───────────────────────────────────────────────────────────────────────────
-- Internal helpers
-- ───────────────────────────────────────────────────────────────────────────

local function get_field(t, k)
  return t[k]
end

---`entry.expires_at`, or nil. A list stored in GLOBAL is an array proxy that
---raises when indexed with a string, so guard that case.
---@param entry any
---@return number|nil
local function expires_at(entry)
  local t = type(entry)
  if t == "table" then
    return entry.expires_at
  elseif t == "userdata" then
    local ok, v = pcall(get_field, entry, "expires_at")
    return ok and v or nil
  end
end

---@return boolean
local function ttl_enabled()
  return _cfg.ttl ~= nil
end

---Get the effective TTL for an entry, respecting per-entry override.
---
---A per-entry `opts.ttl` applies even when TTL is disabled globally.
---@param opts table|nil  Per-call options `{ ttl = N }`.
---@return number|nil     TTL in seconds, or nil if no TTL applies.
local function effective_ttl(opts)
  if opts and opts.ttl then
    return opts.ttl
  end
  if not ttl_enabled() then
    return nil
  end
  return _cfg.ttl and _cfg.ttl.default
end

---Whether `entry` is a TTL wrapper that should be unwrapped.
---
---With TTL enabled any `{ expires_at }` table is a wrapper (legacy shape);
---otherwise only wrappers tagged by `raw_set` count, so user tables that
---happen to carry an `expires_at` field are returned untouched.
---@param entry any
---@return boolean
local function is_wrapper(entry)
  if expires_at(entry) == nil then
    return false
  end
  return ttl_enabled() or entry.__memo_ttl == true
end

---Bump stats counters.
---@param counter string  "hits"|"misses"|"evictions"
local function bump(counter)
  if not _cfg.stats then
    return
  end
  local st = wt.GLOBAL[STATS_KEY]
  if not st then
    wt.GLOBAL[STATS_KEY] = { hits = 0, misses = 0, evictions = 0 }
    st = wt.GLOBAL[STATS_KEY]
  end
  st[counter] = (st[counter] or 0) + 1
end

---Check whether a TTL-wrapped entry has expired.
---@param entry table  `{ value, expires_at }`.
---@return boolean
local function is_expired(entry)
  if not entry.expires_at then
    return false
  end
  return _cfg.clock() >= entry.expires_at
end

---Raw read from the cache slot, handling TTL transparently.
---@param key string
---@return any value  The stored value, or nil if missing/expired.
---@return boolean hit  True if value was found and fresh.
local function raw_get(key)
  local slot = SLOT()
  local entry = slot[key]
  if entry == nil then
    return nil, false
  end

  -- TTL-wrapped entry: { value = ..., expires_at = ... }
  if is_wrapper(entry) then
    if is_expired(entry) then
      forget(slot, key)
      bump "evictions"
      compact()
      return nil, false
    end
    return entry.value, true
  end

  -- Bare value (TTL disabled, or set before TTL was enabled).
  return entry, true
end

---Raw write into the cache slot, wrapping with TTL metadata when needed.
---@param key   string
---@param value any
---@param opts  table|nil  Per-call options `{ ttl = N }`.
local function raw_set(key, value, opts)
  local slot = SLOT()
  local ttl = effective_ttl(opts)
  if ttl then
    local now = _cfg.clock()
    slot[key] =
      { value = value, expires_at = now + ttl, created_at = now, ttl = ttl, __memo_ttl = true }
  else
    slot[key] = value
  end
end

---Count entries currently in the cache.
---@return integer
local function entry_count()
  local slot = SLOT()
  local count = 0
  -- GLOBAL keeps deleted keys as nulls; they index to nil.
  for k in pairs(slot) do
    if slot[k] ~= nil then
      count = count + 1
    end
  end
  return count
end

---Make room for `key` if max_entries is set and would be exceeded.
---Prefers expired entries when TTL is enabled; otherwise picks an arbitrary
---victim ("expire-first" policy). Overwriting an existing key adds no
---entry, so it evicts nothing.
---@param key string
local function maybe_evict(key)
  if not _cfg.max_entries or SLOT()[key] ~= nil then
    return
  end
  while entry_count() >= _cfg.max_entries do
    -- Prefer expired entries first, else any live entry. `next` cannot walk
    -- GLOBAL proxies, so iterate with `pairs`.
    local slot = SLOT()
    local victim, fallback = nil, nil
    for k in pairs(slot) do
      local v = slot[k]
      if v ~= nil then
        fallback = fallback or k
        if not ttl_enabled() then
          break
        end
        if is_wrapper(v) and is_expired(v) then
          victim = k
          break
        end
      end
    end
    victim = victim or fallback
    if not victim then
      break
    end
    forget(slot, victim)
    bump "evictions"
  end
  compact()
end

-- ───────────────────────────────────────────────────────────────────────────
-- Public API
-- ───────────────────────────────────────────────────────────────────────────

---@class memo.Cache
local M = {}

---Configure the cache.
---
---Merges the provided options into the current configuration.  Pass `false`
---for nullable fields (`ttl`, `max_entries`) to explicitly disable them.
---
---@param opts table  Partial config table (see `memo.cache.Config` fields).
function M.configure(opts)
  if not opts then
    return
  end
  for k, v in pairs(opts) do
    if _cfg_keys[k] then
      -- `false` on nullable fields means "set to nil / disable".
      if v == false and (k == "ttl" or k == "max_entries") then
        _cfg[k] = nil
      else
        _cfg[k] = v
      end
    end
  end
  if _cfg.stats then
    ensure_global_tbl(STATS_KEY, STATS_DEFAULT)
  end
end

---Reset all configuration to defaults.
---
---Intended for test teardown; not part of the normal public API.
function M._reset_config()
  _cfg.max_entries = nil
  _cfg.eviction = "expire-first"
  _cfg.ttl = nil
  _cfg.stats = false
  _cfg.debug = false
  _cfg.clock = os.time
end

---Get a cached value.
---
---@param key string  Cache key.
---@return any|nil    Stored value or nil.
function M.get(key)
  local value, hit = raw_get(key)
  if hit then
    bump "hits"
  else
    bump "misses"
  end
  return value
end

---Store a value in the cache.
---
---Functions cannot be stored in `wezterm.GLOBAL`. Attempting to store a
---function logs an error and returns without writing.
---
---@param key   string     Cache key.
---@param value any        Value to store (must not be a function).
---@param opts  table|nil  Per-call options `{ ttl = N }`.
function M.set(key, value, opts)
  if type(value) == "function" then
    wt.log_error(
      "[memo.cache] functions cannot be stored in wezterm.GLOBAL; "
        .. "use cache.compute() to cache the function's return value instead"
    )
    return
  end
  if value == nil then
    M.delete(key)
    return
  end
  -- Avoid unnecessary writes: if the key is present, do not overwrite it
  -- unless the caller explicitly passes `opts = { force = true }`.
  -- This matches `compute()` semantics (compute only on miss) and avoids
  -- repeated writes during frequent reloads.
  local _, hit = raw_get(key)
  local force = opts and opts.force
  local per_entry_ttl = opts and opts.ttl ~= nil
  -- Allow TTL-updates via per-entry TTLs even when the key already exists.
  -- Otherwise do not overwrite existing entries unless `force` is true.
  if hit and not force and not per_entry_ttl then
    return
  end

  maybe_evict(key)
  raw_set(key, value, opts)
end

---Check whether a key exists and is fresh.
---
---@param key string  Cache key.
---@return boolean
function M.has(key)
  local _, hit = raw_get(key)
  return hit
end

---Delete a single cache entry.
---
---@param key string  Cache key.
function M.delete(key)
  forget(SLOT(), key)
  compact()
end

---Clear cache entries.
---
---Without arguments, clears the entire cache. With a selector table:
--- - `{ prefix = "foo" }`: delete all keys starting with `"foo"`.
--- - `{ older_than = N }`: delete entries older than N seconds in TTL mode
---   (nothing when TTL is disabled).
--- - Both: delete only the keys starting with `prefix` that are older than N.
---
---@param selector table|nil
function M.clear(selector)
  local slot = SLOT()
  if not selector then
    -- Reassign: a GLOBAL object keeps keys set to nil as nulls.
    wt.GLOBAL[SLOT_KEY] = {}
    return
  end

  local prefix = selector.prefix
  local plen = prefix and #prefix
  local older_than = selector.older_than
  if not (prefix or older_than) or (older_than and not ttl_enabled()) then
    return
  end
  local cutoff = older_than and _cfg.clock() - older_than
  for k in pairs(slot) do
    local v = slot[k]
    if v ~= nil and (not prefix or k:sub(1, plen) == prefix) then
      if not older_than then
        forget(slot, k)
      elseif expires_at(v) then
        -- Entries from before `created_at` was stored: estimate from the default TTL.
        local created = v.created_at or (v.expires_at - (effective_ttl() or 0))
        if created < cutoff then
          forget(slot, k)
          bump "evictions"
        end
      end
    end
  end
  compact()
end

---Mark a key as expired immediately.
---
---No-op for entries stored without a TTL.
---
---@param key string  Cache key.
function M.expire(key)
  local entry = SLOT()[key]
  if is_wrapper(entry) then
    entry.expires_at = 0
  end
end

---Check whether a cached entry is still fresh.
---
---Entries stored without a TTL never expire.
---
---@param key string  Cache key.
---@return boolean
function M.is_fresh(key)
  local _, hit = raw_get(key)
  return hit
end

---Reset the TTL on an existing key: its expiry becomes now + its own TTL
---(entries stored before TTLs were recorded use the default TTL).
---
---No-op for missing keys and entries stored without a TTL.
---
---@param key string  Cache key.
function M.touch(key)
  local entry = SLOT()[key]
  if is_wrapper(entry) then
    local ttl = entry.ttl or (_cfg.ttl and _cfg.ttl.default)
    if ttl then
      local now = _cfg.clock()
      entry.expires_at = now + ttl
      entry.created_at = now
    end
  end
end

---Execute a function and cache its result using an argument-derived key.
---
---Generates a deterministic key from `name` plus the serialised arguments,
---checks the cache first, and only calls `fn(...)` on a miss. A nil result
---is not cached. Errors from `fn` propagate unchanged.
---
---@param name string              Namespace / context identifier.
---@param fn   fun(...: any): any  Function to execute on cache miss.
---@param ...  any                 Arguments forwarded to `fn`.
---@return any                     Cached or freshly computed result.
function M.compute(name, fn, ...)
  local key = make_cache_key(name, ...)
  local value, hit = raw_get(key)
  if hit then
    bump "hits"
    return value
  end
  bump "misses"
  local res = fn(...)
  if res ~= nil then
    maybe_evict(key)
    raw_set(key, res)
  end
  return res
end

---Deep-copy a value into plain Lua tables.
---
---Values read from `wezterm.GLOBAL` are userdata proxies: they cannot be
---mutated freely, passed to `table.*` helpers or compared by identity. This
---turns them (and nested tables) into ordinary tables. Scalars pass through.
---
---@param v any
---@return any
function M.plain(v)
  local tv = type(v)
  if tv ~= "table" and tv ~= "userdata" then
    return v
  end
  local ok, iter, s, init = pcall(pairs, v)
  if not ok then
    return v
  end
  local out = {}
  -- Read by index: GLOBAL `pairs` yields every value as userdata, and
  -- deleted keys linger as nulls that index to nil.
  for k in iter, s, init do
    local val = v[k]
    if val ~= nil then
      out[k] = M.plain(val)
    end
  end
  return out
end
plain = M.plain

---Read-through cache with an exact key.
---
---Returns the cached value for `key` when fresh. Otherwise it calls `fn()`,
---stores a non-nil result (overwriting any stale entry) and returns it.
---Errors from `fn` propagate and nothing is cached.
---
---Options:
--- - `ttl`   seconds the entry stays fresh. `0` bypasses the cache entirely.
---           Defaults to the global TTL, or no expiry when TTL is disabled.
--- - `plain` return a plain-table copy (see `plain`) instead of the raw
---           GLOBAL-backed value. Applies to both hits and fresh results.
---
---@param key  string
---@param fn   fun(): any
---@param opts { ttl?: number, plain?: boolean }|nil
---@return any
function M.fetch(key, fn, opts)
  local ttl = opts and opts.ttl
  local as_plain = opts and opts.plain
  if ttl == 0 then
    local res = fn()
    return as_plain and M.plain(res) or res
  end
  local value, hit = raw_get(key)
  if hit then
    bump "hits"
    return as_plain and M.plain(value) or value
  end
  bump "misses"
  local res = fn()
  if res ~= nil and type(res) ~= "function" then
    maybe_evict(key)
    raw_set(key, res, ttl and { ttl = ttl } or nil)
  end
  return as_plain and M.plain(res) or res
end

---`compute` with per-call options.
---
---Same argument-derived key as `compute(name, fn, ...)`, but accepts the
---options of `fetch` (`ttl`, `plain`). Like `compute`, nil results are not
---cached, so a failed lookup is retried on the next call.
---
---@param name string
---@param opts { ttl?: number, plain?: boolean }|nil
---@param fn   fun(...: any): any
---@param ...  any
---@return any
function M.compute_with(name, opts, fn, ...)
  local n, args = select("#", ...), { ... }
  local unpack_ = table.unpack
  return M.fetch(make_cache_key(name, ...), function()
    return fn(unpack_(args, 1, n))
  end, opts)
end

---Return all cache keys, optionally filtered.
---
---@param selector table|nil  `{ prefix = "foo" }` to filter.
---@return string[]
function M.keys(selector)
  local result = {}
  local prefix = selector and selector.prefix
  local slot = SLOT()
  for k in pairs(slot) do
    if slot[k] ~= nil and (not prefix or k:sub(1, #prefix) == prefix) then
      result[#result + 1] = k
    end
  end
  return result
end

---Return cache statistics.
---
---Only meaningful when `configure({ stats = true })` has been called.
---Returns a table with `hits`, `misses`, `evictions`, and `entries`.
---
---@return table
function M.stats()
  local st = wt.GLOBAL[STATS_KEY] or STATS_DEFAULT
  st.entries = entry_count()
  return st
end

-- ───────────────────────────────────────────────────────────────────────────
-- Namespace wrapper
-- ───────────────────────────────────────────────────────────────────────────

---@class memo.cache.Namespace
---@field _prefix string

---Create a namespaced cache wrapper.
---
---All keys are automatically prefixed with `name .. ":"`.  The returned
---wrapper exposes the same API as `memo.cache` but scoped to the prefix.
---
---@param name string  Namespace identifier.
---@return memo.cache.Namespace
function M.namespace(name)
  local prefix = name .. ":"

  ---@class memo.cache.Namespace
  local ns = { _prefix = prefix }

  function ns.get(key)
    return M.get(prefix .. key)
  end

  function ns.set(key, value, opts)
    return M.set(prefix .. key, value, opts)
  end

  function ns.has(key)
    return M.has(prefix .. key)
  end

  function ns.delete(key)
    return M.delete(prefix .. key)
  end

  function ns.compute(ns_name, fn, ...)
    return M.compute(prefix .. ns_name, fn, ...)
  end

  function ns.compute_with(ns_name, opts, fn, ...)
    return M.compute_with(prefix .. ns_name, opts, fn, ...)
  end

  function ns.fetch(key, fn, opts)
    return M.fetch(prefix .. key, fn, opts)
  end

  function ns.expire(key)
    return M.expire(prefix .. key)
  end

  function ns.is_fresh(key)
    return M.is_fresh(prefix .. key)
  end

  function ns.touch(key)
    return M.touch(prefix .. key)
  end

  function ns.clear(selector)
    M.clear {
      prefix = prefix .. (selector and selector.prefix or ""),
      older_than = selector and selector.older_than,
    }
  end

  function ns.keys(selector)
    local sel = { prefix = prefix .. (selector and selector.prefix or "") }
    local raw_keys = M.keys(sel)
    local result = {}
    local plen = #prefix
    for i = 1, #raw_keys do
      result[i] = raw_keys[i]:sub(plen + 1)
    end
    return result
  end

  return ns
end

-- ───────────────────────────────────────────────────────────────────────────
-- Exported internals for sibling modules
-- ───────────────────────────────────────────────────────────────────────────

M._ensure_global_tbl = ensure_global_tbl
M._sync_to_global = sync_to_global

return M
