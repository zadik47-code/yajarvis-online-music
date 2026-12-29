-- Онлайн-музыка — музыкальный провайдер для YaJarvis без аккаунтов и ключей.
-- Источники: Deezer (30-секундные превью, MP3), Jamendo через Openverse (полные треки),
-- Internet Archive (полные треки) и прямые MP3-потоки радио из белого списка.
-- Сеть и декодирование MP3 выполняет ядро: jarvis.fetch / jarvis.audio.
-- min_core: 0.11.3 (jarvis.audio, jarvis.norm, jarvis.urlencode, jarvis.store).

local HISTORY_LIMIT = 30
local LIKED_LIMIT = 200
local QUEUE_LIMIT = 40
local CACHE_TTL_MS = 10 * 60 * 1000
local TICK_MS = 400
local STEP_TIMEOUT = 1200
local ARCHIVE_TIMEOUT = 1500
local PREVIEW_SEC = 30

-- Белый список радио: только HTTPS и только проверенные MP3-потоки без заголовков.
local STATIONS = {
  { key = "radioparadise", name = "Radio Paradise", tags = "рок, поп, инди",
    url = "https://stream.radioparadise.com/mp3-128" },
  { key = "radioparadise192", name = "Radio Paradise 192", tags = "рок, поп, инди",
    url = "https://stream.radioparadise.com/mp3-192" },
  { key = "anonfm", name = "Anon.FM", tags = "электроника, джаз, dnb",
    url = "https://icecast.anon.fm/radio" },
  { key = "armisa", name = "Radio Armisa", tags = "итальянская эстрада",
    url = "https://onair.armisa.it/listen/armisa/radio.mp3" },
  { key = "eurodance90", name = "EuroDance 90", tags = "евродэнс 90-х",
    url = "https://stream-eurodance90.fr/radio/8000/128.mp3" },
  { key = "mangoradio", name = "MANGORADIO", tags = "разное",
    url = "https://mangoradio.stream.laut.fm/mangoradio" },
  { key = "swr3", name = "SWR3", tags = "немецкий поп и рок",
    url = "https://liveradio.swr.de/sw282p3/swr3/play.mp3" },
}

-- Запросы для «включи музыку»: чарты Deezer сезонные, поэтому берём жанры.
local KEYWORDS = {
  "jazz", "lofi", "rock", "electronic", "piano", "chillout",
  "hip hop", "soul", "blues", "классика", "джаз", "рок",
}

local function arr(t)
  if type(t) ~= "table" or #t == 0 then
    return jarvis.json.decode("[]")
  end
  return t
end

local function trim(s)
  return tostring(s or ""):match("^%s*(.-)%s*$")
end

local function norm(s)
  return jarvis.norm(tostring(s or ""))
end

local function log(msg)
  pcall(jarvis.log, "Онлайн-музыка: " .. tostring(msg))
end

-- Ошибки Lua выглядят как «main.lua:123: текст»; в карточке оставляем только текст.
local function clean_error(err)
  local text = tostring(err or "")
  text = text:gsub("^[^:]*%.lua:%d+:%s*", "")
  text = text:gsub("^.-:error:%s*", "")
  return trim(text)
end

local function now_ms()
  return tonumber(jarvis.now()) or 0
end

-- Ядро даёт на один вызов около 2 с чистого времени Lua (плюс сон внутри fetch).
-- Держим запас и не начинаем новый сетевой этап, если время почти вышло.
local CALL_BUDGET_MS = 1700
local call_started = 0

local function enter_call()
  call_started = now_ms()
end

local function time_left()
  return CALL_BUDGET_MS - (now_ms() - call_started)
end

local function can_fetch(need_ms)
  return time_left() >= (need_ms or 500)
end

local function empty_track()
  return { ID = "", Title = "", Author = "", Album = "", Art = "", Url = "", Duration = 0, Source = "" }
end

local cfg = {
  source = "auto", -- auto | deezer | jamendo | archive
  radio = true,
  store = true,
}

local state = {
  phase = "idle", -- idle | loading | buffering | playing | paused
  track = empty_track(),
  pos = 0,
  dur = 0,
  queue = {},
  prev_stack = {},
  history = {},
  repeat_mode = "off", -- off | all | one
  radio = true,
  error = "",
  source = "", -- deezer | jamendo | archive | radio
  audio_gen = 0,
  errors = 0,
  run = 0,
  job = nil,
  cached = nil, -- { q = "...", at = 0, tracks = {...} }
  liked = {},
  known = {},
  known_order = {},
  origin = "",
}

local function is_active()
  return state.phase ~= "idle"
end

local function is_playing()
  return state.phase == "playing" or state.phase == "buffering"
end

-- ---------- Настройки и хранилище ----------

local function refresh_status_badge()
  if not jarvis.status then return end
  if state.phase == "idle" then
    pcall(jarvis.status, "Онлайн-музыка: готова")
  end
end

local function apply_settings(s)
  s = type(s) == "table" and s or {}
  local src = trim(s.source)
  if src == "auto" or src == "deezer" or src == "jamendo" or src == "archive" then
    cfg.source = src
  end
  cfg.radio = s.radio ~= false
  cfg.store = s.save ~= false
  state.radio = cfg.radio
  refresh_status_badge()
end

local function store_get(key)
  if not jarvis.store then return nil end
  local ok, value = pcall(jarvis.store.get, key)
  if ok then return value end
  return nil
end

local function store_set(key, value)
  if not jarvis.store or not cfg.store then return end
  pcall(jarvis.store.set, key, value)
end

-- «Updated» нужно ядру: по нему оно сливает историю разных источников по времени.
-- «Fetched» помнит, когда ссылка на превью Deezer была подписана.
local function track_public(t, updated)
  return {
    ID = trim(t.ID), Title = trim(t.Title), Author = trim(t.Author),
    Album = trim(t.Album), Art = trim(t.Art), Url = trim(t.Url),
    Duration = tonumber(t.Duration) or 0, Source = trim(t.Source),
    Updated = tonumber(updated or t.Updated) or 0,
    Fetched = tonumber(t.Fetched) or 0,
  }
end

-- Панель присылает в лайк/очередь только id, поэтому метаданные запоминаем сразу.
-- Список ограничен: старые записи вытесняются, память не растёт.
local KNOWN_LIMIT = 400

local function remember(t)
  if type(t) ~= "table" then return t end
  local id = trim(t.ID)
  if id == "" then return t end
  if not state.known[id] then
    state.known_order[#state.known_order + 1] = id
    if #state.known_order > KNOWN_LIMIT then
      local old = table.remove(state.known_order, 1)
      if old and old ~= id then
        state.known[old] = nil
      end
    end
  end
  state.known[id] = track_public(t)
  return t
end

local function save_liked()
  local list = {}
  for _, t in pairs(state.liked) do
    list[#list + 1] = track_public(t)
    if #list >= LIKED_LIMIT then break end
  end
  store_set("liked", list)
end

local function load_liked()
  local list = store_get("liked")
  state.liked = {}
  if type(list) ~= "table" then return end
  for _, t in ipairs(list) do
    local entry = track_public(t)
    if entry.ID ~= "" then
      state.liked[entry.ID] = entry
      remember(entry)
    end
  end
end

local function save_history()
  local list = {}
  for i = 1, math.min(HISTORY_LIMIT, #state.history) do
    list[i] = state.history[i]
  end
  store_set("history", list)
end

local function load_history()
  local list = store_get("history")
  state.history = {}
  if type(list) ~= "table" then return end
  for _, t in ipairs(list) do
    local entry = track_public(t)
    if entry.ID ~= "" then
      state.history[#state.history + 1] = entry
      remember(entry)
    end
  end
end

-- ---------- Сеть ----------

-- Один запрос: возвращает таблицу JSON или nil и короткий текст ошибки.
local function fetch_json(url, timeout_ms)
  local t = tonumber(timeout_ms) or STEP_TIMEOUT
  -- Ядро обрывает вызов на 2 с; не начинаем запрос, если он не успеет.
  if not can_fetch(t) then
    return nil, "не хватило времени на запрос"
  end
  local opts = { timeout_ms = t }
  local ok, res = pcall(jarvis.fetch, url, opts)
  if not ok then
    return nil, "сеть: " .. clean_error(res)
  end
  if type(res) ~= "table" then
    return nil, "пустой ответ"
  end
  if res.ok ~= true then
    return nil, "HTTP " .. tostring(res.status or 0)
  end
  local body = tostring(res.body or "")
  if body == "" then
    return nil, "пустой ответ"
  end
  local okd, data = pcall(jarvis.json.decode, body)
  if not okd or type(data) ~= "table" then
    return nil, "не разобрал ответ"
  end
  return data, ""
end

-- ---------- Источник: Deezer ----------

local function cover_from_md5(md5)
  local hash = trim(md5)
  if hash == "" then return "" end
  return "https://cdn-images.dzcdn.net/images/cover/" .. hash .. "/600x600-000000-80-0-0.jpg"
end

local function deezer_track(raw)
  if type(raw) ~= "table" then return nil end
  local preview = trim(raw.preview)
  local id = trim(raw.id)
  if preview == "" or id == "" then return nil end
  local artist = ""
  if type(raw.artist) == "table" then artist = trim(raw.artist.name) end
  local album, cover = "", ""
  if type(raw.album) == "table" then
    album = trim(raw.album.title)
    cover = trim(raw.album.cover_big)
    if cover == "" then cover = trim(raw.album.cover_xl) end
    if cover == "" then cover = trim(raw.album.cover_medium) end
  end
  if cover == "" then cover = cover_from_md5(raw.md5_image) end
  return {
    ID = "deezer:" .. id,
    Title = trim(raw.title),
    Author = artist,
    Album = album,
    Art = cover,
    Url = preview,
    Duration = PREVIEW_SEC,
    Source = "deezer",
    Fetched = now_ms(), -- подпись ссылки живёт ~15 минут, старые ссылки обновляем
  }
end

local function deezer_search(query, limit)
  local q = trim(query)
  if q == "" then return {} end
  local action = "search?q=" .. jarvis.urlencode(q) .. "&limit=" .. tostring(limit or 12)
  local data, err = fetch_json("https://api.deezer.com/" .. action, STEP_TIMEOUT)
  if not data then return {}, err end
  local out = {}
  if type(data.data) == "table" then
    for _, raw in ipairs(data.data) do
      local t = deezer_track(raw)
      if t then out[#out + 1] = remember(t) end
    end
  end
  return out, ""
end

local function deezer_chart(limit)
  local data, err = fetch_json("https://api.deezer.com/chart/0/tracks?limit=" .. tostring(limit or 12), STEP_TIMEOUT)
  if not data then return {}, err end
  local out = {}
  if type(data.data) == "table" then
    for _, raw in ipairs(data.data) do
      local t = deezer_track(raw)
      if t then out[#out + 1] = remember(t) end
    end
  end
  return out, ""
end

-- ---------- Источник: Jamendo через Openverse (полные треки) ----------

local function jamendo_track(raw)
  if type(raw) ~= "table" then return nil end
  if trim(raw.source) ~= "jamendo" then return nil end
  local url = trim(raw.url)
  local id = url:match("trackid=(%d+)") or trim(raw.id)
  if url == "" or id == "" then return nil end
  if not url:find("storage.jamendo.com", 1, true) then return nil end
  local dur = tonumber(raw.duration) or 0
  if dur > 0 then dur = dur / 1000 end
  return {
    ID = "jamendo:" .. id,
    Title = trim(raw.title),
    Author = trim(raw.creator),
    Album = "Jamendo",
    Art = trim(raw.thumbnail),
    Url = url,
    Duration = dur,
    Source = "jamendo",
  }
end

local function jamendo_search(query)
  local q = trim(query)
  if q == "" then return {} end
  local url = "https://api.openverse.org/v1/audio/?q=" .. jarvis.urlencode(q)
    .. "&page_size=5&source=jamendo"
  local data, err = fetch_json(url, STEP_TIMEOUT)
  if not data then return {}, err end
  local out = {}
  if type(data.results) == "table" then
    for _, raw in ipairs(data.results) do
      local t = jamendo_track(raw)
      if t then out[#out + 1] = remember(t) end
    end
  end
  return out, ""
end
-- ---------- Источник: Internet Archive (полные треки) ----------

local function parse_length(value)
  local text = trim(value)
  if text == "" then return 0 end
  local m, s = text:match("^(%d+):(%d%d)$")
  if m then
    return (tonumber(m) or 0) * 60 + (tonumber(s) or 0)
  end
  return tonumber(text) or 0
end

local function archive_search(query, rows)
  local q = trim(query)
  if q == "" then
    q = "collection:(netlabels) AND mediatype:(audio)"
  else
    q = "(" .. q .. ") AND mediatype:(audio)"
  end
  local url = "https://archive.org/advancedsearch.php?q=" .. jarvis.urlencode(q)
    .. "&fl%5B%5D=identifier&fl%5B%5D=title&fl%5B%5D=creator&fl%5B%5D=year"
    .. "&rows=" .. tostring(rows or 4) .. "&page=1&output=json&sort%5B%5D=downloads+desc"
  local data, err = fetch_json(url, ARCHIVE_TIMEOUT)
  if not data then return {}, err end
  local docs = type(data.response) == "table" and data.response.docs or nil
  local out = {}
  if type(docs) == "table" then
    for _, doc in ipairs(docs) do
      local id = trim(doc.identifier)
      if id ~= "" then
        out[#out + 1] = {
          id = id,
          title = trim(doc.title),
          creator = type(doc.creator) == "table" and trim(doc.creator[1]) or trim(doc.creator),
        }
      end
    end
  end
  return out, ""
end

local function archive_tracks(identifier)
  local id = trim(identifier)
  if id == "" then return {}, "нет идентификатора" end
  local data, err = fetch_json("https://archive.org/metadata/" .. jarvis.urlencode(id) .. "/files", ARCHIVE_TIMEOUT)
  if not data then return {}, err end
  local files = data.result
  if type(files) ~= "table" then return {}, "нет файлов" end
  local out = {}
  for _, f in ipairs(files) do
    local name = trim(f.name)
    if name:lower():match("%.mp3$") then
      local dur = parse_length(f.length)
      if dur > 0 and dur <= 3600 then
        out[#out + 1] = remember({
          ID = "archive:" .. id .. "/" .. name,
          Title = trim(f.title) ~= "" and trim(f.title) or name:gsub("%.mp3$", ""),
          Author = trim(f.creator) ~= "" and trim(f.creator) or trim(f.artist),
          Album = trim(f.album),
          Art = "https://archive.org/services/img/" .. id,
          Url = "https://archive.org/download/" .. id .. "/" .. jarvis.urlencode(name),
          Duration = dur,
          Source = "archive",
        })
      end
    end
    if #out >= 12 then break end
  end
  return out, ""
end

-- ---------- Радио (белый список) ----------

local function station_track(st, index)
  return {
    ID = "radio:" .. st.key,
    Title = st.name,
    Author = st.tags,
    Album = "Радио",
    Art = "",
    Url = st.url,
    Duration = 0,
    Source = "radio",
    Station = index,
  }
end

local function radio_matches(query)
  local n = norm(query)
  local out = {}
  for i, st in ipairs(STATIONS) do
    local hay = norm(st.name .. " " .. st.tags .. " " .. st.key)
    if n == "" or hay:find(n, 1, true) then
      out[#out + 1] = station_track(st, i)
    end
  end
  if #out == 0 then
    for i, st in ipairs(STATIONS) do out[#out + 1] = station_track(st, i) end
  end
  return out
end

-- ---------- Воспроизведение ----------

local function stop_audio_only()
  if jarvis.audio then pcall(jarvis.audio.stop) end
  state.audio_gen = state.audio_gen + 1
end

local function halt(pause)
  stop_audio_only()
  if pause and is_active() and state.track.ID ~= "" then
    state.phase = "paused"
  else
    state.phase = "idle"
    state.track = empty_track()
    state.pos = 0
    state.dur = 0
    state.error = ""
  end
end

local function push_prev(track)
  if not track or trim(track.ID) == "" then return end
  local last = state.prev_stack[#state.prev_stack]
  if not last or last.ID ~= track.ID then
    state.prev_stack[#state.prev_stack + 1] = track
    if #state.prev_stack > 30 then table.remove(state.prev_stack, 1) end
  end
end

local function record_history(track)
  local entry = track_public(track, now_ms())
  entry.ID = trim(track.ID)
  local next_hist = { entry }
  for _, old in ipairs(state.history) do
    if old.ID ~= entry.ID then
      next_hist[#next_hist + 1] = old
      if #next_hist >= HISTORY_LIMIT then break end
    end
  end
  state.history = next_hist
  save_history()
end

-- Превью Deezer подписаны на ~15 минут: перед запуском обновляем старую ссылку.
local function refresh_preview(track)
  if trim(track.Source) ~= "deezer" then return track end
  local fetched = tonumber(track.Fetched) or 0
  if fetched > 0 and now_ms() - fetched < 10 * 60 * 1000 then return track end
  local id = trim(track.ID):match("^deezer:(%d+)$")
  if not id or not can_fetch(STEP_TIMEOUT) then return track end
  local data = fetch_json("https://api.deezer.com/track/" .. jarvis.urlencode(id), STEP_TIMEOUT)
  local fresh = data and deezer_track(data)
  if not fresh or trim(fresh.Url) == "" then return track end
  if trim(fresh.Title) == "" then fresh.Title = trim(track.Title) end
  if trim(fresh.Author) == "" then fresh.Author = trim(track.Author) end
  fresh.ID = trim(track.ID)
  remember(fresh)
  return fresh
end

local function start_track(track, start_sec)
  if not track or trim(track.Url) == "" then error("Не нашёл MP3-поток для этого трека") end
  track = refresh_preview(track)
  remember(track)
  start_sec = tonumber(start_sec) or 0
  if start_sec < 0 then start_sec = 0 end
  if is_active() and state.track.ID ~= "" and state.track.ID ~= track.ID then
    push_prev(state.track)
  end
  state.track = track
  state.source = track.Source or ""
  state.pos = start_sec
  state.dur = tonumber(track.Duration) or 0
  state.phase = "buffering"
  state.error = ""
  state.errors = 0
  record_history(track)
  local res = jarvis.audio.play(track.Url, {
    start_sec = start_sec,
    duration = tonumber(track.Duration) or 0,
  })
  state.audio_gen = tonumber(type(res) == "table" and res.generation) or (state.audio_gen + 1)
  return track
end

local function begin_list(tracks, origin)
  local list = {}
  for _, t in ipairs(tracks or {}) do list[#list + 1] = t end
  local first = table.remove(list, 1)
  if not first then error("Ничего не нашёл") end
  state.queue = {}
  for _, t in ipairs(list) do
    if #state.queue < QUEUE_LIMIT then state.queue[#state.queue + 1] = t end
  end
  state.origin = origin or "search"
  return start_track(first, 0)
end

local function advance_next(skip)
  if state.repeat_mode == "one" and not skip and state.track.ID ~= "" then
    return start_track(state.track, 0)
  end
  if #state.queue > 0 then
    local nxt = table.remove(state.queue, 1)
    return start_track(nxt, 0)
  end
  if state.repeat_mode == "all" and #state.history > 0 then
    local list = {}
    for _, t in ipairs(state.history) do
      if t.ID ~= state.track.ID then list[#list + 1] = t end
    end
    if #list > 0 then return begin_list(list, "history") end
  end
  halt(false)
  return nil
end
-- ---------- Состояние для ядра ----------

local function remote_state()
  local active = is_active()
  local status_text
  if state.phase == "idle" then
    status_text = state.error ~= "" and state.error or "Сейчас ничего не играет"
  elseif state.phase == "loading" then
    status_text = "Ищу музыку в интернете"
  elseif state.phase == "paused" then
    status_text = "На паузе «" .. state.track.Title .. "»"
  else
    local author = state.track.Author ~= "" and (state.track.Author .. " — ") or ""
    status_text = "Играет " .. author .. "«" .. state.track.Title .. "»"
  end
  return {
    playing = is_playing(),
    active = active,
    paused = state.phase == "paused",
    proposal = false,
    personal_search = false,
    ["repeat"] = state.repeat_mode == "one",
    cur = active and state.track or empty_track(),
    pos = active and (math.floor((state.pos or 0) * 10 + 0.5) / 10) or 0,
    status = status_text,
  }
end

local function ok_reply(value)
  return { state = remote_state(), value = value }
end

local function liked_list()
  local out = {}
  for id in pairs(state.liked) do out[#out + 1] = id end
  return out
end

local function build_snapshot()
  local active = is_active()
  local next_list = {}
  for _, t in ipairs(state.queue) do
    next_list[#next_list + 1] = t
    if #next_list >= 50 then break end
  end
  local hist = {}
  for i = 1, math.min(HISTORY_LIMIT, #state.history) do hist[i] = state.history[i] end
  local tr = active and state.track or empty_track()
  local dur = 0
  if active then
    dur = (state.dur and state.dur > 0) and state.dur or (tonumber(tr.Duration) or 0)
  end
  return {
    source = "online-music",
    source_name = "Онлайн-музыка",
    media = "music",
    playing = is_playing(),
    paused = state.phase == "paused",
    loading = state.phase == "loading" or state.phase == "buffering",
    track = tr,
    album = active and tr.Album or "",
    cover = active and tr.Art or "",
    link = active and tr.Url or "",
    pos = active and (state.pos or 0) or 0,
    dur = dur,
    next = arr(next_list),
    queue = #state.queue,
    can_reorder = true,
    can_like = true,
    repeat_mode = state.repeat_mode,
    ["repeat"] = state.repeat_mode == "one",
    radio = state.radio,
    liked = state.liked[tr.ID] ~= nil,
    liked_ids = arr(liked_list()),
    history = arr(hist),
    error = state.error or "",
  }
end

-- ---------- Отслеживание звука ----------

local function on_tick()
  enter_call()
  if not (state.phase == "playing" or state.phase == "buffering") then return end
  if not jarvis.audio then return end
  local ast = jarvis.audio.state()
  if type(ast) ~= "table" or tonumber(ast.generation) ~= state.audio_gen then return end
  if ast.playing then
    state.phase = "playing"
    state.pos = tonumber(ast.pos) or state.pos
    if (tonumber(ast.dur) or 0) > 0 then state.dur = tonumber(ast.dur) end
    state.errors = 0
  elseif ast.ended then
    local err = trim(ast.error)
    if err ~= "" then
      log(err)
      state.error = err
      state.errors = (state.errors or 0) + 1
      if state.errors >= 3 then
        halt(false)
        state.error = err
        return
      end
      pcall(advance_next, true)
    else
      state.errors = 0
      pcall(advance_next, false)
    end
  end
end

-- ---------- Планировщик поиска ----------

local function schedule(fn, delay)
  if not jarvis.timers then return end
  pcall(jarvis.timers.after, delay or 20, function()
    enter_call()
    local ok, err = pcall(fn)
    if not ok then log("шаг поиска: " .. tostring(err)) end
  end)
end

local run_stage, finish_play

local function job_alive(job)
  return job ~= nil and state.job == job
end

local function pick_keyword()
  local i = math.floor((tonumber(jarvis.now()) or 0) / 1000) % #KEYWORDS + 1
  return KEYWORDS[i]
end

-- Следующий этап: deezer -> jamendo -> archive (поиск) -> archive (файлы) -> радио.
local ALL_STAGES = { "deezer", "jamendo", "archive", "archive_files", "radio" }

local function stage_allowed(name, job)
  if cfg.source == "deezer" then return name == "deezer" end
  if cfg.source == "jamendo" then return name == "jamendo" end
  if cfg.source == "archive" then return name == "archive" or name == "archive_files" end
  if name == "radio" then return cfg.radio end
  if name == "archive_files" then
    return job.identifiers ~= nil and #job.identifiers > 0
  end
  return true
end

local function next_stage(job, from)
  local start = 1
  for i, name in ipairs(ALL_STAGES) do
    if name == from then start = i + 1 break end
  end
  for i = start, #ALL_STAGES do
    local name = ALL_STAGES[i]
    if stage_allowed(name, job) then
      schedule(function()
        if job_alive(job) then run_stage(job, name) end
      end, 20)
      return
    end
  end
  -- Ничего не нашли: останавливаемся с понятным текстом.
  if job_alive(job) then
    state.phase = "idle"
    state.job = nil
    state.error = "Не нашёл музыку по запросу «" .. tostring(job.query) .. "»"
    log(state.error)
    pcall(jarvis.status, "Онлайн-музыка: " .. state.error)
  end
end

finish_play = function(job, tracks, origin)
  if not job_alive(job) then return end
  state.job = nil
  state.errors = 0
  if job.shuffle then
    local list = {}
    while #tracks > 0 do
      local i = math.random(#tracks)
      list[#list + 1] = table.remove(tracks, i)
    end
    tracks = list
  end
  local ok, err = pcall(begin_list, tracks, origin)
  if not ok then
    state.phase = "idle"
    state.error = clean_error(err)
    log(state.error)
  end
end

run_stage = function(job, name)
  if name == "deezer" then
    local query = job.query
    if job.kind == "random" or trim(query) == "" then query = job.keyword or pick_keyword() end
    local list, err = deezer_search(query, 12)
    if #list > 0 then return finish_play(job, list, "deezer") end
    log("deezer: " .. tostring(err))
    if job.kind == "random" or trim(job.query) == "" then
      local chart, cerr = deezer_chart(12)
      if #chart > 0 then return finish_play(job, chart, "chart") end
      log("чарт: " .. tostring(cerr))
    end
  elseif name == "jamendo" then
    local list, err = jamendo_search(job.query)
    if #list > 0 then return finish_play(job, list, "jamendo") end
    log("openverse: " .. tostring(err))
  elseif name == "archive" then
    local list, err = archive_search(job.query, 4)
    if #list > 0 then
      job.identifiers = list
      return next_stage(job, "archive")
    end
    log("archive: " .. tostring(err))
  elseif name == "archive_files" then
    local ids = job.identifiers or {}
    local collected = {}
    for _, item in ipairs(ids) do
      if #collected >= 12 then break end
      local tracks = archive_tracks(item.id)
      for _, t in ipairs(tracks) do
        if t.Title == "" then t.Title = item.title end
        if t.Author == "" then t.Author = item.creator end
        collected[#collected + 1] = t
      end
      if #collected > 0 then break end
    end
    if #collected > 0 then return finish_play(job, collected, "archive") end
  elseif name == "radio" then
    local list = radio_matches(job.query)
    if #list > 0 then return finish_play(job, list, "radio") end
  end
  next_stage(job, name)
end
-- ---------- Запуск по запросу ----------

local function cached_job(query, shuffle)
  local c = state.cached
  local nq = norm(query)
  if c and nq ~= "" and c.q == nq and now_ms() - c.at < CACHE_TTL_MS and #c.tracks > 0 then
    local list = {}
    for _, t in ipairs(c.tracks) do list[#list + 1] = t end
    local job = { query = query, kind = "search", shuffle = shuffle }
    state.job = job
    finish_play(job, list, c.origin or "cache")
    return true
  end
  return false
end

local function play_query(query, opts)
  opts = opts or {}
  local q = trim(query)
  local kind = opts.kind or "search"
  if kind == "search" and q ~= "" and not opts.fresh then
    if cached_job(q, opts.shuffle) then return true end
  end
  local job = {
    query = q,
    kind = kind,
    shuffle = opts.shuffle == true,
    keyword = opts.keyword,
  }
  state.run = state.run + 1
  state.job = job
  state.phase = "loading"
  state.error = ""
  local first = "deezer"
  if cfg.source == "jamendo" then first = "jamendo"
  elseif cfg.source == "archive" then first = "archive"
  elseif cfg.source == "deezer" then first = "deezer" end
  schedule(function()
    if job_alive(job) then run_stage(job, first) end
  end, 20)
  return true
end

local function play_radio(key_or_query)
  local want = trim(key_or_query)
  local list = {}
  if want == "" then
    list = radio_matches("")
  else
    local nk = want:lower()
    for i, st in ipairs(STATIONS) do
      if st.key == nk then list = { station_track(st, i) } break end
    end
    if #list == 0 then
      local all = radio_matches(want)
      for _, t in ipairs(all) do
        local st = STATIONS[t.Station]
        if st and norm(want) ~= "" and norm(st.name .. " " .. st.tags):find(norm(want), 1, true) then
          list[#list + 1] = t
        end
      end
      if #list == 0 then list = all end
    end
  end
  state.job = nil
  return begin_list(list, "radio")
end

local function do_search(query, limit)
  local q = trim(query)
  if q == "" then return {} end
  local list, err = deezer_search(q, limit or 8)
  if #list > 0 then return list, "deezer", "" end
  local jlist, jerr = jamendo_search(q)
  if #jlist > 0 then return jlist, "jamendo", "" end
  local alist, aerr = archive_search(q, 2)
  if #alist > 0 then
    local tracks = archive_tracks(alist[1].id)
    if #tracks > 0 then
      local out = {}
      for _, t in ipairs(tracks) do
        if t.Title == "" then t.Title = alist[1].title end
        if t.Author == "" then t.Author = alist[1].creator end
        out[#out + 1] = t
      end
      return out, "archive", ""
    end
  end
  return {}, "", (err ~= "" and err) or (jerr ~= "" and jerr) or aerr or "ничего не найдено"
end

-- ---------- Разбор фраз ----------

local PLAY_LEADS = { "включи ", "поставь ", "запусти ", "сыграй ", "играй ", "вруби " }
local STOP_WORDS = {
  ["стоп"] = true, ["стоп музыка"] = true, ["останови музыку"] = true,
  ["выключи музыку"] = true, ["хватит музыки"] = true, ["тишина"] = true,
}

local function strip_leads(text)
  local n = trim(text)
  local changed = true
  while changed do
    changed = false
    for _, lead in ipairs({ "эй ", "слушай ", "джарвис ", "jarvis ", "алиса ", "пожалуйста " }) do
      if n:sub(1, #lead) == lead then
        n = trim(n:sub(#lead + 1))
        changed = true
      end
    end
  end
  return n
end

local function parse_fast_command(raw)
  local n = strip_leads(raw)
  if n == "" then return nil end
  if n:find("ютуб", 1, true) or n:find("youtube", 1, true) then return nil end
  if STOP_WORDS[n] then return { kind = "stop" } end
  if n == "пауза" or n == "на паузу" then return { kind = "pause" } end
  if n == "продолжи" or n == "дальше играй" or n == "сними с паузы" then return { kind = "resume" } end
  if n == "следующий" or n == "следующий трек" or n == "дальше" or n == "переключи" then
    return { kind = "next" }
  end
  if n == "предыдущий" or n == "предыдущий трек" or n == "назад" then return { kind = "prev" } end

  local has_play = false
  for _, lead in ipairs(PLAY_LEADS) do
    if n:sub(1, #lead) == lead then has_play = true break end
  end
  local is_radio = n:find("радио", 1, true) ~= nil
  local is_music = false
  for _, w in ipairs({ "музык", "онлайн", "что нибудь", "что-нибудь", "посоветуй", "песн" }) do
    if n:find(w, 1, true) then is_music = true break end
  end
  if not has_play and not (is_radio and is_music) then return nil end

  local body = n
  for _, lead in ipairs(PLAY_LEADS) do
    if body:sub(1, #lead) == lead then
      body = trim(body:sub(#lead + 1))
      break
    end
  end

  if is_radio then
    local q = body
    for _, w in ipairs({ "включи", "поставь", "запусти", "сыграй", "играй", "вруби",
      "радио", "радиостанцию", "поток", "онлайн", "музыку", "музыка" }) do
      q = q:gsub(w, " ")
    end
    q = trim(q:gsub("%s+", " "))
    return { kind = "radio", query = q }
  end

  local generic = body == "" or body == "музыку" or body == "музыка" or body == "онлайн"
    or body == "что нибудь" or body == "что-нибудь" or is_music and #body <= 14
  if generic then
    return { kind = "random", shuffle = n:find("перемеш", 1, true) ~= nil or true }
  end
  if n:find("перемеш", 1, true) then
    return { kind = "search", query = body, shuffle = true }
  end
  return { kind = "search", query = body }
end

local function panel_action(req)
  enter_call()
  req = type(req) == "table" and req or {}
  local action = trim(req.action)
  if action == "check" then
    local list, src, err = do_search("jazz", 3)
    if #list == 0 then
      error("Источники не ответили: " .. tostring(err))
    end
    local tr = list[1]
    return { message = "Онлайн-музыка работает: нашёл «" .. tr.Title .. "» через " .. src .. "." }
  elseif action == "random" then
    play_query("", { kind = "random", keyword = pick_keyword() })
    return { message = "Включаю онлайн-музыку." }
  elseif action == "radio" then
    local tr = play_radio("")
    return { message = "Включаю радио " .. tr.Title .. "." }
  elseif action == "stop" then
    halt(false)
    return { message = "Музыка остановлена." }
  end
  error("Неизвестное действие карточки: " .. action)
end
-- ---------- Разрешение трека по id ----------

local function resolve_track(track_id)
  local sid = trim(track_id)
  if sid == "" then error("Не указан трек") end
  local known = state.known[sid]
  local prefix, rest = sid:match("^([%a]+):(.+)$")
  if prefix == "deezer" then
    -- Подпись ссылки на превью Deezer живёт ~15 минут, поэтому трек берём заново.
    local data = fetch_json("https://api.deezer.com/track/" .. jarvis.urlencode(rest), STEP_TIMEOUT)
    local t = data and deezer_track(data)
    if t then
      remember(t)
      return t
    end
    if known and trim(known.Url) ~= "" then
      local copy = track_public(known)
      copy.ID = sid
      copy.Source = trim(known.Source)
      return copy
    end
    error("Deezer не отдал трек " .. rest)
  end
  if known and trim(known.Url) ~= "" then
    local copy = track_public(known)
    copy.ID = sid
    copy.Source = trim(known.Source)
    return copy
  end
  if prefix == "jamendo" then
    local t = {
      ID = sid, Title = "Jamendo " .. rest, Author = "", Album = "Jamendo", Art = "",
      Url = "https://prod-1.storage.jamendo.com/?trackid=" .. rest .. "&format=mp32",
      Duration = 0, Source = "jamendo",
    }
    remember(t)
    return t
  elseif prefix == "archive" then
    local item, name = rest:match("^([^/]+)/(.+)$")
    if not item then error("Неверный id трека Internet Archive") end
    local t = {
      ID = sid, Title = name:gsub("%.mp3$", ""), Author = "", Album = item,
      Art = "https://archive.org/services/img/" .. item,
      Url = "https://archive.org/download/" .. item .. "/" .. jarvis.urlencode(name),
      Duration = 0, Source = "archive",
    }
    remember(t)
    return t
  elseif prefix == "radio" then
    for i, st in ipairs(STATIONS) do
      if st.key == rest then
        local t = station_track(st, i)
        remember(t)
        return t
      end
    end
  end
  error("Неизвестный трек: " .. sid)
end

-- ---------- Быстрый поиск для интерфейса ----------

local function quick_search(query, limit)
  local q = trim(query)
  if q == "" then return {}, "" end
  local cached = state.cached
  local nq = norm(q)
  if cached and cached.q == nq and now_ms() - cached.at < CACHE_TTL_MS then
    local list = {}
    for _, t in ipairs(cached.tracks) do list[#list + 1] = t end
    return list, cached.origin or "cache"
  end
  local list, err = deezer_search(q, limit or 8)
  local origin = "deezer"
  if #list == 0 then
    local jlist, jerr = jamendo_search(q)
    if #jlist > 0 then
      list, origin = jlist, "jamendo"
    else
      err = (err ~= "" and err) or jerr
    end
  end
  if #list > 0 then
    state.cached = { q = nq, at = now_ms(), tracks = list, origin = origin }
  end
  return list, origin, err
end

-- ---------- Музыкальные операции ----------

local function queue_locate(index, expected)
  local n = tonumber(index)
  if not n or n < 0 or n ~= math.floor(n) then error("Неверная позиция") end
  local pos = n + 1
  local tr = state.queue[pos]
  if not tr or (type(expected) == "string" and expected ~= tr.ID) then
    error("Очередь уже изменилась")
  end
  return pos, tr
end

local function liked_tracks()
  local list = {}
  for _, t in pairs(state.liked) do
    if type(t) == "table" and trim(t.ID) ~= "" and trim(t.Url) ~= "" then
      local copy = track_public(t)
      copy.ID = trim(t.ID)
      list[#list + 1] = copy
    end
  end
  table.sort(list, function(a, b)
    return (tonumber(a.Updated) or 0) > (tonumber(b.Updated) or 0)
  end)
  return list
end

local function playlist_tracks(pid)
  local cid = trim(pid)
  if cid == "liked" then return liked_tracks(), "Мне нравится" end
  if cid == "radio" then return radio_matches(""), "Радио" end
  if cid == "chart" then
    local list = deezer_chart(20)
    return list, "Чарт Deezer"
  end
  return nil, ""
end

local function start_playing_list(tracks, origin, args)
  args = args or {}
  local list = {}
  for _, t in ipairs(tracks or {}) do list[#list + 1] = t end
  if #list == 0 then error("Список пуст") end
  local idx = tonumber(args.index)
  if args.shuffle == true then
    for i = #list, 2, -1 do
      local j = math.random(i)
      list[i], list[j] = list[j], list[i]
    end
  elseif idx and idx >= 1 and idx <= #list then
    local t = table.remove(list, idx)
    table.insert(list, 1, t)
  end
  if args.queue == true and is_active() then
    for _, t in ipairs(list) do
      if #state.queue < QUEUE_LIMIT then state.queue[#state.queue + 1] = t end
    end
    return list[1]
  end
  state.job = nil
  return begin_list(list, origin)
end

local function music(req)
  enter_call()
  req = type(req) == "table" and req or {}
  local op = trim(req.op)
  local args = type(req.args) == "table" and req.args or {}
  if op == "" then op = "state" end

  if op == "state" or op == "status" then
    return ok_reply(remote_state())
  elseif op == "snapshot" then
    return ok_reply(build_snapshot())
  elseif op == "play" then
    local id = trim(args.id)
    if id ~= "" and trim(args.query) == "" then
      local tr = resolve_track(id)
      state.job = nil
      return ok_reply(begin_list({ tr }, "id"))
    end
    local q = trim(args.query)
    if q == "" or args.autoplay == true then
      play_query("", { kind = "random", keyword = pick_keyword() })
      return ok_reply("Ищу музыку в интернете.")
    end
    play_query(q, { shuffle = args.shuffle == true })
    return ok_reply("Ищу «" .. q .. "».")
  elseif op == "play_id" then
    local tr = resolve_track(trim(args.id))
    state.job = nil
    return ok_reply(begin_list({ tr }, "id"))
  elseif op == "play_liked" then
    local list = liked_tracks()
    if #list == 0 then error("В избранном пока нет треков") end
    local tr = start_playing_list(list, "liked", args)
    return ok_reply(tr)
  elseif op == "play_playlist" then
    local pid = trim(args.id)
    if pid == "" and trim(args.query) ~= "" then
      local nq = norm(args.query)
      if nq:find("мне нрав", 1, true) or nq:find("любим", 1, true) or nq:find("избран", 1, true) then
        pid = "liked"
      elseif nq:find("чарт", 1, true) or nq:find("хит", 1, true) or nq:find("топ", 1, true) then
        pid = "chart"
      elseif nq:find("радио", 1, true) then
        pid = "radio"
      end
    end
    local list, title = playlist_tracks(pid)
    if not list then error("Неизвестный плейлист: " .. pid) end
    if #list == 0 then error("В плейлисте «" .. tostring(title) .. "» нет треков") end
    local tr = start_playing_list(list, "playlist", args)
    return ok_reply(tr)
  elseif op == "enqueue" then
    local id = trim(args.id)
    local tr = nil
    if id ~= "" then
      tr = resolve_track(id)
    else
      local q = trim(args.query)
      if q == "" then error("Не указан трек") end
      local list = quick_search(q, 1)
      tr = list[1]
      if not tr then error("Не нашёл «" .. q .. "»") end
    end
    if is_active() then
      state.queue[#state.queue + 1] = tr
      return ok_reply(tr)
    end
    return ok_reply(begin_list({ tr }, "id"))
  elseif op == "pause" then
    if state.phase == "playing" or state.phase == "buffering" then halt(true) end
    return ok_reply(remote_state())
  elseif op == "resume" then
    if state.phase == "paused" and state.track.ID ~= "" then
      return ok_reply(start_track(state.track, state.pos or 0))
    end
    return ok_reply(remote_state())
  elseif op == "stop" then
    state.job = nil
    halt(false)
    return ok_reply(remote_state())
  elseif op == "next" or op == "related" then
    state.job = nil
    local tr = advance_next(true)
    if tr then return ok_reply("Включил «" .. tr.Title .. "».") end
    return ok_reply("Остановлено.")
  elseif op == "prev" then
    state.job = nil
    if #state.prev_stack > 0 then
      local tr = table.remove(state.prev_stack)
      return ok_reply(start_track(tr, 0))
    end
    if is_active() and state.track.ID ~= "" then
      return ok_reply(start_track(state.track, 0))
    end
    error("Нет предыдущего трека")
  elseif op == "seek" then
    local delta = tonumber(args.delta) or 0
    local abs = args.abs == true
    if not is_active() or state.track.ID == "" then error("Сейчас ничего не играет") end
    local dur = state.dur > 0 and state.dur or (tonumber(state.track.Duration) or 0)
    local target = abs and delta or ((state.pos or 0) + delta)
    if target < 0 then target = 0 end
    if dur > 0 and target > dur then target = dur end
    return ok_reply(start_track(state.track, target))
  elseif op == "like" then
    local id = trim(args.id)
    if id == "" then id = state.track.ID end
    if id == "" then error("Нет активного трека") end
    local liked = args.liked
    if liked == nil then liked = state.liked[id] == nil end
    if liked then
      local entry = state.known[id]
      if not entry and state.track.ID == id then entry = state.track end
      if not entry then error("Трек не найден, включите его заново") end
      state.liked[id] = track_public(entry)
      state.liked[id].ID = id
    else
      state.liked[id] = nil
    end
    save_liked()
    return ok_reply({ id = id, liked = liked == true })
  elseif op == "dislike" then
    local id = trim(args.id)
    if id == "" then id = state.track.ID end
    if id == "" then error("Нет активного трека") end
    state.liked[id] = nil
    save_liked()
    return ok_reply({ id = id, liked = false, disliked = true })
  elseif op == "radio" then
    local on = args.on
    if on == nil then on = not state.radio end
    state.radio = (on == true)
    return ok_reply(state.radio)
  elseif op == "repeat" then
    local mode = trim(args.mode)
    if mode == "off" or mode == "all" or mode == "one" then
      state.repeat_mode = mode
    elseif args.on ~= nil then
      state.repeat_mode = args.on == true and "one" or "off"
    else
      state.repeat_mode = state.repeat_mode == "one" and "off" or "one"
    end
    return ok_reply({ mode = state.repeat_mode, on = state.repeat_mode == "one",
      ["repeat"] = state.repeat_mode == "one" })
  elseif op == "search" then
    local q = trim(args.query)
    if q == "" then error("Введите поисковый запрос") end
    local list = quick_search(q, 8)
    local out = {}
    for _, t in ipairs(list) do
      t.kind = "track"
      out[#out + 1] = t
    end
    return ok_reply({ items = arr(out) })
  elseif op == "suggest" then
    local q = trim(args.query)
    local out = {}
    if q ~= "" then
      local list = quick_search(q, 6)
      for _, t in ipairs(list) do
        if trim(t.Title) ~= "" then out[#out + 1] = t.Title end
        if #out >= 8 then break end
      end
    end
    return ok_reply({ suggestions = arr(out) })
  elseif op == "library" then
    local pls = {}
    local okc, chart = pcall(deezer_chart, 5)
    if okc and type(chart) == "table" and #chart > 0 then
      pls[#pls + 1] = {
        kind = "playlist", ID = "chart", Title = "Чарт Deezer", Count = tostring(#chart),
        track_count = #chart, Art = chart[1].Art,
      }
    end
    local liked_count = 0
    for _ in pairs(state.liked) do liked_count = liked_count + 1 end
    if liked_count > 0 then
      table.insert(pls, 1, {
        kind = "playlist", ID = "liked", Title = "Мне нравится",
        Count = tostring(liked_count), Liked = true, track_count = liked_count,
      })
    end
    pls[#pls + 1] = {
      kind = "playlist", ID = "radio", Title = "Радио", Count = tostring(#STATIONS),
      track_count = #STATIONS,
    }
    local sections = {
      { id = "liked", label = "Мне нравится", icon = "heart", kind = "liked" },
      { id = "chart", label = "Чарт Deezer", icon = "music", kind = "playlists" },
      { id = "radio", label = "Радио", icon = "radio", kind = "playlists" },
    }
    return ok_reply({
      playlists = arr(pls), items = arr(pls), sections = arr(sections),
      liked_count = liked_count, liked_total = liked_count,
    })
  elseif op == "playlist_tracks" or op == "playlist_items" then
    local cid = trim(args.id)
    if cid == "liked" then
      local items = liked_tracks()
      return ok_reply({ items = arr(items), tracks = arr(items), title = "Мне нравится" })
    elseif cid == "radio" then
      local items = radio_matches("")
      return ok_reply({ items = arr(items), tracks = arr(items), title = "Радио" })
    elseif cid == "chart" then
      local chart = deezer_chart(12)
      return ok_reply({ items = arr(chart), tracks = arr(chart), title = "Чарт Deezer" })
    end
    error("Неизвестный плейлист: " .. cid)
  elseif op == "queue_move" or op == "queue_remove" or op == "unqueue" or op == "queue_play" then
    local pos, tr = queue_locate(args.index, args.expected)
    if op == "queue_move" then
      local raw_to = tonumber(args.to)
      if not raw_to or raw_to < 0 or raw_to ~= math.floor(raw_to) then error("Неверная позиция") end
      local dest = state.queue[raw_to + 1]
      if not dest or (type(args.target) == "string" and args.target ~= dest.ID) then
        error("Очередь уже изменилась")
      end
      if raw_to >= #state.queue then raw_to = #state.queue - 1 end
      table.remove(state.queue, pos)
      table.insert(state.queue, raw_to + 1, tr)
    else
      table.remove(state.queue, pos)
      if op == "queue_play" then
        return ok_reply(start_track(tr, 0))
      end
    end
    return ok_reply(build_snapshot())
  elseif op == "queue_clear" then
    state.queue = {}
    return ok_reply(build_snapshot())
  end
  error("Операция не поддерживается: " .. op)
end
-- ---------- Голосовые команды ----------

local function command(text, ctx)
  enter_call()
  local act = parse_fast_command(text)
  if not act then return nil end
  local function run_delayed(fn)
    state.phase = is_active() and state.phase or "loading"
    pcall(schedule, fn, 10)
  end
  if act.kind == "stop" then
    state.job = nil
    if not is_active() then return "Сейчас ничего не играет." end
    halt(false)
    return "Выключил музыку."
  elseif act.kind == "pause" then
    if state.phase ~= "playing" and state.phase ~= "buffering" then
      return "Сейчас ничего не играет."
    end
    halt(true)
    return "Пауза."
  elseif act.kind == "resume" then
    if state.phase ~= "paused" or state.track.ID == "" then
      return "Нечего продолжать."
    end
    run_delayed(function() start_track(state.track, state.pos or 0) end)
    return "Продолжаю «" .. state.track.Title .. "»."
  elseif act.kind == "next" then
    if not is_active() then return "Сейчас ничего не играет." end
    run_delayed(function() advance_next(true) end)
    return "Включаю следующий трек."
  elseif act.kind == "prev" then
    if not is_active() then return "Сейчас ничего не играет." end
    run_delayed(function()
      if #state.prev_stack > 0 then
        start_track(table.remove(state.prev_stack), 0)
      else
        start_track(state.track, 0)
      end
    end)
    return "Включаю предыдущий трек."
  elseif act.kind == "radio" then
    local q = trim(act.query)
    run_delayed(function() play_radio(q) end)
    if q == "" then return "Включаю радио." end
    return "Включаю радио «" .. q .. "»."
  elseif act.kind == "random" then
    run_delayed(function()
      play_query("", { kind = "random", keyword = pick_keyword() })
    end)
    return "Включаю музыку из интернета."
  end
  local q = trim(act.query)
  if q == "" then return "Что включить?" end
  run_delayed(function() play_query(q, { shuffle = act.shuffle == true }) end)
  return "Ищу «" .. q .. "» в интернете."
end

-- ---------- Инструменты для ИИ ----------

local function search_tool(args)
  args = type(args) == "table" and args or {}
  local q = trim(args.query)
  if q == "" then return { ok = false, error = "укажите query" } end
  local limit = math.floor(tonumber(args.limit) or 5)
  if limit < 1 then limit = 1 end
  if limit > 10 then limit = 10 end
  local list, origin, err = quick_search(q, limit)
  if #list == 0 then
    return { ok = false, error = tostring(err ~= "" and err or "ничего не найдено") }
  end
  local out = {}
  for i, t in ipairs(list) do
    if i > limit then break end
    out[#out + 1] = {
      id = t.ID, title = t.Title, artist = t.Author, album = t.Album,
      duration = math.floor(tonumber(t.Duration) or 0), source = t.Source,
    }
  end
  return { ok = true, source = origin, count = #out, tracks = out }
end

local function play_tool(args)
  args = type(args) == "table" and args or {}
  local id = trim(args.id)
  if id ~= "" then
    local tr = resolve_track(id)
    local started = begin_list({ tr }, "tool")
    return { ok = true, playing = started.Title, artist = started.Author, source = started.Source }
  end
  local q = trim(args.query)
  if q == "" then return { ok = false, error = "укажите query или id" } end
  local list = quick_search(q, 1)
  local tr = list[1]
  if not tr then return { ok = false, error = "не нашёл «" .. q .. "»" } end
  local started = begin_list({ tr }, "tool")
  return { ok = true, playing = started.Title, artist = started.Author, source = started.Source }
end

local function radio_tool(args)
  args = type(args) == "table" and args or {}
  local want = trim(args.query)
  if args.play == true then
    local tr = play_radio(want)
    return { ok = true, playing = tr.Title, url = tr.Url }
  end
  local list = want == "" and radio_matches("") or radio_matches(want)
  local out = {}
  for _, t in ipairs(list) do
    out[#out + 1] = { id = t.ID, name = t.Title, tags = t.Author, url = t.Url }
  end
  return { ok = true, count = #out, stations = out }
end

local tools = {
  {
    name = "music_search_online",
    description = "Найти музыку в интернете без аккаунтов: Deezer (30-секундные превью), Jamendo и Internet Archive (полные треки). Возвращает список треков с id, названием, исполнителем и источником. id потом можно передать в music_play_online.",
    parameters = {
      type = "object",
      properties = {
        query = { type = "string", description = "Название песни, исполнитель или жанр" },
        limit = { type = "integer", description = "Сколько треков вернуть, от 1 до 10 (по умолчанию 5)" },
      },
      required = { "query" },
    },
    handler = function(args)
      enter_call()
      local ok, result = pcall(search_tool, args)
      if ok then return result end
      return { ok = false, error = "error: " .. clean_error(result) }
    end,
  },
  {
    name = "music_play_online",
    description = "Включить музыку из интернета на колонке. Можно передать id трека из music_search_online или текстовый запрос (тогда берётся первый найденный трек).",
    parameters = {
      type = "object",
      properties = {
        id = { type = "string", description = "id трека из music_search_online, например deezer:14408104" },
        query = { type = "string", description = "Название песни или исполнитель, если id нет" },
      },
    },
    handler = function(args)
      enter_call()
      local ok, result = pcall(play_tool, args)
      if ok then return result end
      return { ok = false, error = "error: " .. clean_error(result) }
    end,
  },
  {
    name = "music_radio_list",
    description = "Показать проверенные MP3-радиостанции из белого списка плагина или включить одну из них.",
    parameters = {
      type = "object",
      properties = {
        query = { type = "string", description = "Название или жанр станции: paradise, anon, armisa, dance, mango, swr" },
        play = { type = "boolean", description = "true — сразу включить станцию" },
      },
    },
    handler = function(args)
      enter_call()
      local ok, result = pcall(radio_tool, args)
      if ok then return result end
      return { ok = false, error = "error: " .. clean_error(result) }
    end,
  },
}

-- ---------- Жизненный цикл ----------

function init()
  enter_call()
  apply_settings(jarvis.settings)
  load_history()
  load_liked()
  state.radio = cfg.radio
  jarvis.timers.every(TICK_MS, on_tick)
  refresh_status_badge()
end

function configure(s)
  enter_call()
  apply_settings(s)
end

function stop()
  state.job = nil
  halt(false)
end

function volume(req)
  if jarvis.audio and type(req) == "table" and tonumber(req.v) then
    jarvis.audio.set_gain(tonumber(req.v))
  end
  return true
end

return {
  init = init,
  configure = configure,
  stop = stop,
  music = music,
  volume = volume,
  command = command,
  panel_action = panel_action,
  tools = tools,
}
