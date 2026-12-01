--!nonstrict
-- Sesame picker: one list over gopass names and the clipboard history the
-- service publishes.
--
-- The panel holds no secret. A gopass value is fetched with `gopass show -o`
-- only after the user activates that row. A copied value is handed to the
-- service as a digest and a clear deadline, so the history skips it and the
-- clipboard can be emptied later.

local model = require("./lib/model.luau")

local MAX_RESULTS = 100

-- A typing run is short. Remove a leftover temp file from a reload.
local dataDir = noctalia.pluginDataDir()
if dataDir then
  noctalia.removeFile(dataDir .. "/type.txt")
end

local secrets = {}
local clips = {}
local visible = {}
local query = ""
local selected = 1
local inputKey = 0
local isOpen = false
local loading = false
local loadFailed = false
local refreshToken = 0

local render -- defined below; rows and async callbacks call back into it

local function tr(key, subst)
  return noctalia.tr(key, subst)
end

local function now_ms()
  return noctalia.nowMs()
end

local function normalize_history(value)
  local list = {}
  if type(value) ~= "table" then
    return list
  end
  for _, entry in ipairs(value) do
    if type(entry) == "table" and type(entry.text) == "string" and type(entry.ts) == "number" then
      list[#list + 1] = model.clip_item(entry.text, entry.ts)
    end
  end
  return list
end

local function age_label(ts)
  local age = model.age(ts, now_ms())
  if age == nil then
    return ""
  end
  if age.key == "now" then
    return tr("panel.age.now")
  end
  return tr("panel.age." .. age.key, { count = tostring(age.count) })
end

local function selected_item()
  return visible[selected]
end

local function rebuild()
  local previous = selected_item()
  local previousId = previous and previous.id or nil
  visible = model.filter(secrets, clips, query, noctalia.fuzzyScore, MAX_RESULTS)
  selected = 1
  if previousId then
    for i, item in ipairs(visible) do
      if item.id == previousId then
        selected = i
        break
      end
    end
  end
  if #visible == 0 then
    selected = 1
  elseif selected > #visible then
    selected = #visible
  end
end

local function notify_error(title, body)
  noctalia.notifyError(title, body)
end

local function write_secret_digest(text)
  local seconds = math.floor(tonumber(noctalia.getConfig("copy_clear_seconds")) or 45)
  if seconds < 0 then
    seconds = 0
  end
  local now = now_ms()
  noctalia.state.set("secret_digest", model.hash(text))
  noctalia.state.set("secret_clear_at", now + (seconds > 0 and seconds * 1000 or 0))
end

local function copy_text(text, sensitive)
  if not noctalia.copyToClipboard(text, "text/plain") then
    notify_error(tr("notify.copy_failed"), tr("panel.title"))
    return
  end
  if sensitive then
    write_secret_digest(text)
  end
  panel.close()
end

local function type_text(text)
  local dir = noctalia.pluginDataDir()
  if not dir then
    notify_error(tr("notify.type_failed"), tr("panel.title"))
    return
  end
  local path = dir .. "/type.txt"
  local ok = noctalia.writeFile(path, text)
  if not ok then
    notify_error(tr("notify.type_failed"), tr("panel.title"))
    return
  end
  panel.close()
  local script = 'sleep 0.2; if command -v wtype >/dev/null 2>&1; then wtype - < "$1"; '
    .. 'else ydotool type -f "$1"; fi; rm -f "$1"'
  noctalia.runAsync({ "sh", "-c", script, "sh", path })
end

local function with_secret(name, callback)
  noctalia.runAsync({ "gopass", "show", "-o", name }, function(result)
    if result == nil or result.exitCode ~= 0 then
      local reason = ""
      if result ~= nil and type(result.stderr) == "string" then
        reason = noctalia.string.trim(result.stderr):sub(1, 200)
      end
      notify_error(tr("notify.read_failed"), tr("notify.read_failed_body", { name = name, error = reason }))
      return
    end
    local value = (result.stdout or ""):gsub("\r?\n$", "")
    if value == "" then
      notify_error(tr("notify.empty_secret"), name)
      return
    end
    callback(value)
  end)
end

local function activate(item, action)
  if item == nil then
    return
  end
  local chosen = action or noctalia.getConfig("default_action") or "copy"
  if item.source == "clip" then
    if chosen == "type" then
      type_text(item.payload.text)
    else
      copy_text(item.payload.text, false)
    end
    return
  end
  with_secret(item.payload.name, function(value)
    if chosen == "type" then
      type_text(value)
    else
      copy_text(value, true)
    end
  end)
end

local function activate_current(action)
  activate(selected_item(), action)
end

local function render_row(item, index)
  local children = {
    ui.glyph({
      name = item.source == "secret" and "key" or "clipboard",
      size = 16,
      color = item.source == "secret" and "primary" or "on_surface_variant",
    }),
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.label({
        text = item.title,
        maxLines = 1,
        fontWeight = index == selected and "medium" or "regular",
      }),
      ui.label({
        text = item.source == "secret"
          and (item.subtitle ~= "" and item.subtitle or tr("panel.source.secret"))
          or age_label(item.ts),
        fontSize = 11,
        color = "on_surface_variant",
        maxLines = 1,
      }),
    }),
  }

  return ui.row({
    key = "row-" .. item.id,
    gap = 10,
    align = "center",
    paddingH = 12,
    paddingV = 9,
    radius = 8,
    fill = index == selected and "primary/0.15" or nil,
    onClick = function()
      activate(item)
    end,
    onHover = function(state)
      if state == "true" and selected ~= index then
        selected = index
        render()
      end
    end,
  }, children)
end

local function empty_state()
  if loading then
    return ui.column({ flexGrow = 1, justify = "center", align = "center" }, {
      ui.label({ text = tr("panel.loading"), color = "on_surface_variant" }),
    })
  end
  if loadFailed then
    return ui.column({ flexGrow = 1, justify = "center", align = "center", gap = 4 }, {
      ui.label({ text = tr("panel.error_gopass"), fontWeight = "medium" }),
      ui.label({ text = tr("panel.error_gopass_hint"), fontSize = 12, color = "on_surface_variant" }),
    })
  end
  return ui.column({ flexGrow = 1, justify = "center", align = "center", gap = 4 }, {
    ui.label({ text = tr("panel.empty"), fontWeight = "medium" }),
    ui.label({ text = tr("panel.empty_hint"), fontSize = 12, color = "on_surface_variant" }),
  })
end

render = function()
  local rows = {}
  for index, item in ipairs(visible) do
    rows[#rows + 1] = render_row(item, index)
  end

  local body
  if #rows == 0 then
    body = empty_state()
  else
    body = ui.scroll({
      flexGrow = 1,
      gap = 4,
      revealKey = selected_item() and ("row-" .. selected_item().id) or "",
    }, rows)
  end

  local total = #secrets + #clips

  panel.render(ui.column({ flexGrow = 1, gap = 10, align = "stretch" }, {
    ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = tr("panel.title"), fontSize = 16, fontWeight = "bold", flexGrow = 1 }),
      ui.label({
        text = tr("panel.count", { visible = tostring(#visible), total = tostring(total) }),
        fontSize = 12,
        color = "on_surface_variant",
      }),
      ui.button({ glyph = "refresh", variant = "ghost", tooltip = tr("panel.refresh"), onClick = "onRefresh" }),
      ui.button({ glyph = "settings", variant = "ghost", tooltip = tr("panel.settings"), onClick = "onOpenSettings" }),
    }),
    ui.input({
      key = "query_" .. tostring(inputKey),
      value = query,
      placeholder = tr("panel.placeholder"),
      focus = true,
      onChange = "onQueryChange",
      onSubmit = "onEnter",
    }),
    body,
    ui.label({ text = tr("panel.hint"), fontSize = 11, color = "on_surface_variant" }),
  }))
end

local function refresh()
  if not isOpen then
    return
  end
  loading = true
  loadFailed = false
  refreshToken = refreshToken + 1
  local token = refreshToken

  if not noctalia.commandExists("gopass") then
    loading = false
    secrets = {}
    loadFailed = true
    rebuild()
    render()
    return
  end

  rebuild()
  render()
  noctalia.runAsync({ "gopass", "ls", "--flat" }, function(result)
    if token ~= refreshToken or not isOpen then
      return
    end
    loading = false
    if result == nil or result.exitCode ~= 0 then
      secrets = {}
      loadFailed = true
    else
      local list = {}
      for _, name in ipairs(model.parse_list(result.stdout)) do
        list[#list + 1] = model.secret_item(name)
      end
      secrets = list
    end
    rebuild()
    render()
  end)
end

function onOpen(context)
  isOpen = true
  inputKey = inputKey + 1
  query = type(context) == "string" and context or ""
  visible = {}
  selected = 1
  clips = normalize_history(noctalia.state.get("history"))
  refresh()
end

function onClose()
  isOpen = false
end

function onQueryChange(value)
  query = type(value) == "string" and value or ""
  selected = 1
  rebuild()
  render()
end

function onEnter()
  activate_current(nil)
end

function onKey(chord, pressed)
  if pressed == false or pressed == "false" then
    return
  end
  if chord == "Up" then
    if #visible > 0 then
      selected = math.max(1, selected - 1)
      render()
    end
  elseif chord == "Down" then
    if #visible > 0 then
      selected = math.min(#visible, selected + 1)
      render()
    end
  elseif chord == "Ctrl+Return" then
    activate_current("type")
  elseif chord == "Ctrl+d" then
    local item = selected_item()
    if item ~= nil and item.source == "clip" then
      noctalia.state.set("history_delete", { ts = item.ts, text = item.payload.text })
      noctalia.notify(tr("panel.title"), tr("panel.deleted"))
    end
  end
end

function onRefresh()
  refresh()
end

function onOpenSettings()
  noctalia.openSettings()
end

function onIpc(event, _payload)
  if event == "refresh" then
    refresh()
  end
end

noctalia.state.watch("history", function(value)
  clips = normalize_history(value)
  if isOpen then
    rebuild()
    render()
  end
end)
