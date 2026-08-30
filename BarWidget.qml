import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// Global menu bar widget.
//
// Renders the focused application's menu bar (from the bridge's
// <state-dir>/active.json) exactly like macOS: app name on the left, then the
// top-level menus. Clicking a top-level menu opens a MenuCard (drill-down
// submenus); activating an item writes `bus\0path` to the bridge's FIFO, which
// dispatches it back to the application via org.a11y.atspi.Action.DoAction.
//
// The widget self-starts the bridge, so `omarchy plugin add <url> --enable` is
// all a fresh Omarchy install needs: if the optional systemd unit is present
// it is started (for journald logging); otherwise the pure-Perl bridge is
// launched directly from the plugin dir. The bridge's own flock guard stops
// duplicates. No other packages or manual setup are required.

BarWidget {
  id: root
  moduleName: "global-menu"

  readonly property string homePath: String(Quickshell.env("HOME") || "")
  readonly property string cacheRoot: String(Quickshell.env("XDG_CACHE_HOME") || root.homePath + "/.cache")
  readonly property string stateDir: root.cacheRoot + "/omarchy-global-menu"
  readonly property string stateFile: root.stateDir + "/active.json"
  readonly property string fifoPath: root.stateDir + "/activate"
  readonly property string pluginDir: root.homePath + "/.config/omarchy/plugins/global-menu"
  readonly property string bridgeScript: root.pluginDir + "/bridge/bridge.pl"
  readonly property string bridgeUnit: root.homePath + "/.config/systemd/user/omarchy-global-menu.service"

  property var state: null
  property int activeMenu: -1
  property bool popupOpen: false

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property string appTitle: state && state.app ? String(state.app.title || state.app.name || "") : ""
  readonly property var menus: state && state.menus instanceof Array ? state.menus : []

  visible: state !== null
  implicitWidth: menubarRow.implicitWidth
  implicitHeight: menubarRow.implicitHeight

  function refresh() {
    if (!stateProc.running) stateProc.running = true
  }

  function openMenu(index, button) {
    if (!menus || index < 0 || index >= menus.length) return
    if (menuCard.open && activeMenu === index) {
      menuCard.closeAll()
      return
    }
    menuCard.entries = menus[index].submenu || []
    menuCard.anchorItem = button
    menuCard.open = true
    popupOpen = true
    activeMenu = index
  }

  function activateItem(bus, path) {
    if (!bus || !path) return
    menuCard.closeAll()
    var cmd = "printf '%s\\0%s\\n' " + Util.shellQuote(bus) + " " + Util.shellQuote(path) + " > " + Util.shellQuote(fifoPath)
    Util.execDetached(cmd)
  }

  function startBridge() {
    var cmd = "if [ -f " + Util.shellQuote(root.bridgeUnit) + " ]; then\n"
      + "  systemctl --user start omarchy-global-menu\n"
      + "else\n"
      + "  exec perl " + Util.shellQuote(root.bridgeScript) + "\n"
      + "fi"
    Util.execDetached(cmd)
  }

  Timer {
    id: refreshTimer
    interval: 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Process {
    id: stateProc
    command: ["cat", root.stateFile]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var parsed = JSON.parse(text || "")
          if (parsed && typeof parsed === "object") root.state = parsed
        } catch (e) {
          root.state = null
        }
      }
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) root.state = null
    }
  }

  Component.onCompleted: root.startBridge()

  // --------------------------------------------------------------------------
  // Bar content
  // --------------------------------------------------------------------------

  Row {
    id: menubarRow
    spacing: Style.space(8)

    Text {
      id: titleLabel
      anchors.verticalCenter: parent.verticalCenter
      text: root.appTitle
      color: root.foreground
      font.family: bar ? bar.fontFamily : Style.font.family
      font.pixelSize: Style.font.body
      font.bold: true
      elide: Text.ElideRight
      width: root.vertical ? 0 : Math.min(implicitWidth, Style.space(180))
      visible: root.appTitle !== ""
    }

    Item {
      width: root.appTitle !== "" ? Style.space(6) : 0
      height: 1
      visible: width > 0
    }

    Repeater {
      model: root.menus
      delegate: WidgetButton {
        id: menuButton
        readonly property int menuIndex: index
        required property var modelData

        text: modelData ? String(modelData.label || "") : ""
        bar: root.bar
        horizontalMargin: 4
        verticalPadding: 0
        foreground: root.foreground
        active: root.popupOpen && root.activeMenu === index
        implicitHeight: root.barSize
        fontSize: Style.font.body
        onPressed: function(button) {
          if (button === Qt.LeftButton) root.openMenu(menuIndex, menuButton)
        }
      }
    }
  }

  // --------------------------------------------------------------------------
  // Dropdown
  // --------------------------------------------------------------------------

  MenuCard {
    id: menuCard
    anchorItem: null
    bar: root.bar
    owner: root
    onActivate: root.activateItem(bus, path)
    onOpenChanged: {
      if (!menuCard.open) {
        root.popupOpen = false
        root.activeMenu = -1
      }
    }
  }
}