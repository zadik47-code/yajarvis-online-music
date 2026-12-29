-- Сценарии 9-16: поиск/подсказки, медиатека, очередь, лайки, карточка, команды, инструменты.

-- 9. Поиск и подсказки.
reset_env({})
local found = music("search", { query = "Song" })
assert_eq(#found.value.items, 3, "search: три трека Deezer")
assert_eq(found.value.items[1].kind, "track", "search: kind=track")
assert_eq(found.value.items[1].Title, "Song One", "search: название")
local sug = music("suggest", { query = "Song" })
assert_true(#sug.value.suggestions >= 1, "suggest: подсказки есть")
assert_true(type(sug.value.suggestions[1]) == "string", "suggest: строки")
assert_eq(sug.value.suggestions[1], "Song One", "suggest: первая подсказка")
local no_q = music_err("search", {})
contains(no_q, "поисковый запрос", "search: без запроса ошибка")
print("OK search/suggest")

-- 10. Медиатека: чарт, лайки, радио.
reset_env({})
local lib = music("library").value
local titles = {}
for _, p in ipairs(lib.playlists) do titles[#titles + 1] = p.Title end
assert_true(#lib.playlists >= 2, "library: минимум чарт и радио")
assert_eq(lib.playlists[1].Title, "Чарт Deezer", "library: чарт первым")
assert_true(#lib.sections >= 3, "library: разделы")
local chart_items = music("playlist_items", { id = "chart" })
assert_eq(#chart_items.value.items, 2, "playlist_items: чарт")
assert_eq(chart_items.value.title, "Чарт Deezer", "playlist_items: заголовок чарта")
local radio_items = music("playlist_items", { id = "radio" })
assert_eq(#radio_items.value.items, 7, "playlist_items: семь станций")
local bad_pl = music_err("playlist_items", { id = "nope" })
contains(bad_pl, "Неизвестный плейлист", "playlist_items: ошибка")
print("OK library/playlist_items")

-- 11. Лайки и «Мне нравится».
reset_env({})
music("play", { query = "Song" })
run_timers()
local like = music("like")
assert_eq(like.value.liked, true, "like: лайк поставлен")
assert_eq(snapshot().liked, true, "snapshot: liked текущего трека")
assert_eq(#snapshot().liked_ids, 1, "snapshot: liked_ids")
assert_eq(#((store_data.liked) or {}), 1, "лайки сохраняются в store")
local unlike = music("like", { liked = false })
assert_eq(unlike.value.liked, false, "like: лайк снят")
local disliked = music("dislike")
assert_eq(disliked.value.disliked, true, "dislike: отметка")
reset_env({ store = { liked = {
  { ID = "deezer:777", Title = "Stored Song", Author = "Stored", Url = "https://cdn/x.mp3",
    Source = "deezer", Duration = 30 },
} } })
local lib2 = music("library").value
assert_eq(lib2.playlists[1].ID, "liked", "library: «Мне нравится» первым")
assert_eq(lib2.liked_count, 1, "library: liked_count")
local lik_items = music("playlist_items", { id = "liked" })
assert_eq(lik_items.value.title, "Мне нравится", "playlist_items: избранное")
assert_eq(lik_items.value.items[1].Title, "Stored Song", "playlist_items: сохранённый трек")
local by_like = music("play_id", { id = "deezer:777" })
assert_eq(by_like.value.Title, "Stored Song", "play_id: сохранённый трек из store")
print("OK likes/library")

-- 12. Очередь: enqueue, queue_move, queue_play, unqueue, queue_clear.
reset_env({})
music("play", { query = "Song" })
run_timers()
assert_eq(snapshot().queue, 2, "очередь: два трека")
local first_id = snapshot().next[1].ID
local second_id = snapshot().next[2].ID
local moved = music("queue_move", { index = 0, to = 1, expected = first_id, target = second_id })
assert_eq(moved.value.next[1].ID, second_id, "queue_move: второй стал первым")
assert_eq(moved.value.next[2].ID, first_id, "queue_move: первый стал вторым")
local bad_move = music_err("queue_move", { index = 0, to = 1, expected = "deezer:нет", target = "deezer:нет" })
contains(bad_move, "изменилась", "queue_move: устаревшая очередь")
local qp = music("queue_play", { index = 0, expected = second_id })
assert_eq(qp.state.playing, true, "queue_play: играет")
assert_eq(snapshot().track.ID, second_id, "queue_play: выбранный трек")
local enq = music("enqueue", { query = "Song Three" })
assert_true(enq.value.ID ~= "", "enqueue: трек добавлен")
assert_eq(snapshot().queue >= 1, true, "enqueue: очередь не пуста")
local clr = music("queue_clear")
assert_eq(clr.value.queue, 0, "queue_clear: очередь пуста")
assert_eq(#clr.value.next, 0, "queue_clear: next пуст")
local bad_index = music_err("unqueue", { index = 99 })
contains(bad_index, "изменилась", "unqueue: неверная позиция")
print("OK queue")

-- 13. Радио: список, поиск станции, включение.
reset_env({})
local radio_on = music("radio", { on = false })
assert_eq(radio_on.value, false, "radio: выключено")
assert_eq(snapshot().radio, false, "snapshot: radio=false")
local radio_on2 = music("radio")
assert_eq(radio_on2.value, true, "radio: переключено обратно")
reset_env({})
local played_st = plugin.panel_action({ action = "radio" })
contains(played_st.message, "радио", "panel radio: сообщение")
assert_eq(snapshot().track.Source, "radio", "panel radio: играет радио")
contains(audio_plays()[1].audio_url, "radioparadise", "panel radio: первый поток списка")
print("OK radio")

-- 14. Карточка: проверка источников и случайная музыка.
reset_env({})
local chk = plugin.panel_action({ action = "check" })
contains(chk.message, "Онлайн-музыка работает", "check: сообщение")
contains(chk.message, "deezer", "check: источник")
reset_env({ deezer_empty = true })
local chk2 = plugin.panel_action({ action = "check" })
contains(chk2.message, "jamendo", "check: переключился на jamendo")
reset_env({})
local rnd = plugin.panel_action({ action = "random" })
contains(rnd.message, "Включаю", "random: сообщение")
run_timers()
assert_eq(snapshot().playing, true, "random: играет")
local stopped = plugin.panel_action({ action = "stop" })
contains(stopped.message, "остановлена", "stop: сообщение")
local bad_action = select(2, pcall(plugin.panel_action, { action = "nope" }))
contains(tostring(bad_action), "Неизвестное действие", "panel: неизвестное действие")
print("OK panel actions")

-- 15. Голосовые команды.
reset_env({})
local reply = plugin.command("включи группу кино", nil)
contains(reply, "Ищу", "command: ответ на поиск")
run_timers()
assert_eq(plugin.music({ op = "state" }).state.playing, true, "command: музыка заиграла")
local stop_reply = plugin.command("выключи музыку", nil)
contains(stop_reply, "Выключил", "command: остановка")
assert_eq(plugin.music({ op = "state" }).state.active, false, "command: остановлено")
local nothing = plugin.command("какая погода", nil)
assert_eq(nothing, nil, "command: чужая фраза не обрабатывается")
local yt = plugin.command("включи на ютубе кино", nil)
assert_eq(yt, nil, "command: ютуб не наш")
local radio_reply = plugin.command("включи радио", nil)
contains(radio_reply, "Включаю радио", "command: радио")
run_timers()
assert_eq(plugin.music({ op = "state" }).state.playing, true, "command: радио играет")
local pause_reply = plugin.command("пауза", nil)
contains(pause_reply, "Пауза", "command: пауза")
local next_reply = plugin.command("следующий", nil)
contains(next_reply, "следующий", "command: следующий")
run_timers()
reset_env({})
local random_reply = plugin.command("включи музыку", nil)
contains(random_reply, "Включаю музыку", "command: случайная музыка")
run_timers()
assert_eq(#audio_plays(), 1, "command: один запуск")
print("OK commands")

-- 16. Инструменты для ИИ.
reset_env({})
local s_tool = plugin.tools[1].handler({ query = "Song", limit = 2 })
assert_eq(s_tool.ok, true, "tool search: ok")
assert_eq(s_tool.count, 2, "tool search: лимит соблюдён")
assert_eq(s_tool.tracks[1].id, "deezer:101", "tool search: id")
assert_eq(s_tool.tracks[1].source, "deezer", "tool search: источник")
local s_bad = plugin.tools[1].handler({})
assert_eq(s_bad.ok, false, "tool search: без запроса ошибка")
local p_tool = plugin.tools[2].handler({ id = "deezer:101" })
assert_eq(p_tool.ok, true, "tool play: ok")
assert_eq(plugin.music({ op = "state" }).state.playing, true, "tool play: заиграло")
local p_tool2 = plugin.tools[2].handler({})
assert_eq(p_tool2.ok, false, "tool play: без аргументов ошибка")
local r_tool = plugin.tools[3].handler({})
assert_eq(r_tool.ok, true, "tool radio: ok")
assert_eq(r_tool.count, 7, "tool radio: семь станций")
local r_play = plugin.tools[3].handler({ query = "armisa", play = true })
assert_eq(r_play.ok, true, "tool radio play: ok")
contains(r_play.url, "armisa", "tool radio play: станция armisa")
for _, t in ipairs(plugin.tools) do
  assert_eq(type(t.parameters), "table", "tool " .. t.name .. ": parameters таблица")
  assert_eq(t.parameters.type, "object", "tool " .. t.name .. ": type=object")
  assert_true(type(t.description) == "string" and #t.description > 20, "tool " .. t.name .. ": описание")
  assert_true(type(t.handler) == "function", "tool " .. t.name .. ": handler")
end
print("OK tools")

-- 17. Настройки, configure, stop, volume и сохранение истории.
reset_env({})
plugin.volume({ v = 0.3 })
assert_eq(gain, 0.3, "volume: усиление передано")
music("play", { query = "Song" })
run_timers()
assert_eq(#((store_data.history) or {}), 1, "история пишется в store")
plugin.configure({ source = "jamendo", radio = false, save = true })
local snap_cfg = snapshot()
assert_eq(snap_cfg.radio, false, "configure: радио выключено")
reset_env({ source = "deezer", deezer_empty = true, jamendo = false, archive = false, radio = true })
music("play", { query = "song" })
run_timers()
assert_eq(#audio_plays(), 0, "source=deezer: других источников не трогаем")
contains(plugin.music({ op = "state" }).state.status, "Не нашёл", "source=deezer: понятная ошибка")
reset_env({ source = "archive" })
music("play", { query = "proleter" })
run_timers()
assert_eq(snapshot().track.Source, "archive", "source=archive: только архив")
plugin.stop()
assert_eq(plugin.music({ op = "state" }).state.active, false, "stop: плагин остановлен")
local bad_op = music_err("nope")
contains(bad_op, "не поддерживается", "музыка: неизвестная операция")
print("OK configure/stop")

-- 18. Плейлисты панели: «Мне нравится» и «Чарт» через play_liked/play_playlist.
reset_env({})
music("play", { query = "Song" })
run_timers()
local liked_id = snapshot().track.ID
music("like", {})
local liked_reply = music("play_liked", {})
assert_eq(liked_reply.value.ID, liked_id, "play_liked: запустил лайкнутый трек")
assert_eq(plugin.music({ op = "state" }).state.playing, true, "play_liked: играет")
local pl_reply = music("play_playlist", { id = "liked" })
assert_eq(pl_reply.value.ID, liked_id, "play_playlist liked: трек из лайков")
local pl_chart = music("play_playlist", { id = "chart" })
assert_true(pl_chart.value.Title ~= "", "play_playlist chart: трек чарта")
local pl_radio = music("play_playlist", { id = "radio" })
assert_true(pl_radio.value.Source == "radio", "play_playlist radio: радио")
local pl_word = music("play_playlist", { query = "мне нравится" })
assert_eq(pl_word.value.ID, liked_id, "play_playlist: фраза «мне нравится»")
local pl_err = music_err("play_playlist", { id = "nope" })
contains(pl_err, "Неизвестный плейлист", "play_playlist: неизвестный id")
reset_env({})
local pl_empty = music_err("play_liked", {})
contains(pl_empty, "избранном", "play_liked: пустое избранное")
print("OK playlists")

-- 19. Панель присылает только id: лайк и очередь по id из плейлиста/чарта.
reset_env({})
local chart_items = plugin.music({ op = "playlist_items", args = { id = "chart" } }).value
local chart_id = chart_items.items[1].ID
local liked_chart = music("like", { id = chart_id, title = chart_items.items[1].Title })
assert_eq(liked_chart.value.liked, true, "like по id из плейлиста")
local snap_liked = snapshot()
assert_eq(snap_liked.liked, false, "лайк по id из плейлиста: текущий трек не тронут")
local liked_now = music("play_liked", {})
assert_eq(liked_now.value.ID, chart_id, "play_liked: запустил лайкнутый из плейлиста")
local enq = music("enqueue", { id = chart_id, query = chart_id })
assert_eq(enq.value.ID, chart_id, "queue по id из плейлиста")
local like_err = music_err("like", { id = "deezer:999" })
contains(like_err, "не найден", "like неизвестного id: понятная ошибка")
print("OK panel ids")

-- 20. Превью Deezer: старая подпись ссылки обновляется перед запуском.
reset_env({})
music("play", { query = "Song" })
run_timers()
local first_play = audio_plays()[1]
assert_true(first_play ~= nil, "preview: трек запущен")
local refreshes = 0
for _, c in ipairs(calls) do
  if type(c.url) == "string" and c.url:find("api.deezer.com/track/", 1, true) then
    refreshes = refreshes + 1
  end
end
assert_eq(refreshes, 0, "preview: свежую ссылку не обновляем")
now_value = 1798497000000 + 11 * 60 * 1000
local seek_reply = music("seek", { delta = 5 })
assert_true(seek_reply.value ~= nil, "seek: ответ получен")
local refreshed = 0
for _, c in ipairs(calls) do
  if type(c.url) == "string" and c.url:find("api.deezer.com/track/", 1, true) then
    refreshed = refreshed + 1
  end
end
assert_eq(refreshed, 1, "preview: старую ссылку обновили один раз")
print("OK preview refresh")

print("ALL ONLINE MUSIC TESTS PASSED")
