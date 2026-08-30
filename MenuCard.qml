import QtQuick
import QtQuick.Layouts
import Quickshell
import qs.Commons
import qs.Ui

// Dropdown card for one top-level menu. Drill-down submenus: hovering or
// clicking a row with a submenu swaps the card contents one level deeper (the
// header row navigates back), which keeps the popup a single surface with no
// window-position juggling. Leaf rows emit `activate(bus, path)`; the owning
// widget writes them to the bridge FIFO (org.a11y.atspi.Action.DoAction).

PopupCard {
  id: root

  property var entries: []
  property var drillStack: []

  signal activate(string bus, string path)

  readonly property color fg: bar ? bar.foreground : Color.foreground
  readonly property string currentTitle: drillStack.length > 0 ? String(drillStack[drillStack.length - 1].title || "") : ""
  readonly property var currentEntries: drillStack.length > 0 ? drillStack[drillStack.length - 1].entries : root.entries

  function pushLevel(title, entries) {
    var s = drillStack.slice()
    s.push({ title: title, entries: entries })
    drillStack = s
  }

  function popLevel() {
    if (drillStack.length === 0) return
    var s = drillStack.slice()
    s.pop()
    drillStack = s
  }

  function closeAll() {
    drillStack = []
    open = false
  }

  // Sizing: card widths track the widest label in the current level; heights
  // track the row count, capped by PopupCard's fitted* helpers with scrolling.
  // The width hint is recomputed explicitly on model changes (updating a text
  // probe inside a binding evaluation causes a contentWidth binding loop).
  property int widthHint: Style.space(140)
  Text {
    id: measurer
    visible: false
  }

  function updateWidthHint() {
    measurer.font.family = bar ? bar.fontFamily : Style.font.family
    measurer.font.pixelSize = Style.font.body
    var w = 0
    var e = currentEntries
    for (var i = 0; i < e.length; i++) {
      var en = e[i]
      if (en && !(en.sep === true) && en.label) {
        measurer.text = String(en.label)
        if (measurer.implicitWidth > w) w = measurer.implicitWidth
      }
    }
    widthHint = Math.max(Style.space(140), Style.space(8) + w + Style.space(30) + Style.space(8))
  }

  onCurrentEntriesChanged: root.updateWidthHint()
  Component.onCompleted: root.updateWidthHint()

  contentWidth: root.fittedContentWidth(root.widthHint)
  contentHeight: root.fittedContentHeight(list.implicitHeight)

  ListView {
    id: list
    anchors.fill: parent
    clip: true
    model: root.currentEntries
    boundsBehavior: Flickable.StopAtBounds
    onModelChanged: Qt.callLater(positionViewAtBeginning)

    header: Component {
      Item {
        id: back
        width: list.width
        height: root.currentTitle !== "" ? Style.spacing.popupRowHeight : 0
        visible: root.currentTitle !== ""

        Rectangle {
          id: backFill
          anchors.fill: parent
          anchors.margins: Style.space(3)
          visible: backMouse.containsMouse
          radius: Style.cornerRadius
          color: Style.hoverFillFor(root.fg, Color.accent)
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          anchors.left: parent.left
          anchors.leftMargin: Style.space(6)
          text: "◂ " + root.currentTitle
          color: Qt.darker(root.fg, 1.2)
          font.family: bar ? bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
          width: parent.width - Style.space(12)
        }

        MouseArea {
          id: backMouse
          anchors.fill: parent
          hoverEnabled: true
          onClicked: root.popLevel()
        }
      }
    }

    delegate: Component {
      Item {
        id: row
        required property var modelData
        readonly property var entry: modelData
        readonly property bool isSep: entry && entry.sep === true
        readonly property bool hasSubmenu: !isSep && entry.submenu instanceof Array && entry.submenu.length > 0
        readonly property bool isEnabled: !isSep && entry.enabled !== false && entry.enabled !== 0

        width: list.width
        height: isSep ? Style.space(10) : Style.spacing.popupRowHeight

        Rectangle {
          visible: isSep
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: Style.space(6)
          anchors.rightMargin: Style.space(6)
          anchors.verticalCenter: parent.verticalCenter
          height: Style.spacing.hairline
          color: Qt.lighter(root.fg, 3.2)
        }

        Rectangle {
          visible: !isSep
          anchors.fill: parent
          anchors.margins: Style.space(3)
          radius: Style.cornerRadius
          color: rowHover.containsMouse && isEnabled ? Style.hoverFillFor(root.fg, Color.accent) : "transparent"
        }

        RowLayout {
          visible: !isSep
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.leftMargin: Style.space(8)
          anchors.rightMargin: Style.space(8)
          spacing: Style.space(4)

          Text {
            text: entry ? String(entry.label || "") : ""
            color: isEnabled ? root.fg : Qt.darker(root.fg, 1.6)
            font.family: bar ? bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
            elide: Text.ElideRight
            Layout.fillWidth: true
          }

          Text {
            visible: entry.checked === 1 || entry.checked === true
            text: "✓"
            color: root.fg
            font.family: bar ? bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
          }

          Text {
            visible: hasSubmenu
            text: "›"
            color: Qt.darker(root.fg, 1.2)
            font.family: bar ? bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
          }
        }

        MouseArea {
          id: rowHover
          anchors.fill: parent
          hoverEnabled: true
          acceptedButtons: Qt.LeftButton
          cursorShape: isEnabled ? Qt.PointingHandCursor : Qt.ArrowCursor

          onClicked: {
            if (!isEnabled) return
            if (hasSubmenu) root.pushLevel(String(entry.label || ""), entry.submenu)
            else root.activate(String(entry.bus || ""), String(entry.path || ""))
          }

          onEntered: {
            if (hasSubmenu && isEnabled) drillTimer.restart()
          }

          onExited: drillTimer.stop()

          Timer {
            id: drillTimer
            interval: 280
            onTriggered: {
              if (rowHover.containsMouse && row.hasSubmenu && row.isEnabled) {
                root.pushLevel(String(row.entry.label || ""), row.entry.submenu)
              }
            }
          }
        }
      }
    }
  }
}