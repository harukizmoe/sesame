--!nonstrict
-- Sesame picker: a two-pane list over clipboard entries and gopass names.
--
-- The panel holds no secret. A gopass value is fetched with `gopass show -o`
-- only after the user activates that row. Clipboard images are cached by the
-- service and shown through `ui.image`; the preview never decrypts a secret.

local model = require("./lib/model.luau")

local MAX_RESULTS = 100
local PREVIEW_CHARS = 6000
local LEFT_WIDTH = 300
local IMAGE_WIDTH = 560
local IMAGE_HEIGHT = 420

-- The preview card follows the shell mode with fixed glass colors. Dark mode
-- gets a dark card and white text. Light mode gets a light card and black text.
local function card_style()
  if noctalia.isDarkMode() then
    return "#3a3446b3", { text = "#f2eef7", muted = "#d8d2e2", accent = "#cfbcff" }
  end
  return "#f2eef699", { text = "#1b1720", muted = "#4d4560", accent = "#5b4b8a" }
end

-- A typing run is short. Remove a leftover temp file from a reload.
local dataDir = noctalia.pluginDataDir()
if dataDir then
  noctalia.removeFile(dataDir .. "/type.txt")
end

local secrets = {}
local clips = {}
local visible = {}
local source = "clip" -- "clip" | "secret"
local query = ""
local selected = 1
local inputKey = 0
local isOpen = false
local loading = false
local loadFailed = false
local refreshToken = 0
local clickedId = nil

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
    if type(entry) == "table" and type(entry.ts) == "number" then
      if type(entry.text) == "string" then
        list[#list + 1] = model.text_item(entry.text, entry.ts)
      elseif type(entry.image) == "table" and type(entry.image.path) == "string" then
        list[#list + 1] = model.image_item(entry.image, entry.ts)
      end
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

local function source_items()
  return source == "clip" and clips or secrets
end

local function rebuild()
  local previous = selected_item()
  local previousId = previous and previous.id or nil
  visible = model.filter(source_items(), query, noctalia.fuzzyScore, MAX_RESULTS)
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

local function paste_after_close(focusId)
  local focus = ""
  if type(focusId) == "number" then
    focus = "niri msg action focus-window --id " .. math.floor(focusId) .. " >/dev/null 2>&1; sleep 0.2; "
  end
  local script = focus
    .. "if command -v wtype >/dev/null 2>&1; then "
    .. "wtype -M ctrl -k v -m ctrl; else ydotool key 29:1 47:1 47:0 29:0; fi"
  noctalia.runAsync({ "sh", "-c", script })
end

local function copy_text(text, sensitive, paste, focusId)
  if not noctalia.copyToClipboard(text, "text/plain") then
    notify_error(tr("notify.copy_failed"), tr("panel.title"))
    return
  end
  if sensitive then
    write_secret_digest(text)
  end
  panel.close()
  if paste then
    paste_after_close(focusId)
  end
end

local function copy_image(item, paste, focusId)
  local mimes = { png = "image/png", jpg = "image/jpeg", webp = "image/webp" }
  local mime = mimes[item.image.ext] or "image/png"
  local script = 'wl-copy --type "$2" < "$1"'
  noctalia.runAsync({ "sh", "-c", script, "sh", item.image.path, mime }, function(result)
    if result == nil or result.exitCode ~= 0 then
      notify_error(tr("notify.image_copy_failed"), tr("panel.image"))
      return
    end
    panel.close()
    if paste then
      paste_after_close(focusId)
    end
  end)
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
  local paste = chosen == "paste"
  local focusId = paste and noctalia.state.get("focus_window") or nil
  if item.kind == "image" then
    copy_image(item, paste, focusId)
    return
  end
  if item.kind == "text" then
    if chosen == "type" then
      type_text(item.payload.text)
    else
      copy_text(item.payload.text, false, paste, focusId)
    end
    return
  end
  with_secret(item.payload.name, function(value)
    if chosen == "type" then
      type_text(value)
    else
      copy_text(value, true, paste, focusId)
    end
  end)
end

local function activate_current(action)
  activate(selected_item(), action)
end

local function delete_current()
  local item = selected_item()
  if item == nil or item.source ~= "clip" then
    return
  end
  if item.kind == "image" then
    noctalia.state.set("history_delete", { image_hash = item.image.hash })
  else
    noctalia.state.set("history_delete", { text = item.payload.text })
  end
  noctalia.notify(tr("panel.title"), tr("panel.deleted"))
end

local function label_for(item)
  if item.kind == "image" then
    return tr("panel.image")
  end
  return item.title
end

local function icon_for(item)
  if item.kind == "image" then
    return "photo"
  elseif item.kind == "secret" then
    return "key"
  end
  return "file-text"
end

local function item_meta(item)
  if item.kind == "secret" then
    if item.subtitle ~= "" then
      return tr("panel.meta.secret", { folder = item.subtitle })
    end
    return tr("panel.meta.secret_plain")
  end

  local age = age_label(item.ts)
  local prefix = age ~= "" and (age .. " · ") or ""
  if item.kind == "image" then
    local size = model.size_label(item.image.size)
    local ext = string.upper(item.image.ext or "")
    if (item.image.width or 0) > 0 and (item.image.height or 0) > 0 then
      return tr("panel.meta.image_size", {
        age = prefix .. size .. " · " .. ext,
        width = tostring(item.image.width),
        height = tostring(item.image.height),
      })
    end
    return prefix .. size .. " · " .. ext
  end
  return tr("panel.meta.text", {
    age = prefix,
    size = model.size_label(#item.payload.text),
    lines = tostring(model.line_count(item.payload.text)),
  })
end

local function render_row(item, index)
  return ui.row({
    key = "row-" .. item.id,
    gap = 10,
    align = "center",
    paddingH = 10,
    paddingV = 8,
    radius = 8,
    fill = index == selected and "primary/0.18" or nil,
    onClick = function()
      if clickedId == item.id then
        activate(item, "paste")
      else
        clickedId = item.id
        selected = index
        render()
      end
    end,
    onHover = function(state)
      if state == "true" and selected ~= index then
        selected = index
        render()
      end
    end,
  }, {
    ui.glyph({
      name = icon_for(item),
      size = 16,
      color = item.kind == "secret" and "primary" or "on_surface_variant",
    }),
    ui.column({ gap = 1, flexGrow = 1 }, {
      ui.label({
        text = label_for(item),
        maxLines = 1,
        fontWeight = index == selected and "medium" or "regular",
      }),
      ui.label({
        text = item_meta(item),
        fontSize = 11,
        color = "on_surface_variant",
        maxLines = 1,
      }),
    }),
  })
end

local function empty_list()
  local title
  local hint
  if source == "secret" and loading then
    title = tr("panel.loading")
  elseif source == "secret" and loadFailed then
    title = tr("panel.error_gopass")
    hint = tr("panel.error_gopass_hint")
  elseif query ~= "" then
    title = tr("panel.empty_search")
  elseif source == "clip" then
    title = tr("panel.empty_clipboard")
    hint = tr("panel.empty_hint")
  else
    title = tr("panel.empty_secrets")
    hint = tr("panel.empty_secrets_hint")
  end

  local children = {
    ui.label({ text = title, fontWeight = "medium", textAlign = "center" }),
  }
  if hint then
    children[#children + 1] = ui.label({
      text = hint,
      fontSize = 11,
      color = "on_surface_variant",
      textAlign = "center",
    })
  end
  return ui.column({
    flexGrow = 1,
    justify = "center",
    align = "center",
    gap = 4,
    paddingH = 18,
  }, children)
end

local function preview_title(item)
  if item.kind == "image" then
    return tr("panel.image_item")
  elseif item.kind == "secret" then
    return item.title
  end
  return tr("panel.text_item")
end

local function preview_body(item)
  local card_fill, colors = card_style()
  local is_image = item.kind == "image"
  local is_text = item.kind == "text"
  local is_secret = item.kind == "secret"

  local image_path = "assets/clear.png"
  local image_ok = false
  if is_image then
    image_ok = noctalia.fileExists(item.image.path)
    if image_ok then
      image_path = item.image.path
    end
  end

  local image_children = {}
  if is_image and not image_ok then
    image_children[1] = ui.label({ text = tr("panel.image_missing"), color = "on_surface_variant" })
  else
    image_children[1] = ui.image({
      key = "preview-image",
      path = image_path,
      width = is_image and IMAGE_WIDTH or 1,
      height = is_image and IMAGE_HEIGHT or 1,
      fit = "contain",
      radius = 8,
    })
  end

  local text = is_text and item.payload.text or ""
  local shown = model.truncate(text, PREVIEW_CHARS)
  local text_children = {
    ui.label({ text = shown, fontSize = 13, color = colors.text }),
  }
  if is_text and #shown < #text then
    text_children[#text_children + 1] = ui.label({
      text = tr("panel.truncated"),
      fontSize = 11,
      color = colors.muted,
    })
  end

  return ui.column({
    key = "preview-card",
    flexGrow = 1,
    fill = card_fill,
    border = "outline_variant/0.25",
    borderWidth = 1,
    radius = 12,
    padding = 14,
    align = "stretch",
  }, {
    ui.column({
      key = "preview-image-wrap",
      flexGrow = is_image and 1 or 0,
      height = is_image and nil or 0,
      clip = true,
      align = "center",
      justify = "center",
    }, image_children),
    ui.scroll({
      key = "preview-text-scroll",
      visible = is_text,
      flexGrow = is_text and 1 or 0,
      align = "stretch",
    }, text_children),
    ui.column({
      key = "preview-secret-wrap",
      visible = is_secret,
      flexGrow = is_secret and 1 or 0,
      align = "center",
      justify = "center",
      gap = 8,
    }, {
      ui.glyph({ name = "lock", size = 36, color = colors.accent }),
      ui.label({ text = tr("panel.secret_hidden"), fontWeight = "medium", fontSize = 14, color = colors.text }),
      ui.label({
        text = tr("panel.secret_hint"),
        fontSize = 12,
        color = colors.muted,
        textAlign = "center",
      }),
    }),
  })
end

local function preview_actions(item)
  local actions = {
    ui.button({
      glyph = "copy",
      variant = "secondary",
      tooltip = tr("panel.copy"),
      onClick = "onCopySelected",
    }),
  }
  if item.kind ~= "image" then
    actions[#actions + 1] = ui.button({
      glyph = "keyboard",
      variant = "ghost",
      tooltip = tr("panel.type"),
      onClick = "onTypeSelected",
    })
  end
  if item.source == "clip" then
    actions[#actions + 1] = ui.button({
      glyph = "trash",
      variant = "ghost",
      tooltip = tr("panel.delete"),
      onClick = "onDeleteSelected",
    })
  end
  actions[#actions + 1] = ui.button({
    glyph = "close",
    variant = "ghost",
    tooltip = tr("panel.close"),
    onClick = "onClosePanel",
  })
  return ui.row({ gap = 4, align = "center" }, actions)
end

local function preview_pane(item)
  if item == nil then
    local card_fill, colors = card_style()
    return ui.column({
      key = "preview-empty",
      flexGrow = 1,
      fill = card_fill,
      border = "outline_variant/0.25",
      borderWidth = 1,
      radius = 12,
      padding = 20,
      justify = "center",
      align = "center",
      gap = 6,
    }, {
      ui.glyph({ name = "search", size = 30, color = colors.muted }),
      ui.label({ text = tr("panel.preview_empty_title"), fontWeight = "medium", color = colors.text }),
      ui.label({
        text = tr("panel.preview_empty_hint"),
        fontSize = 12,
        color = colors.muted,
        textAlign = "center",
      }),
    })
  end

  return ui.column({ key = "preview-" .. item.id, flexGrow = 1, gap = 10, align = "stretch" }, {
    ui.row({ align = "center", gap = 8 }, {
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = preview_title(item), fontSize = 14, fontWeight = "bold", maxLines = 1 }),
        ui.label({ text = item_meta(item), fontSize = 11, color = "on_surface_variant", maxLines = 1 }),
      }),
      preview_actions(item),
    }),
    preview_body(item),
  })
end

render = function()
  local rows = {}
  for index, item in ipairs(visible) do
    rows[#rows + 1] = render_row(item, index)
  end

  local list_body
  if #rows == 0 then
    list_body = empty_list()
  else
    list_body = ui.scroll({
      flexGrow = 1,
      gap = 2,
      revealKey = selected_item() and ("row-" .. selected_item().id) or "",
    }, rows)
  end

  local tabs = ui.row({ gap = 6, align = "center" }, {
    ui.button({
      text = tr("panel.tab.clipboard") .. "  " .. tostring(#clips),
      variant = source == "clip" and "primary" or "ghost",
      controlSize = "sm",
      onClick = "onShowClipboard",
    }),
    ui.button({
      text = tr("panel.tab.secrets") .. "  " .. tostring(#secrets),
      variant = source == "secret" and "primary" or "ghost",
      controlSize = "sm",
      onClick = "onShowSecrets",
    }),
    ui.spacer({ flexGrow = 1 }),
    ui.button({
      glyph = "refresh",
      variant = "ghost",
      tooltip = tr("panel.refresh"),
      onClick = "onRefresh",
    }),
  })

  panel.render(ui.row({ flexGrow = 1, gap = 14, align = "stretch" }, {
    ui.column({ width = LEFT_WIDTH, gap = 10, align = "stretch" }, {
      tabs,
      ui.column({
        fill = "on_surface/0.08",
        radius = 8,
        paddingH = 10,
        paddingV = 5,
        border = "outline_variant/0.35",
        borderWidth = 1,
        align = "stretch",
      }, {
        ui.input({
          key = "query_" .. tostring(inputKey),
          value = query,
          placeholder = source == "clip" and tr("panel.placeholder_clip") or tr("panel.placeholder_secret"),
          focus = true,
          frameVisible = false,
          controlSize = "sm",
          onChange = "onQueryChange",
          onSubmit = "onEnter",
        }),
      }),
      list_body,
      ui.label({ text = tr("panel.hint"), fontSize = 10, color = "on_surface_variant", maxLines = 1 }),
    }),
    ui.separator({ orientation = "vertical" }),
    ui.column({ flexGrow = 1, gap = 10, align = "stretch" }, {
      preview_pane(selected_item()),
    }),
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
      table.sort(list, function(a, b)
        return a.title < b.title
      end)
      secrets = list
    end
    rebuild()
    render()
  end)
end

function onOpen(context)
  isOpen = true
  inputKey = inputKey + 1
  source = "clip"
  query = type(context) == "string" and context or ""
  visible = {}
  selected = 1
  clickedId = nil
  clips = normalize_history(noctalia.state.get("history"))
  refresh()
end

function onClose()
  isOpen = false
end

function onQueryChange(value)
  query = type(value) == "string" and value or ""
  selected = 1
  clickedId = nil
  rebuild()
  render()
end

local function show_source(next)
  if source == next then
    return
  end
  source = next
  query = ""
  inputKey = inputKey + 1
  selected = 1
  clickedId = nil
  visible = {}
  rebuild()
  render()
end

function onShowClipboard()
  show_source("clip")
end

function onShowSecrets()
  show_source("secret")
end

function onEnter()
  activate_current(nil)
end

function onCopySelected()
  activate_current("copy")
end

function onTypeSelected()
  activate_current("type")
end

function onDeleteSelected()
  delete_current()
end

function onClosePanel()
  panel.close()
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
    delete_current()
  elseif chord == "Ctrl+1" then
    show_source("clip")
  elseif chord == "Ctrl+2" then
    show_source("secret")
  end
end

function onRefresh()
  refresh()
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
