# Sesame

A Noctalia panel that lists clipboard history and gopass entries in two separate
views. The left pane filters the active view, the right pane previews the selected
row. Enter copies the row, or Ctrl+Enter types it into the focused window.

## Requirements

- Noctalia 5.6.0 or newer.
- `gopass` on `PATH`, with a store under `~/.local/share/gopass/stores`.
- `wl-clipboard` for image capture and the clipboard clear fallback.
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
| Type | Filter the active view |
| Enter | Copy the selected row |
| Click once | Select the row and show its preview |
| Click again | Paste the row into the focused window |
| Ctrl+Enter | Type the selected value into the focused window |
| Up, Down | Move the selection |
| Ctrl+1 | Show clipboard entries |
| Ctrl+2 | Show gopass entries |
| Ctrl+p | Pin or unpin the selected clipboard row |
| Ctrl+n | New gopass entry while the Passwords view is open |
| Ctrl+d | Delete the selected row (clipboard immediately, password asks first) |
| Esc | Close |

## Views

- **Clipboard** holds text and images. Text rows show a one-line preview; images
  show a thumbnail in the right pane. Selecting a row previews it without copying.
  Pinned rows stay at the top, are never trimmed off the list, and keep their pin
  when the same text is copied again. Pins follow `persist_history`: with it off,
  they last for the session.
- **Passwords** lists gopass entry names. The right pane shows the entry's YAML
  fields and a masked password, each with its own copy button. Fields load with
  `gopass show -n` for the selected entry and stay cached, so opening the list
  never decrypts every entry. The password is revealed only on request. Ctrl+n
  or the New password button under the list opens an inline form with path,
  password, and an empty field editor; Add field appends key/value rows before
  saving. Ctrl+d or the Delete button asks for confirmation before `gopass rm`.
  Each existing field can be edited with its pencil button or deleted with its
  trash button after confirmation; other fields and comments are left intact.
  Change password rewrites the first line and keeps every field. Show password
  decrypts only on request and hides the value after 15 seconds, on switching
  entries, and on close.

## How it works

- The `history` service polls the clipboard once a second. Text lives in memory.
  Images are written to `images/` under the plugin data directory, capped at 20,
  and deleted when they leave the list or the service stops. Pinned entries are
  exempt from both the entry cap and the image cap.
- The `pick` panel lists gopass names with `gopass ls --flat`. It reads the
  selected entry's fields with `gopass show -n`; copy and paste fetch the value
  with `gopass show -o` only when you activate that row. A new entry is written
  to the plugin data directory, inserted with `gopass insert` reading the value
  from stdin, and the temporary file is always removed. The password never
  appears in a command argument, a log, or a notification.
- A value copied from gopass is suppressed from the history by digest. After
  `copy_clear_seconds` (default 45) the service clears the clipboard if it still
  holds that value. Set the setting to 0 to keep the value in the clipboard.
- History persists to disk when `persist_history` is on, which is the default.
  Only text is saved; images never outlive the session. The file is encrypted
  with AES-256-CBC under a key kept in gopass, `personal/sesame-history-key`,
  which is created on first use and never written to the plugin data directory.

## Settings

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `history_limit` | int | 200 | Clipboard entries kept |
| `copy_clear_seconds` | int | 45 | Seconds before a copied password is cleared |
| `default_action` | select | copy | Enter copies or types |
| `persist_history` | bool | true | Save clipboard text history to disk, encrypted |

## Development

```sh
noctalia plugins lint .
lua5.4 tests/model_test.lua
```

`lib/model.luau` is plain Lua so the test runs outside Noctalia.
`assets/clear.png` is a transparent pixel used to clear the image preview slot
when the selected row is not an image.
