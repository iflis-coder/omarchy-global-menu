# Omarchy global menu

A macOS-style application menu bar for Omarchy. While any GTK/Qt/LibreOffice
app is focused, its menu tree appears in the bar (app name first, then the
top-level menus). Click a menu to open a dropdown with drill-down submenus;
click an item to activate it in the application.

Zero extra system packages: the menu data comes from a **pure-Perl** AT-SPI
sidecar (`bridge/bridge.pl`) that speaks the D-Bus wire protocol by hand —
perl is already a dependency of the Omarchy package itself.

- [Install](#install)
- [How it works](#how-it-works)
- [What is supported](#what-is-supported)

## Install

That's it — one command, no other packages or setup:

```sh
omarchy plugin add https://github.com/iflis-coder/omarchy-global-menu.git --enable
```

The bar widget starts the bridge itself on first mount: it launches the
pure-Perl bridge from the plugin directory directly if no systemd unit is
installed, or uses the unit when present. A flock guard makes sure only one
bridge instance ever runs.

Optionally place it in the bar (it already is by default):

```sh
omarchy bar move global-menu
```

### Optional: run the bridge as a user service (for logs)

Only needed if you want the bridge under journald supervision:

```sh
mkdir -p ~/.config/systemd/user
cp ~/.config/omarchy/plugins/global-menu/bridge/omarchy-global-menu.service ~/.config/systemd/user/
systemctl --user enable --now omarchy-global-menu
journalctl --user -u omarchy-global-menu -f
```

### Making apps expose their menu

At-SPI is on by default for Qt apps. For GTK apps set:

```sh
gsettings set org.gnome.desktop.interface toolkit-accessibility true
```

Firefox (if you want its menu) — set in `about:config`:

- `widget.gtk.global-menu.enabled = true`
- `widget.gtk.global-menu.wayland.enabled = true` (for secure wayland sessions)

LibreOffice needs no extra step.

## How it works

```
focused app --AT-SPI--> bridge.pl --active.json--> bar widget (QML)
focused app <--DoAction-- bridge.pl <--FIFO 'activate'--< clicks
```

The bridge polls `hyprctl activewindow`, resolves the app's accessibility
service over `org.a11y`, walks its menu-bar tree (roles `menu bar`,
`menu item`, `separator`, …; state masks to decide enabled/checked), and
serializes the result to `~/.cache/omarchy-global-menu/active.json` for the
bar. Selecting an item writes `bus\0path` to the `activate` FIFO; the bridge
replays it to the app as `org.a11y.atspi.Action.DoAction` (the action index
`0`). Results are cached per focus key and the walk is deadline/node capped,
so a stalled app can never wedge the widget.

The QML side is two files: `BarWidget.qml` (bar entry + polling + FIFO
dispatch) and `MenuCard.qml` (the drill-down dropdown). Both use only
`qs.Ui`/`qs.Commons` tokens and `Util.execDetached`, with no shell coupling
and no extra Qt modules beyond what Omarchy ships.

## What is supported

| App family | Menu visibility | Activation |
| --- | --- | --- |
| GTK (gnome apps, …) | yes | yes |
| Qt / KDE apps | yes | yes |
| LibreOffice | yes | yes (action dispatched via DoAction on items) |
| Electron/other no-menu apps | app name only | — |