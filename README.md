# Sesame

A Noctalia panel that lists gopass entries and clipboard history in one searchable
list. Press Enter to copy the selected row, or Ctrl+Enter to type it into the
focused window.

## Requirements

- Noctalia 5.6.0 or newer.
- `gopass` on `PATH`, with a store under `~/.local/share/gopass/stores`.
- `wl-clipboard` for the clipboard clear fallback.
- `wtype` for the type action. `ydotool` works as a fallback.

## Install

Copy the plugin directory to the local plugin directory and enable it.

```sh
mkdir -p ~/.local/share/noctalia/plugins
cp -r sesame ~/.local/share/noctalia/plugins/
noctalia msg plugins enable harukiz/sesame
```

Noctalia hot-reloads `.luau` edits. A manifest edit needs a config reload.

## Open the panel

```sh
noctalia msg panel-toggle harukiz/sesame:pick
```

Bind that command to a shortcut in niri, or add a bar widget that calls
`noctalia.togglePanel("harukiz/sesame:pick")`.

## Keys

| Key | Action |
| --- | --- |
| Type | Filter gopass names and clipboard text |
| Enter | Activate the selected row (`copy` or `type`, see `default_action`) |
| Ctrl+Enter | Type the selected value into the focused window |
| Up, Down | Move the selection |
| Ctrl+d | Remove the selected clipboard row from history |
| Esc | Close |

## How it works

- The `history` service polls `noctalia.clipboardText()` once a second, dedupes,
  and publishes the list. It is the only writer.
- The `pick` panel lists gopass names with `gopass ls --flat`. It fetches a value
  with `gopass show -o <name>` only when you activate that row.
- A value copied from gopass is suppressed from the history by digest. After
  `copy_clear_seconds` (default 45) the service clears the clipboard if it still
  holds that value. Set the setting to 0 to keep the value in the clipboard.
- History lives in memory by default. `persist_history` writes
  `history.json` in the plugin data directory as plain text. Turn it off to
  delete the file.

## Settings

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `history_limit` | int | 200 | Clipboard entries kept |
| `copy_clear_seconds` | int | 45 | Seconds before a copied password is cleared |
| `default_action` | select | copy | Enter copies or types |
| `persist_history` | bool | false | Save clipboard history to disk |

## Development

```sh
noctalia plugins lint .
lua5.4 tests/model_test.lua
```

`lib/model.luau` is plain Lua so the test runs outside Noctalia.
