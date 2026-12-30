-- «Громче» и «тише» колонка слышит сама, сразу и даже без имени, но меняет свою громкость, а плагинам
-- об этом не сообщает. Плагин следит за громкостью колонки, переносит каждый шаг на WiiM, если там
-- играет музыка, и возвращает колонке прежний уровень. GPT для этого не нужен.

local PORTS = { 8080, 8088, 8081, 8090 }
local EVERY = 500
local IDLE = 1000 -- пока музыки и разговора нет, спрашиваем реже
local LIMIT = 90000 -- дольше разговор не бывает: страховка, если конец не пришёл
local TAIL = 3000 -- столько ещё спрашиваем часто после разговора
local SAME = 1500 -- повторный шаг колонки в это время — то же слово: Алиса бывает с опозданием
local JUMP = 3 -- так далеко слово не двигает: это ползунок в панели, меняли саму колонку

local port = 1
local base, timer
local busy, quiet = 0, 0 -- до какого времени идёт разговор; до какого не спрашивать
local named_level -- «громкость 5» уже выполнена на WiiM: какое число назвали и до какого времени ждём то же от GPT
local own_voice = 0 -- просили громкость самой колонки: до какого времени её не трогать
local own_set -- уровень колонки поставили мы сами: до какого времени и сколько раз отменять шаг того же слова от Алисы или GPT
local moved -- когда шаг колонки в последний раз перенесли на WiiM: вдруг просили о самой колонке
local settle -- шаг только что перенесён: до какого времени это то же слово и сколько ещё раз возвращать колонке уровень

local function request(path, body, wait)
  local token = tostring(jarvis.settings.token or ""):match("^%s*(.-)%s*$")
  if token == "" then return nil, "Вставьте токен моста." end
  local wrong = false
  -- Панель бывает на запасном порту. Ищем только при чтении, а запоминаем порт, только если ответила она сама:
  -- на соседних портах живут другие службы. Команду второй раз не шлём.
  for i = 0, body and 0 or #PORTS - 1 do
    local p = (port - 1 + i) % #PORTS + 1
    local ok, res = pcall(jarvis.fetch, "http://127.0.0.1:" .. PORTS[p] .. path, {
      method = body and "POST" or "GET",
      timeout_ms = wait or 2000,
      body = body and jarvis.json.encode(body) or nil,
      headers = { Authorization = "Bearer " .. token, ["Content-Type"] = "application/json" },
    })
    if ok and res.ok then
      local fine, value = pcall(jarvis.json.decode, res.body)
      if fine and type(value) == "table" and value.ok then port = p return value end
    end
    wrong = wrong or (ok and res.status == 401)
  end
  return nil, wrong and "Токен не подошёл." or "Колонка не ответила."
end

local function volume()
  local r, err = request("/api/ha/status")
  local v = r and tonumber(r.volume)
  if not v or v < 0 then return nil, err or "Колонка не сообщила громкость." end
  return math.floor(v), type(r.music) == "table" and r.music.playing == true
end

local function set_volume(level) return request("/api/ha/action", { action = "volume", level = level }) end

-- Плагин WiiM обновился посреди песни, и Джарвис считает, что музыки нет: «стоп» и «пауза» её не касаются.
-- Называем ему WiiM через мост. Команду WiiM при этом не получает: музыка и так играет или уже стоит.
local REMIND = 10000
local remind = 0
local function reminder()
  local r = jarvis.plugins.call("wiim", "wiim_sound_level", { action = "unseen" }, { timeout_ms = 3000 })
  local op = r.ok and ({ playing = "resume", paused = "pause" })[r.result]
  if op then request("/api/ha/action", { action = "music", op = op, source = "wiim" }, 5000) end
end

local function tick()
  local at = jarvis.now()
  if at < quiet then return end
  local now, playing = volume()
  if not now then quiet = at + 4 * IDLE return end
  if not playing and at > remind and at > busy then remind = at + REMIND; reminder() end
  if not playing and not settle and at > busy then quiet = at + IDLE end
  if settle and at > settle.till then settle = nil end
  if not base or (math.abs(now - base) >= JUMP and not named_level) then base = now end
  -- На самом верху «громче» колонку не сдвинет, и слова не заметить: оставляем одну ступеньку.
  if playing and base == 10 then base = 9; set_volume(base) return end
  if now == base then return end
  if own_set and at > own_set.till then own_set = nil end
  if own_set then
    if own_set.left > 0 then own_set.left = own_set.left - 1; set_volume(base) end
    return
  end
  if at < own_voice then base = now return end
  -- «Громкость 5» GPT относит к колонке, у неё десять ступеней. Музыке число уже передано, колонку возвращаем.
  if named_level and at > named_level.till then named_level = nil end
  if named_level and (now == math.min(named_level.n, 10) or now == named_level.n // 10) then set_volume(base) return end
  local dir = now > base and 1 or -1
  if settle and settle.dir == dir then
    -- Алиса иногда делает свой шаг с опозданием. Это то же слово: WiiM не трогаем, колонку возвращаем.
    if settle.left > 0 then settle.left = settle.left - 1; set_volume(base) end
    return
  end
  local r = jarvis.plugins.call("wiim", "wiim_sound_level", { action = dir > 0 and "up" or "down", heard = true }, { timeout_ms = 5000 })
  -- На WiiM тихо или он выключен: человек менял голос колонки, не мешаем.
  if not r.ok or type(r.result) ~= "table" or not r.result.changed then base = now return end
  jarvis.status(r.result.text)
  settle = { till = jarvis.now() + SAME, left = 3, dir = dir }
  moved = jarvis.now()
  busy, quiet = math.max(busy, jarvis.now() + 60000), 0 -- музыка точно играет, даже если включил её не Джарвис
  set_volume(base)
end

-- Слова человека, как только GPT взялся за просьбу, — раньше, чем он выбрал, чью громкость менять.
local SETS = { "громкость", "сделай громкость", "поставь громкость" }
local OWN = 45000 -- столько разговор ещё может быть о голосе колонки: «какая громкость колонки?» … «сделай три»
local MUSIC = { "музык", "песн", "трек", "усилител", "wiim", "виим", "ролик", "видео" }
local function has(text, list)
  for _, w in ipairs(list) do if text:find(w, 1, true) then return true end end
  return false
end
local function clean(text)
  text = jarvis.normalize(text)
  local all = {}
  for w in text:gmatch("%S+") do
    if #all > 0 or not (w == "джарвис" or w == "захар" or w == "а" or w == "ну" or w == "и") then all[#all + 1] = w end
  end
  return table.concat(all, " ")
end
local function about_voice(text)
  return (text:find("колонк") or text:find("голос") or text:find("^говори ")) and not has(text, MUSIC)
end

local NUMBERS = { ["ноль"] = 0, ["один"] = 1, ["два"] = 2, ["две"] = 2, ["три"] = 3, ["четыре"] = 4, ["пять"] = 5, ["шесть"] = 6, ["семь"] = 7, ["восемь"] = 8, ["девять"] = 9, ["десять"] = 10 }
local UP = { "громч", "прибав" }
local DOWN = { "тише", "убав" }
-- Слова просьбы о громкости. Есть любое другое слово — это не она: решает GPT.
local PLAIN = { "сделай", "сделать", "поставь", "говори", "на", "до", "громкост", "голос", "колонк", "свой", "своей", "свою", "себя", "у", "чуть", "еще", "немного",
  "пожалуйста", "громч", "погромч", "тише", "потише", "прибав", "убав", "звук", "уровень", "в", "самой", "сам" }

-- «Сделай колонку тише»: Джарвис отдаёт это Алисе, плагинам слов не говорит, и шаг уходил музыке.
-- Поэтому просьбу о голосе колонки выполняем здесь. Число без слова «колонка» — только если речь уже о ней.
local function own_volume(text)
  if tostring(jarvis.settings.token or "") == "" then return nil end
  text = clean(text)
  local at = jarvis.now()
  local direct = about_voice(text)
  if not direct and at >= own_voice then return nil end
  local n
  for w in text:gmatch("%S+") do
    local d = NUMBERS[w] or tonumber(w)
    if d then
      if n then return nil end
      n = d
    else
      local known = false
      for _, p in ipairs(PLAIN) do known = known or w == p or (#p > 6 and w:sub(1, #p) == p) end
      if not known then return nil end
    end
  end
  local dir = has(text, UP) and 1 or has(text, DOWN) and -1 or nil
  if not dir and not n or n and (n > 10 or n ~= math.floor(n)) then return nil end
  local level = base or volume()
  if not level then return nil end
  -- Колонка сама услышала «тише» и убавила музыку раньше, чем стало ясно, о чём просят: возвращаем.
  if moved and at - moved < 9000 then jarvis.plugins.call("wiim", "wiim_sound_level", { action = "undo" }, { timeout_ms = 4000 }) end
  moved, settle, named_level = nil, nil, nil
  -- «Тише» без числа голос совсем не выключает.
  local want = dir and math.max(1, math.min(10, level + dir * (n or 1))) or n
  if dir and text:find(" до ") and n then want = n end
  base, own_voice, own_set = want, jarvis.now() + OWN, { till = jarvis.now() + 8000, left = 3 }
  if not set_volume(want) then own_set = nil return { handled = true, answer = "Не получилось изменить громкость." } end
  jarvis.status("Голос колонки " .. want .. " из 10")
  return { handled = true, answer = "" }
end

local function words(text)
  text = clean(text)
  local about = text:find("громк") or text:find("громч") or text:find("тише") or text:find("прибав") or text:find("убав")
  if about and about_voice(text) then own_voice = jarvis.now() + OWN return end
  -- Разговор ушёл в сторону: «громче» снова про музыку. «Сделай три» — ещё о том же.
  if jarvis.now() < own_voice then
    if own_set or (text:find("^сделай ") or text:find("^поставь ")) and not has(text, MUSIC) then return end
    if not about or has(text, MUSIC) then own_voice = 0 end
  end
  local set = false
  for _, p in ipairs(SETS) do set = set or text:sub(1, #p + 1) == p .. " " end
  if not set then return end
  local now, playing = volume()
  if not now or not playing then return end
  base = base or now
  local r = jarvis.plugins.call("wiim", "wiim_sound_level", { action = "phrase", text = text }, { timeout_ms = 5000 })
  local answer = r.ok and type(r.result) == "table" and r.result.status == "handled" and tostring(r.result.answer) or ""
  local n = tonumber(answer:match("(%d+)%.$") or "")
  if n then
    named_level = { n = n, till = jarvis.now() + 12000 }
    jarvis.status(answer)
  end
end

-- Имя колонка услышала, а ChatGPT не вернул ни слова: Джарвис молча заканчивает разговор. Снова слушаем, с обычным сигналом.
-- Сказать «Не расслышал» можно по желанию: запись отдельной фразы звучит не так, как живой разговор.
-- Второй раз подряд не просим: возможно, имя послышалось.
local AGAIN = 60000
local named, answered = false, false -- разговор начат именем; в нём было хоть одно слово
local asked = -1e9
local PHRASE = { id = "wiim_again", name = "Просьба повторить", text = "Не расслышал. Повторите, пожалуйста.", respect_night = true }
-- Голос записываем заранее: иначе фраза готовится несколько секунд, и человек успевает позвать снова.
local function prepare()
  if jarvis.settings.again == false or jarvis.settings.again_voice ~= true then return end
  if request("/api/ha/phrases", PHRASE) then request("/api/ha/phrases/" .. PHRASE.id .. "/generate", {}, 15000) end
end
local function repeat_please()
  if jarvis.settings.again == false or tostring(jarvis.settings.token or "") == "" then return end
  if jarvis.now() - asked < AGAIN then return end
  asked = jarvis.now()
  jarvis.status("ChatGPT не ответил, слушаю ещё раз")
  local r
  if jarvis.settings.again_voice == true then
    -- volume = 0: громкость колонки не трогать, за ней следит этот же плагин.
    r = request("/api/ha/announce", { phrase_id = PHRASE.id, text = PHRASE.text, volume = 0, wait = true }, 10000)
    if r and r.skipped then return end -- ночь или «не беспокоить»
    if not r then jarvis.timers.after(30000, prepare) end -- голос не записан: к следующему разу
  end
  r = request("/api/ha/status")
  if r and not r.talking and not r.night_mode then request("/api/ha/action", { action = "talk" }) end
end

local function start()
  if timer then jarvis.timers.cancel(timer) end
  timer, base, settle, named_level, own_voice, busy, quiet, own_set, moved, remind = nil, nil, nil, nil, 0, 0, 0, nil, nil, 0
  if tostring(jarvis.settings.token or "") ~= "" then
    timer = jarvis.timers.every(EVERY, tick)
    jarvis.timers.after(3000, prepare)
  end
end

local function ready() jarvis.status(tostring(jarvis.settings.token or "") ~= "" and "Готов" or "Вставьте токен моста") end

return {
  init = function() start(); ready() end,
  configure = function() start(); ready() end,
  on_event = function(ev)
    if ev.type == "dialog.listening" then
      busy, quiet = jarvis.now() + LIMIT, 0
      if ev.prob then
        named, answered = ev.source == "слово", false
        own_voice = 0 -- позвали заново: разговор с начала
      end
    elseif ev.type == "dialog.ended" then
      busy = jarvis.now() + TAIL
      local silent = named and not answered and (ev.reason == "error" or ev.reason == "idle")
      named = false
      if silent then jarvis.timers.after(300, repeat_please) end
    elseif ev.type ~= "dialog.thinking" then
      answered = true
    elseif (ev.text or "") ~= "" then
      answered = true
      words(ev.text)
    end -- «думаю» без слов Джарвис сообщает, ещё только соединяясь с ChatGPT: это не ответ
  end,
  -- GPT иногда записывает фразу вместе с именем: «Джарвис, громче». Такие Джарвис плагину WiiM не отдаёт.
  voice_command = function(req)
    local r = jarvis.plugins.call("wiim", "wiim_sound_level", { action = "phrase", text = req.text or "" }, { timeout_ms = 8000 })
    if r.ok and type(r.result) == "table" and r.result.status then return r.result end
    return { status = "declined" }
  end,
  command = own_volume,
  tools = {},
  panel_action = function(req)
    if req.action ~= "check" then return { message = "Неизвестное действие." } end
    local v, err = volume()
    if not v then return { message = err } end
    local r = jarvis.plugins.call("wiim", "wiim_sound_level", { action = "get" }, { timeout_ms = 5000 })
    if not r.ok then return { message = "Колонка на связи, а плагин WiiM не ответил." } end
    return { message = "Всё готово. Колонка: " .. v .. " из 10. " .. tostring(r.result) }
  end,
}
