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
  for _, name in ipairs(noctalia.listDir(dataDir) or {}) do
    if name == "type.txt"
      or name == "new-secret.txt"
      or name:match("^new%-secret%-")
      or name:match("^add%-field%-")
    then
      noctalia.removeFile(dataDir .. "/" .. name)
    end
  end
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
local REVEAL_MS = 15000
local reveal_name = nil
local reveal_value = nil
local reveal_token = 0
local creating = false
local create_path = ""
local create_value = ""
local create_error = ""
local create_busy = false
local create_focus = "path"
local createKey = 0
local create_overwrite = false
local pendingSelect = nil
local pending_delete = nil
local delete_busy = false
local entry_cache = {}
local entry_token = 0
local create_username = ""
local adding_field = false
local field_key = ""
local field_value = ""
local field_error = ""
local field_busy = false
local field_focus = "key"
local fieldKey = 0

local render -- defined below; rows and async callbacks call back into it
local refresh
local request_secret_delete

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
      local item
      if type(entry.text) == "string" then
        item = model.text_item(entry.text, entry.ts)
      elseif type(entry.image) == "table" and type(entry.image.path) == "string" then
        item = model.image_item(entry.image, entry.ts)
      end
      if item ~= nil then
        item.pinned = entry.pinned == true
        list[#list + 1] = item
      end
    end
  end
  return model.sort_pinned(list)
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
  if loading or loadFailed then
    create_error = tr("panel.create_error_loading")
    render()
    return
  end
  if not create_overwrite then
    for _, item in ipairs(secrets) do
      if item.payload ~= nil and item.payload.name == name then
        create_overwrite = true
        create_error = tr("panel.create_error_exists", { name = name })
        render()
        return
      end
    end
  end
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

local function with_entry(name, callback)
  local cached = entry_cache[name]
  if cached ~= nil then
    callback(cached)
    return
  end
  noctalia.runAsync({ "gopass", "show", "-n", name }, function(result)
    if result == nil or result.exitCode ~= 0 then
      local reason = ""
      if result ~= nil and type(result.stderr) == "string" then
        reason = noctalia.string.trim(result.stderr):sub(1, 200)
      end
      callback(nil, reason)
      return
    end
    local entry = model.parse_entry(result.stdout)
    entry_cache[name] = entry
    callback(entry)
  end)
end

local function apply_entry(item, entry)
  item.entry = entry
  item.fields = entry.fields
  item.username = model.field_by_key(entry.fields, "username")
  if item.username ~= nil and item.username ~= "" then
    item.search = item.title .. " " .. item.username
  end
  item.entry_error = nil
end

local function load_entry(item, force)
  if item == nil or item.kind ~= "secret" then
    return
  end
  local name = item.payload.name
  if force then
    entry_cache[name] = nil
  end
  entry_token = entry_token + 1
  local token = entry_token
  local cached = entry_cache[name]
  if cached ~= nil then
    apply_entry(item, cached)
    render()
    return
  end
  item.entry_error = nil
  render()
  local started = noctalia.runAsync({ "sleep", "0.15" }, function()
    if token ~= entry_token or not isOpen then
      return
    end
    with_entry(name, function(entry, reason)
      if token ~= entry_token or not isOpen then
        return
      end
      if entry == nil then
        item.entry_error = reason ~= "" and reason or tr("notify.read_failed")
        render()
        return
      end
      apply_entry(item, entry)
      render()
    end)
  end)
  if not started then
    render()
  end
end

local function copy_field(value, sensitive, label)
  if type(value) ~= "string" or value == "" then
    return
  end
  if not noctalia.copyToClipboard(value, "text/plain") then
    notify_error(tr("notify.copy_failed"), tr("panel.title"))
    return
  end
  if sensitive then
    write_secret_digest(value)
  end
  noctalia.notify(tr("panel.title"), tr("panel.field.copy_done", { field = label }))
end

local function reset_field()
  adding_field = false
  field_busy = false
  field_error = ""
  field_focus = "key"
  field_key = ""
  field_value = ""
end

local function hide_reveal(redraw)
  reveal_token = reveal_token + 1
  reveal_name = nil
  reveal_value = nil
  if redraw ~= false and isOpen then
    render()
  end
end

local function toggle_reveal(item)
  if item == nil or item.kind ~= "secret" then
    return
  end
  if reveal_name == item.payload.name then
    hide_reveal()
    return
  end
  local token = reveal_token + 1
  reveal_token = token
  reveal_name = nil
  reveal_value = nil
  local cached = entry_cache[item.payload.name]
  if cached ~= nil and cached.password ~= "" then
    reveal_name = item.payload.name
    reveal_value = cached.password
    render()
    noctalia.runAsync({ "sleep", tostring(REVEAL_MS / 1000) }, function()
      if token == reveal_token then
        hide_reveal()
      end
    end)
    return
  end
  with_secret(item.payload.name, function(value)
    if token ~= reveal_token or not isOpen then
      return
    end
    reveal_name = item.payload.name
    reveal_value = value
    render()
    noctalia.runAsync({ "sleep", tostring(REVEAL_MS / 1000) }, function()
      if token == reveal_token then
        hide_reveal()
      end
    end)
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
  if item == nil then
    return
  end
  if item.source == "secret" then
    hide_reveal(false)
    request_secret_delete(item.payload.name)
    return
  end
  if item.kind == "image" then
    noctalia.state.set("history_delete", { image_hash = item.image.hash })
  else
    noctalia.state.set("history_delete", { text = item.payload.text })
  end
  noctalia.notify(tr("panel.title"), tr("panel.deleted"))
end

local function toggle_pin()
  local item = selected_item()
  if item == nil or item.source ~= "clip" then
    return
  end
  if item.kind == "image" then
    noctalia.state.set("history_pin", { image_hash = item.image.hash })
  else
    noctalia.state.set("history_pin", { text = item.payload.text })
  end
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
    if item.username ~= nil and item.username ~= "" then
      if item.subtitle ~= "" then
        return tr("panel.meta.secret_user", { user = item.username, folder = item.subtitle })
      end
      return tr("panel.meta.secret_user_plain", { user = item.username })
    end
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
  local children = {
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
  }
  if item.pinned == true then
    children[#children + 1] = ui.glyph({ name = "pin-filled", size = 12, color = "primary" })
  end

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
        if selected ~= index then
          hide_reveal(false)
          reset_field()
        end
        clickedId = item.id
        selected = index
        render()
        load_entry(item)
      end
    end,
    onHover = function(state)
      if state == "true" and selected ~= index then
        hide_reveal(false)
        reset_field()
        selected = index
        render()
        load_entry(item)
      end
    end,
  }, children)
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
  })
end

local function preview_footer(item)
  local actions = {
    ui.button({
      text = tr("panel.copy"),
      glyph = "copy",
      variant = "primary",
      controlSize = "sm",
      onClick = "onCopySelected",
    }),
    ui.button({
      text = tr("panel.paste"),
      glyph = "clipboard",
      variant = "secondary",
      controlSize = "sm",
      onClick = "onPasteSelected",
    }),
  }
  if item.kind ~= "image" then
    actions[#actions + 1] = ui.button({
      text = tr("panel.type"),
      glyph = "keyboard",
      variant = "secondary",
      controlSize = "sm",
      onClick = "onTypeSelected",
    })
  end
  actions[#actions + 1] = ui.button({
    text = item.pinned == true and tr("panel.unpin") or tr("panel.pin"),
    glyph = "pin-filled",
    variant = "secondary",
    controlSize = "sm",
    onClick = "onPinSelected",
  })
  actions[#actions + 1] = ui.button({
    text = tr("panel.delete"),
    glyph = "trash",
    variant = "destructive",
    controlSize = "sm",
    onClick = "onDeleteSelected",
  })
  return ui.row({ gap = 6, align = "center" }, actions)
end

local function delete_confirm_row(item)
  return ui.row({
    key = "confirm-delete",
    gap = 8,
    align = "center",
    fill = "error/0.15",
    border = "error",
    borderWidth = 1,
    radius = 8,
    paddingH = 10,
    paddingV = 6,
  }, {
    ui.label({
      text = tr("panel.delete_secret_confirm", { name = item.payload.name }),
      fontSize = 12,
      flexGrow = 1,
      maxLines = 2,
    }),
    ui.button({
      text = tr("panel.delete"),
      variant = "destructive",
      controlSize = "sm",
      onClick = "onConfirmDelete",
    }),
    ui.button({
      text = tr("panel.cancel"),
      variant = "ghost",
      controlSize = "sm",
      onClick = "onCancelDelete",
    }),
  })
end

local function field_row(key, value, sensitive, copy_value, colors, row_id)
  return ui.row({
    key = row_id or ("row-field-" .. key),
    gap = 8,
    align = "center",
    fill = "on_surface/0.06",
    radius = 8,
    paddingH = 10,
    paddingV = 6,
  }, {
    ui.column({ gap = 1, flexGrow = 1 }, {
      ui.label({ text = key, fontSize = 10, color = colors.muted, maxLines = 1 }),
      ui.label({
        text = value,
        fontSize = 12,
        fontFamily = "monospace",
        color = colors.text,
        maxLines = 1,
      }),
    }),
    ui.button({
      glyph = "copy",
      variant = "ghost",
      tooltip = tr("panel.field.copy"),
      onClick = function()
        copy_field(copy_value, sensitive, key)
      end,
    }),
  })
end

local function add_field_pane(item)
  local card_fill, colors = card_style()
  local field = {
    fill = "on_surface/0.08",
    radius = 8,
    paddingH = 10,
    paddingV = 5,
    border = "outline_variant/0.35",
    borderWidth = 1,
    align = "stretch",
  }
  local children = {
    ui.label({ text = tr("panel.field.add_title"), fontSize = 14, fontWeight = "bold", color = colors.text }),
    ui.column(field, {
      ui.input({
        key = "field-key-" .. tostring(fieldKey),
        value = field_key,
        placeholder = tr("panel.field.key"),
        focus = field_focus == "key",
        frameVisible = false,
        controlSize = "sm",
        enabled = not field_busy,
        onChange = "onFieldKeyChange",
        onSubmit = "onFieldKeySubmit",
      }),
    }),
    ui.column(field, {
      ui.input({
        key = "field-value-" .. tostring(fieldKey),
        value = field_value,
        placeholder = tr("panel.field.value"),
        focus = field_focus == "value",
        frameVisible = false,
        controlSize = "sm",
        enabled = not field_busy,
        onChange = "onFieldValueChange",
        onSubmit = "onFieldValueSubmit",
      }),
    }),
  }
  if field_error ~= "" then
    children[#children + 1] = ui.label({
      text = field_error,
      fontSize = 11,
      color = "error",
      maxLines = 3,
    })
  end
  children[#children + 1] = ui.row({ gap = 8, align = "center" }, {
    ui.button({
      text = tr("panel.field.save"),
      variant = "primary",
      controlSize = "sm",
      enabled = not field_busy,
      onClick = "onSaveField",
    }),
    ui.button({
      text = tr("panel.field.cancel"),
      variant = "ghost",
      controlSize = "sm",
      onClick = "onCancelField",
    }),
    ui.spacer({ flexGrow = 1 }),
  })
  return ui.column({
    key = "add-field-" .. item.id,
    width = "100%",
    fill = card_fill,
    border = "outline_variant/0.25",
    borderWidth = 1,
    radius = 12,
    padding = 16,
    gap = 10,
    align = "stretch",
  }, children)
end

local function secret_fields(item)
  if adding_field then
    return add_field_pane(item)
  end
  local card_fill, colors = card_style()
  local entry = item.entry
  local name = item.payload.name
  local revealed = reveal_name == name and reveal_value ~= nil
  local rows = {}
  if entry ~= nil then
    rows[#rows + 1] = field_row(
      tr("panel.password_label"),
      revealed and reveal_value or string.rep("•", 8),
      true,
      entry.password,
      colors,
      "row-password"
    )
    for _, field in ipairs(entry.fields) do
      rows[#rows + 1] = field_row(field.key, field.value, false, field.value, colors)
    end
  end

  local header = {
    ui.label({
      text = entry ~= nil and #entry.fields > 0 and tr("panel.fields") or "",
      fontSize = 12,
      fontWeight = "medium",
      color = colors.muted,
    }),
    ui.spacer({ flexGrow = 1 }),
  }
  if revealed then
    header[#header + 1] = ui.label({
      text = tr("panel.reveal_hint"),
      fontSize = 10,
      color = colors.muted,
    })
  end
  header[#header + 1] = ui.button({
    text = tr("panel.field.add"),
    glyph = "plus",
    variant = "ghost",
    controlSize = "sm",
    onClick = "onAddField",
  })

  local children = {
    ui.row({ gap = 8, align = "center" }, header),
  }
  if entry == nil and item.entry_error == nil then
    children[#children + 1] = ui.label({
      text = tr("panel.field.loading"),
      fontSize = 11,
      color = colors.muted,
    })
  elseif item.entry_error ~= nil then
    children[#children + 1] = ui.label({
      text = tr("panel.field.error", { error = item.entry_error }),
      fontSize = 11,
      color = "error",
      maxLines = 2,
    })
  end
  if #rows > 0 then
    children[#children + 1] = ui.scroll({
      flexGrow = 1,
      gap = 6,
      align = "stretch",
    }, rows)
  end
  return ui.column({
    key = "secret-fields-" .. item.id,
    width = "100%",
    height = math.min(220, math.max(110, 70 + #rows * 46)),
    fill = card_fill,
    border = "outline_variant/0.25",
    borderWidth = 1,
    radius = 12,
    padding = 14,
    gap = 8,
    align = "stretch",
  }, children)
end

local function secret_actions(item)
  local card_fill, colors = card_style()
  local revealed = reveal_name == item.payload.name and reveal_value ~= nil
  local children = {
    ui.row({ gap = 10, align = "center" }, {
      ui.glyph({ name = "lock", size = 24, color = colors.accent }),
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = tr("panel.secret_hidden"), fontWeight = "medium", fontSize = 14, color = colors.text }),
        ui.label({
          text = tr("panel.secret_hint"),
          fontSize = 11,
          color = colors.muted,
          maxLines = 4,
        }),
      }),
    }),
    ui.separator({}),
  }
  children[#children + 1] = ui.row({ gap = 6, align = "stretch" }, {
    ui.button({
      text = tr("panel.copy_secret"),
      glyph = "copy",
      variant = "primary",
      flexGrow = 1,
      contentAlign = "start",
      onClick = "onCopySelected",
    }),
    ui.button({
      text = tr("panel.paste_secret"),
      glyph = "clipboard",
      variant = "secondary",
      flexGrow = 1,
      contentAlign = "start",
      onClick = "onPasteSelected",
    }),
  })
  children[#children + 1] = ui.row({ gap = 6, align = "stretch" }, {
    ui.button({
      text = tr("panel.type_secret"),
      glyph = "keyboard",
      variant = "secondary",
      flexGrow = 1,
      contentAlign = "start",
      onClick = "onTypeSelected",
    }),
    ui.button({
      text = revealed and tr("panel.hide") or tr("panel.reveal"),
      glyph = revealed and "eye-off" or "eye",
      variant = "secondary",
      flexGrow = 1,
      contentAlign = "start",
      onClick = "onToggleReveal",
    }),
  })
  children[#children + 1] = ui.button({
    text = tr("panel.delete_secret"),
    glyph = "trash",
    variant = "destructive",
    contentAlign = "start",
    onClick = "onDeleteSelected",
  })
  return ui.column({
    key = "secret-actions",
    flexGrow = 0,
    fill = card_fill,
    border = "outline_variant/0.25",
    borderWidth = 1,
    radius = 12,
    padding = 16,
    gap = 10,
    align = "stretch",
  }, children)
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

  local children = {
    ui.row({ align = "center", gap = 8 }, {
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = preview_title(item), fontSize = 14, fontWeight = "bold", maxLines = 1 }),
        ui.label({ text = item_meta(item), fontSize = 11, color = "on_surface_variant", maxLines = 1 }),
      }),
      ui.button({
        glyph = "close",
        variant = "ghost",
        tooltip = tr("panel.close"),
        onClick = "onClosePanel",
      }),
    }),
  }
  if item.kind == "secret" then
    children[#children + 1] = secret_fields(item)
    children[#children + 1] = secret_actions(item)
    if pending_delete == item.payload.name then
      children[#children + 1] = delete_confirm_row(item)
    end
  else
    children[#children + 1] = preview_body(item)
    children[#children + 1] = preview_footer(item)
  end

  return ui.column({ key = "preview-" .. item.id, flexGrow = 1, gap = 10, align = "stretch" }, children)
end

local function create_pane()
  local field = {
    fill = "on_surface/0.08",
    radius = 8,
    paddingH = 10,
    paddingV = 5,
    border = "outline_variant/0.35",
    borderWidth = 1,
    align = "stretch",
  }
  local children = {
    ui.label({ text = tr("panel.create_title"), fontSize = 14, fontWeight = "bold" }),
    ui.column(field, {
      ui.input({
        key = "create-path-" .. tostring(createKey),
        value = create_path,
        placeholder = tr("panel.create_path_placeholder"),
        focus = create_focus == "path",
        frameVisible = false,
        controlSize = "sm",
        enabled = not create_busy,
        onChange = "onCreatePathChange",
        onSubmit = "onCreatePathSubmit",
      }),
    }),
    ui.column(field, {
      ui.input({
        key = "create-password-" .. tostring(createKey),
        value = create_value,
        placeholder = tr("panel.create_password_placeholder"),
        focus = create_focus == "password",
        password = true,
        frameVisible = false,
        controlSize = "sm",
        enabled = not create_busy,
        onChange = "onCreateValueChange",
        onSubmit = "onCreateSubmit",
      }),
    }),
    ui.column(field, {
      ui.input({
        key = "create-username-" .. tostring(createKey),
        value = create_username,
        placeholder = tr("panel.create.username"),
        focus = create_focus == "username",
        frameVisible = false,
        controlSize = "sm",
        enabled = not create_busy,
        onChange = "onCreateUsernameChange",
        onSubmit = "onCreateUsernameSubmit",
      }),
    }),
  }
  if create_error ~= "" then
    children[#children + 1] = ui.label({
      text = create_error,
      fontSize = 11,
      color = "error",
      maxLines = 2,
    })
  end
  children[#children + 1] = ui.row({ gap = 8, align = "center" }, {
    ui.button({
      text = create_overwrite and tr("panel.create_overwrite") or tr("panel.create_save"),
      variant = "primary",
      controlSize = "sm",
      enabled = not create_busy,
      onClick = "onCreateSave",
    }),
    ui.button({
      text = tr("panel.create_cancel"),
      variant = "ghost",
      controlSize = "sm",
      onClick = "onCreateCancel",
    }),
    ui.spacer({ flexGrow = 1 }),
  })
  return ui.column({ key = "create-pane", flexGrow = 1, gap = 10, align = "stretch" }, children)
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
  })

  local search_box = ui.column({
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
      focus = not creating,
      frameVisible = false,
      controlSize = "sm",
      onChange = "onQueryChange",
      onSubmit = "onEnter",
    }),
  })

  local left_children = { tabs, search_box, list_body }
  if source == "secret" then
    left_children[#left_children + 1] = ui.row({ gap = 6, align = "center" }, {
      ui.button({
        text = tr("panel.new_secret"),
        glyph = "plus",
        variant = "secondary",
        controlSize = "sm",
        flexGrow = 1,
        enabled = not creating,
        onClick = "onNewSecret",
      }),
      ui.button({
        glyph = "refresh",
        variant = "ghost",
        tooltip = tr("panel.refresh"),
        onClick = "onRefresh",
      }),
    })
  end
  left_children[#left_children + 1] = ui.label({
    text = source == "clip" and tr("panel.hint_clip") or tr("panel.hint_secret"),
    fontSize = 10,
    color = "on_surface_variant",
    maxLines = 1,
  })

  panel.render(ui.row({ flexGrow = 1, gap = 14, align = "stretch" }, {
    ui.column({ width = LEFT_WIDTH, gap = 10, align = "stretch" }, left_children),
    ui.separator({ orientation = "vertical" }),
    ui.column({ flexGrow = 1, gap = 10, align = "stretch" }, {
      creating and source == "secret" and create_pane() or preview_pane(selected_item()),
    }),
  }))
end

refresh = function()
  if not isOpen then
    return
  end
  hide_reveal(false)
  entry_cache = {}
  entry_token = entry_token + 1
  reset_field()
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
    if pendingSelect ~= nil and source == "secret" then
      local target = "secret:" .. pendingSelect
      for i, item in ipairs(visible) do
        if item.id == target then
          selected = i
          break
        end
      end
      pendingSelect = nil
    end
    render()
    if source == "secret" then
      load_entry(selected_item())
    end
  end)
end

request_secret_delete = function(name)
  if delete_busy then
    return
  end
  if pending_delete == name then
    delete_busy = true
    noctalia.runAsync({ "gopass", "rm", "-f", name }, function(result)
      delete_busy = false
      if result == nil or result.exitCode ~= 0 then
        local reason = ""
        if result ~= nil and type(result.stderr) == "string" then
          reason = noctalia.string.trim(result.stderr):sub(1, 200)
        end
        notify_error(tr("notify.delete_failed"), tr("notify.delete_failed_body", { name = name, error = reason }))
        render()
        return
      end
      pending_delete = nil
      noctalia.notify(tr("panel.title"), tr("panel.deleted_secret", { name = name }))
      refresh()
    end)
    return
  end
  pending_delete = name
  render()
end

local function validate_create()
  local name = noctalia.string.trim(create_path or "")
  if name == "" or name:sub(1, 1) == "/" then
    return nil, tr("panel.create_error_path")
  end
  for segment in name:gmatch("[^/]+") do
    if segment == ".." then
      return nil, tr("panel.create_error_path")
    end
  end
  if (create_value or "") == "" then
    return nil, tr("panel.create_error_value")
  end
  return name
end

local function save_created()
  if create_busy then
    return
  end
  local name, reason = validate_create()
  if name == nil then
    create_error = reason
    render()
    return
  end
  if loading or loadFailed then
    create_error = tr("panel.create_error_loading")
    render()
    return
  end
  if not create_overwrite then
    for _, item in ipairs(secrets) do
      if item.payload ~= nil and item.payload.name == name then
        create_overwrite = true
        create_error = tr("panel.create_error_exists", { name = name })
        render()
        return
      end
    end
  end
  local dir = noctalia.pluginDataDir()
  if not dir then
    create_error = tr("panel.create_error_start")
    render()
    return
  end
  local username = noctalia.string.trim(create_username or "")
  local fields = {}
  if username ~= "" then
    fields[1] = { key = "username", value = username }
  end
  local content = model.build_entry(create_value, fields)
  local temp = dir .. "/new-secret-" .. tostring(noctalia.nowMs()) .. ".txt"
  if not noctalia.writeFile(temp, content) then
    create_error = tr("panel.create_error_write")
    render()
    return
  end
  create_busy = true
  create_error = ""
  render()

  local script = 'gopass insert -f "$1" < "$2"; rc=$?; rm -f "$2"; exit $rc'
  local started = noctalia.runAsync({ "sh", "-c", script, "sh", name, temp }, function(result)
    noctalia.removeFile(temp)
    create_busy = false
    if result ~= nil and result.exitCode == 0 then
      creating = false
      create_path = ""
      create_value = ""
      create_username = ""
      create_error = ""
      create_focus = "path"
      create_overwrite = false
      pendingSelect = name
      query = ""
      inputKey = inputKey + 1
      noctalia.notify(tr("panel.title"), tr("panel.created", { name = name }))
      refresh()
      return
    end
    local failure = ""
    if result ~= nil and type(result.stderr) == "string" then
      failure = noctalia.string.trim(result.stderr):sub(1, 200)
    end
    create_error = failure ~= "" and failure or tr("panel.create_error_save")
    render()
  end)
  if not started then
    noctalia.removeFile(temp)
    create_busy = false
    create_error = tr("panel.create_error_start")
    render()
  end
end

local function save_field(item)
  if field_busy or item == nil or item.kind ~= "secret" then
    return
  end
  local key = noctalia.string.trim(field_key or "")
  if key == "" or key:match("^[%w_%.%-]+$") == nil then
    field_error = tr("panel.field.error_key")
    render()
    return
  end
  if (field_value or "") == "" then
    field_error = tr("panel.field.error_value")
    render()
    return
  end
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    field_error = tr("panel.field.error_save")
    render()
    return
  end
  local name = item.payload.name
  field_busy = true
  field_error = ""
  render()
  local accepted = noctalia.runAsync({ "gopass", "show", "-n", name }, function(result)
    if result == nil or result.exitCode ~= 0 then
      field_busy = false
      field_error = tr("panel.field.error_read")
      render()
      return
    end
    local content = model.append_field(result.stdout, key, field_value)
    local temp = dir .. "/add-field-" .. tostring(noctalia.nowMs()) .. ".txt"
    if not noctalia.writeFile(temp, content) then
      field_busy = false
      field_error = tr("panel.field.error_save")
      render()
      return
    end
    local script = 'gopass insert -f "$1" < "$2"; rc=$?; rm -f "$2"; exit $rc'
    local started = noctalia.runAsync({ "sh", "-c", script, "sh", name, temp }, function(insert)
      noctalia.removeFile(temp)
      field_busy = false
      if insert ~= nil and insert.exitCode == 0 then
        entry_cache[name] = nil
        reset_field()
        noctalia.notify(tr("panel.title"), tr("panel.field.added", { key = key }))
        load_entry(item, true)
        return
      end
      local reason = ""
      if insert ~= nil and type(insert.stderr) == "string" then
        reason = noctalia.string.trim(insert.stderr):sub(1, 200)
      end
      field_error = reason ~= "" and reason or tr("panel.field.error_save")
      render()
    end)
    if not started then
      noctalia.removeFile(temp)
      field_busy = false
      field_error = tr("panel.field.error_save")
      render()
    end
  end)
  if not accepted then
    field_busy = false
    field_error = tr("panel.field.error_read")
    render()
  end
end

local function open_create()
  if source ~= "secret" then
    return
  end
  creating = true
  create_path = ""
  create_value = ""
  create_username = ""
  create_error = ""
  create_busy = false
  create_focus = "path"
  create_overwrite = false
  createKey = createKey + 1
  inputKey = inputKey + 1
  pending_delete = nil
  reset_field()
  hide_reveal(false)
  render()
end

local function cancel_create()
  creating = false
  create_busy = false
  create_path = ""
  create_value = ""
  create_username = ""
  create_error = ""
  create_focus = "path"
  create_overwrite = false
  inputKey = inputKey + 1
  reset_field()
  hide_reveal(false)
  render()
end

function onOpen(context)
  isOpen = true
  inputKey = inputKey + 1
  source = "clip"
  query = type(context) == "string" and context or ""
  visible = {}
  selected = 1
  clickedId = nil
  creating = false
  create_busy = false
  create_error = ""
  create_path = ""
  create_value = ""
  create_username = ""
  create_overwrite = false
  pending_delete = nil
  reset_field()
  reveal_token = reveal_token + 1
  reveal_name = nil
  reveal_value = nil
  clips = normalize_history(noctalia.state.get("history"))
  refresh()
end

function onClose()
  isOpen = false
  reset_field()
  reveal_token = reveal_token + 1
  reveal_name = nil
  reveal_value = nil
end

function onQueryChange(value)
  query = type(value) == "string" and value or ""
  selected = 1
  clickedId = nil
  pending_delete = nil
  hide_reveal(false)
  reset_field()
  rebuild()
  render()
  if source == "secret" then
    load_entry(selected_item())
  end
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
  creating = false
  create_busy = false
  create_error = ""
  create_username = ""
  create_overwrite = false
  pending_delete = nil
  hide_reveal(false)
  reset_field()
  visible = {}
  rebuild()
  render()
  if next == "secret" then
    load_entry(selected_item())
  else
    entry_token = entry_token + 1
  end
end

function onShowClipboard()
  show_source("clip")
end

function onShowSecrets()
  show_source("secret")
end

function onNewSecret()
  open_create()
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

function onPasteSelected()
  activate_current("paste")
end

function onPinSelected()
  toggle_pin()
end

function onToggleReveal()
  toggle_reveal(selected_item())
end

function onConfirmDelete()
  if pending_delete ~= nil then
    request_secret_delete(pending_delete)
  end
end

function onCancelDelete()
  pending_delete = nil
  render()
end

function onCreateSave()
  save_created()
end

function onCreateCancel()
  cancel_create()
end

function onCreatePathChange(value)
  create_path = type(value) == "string" and value or ""
  create_overwrite = false
end

function onCreateValueChange(value)
  create_value = type(value) == "string" and value or ""
end

function onCreateUsernameChange(value)
  create_username = type(value) == "string" and value or ""
end

function onCreatePathSubmit(value)
  if type(value) == "string" then
    create_path = value
  end
  create_focus = "password"
  createKey = createKey + 1
  render()
end

function onCreateSubmit(value)
  if type(value) == "string" then
    create_value = value
  end
  create_focus = "username"
  createKey = createKey + 1
  render()
end

function onCreateUsernameSubmit(value)
  if type(value) == "string" then
    create_username = value
  end
  save_created()
end

function onAddField()
  local item = selected_item()
  if item == nil or item.kind ~= "secret" then
    return
  end
  reset_field()
  adding_field = true
  field_key = ""
  field_value = ""
  field_error = ""
  field_busy = false
  field_focus = "key"
  fieldKey = fieldKey + 1
  hide_reveal(false)
  render()
end

function onCancelField()
  reset_field()
  render()
end

function onFieldKeyChange(value)
  field_key = type(value) == "string" and value or ""
end

function onFieldValueChange(value)
  field_value = type(value) == "string" and value or ""
end

function onFieldKeySubmit(value)
  if type(value) == "string" then
    field_key = value
  end
  field_focus = "value"
  fieldKey = fieldKey + 1
  render()
end

function onFieldValueSubmit(value)
  if type(value) == "string" then
    field_value = value
  end
  save_field(selected_item())
end

function onSaveField()
  save_field(selected_item())
end

function onClosePanel()
  panel.close()
end

function onKey(chord, pressed)
  if pressed == false or pressed == "false" then
    return
  end
  if creating then
    if chord == "Ctrl+n" then
      cancel_create()
    end
    return
  end
  if chord == "Up" then
    if #visible > 0 then
      hide_reveal(false)
      reset_field()
      selected = math.max(1, selected - 1)
      render()
      load_entry(selected_item())
    end
  elseif chord == "Down" then
    if #visible > 0 then
      hide_reveal(false)
      reset_field()
      selected = math.min(#visible, selected + 1)
      render()
      load_entry(selected_item())
    end
  elseif chord == "Ctrl+Return" then
    activate_current("type")
  elseif chord == "Ctrl+d" then
    delete_current()
  elseif chord == "Ctrl+p" then
    toggle_pin()
  elseif chord == "Ctrl+n" then
    open_create()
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
