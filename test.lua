-- Локальные тесты плагина «Онлайн-музыка» с mock-рантаймом jarvis (без сети и ядра).
-- Ответы источников подменяются таблицами: json.decode получает номер «тела» из fetch.

local function clone(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, val in pairs(v) do out[k] = clone(val) end
  return out
end

local function norm_text(s)
  local t = tostring(s or ""):lower():gsub("ё", "е")
  t = t:gsub("[%z\1-\31!-/:-@%[\\%]^`{-~]", " "):gsub("%s+", " ")
  return t:match("^%s*(.-)%s*$")
end

local bodies = {}
local calls = {}
local after_list = {}
local every_list = {}
local store_data = {}
local logs = {}
local last_status = ""
local now_value = 1798497000000
local gain = nil
local audio = { gen = 0, playing = false, buffering = false, ended = false, pos = 0, dur = 0,
  error = "", active = false }
local plugin
local net = {}

local function deezer_raw(id, title, artist, md5)
  return {
    id = tonumber(id), title = title, duration = 210,
    preview = "https://cdnt-preview.dzcdn.net/api/1/1/e/7/7/0/" .. id .. ".mp3?hdnea=exp=1",
    md5_image = md5 or "8bae8d932aea208fa5a8ecdf1799c423",
    artist = { id = 1, name = artist },
    album = { id = 2, title = "Album " .. id,
      cover_big = "https://cdn-images.dzcdn.net/images/cover/" .. (md5 or "abc") .. "/500x500.jpg" },
  }
end

local function reset_env(opts)
  opts = opts or {}
  bodies = {}
  calls = {}
  after_list = {}
  every_list = {}
  logs = {}
  store_data = opts.store and clone(opts.store) or {}
  last_status = ""
  gain = nil
  now_value = opts.now or 1798497000000
  audio = { gen = 0, playing = false, buffering = false, ended = false, pos = 0, dur = 0,
    error = "", active = false }

  net = {
    deezer = opts.deezer ~= false,
    jamendo = opts.jamendo ~= false,
    archive = opts.archive ~= false,
    openverse429 = opts.openverse429 == true,
    deezer_empty = opts.deezer_empty == true,
    no_track = opts.no_track == true,
    chart = opts.chart ~= false,
  }

  local function add(body)
    bodies[#bodies + 1] = body
    return #bodies
  end

  local function deezer_search_body(q)
    if net.deezer_empty then return add({ data = {}, total = 0 }) end
    local items = {
      deezer_raw(101, "Song One", "Artist A"),
      deezer_raw(102, "Song Two", "Artist B"),
      deezer_raw(103, "Song Three", "Artist C"),
    }
    for _, it in ipairs(items) do it.query = q end
    return add({ data = items, total = #items })
  end

  local function deezer_chart_body()
    local items = { deezer_raw(201, "Chart One", "Pop A"), deezer_raw(202, "Chart Two", "Pop B") }
    return add({ data = items, total = #items })
  end

  local function jamendo_body()
    return add({ result_count = 2, results = {
      {
        id = "ov-1", title = "Jam Track", creator = "Jam Artist", source = "jamendo",
        duration = 214000, thumbnail = "https://api.openverse.org/v1/audio/ov-1/thumb/",
        url = "https://prod-1.storage.jamendo.com/?trackid=923463&format=mp32",
        foreign_landing_url = "https://www.jamendo.com/track/923463", license = "by",
      },
      {
        id = "ov-2", title = "Other Track", creator = "Other", source = "freesound",
        duration = 30000, url = "https://cdn.freesound.org/x.mp3",
      },
    } })
  end

  local function archive_search_body()
    return add({ response = { numFound = 2, docs = {
      { identifier = "DWK123", title = "Curses From Past Times", creator = "ProleteR" },
      { identifier = "NETL001", title = "Second Item", creator = { "Various" } },
    } } })
  end

  local function archive_files_body()
    return add({ result = {
      { name = "DWK123_meta.xml", format = "Metadata" },
      { name = "Track One.mp3", format = "VBR MP3", length = "04:29", title = "April Showers",
        creator = "ProleteR", album = "Curses From Past Times", track = "01" },
      { name = "Track Two.mp3", format = "VBR MP3", length = "215.5", title = "", creator = "",
        album = "", track = "02" },
      { name = "cover.jpg", format = "JPEG" },
    } })
  end

  local function fetch(url, fopts)
    calls[#calls + 1] = { url = url, opts = clone(fopts or {}) }
    assert(type(fopts) == "table", "fetch без таблицы параметров: " .. tostring(url))
    assert(tonumber(fopts.timeout_ms), "fetch без timeout_ms: " .. tostring(url))
    if url:find("api.deezer.com/chart", 1, true) then
      if not net.chart then return { ok = false, status = 500, body = "" } end
      return { ok = true, status = 200, body = tostring(deezer_chart_body()) }
    elseif url:find("api.deezer.com/search", 1, true) then
      if not net.deezer then return { ok = false, status = 500, body = "" } end
      local q = url:match("q=([^&]*)") or ""
      return { ok = true, status = 200, body = tostring(deezer_search_body(q)) }
    elseif url:find("api.deezer.com/track/", 1, true) then
      if not net.deezer then return { ok = false, status = 500, body = "" } end
      local id = url:match("track/(%d+)")
      if id ~= "101" then return { ok = false, status = 404, body = "" } end
      return { ok = true, status = 200, body = tostring(add(deezer_raw(101, "Song One", "Artist A"))) }
    elseif url:find("api.openverse.org", 1, true) then
      if net.openverse429 then return { ok = false, status = 429, body = "" } end
      if not net.jamendo then return { ok = false, status = 500, body = "" } end
      return { ok = true, status = 200, body = tostring(jamendo_body()) }
    elseif url:find("archive.org/advancedsearch", 1, true) then
      if not net.archive then return { ok = false, status = 500, body = "" } end
      return { ok = true, status = 200, body = tostring(archive_search_body()) }
    elseif url:find("archive.org/metadata/", 1, true) then
      if not net.archive then return { ok = false, status = 500, body = "" } end
      return { ok = true, status = 200, body = tostring(archive_files_body()) }
    end
    error("mock fetch: неизвестный адрес " .. tostring(url))
  end

  jarvis = {
    settings = {
      source = opts.source or "auto",
      radio = opts.radio ~= false,
      save = true,
    },
    info = { timezone = "Europe/Moscow", city = "Заречный", language = "ru" },
    now = function() return now_value end,
    norm = norm_text,
    urlencode = function(s)
      return (tostring(s):gsub("[^%w%-_.~]", function(c) return string.format("%%%02X", c:byte()) end))
    end,
    random = function(lo, hi) return math.floor((lo + hi) / 2) end,
    status = function(s) last_status = tostring(s or "") end,
    log = function(s) logs[#logs + 1] = tostring(s or "") end,
    json = {
      encode = function() return "{}" end,
      decode = function(text)
        local t = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if t == "[]" or t == "{}" then return {} end
        local idx = tonumber(t)
        if idx and bodies[idx] then return clone(bodies[idx]) end
        error("mock json.decode: неизвестное тело " .. t)
      end,
    },
    store = {
      get = function(key) return clone(store_data[key]) end,
      set = function(key, value) store_data[key] = value == nil and nil or clone(value) end,
    },
    timers = {
      after = function(ms, fn)
        assert(type(ms) == "number" and ms >= 0, "after: плохой интервал")
        after_list[#after_list + 1] = fn
        return #after_list
      end,
      every = function(ms, fn)
        assert(type(ms) == "number" and ms >= 100, "every: плохой интервал")
        every_list[#every_list + 1] = fn
        return #every_list
      end,
      cancel = function() return true end,
    },
    audio = {
      play = function(url, aopts)
        calls[#calls + 1] = { url = "audio.play", method = "audio.play",
          audio_url = url, opts = clone(aopts or {}) }
        audio.gen = audio.gen + 1
        audio.playing = true
        audio.buffering = false
        audio.ended = false
        audio.active = true
        audio.pos = (aopts and aopts.start_sec) or 0
        audio.dur = (aopts and aopts.duration) or 0
        audio.error = ""
        return { ok = true, generation = audio.gen }
      end,
      stop = function()
        audio.playing = false
        audio.buffering = false
        audio.ended = false
        audio.active = false
        return true
      end,
      set_gain = function(v) gain = v return true end,
      state = function()
        return { active = audio.active, playing = audio.playing, buffering = audio.buffering,
          ended = audio.ended, pos = audio.pos, dur = audio.dur, error = audio.error,
          generation = audio.gen }
      end,
    },
  }
  jarvis.fetch = fetch
  plugin = dofile("main.lua")
  plugin.init()
end

local function run_timers(max_steps)
  local steps = 0
  while #after_list > 0 do
    local list = after_list
    after_list = {}
    for _, fn in ipairs(list) do fn() end
    steps = steps + 1
    if steps > (max_steps or 40) then error("таймеры не остановились") end
  end
end

local function run_every()
  for _, fn in ipairs(every_list) do fn() end
end

local function assert_eq(actual, expected, label)
  if actual ~= expected then
    error(label .. ": ожидалось «" .. tostring(expected) .. "», получено «" .. tostring(actual) .. "»")
  end
end

local function assert_true(value, label)
  if not value then error(label .. ": ожидалось истинное значение") end
end

local function contains(haystack, needle, label)
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error(label .. ": нет «" .. needle .. "» в «" .. tostring(haystack) .. "»")
  end
end

local function music(op, args)
  return plugin.music({ op = op, args = args or {} })
end

local function music_err(op, args)
  local ok, err = pcall(plugin.music, { op = op, args = args or {} })
  assert_true(not ok, op .. ": ожидалась ошибка")
  return tostring(err)
end

local function snapshot()
  return music("snapshot").value
end

local function audio_plays()
  local out = {}
  for _, c in ipairs(calls) do
    if c.url == "audio.play" then out[#out + 1] = c end
  end
  return out
end

local function find_call(fragment)
  for _, c in ipairs(calls) do
    if type(c.url) == "string" and c.url:find(fragment, 1, true) then return c end
  end
  return nil
end
