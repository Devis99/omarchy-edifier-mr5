import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "devis99.edifier-mr5"
  ipcTarget: "devis99.edifier-mr5"
  manageIpc: false

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color background: bar ? bar.background : Commons.Color.background
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.45)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property color surfaceFill: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.045)
  readonly property color urgentSurface: Qt.rgba(urgent.r, urgent.g, urgent.b, 0.12)

  visible: true
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property bool shareExpanded: false
  property bool connectionExpanded: false
  property string deleteTargetProfile: ""
  property bool copiedFeedback: false
  property int wheelAccumulator: 0

  readonly property bool showConnectionControls: !edifier.connected || edifier.connectionBusy || connectionExpanded
  readonly property int panelWidth: panel.fittedContentWidth(edifier.eqMode === 2 ? Style.space(376) : Style.space(348))
  readonly property int rowHeight: Style.space(30)
  readonly property int controlColumn: Math.round(panelWidth * 0.60)

  Service {
    id: edifier
    settings: root.settings
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { edifier.refresh(); return "ok" }
  }

  Component.onCompleted: edifier.refresh()

  onOpenedChanged: {
    if (opened) {
      edifier.refresh()
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    } else {
      deleteTargetProfile = ""
      shareExpanded = false
      copiedFeedback = false
      edifier.eqShareCode = ""
      importField.text = ""
      if (profileDropdown.popupOpen) profileDropdown.close()
    }
  }

  Timer {
    id: copiedTimer
    interval: 1500
    repeat: false
    onTriggered: root.copiedFeedback = false
  }

  function statusText() {
    if (edifier.pendingCommand === "reconnect") return strings.t("status.reconnecting")
    if (edifier.pendingCommand === "rescan") return strings.t("status.scanning")
    if (edifier.pendingCommand === "hard_reconnect") return strings.t("status.powerCycling")
    if (!edifier.connected) return edifier.everConnected ? strings.t("status.disconnected") : strings.t("status.connecting")
    return strings.t("status.connected")
  }

  function modeName(mode) {
    if (mode === 0) return strings.t("mode.monitor")
    if (mode === 1) return strings.t("mode.music")
    if (mode === 2) return strings.t("mode.custom")
    return ""
  }

  function heroMeta() {
    if (!edifier.connected || edifier.connectionBusy) return statusText()
    var m = modeName(edifier.eqMode)
    return m !== "" ? strings.t("meta.connectedMode").arg(m) : strings.t("status.connected")
  }

  function volumePercent() {
    if (edifier.volumeMax <= 0) return 0
    return Math.round((edifier.volume / edifier.volumeMax) * 100)
  }

  function nudgeVolume(steps) {
    if (!edifier.connected || steps === 0) return
    edifier.setVolume(edifier.volume + steps)
  }

  function saveCurrentPreset() {
    var name = String(eqNameField.text || "").trim()
    if (name === "") return
    edifier.setCustomEqName(name)
    edifier.saveEqProfile(name)
    keyCatcher.forceActiveFocus()
  }

  // ---------- Bar icon ----------

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: edifier.connected ? "\u{f04c3}" : "\u{f04c4}"
    dimmed: !edifier.connected
    tooltipText: edifier.connected
      ? strings.t("tooltip.connected").arg(Commons.I18n.formatNumber(root.volumePercent()))
      : strings.t("tooltip.disconnected").arg(root.statusText())

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) {
        edifier.refresh()
        return
      }
      root.toggle()
    }

    onWheelMoved: function(delta) {
      if (!edifier.connected) return
      var wheel = Util.wheelSteps(root.wheelAccumulator, delta)
      root.wheelAccumulator = wheel.remainder
      if (wheel.steps !== 0) root.nudgeVolume(wheel.steps)
    }
  }

  // ---------- Panel ----------

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: root.panelWidth
    contentHeight: panel.fittedContentHeight(outer.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: eqNameField.activeFocus || importField.activeFocus || exportField.activeFocus
        || profileDropdown.popupOpen || root.deleteTargetProfile !== ""

      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "r" || t === "R") {
          edifier.refresh()
        } else if (t === "+" || t === "=") {
          root.nudgeVolume(1)
        } else if (t === "-") {
          root.nudgeVolume(-1)
        } else if (edifier.connected && (t === "1" || t === "2" || t === "3")) {
          edifier.setEq(parseInt(t, 10) - 1)
        }
      }

      ColumnLayout {
        id: outer
        anchors.fill: parent
        spacing: Style.space(10)

        // ---------- Header ----------
        PanelHero {
          Layout.fillWidth: true
          title: strings.t("title")
          meta: root.heroMeta()
          detail: edifier.firmwareVersion !== "" ? strings.t("firmware.badge").arg(edifier.firmwareVersion) : ""
          foreground: root.foreground
          fontFamily: root.fontFamily
          iconComponent: Component {
            SpeakerIcon {
              size: Style.font.display
              connected: edifier.connected
              color: edifier.connected ? root.foreground : (edifier.everConnected ? root.urgent : root.dim)
            }
          }
          trailingControl: Component {
            PanelActionButton {
              iconText: "\u{f0450}"
              tooltipText: strings.t("action.refresh")
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: edifier.refresh()
            }
          }
        }

        // ---------- Error banner ----------
        BorderSurface {
          visible: edifier.lastError !== ""
          Layout.fillWidth: true
          color: root.urgentSurface
          borderSpec: Border.flat(Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.35), 1)
          radius: Style.cornerRadius
          padding: Style.space(8)
          implicitHeight: errorText.implicitHeight + contentTopInset + contentBottomInset

          Txt {
            id: errorText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: parent.contentLeftInset
            anchors.rightMargin: parent.contentRightInset
            text: edifier.lastError
            color: root.urgent
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
            elide: Text.ElideNone
          }
        }

        PanelSeparator {
          Layout.fillWidth: true
          foreground: root.foreground
        }

        // ---------- Scrollable controls ----------
        Flickable {
          id: panelFlick
          Layout.fillWidth: true
          Layout.fillHeight: true
          Layout.preferredHeight: column.implicitHeight
          contentWidth: width
          contentHeight: column.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          flickableDirection: Flickable.VerticalFlick
          interactive: contentHeight > height && !profileDropdown.popupOpen
          ScrollBar.vertical: ScrollBar { policy: panelFlick.interactive ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff }

          Column {
            id: column
            width: panelFlick.width
            spacing: Style.space(12)

            // ---------- Volume ----------
            Column {
              width: parent.width
              spacing: Style.space(4)

              RowLayout {
                width: parent.width
                spacing: Style.space(8)

                SectionTitle {
                  Layout.fillWidth: true
                  text: strings.t("section.volume")
                }

                Txt {
                  text: edifier.connected
                    ? strings.t("percentValue").arg(Commons.I18n.formatNumber(root.volumePercent()))
                    : "—"
                  color: edifier.connected ? root.foreground : root.dim
                  font.pixelSize: Style.font.bodySmall
                  font.bold: true
                }
              }

              ScrollSafeSlider {
                width: parent.width
                minimum: 0
                maximum: edifier.volumeMax > 0 ? edifier.volumeMax : 30
                step: 1
                value: edifier.volume
                enabled: edifier.connected
                onMoved: function(v) { edifier.setVolume(v) }
              }
            }

            // ---------- Sound Mode ----------
            Column {
              width: parent.width
              spacing: Style.space(6)

              SectionTitle { text: strings.t("section.soundMode") }

              Segmented {
                width: parent.width
                enabled: edifier.connected
                value: edifier.eqMode >= 0 ? String(edifier.eqMode) : ""
                options: [
                  { value: "0", label: strings.t("mode.monitor") },
                  { value: "1", label: strings.t("mode.music") },
                  { value: "2", label: strings.t("mode.custom") }
                ]
                onPicked: function(v) { edifier.setEq(parseInt(v, 10)) }
              }
            }

            // ---------- Custom EQ ----------
            Column {
              visible: edifier.eqMode === 2
              width: parent.width
              spacing: Style.space(8)

              PanelSeparator { width: parent.width; foreground: root.foreground }

              RowLayout {
                width: parent.width
                spacing: Style.space(8)

                SectionTitle {
                  Layout.fillWidth: true
                  text: strings.t("section.customEq")
                }

                Txt {
                  visible: edifier.applyingPreset || edifier.customEqName !== ""
                  text: edifier.applyingPreset ? strings.t("eq.applying") : edifier.customEqName
                  color: edifier.applyingPreset ? root.accent : root.dim
                  font.pixelSize: Style.font.caption
                  font.bold: edifier.applyingPreset
                }
              }

              // 9-band graphic EQ with live response curve backdrop
              BorderSurface {
                id: eqSurface
                width: parent.width
                color: root.surfaceFill
                borderSpec: Border.flat(Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.07), 1)
                radius: Style.cornerRadius
                padding: Style.space(10)
                implicitHeight: eqContainer.implicitHeight + contentTopInset + contentBottomInset

                Item {
                  id: eqContainer
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.leftMargin: parent.contentLeftInset
                  anchors.rightMargin: parent.contentRightInset
                  anchors.topMargin: parent.contentTopInset
                  implicitHeight: bandRow.implicitHeight
                  height: implicitHeight

                  // Response curve aligned directly over the 90px slider track area
                  Canvas {
                    id: eqCurve
                    x: 0
                    y: Style.space(16)
                    width: parent.width
                    height: 92

                    property var bands: edifier.customEqBands
                    property color accentColor: root.accent
                    property color fgColor: root.foreground

                    onBandsChanged: requestPaint()
                    onAccentColorChanged: requestPaint()
                    onFgColorChanged: requestPaint()
                    onWidthChanged: requestPaint()

                    onPaint: {
                      var ctx = getContext("2d")
                      ctx.clearRect(0, 0, width, height)

                      // Subtle horizontal reference guides (top, center, bottom)
                      ctx.strokeStyle = Qt.rgba(fgColor.r, fgColor.g, fgColor.b, 0.08)
                      ctx.lineWidth = 1
                      var guides = [0, 0.5, 1]
                      for (var g = 0; g < guides.length; g++) {
                        var gy = Math.round(guides[g] * (height - 1)) + 0.5
                        ctx.beginPath()
                        ctx.moveTo(0, gy)
                        ctx.lineTo(width, gy)
                        ctx.stroke()
                      }

                      if (!bands || bands.length < 2) return
                      var count = bands.length
                      var colW = width / count
                      var pts = []
                      for (var i = 0; i < count; i++) {
                        var gain = Math.max(0, Math.min(20, Number(bands[i].gain || 0)))
                        var px = colW * i + colW / 2
                        var py = height - (gain / 20) * height
                        pts.push({ x: px, y: py })
                      }

                      // Translucent fill under the EQ curve
                      ctx.beginPath()
                      ctx.moveTo(pts[0].x, height)
                      ctx.lineTo(pts[0].x, pts[0].y)
                      for (var j = 0; j < pts.length - 1; j++) {
                        var midX = (pts[j].x + pts[j + 1].x) / 2
                        var midY = (pts[j].y + pts[j + 1].y) / 2
                        ctx.quadraticCurveTo(pts[j].x, pts[j].y, midX, midY)
                      }
                      var last = pts[pts.length - 1]
                      ctx.lineTo(last.x, last.y)
                      ctx.lineTo(last.x, height)
                      ctx.closePath()
                      ctx.fillStyle = Qt.rgba(accentColor.r, accentColor.g, accentColor.b, 0.14)
                      ctx.fill()

                      // Crisp curve line
                      ctx.beginPath()
                      ctx.moveTo(pts[0].x, pts[0].y)
                      for (var k = 0; k < pts.length - 1; k++) {
                        var mx = (pts[k].x + pts[k + 1].x) / 2
                        var my = (pts[k].y + pts[k + 1].y) / 2
                        ctx.quadraticCurveTo(pts[k].x, pts[k].y, mx, my)
                      }
                      ctx.lineTo(last.x, last.y)
                      ctx.strokeStyle = Qt.rgba(accentColor.r, accentColor.g, accentColor.b, 0.65)
                      ctx.lineWidth = 1.5
                      ctx.stroke()
                    }
                  }

                  Row {
                    id: bandRow
                    width: parent.width

                    Repeater {
                      model: edifier.customEqBands
                      EqBandSlider {
                        required property var modelData
                        required property int index
                        width: bandRow.width / Math.max(1, edifier.customEqBands.length)
                        bandIndex: index
                        freq: modelData.freq
                        gain: modelData.gain
                      }
                    }
                  }
                }
              }

              // Preset selector row
              RowLayout {
                visible: edifier.eqProfiles.length > 0
                width: parent.width
                spacing: Style.space(6)

                Dropdown {
                  id: profileDropdown
                  Layout.fillWidth: true
                  showLabel: false
                  foreground: root.foreground
                  background: root.background
                  accent: root.accent
                  fontFamily: root.fontFamily
                  options: edifier.eqProfiles
                  onChanged: function(v) { edifier.applyEqProfile(v) }

                  // Dropdown assigns `value` internally on selection; a Binding
                  // keeps external updates (e.g. from phone app or daemon) in sync.
                  Binding {
                    target: profileDropdown
                    property: "value"
                    value: edifier.customEqName
                  }
                }

                PanelActionButton {
                  iconText: "×"
                  tooltipText: strings.t("eq.deleteTooltip")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  enabled: edifier.eqProfiles.indexOf(edifier.customEqName) >= 0
                  onClicked: root.deleteTargetProfile = edifier.customEqName
                }
              }

              // Save / Share row
              RowLayout {
                width: parent.width
                spacing: Style.space(6)

                PanelTextField {
                  id: eqNameField
                  Layout.fillWidth: true
                  placeholderText: strings.t("eq.presetPlaceholder")
                  onAccepted: root.saveCurrentPreset()

                  Binding {
                    target: eqNameField
                    property: "text"
                    value: edifier.customEqName
                    when: !eqNameField.activeFocus
                  }
                }

                PanelButton {
                  text: strings.t("eq.save")
                  bordered: true
                  enabled: edifier.connected && String(eqNameField.text || "").trim() !== ""
                  onClicked: root.saveCurrentPreset()
                }

                PanelButton {
                  text: root.shareExpanded ? strings.t("eq.hideShare") : strings.t("eq.share")
                  bordered: true
                  selected: root.shareExpanded
                  onClicked: root.shareExpanded = !root.shareExpanded
                }
              }

              // Collapsible share-code drawer
              ColumnLayout {
                visible: root.shareExpanded
                width: parent.width
                spacing: Style.space(6)

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(6)

                  PanelTextField {
                    id: exportField
                    Layout.fillWidth: true
                    readOnly: true
                    selectByMouse: true
                    text: edifier.eqShareCode
                    placeholderText: strings.t("eq.exportPlaceholder")
                  }

                  PanelButton {
                    text: strings.t("eq.export")
                    bordered: true
                    enabled: edifier.customEqName !== ""
                    onClicked: edifier.exportEqProfile(edifier.customEqName)
                  }

                  PanelButton {
                    visible: edifier.eqShareCode !== ""
                    text: root.copiedFeedback ? strings.t("eq.copied") : strings.t("eq.copy")
                    bordered: true
                    selected: root.copiedFeedback
                    onClicked: {
                      edifier.copyToClipboard(edifier.eqShareCode)
                      root.copiedFeedback = true
                      copiedTimer.restart()
                    }
                  }
                }

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(6)

                  PanelTextField {
                    id: importField
                    Layout.fillWidth: true
                    placeholderText: strings.t("eq.importPlaceholder")
                    onAccepted: {
                      edifier.importEqProfile(text)
                      text = ""
                      keyCatcher.forceActiveFocus()
                    }
                  }

                  PanelButton {
                    text: strings.t("eq.import")
                    bordered: true
                    enabled: String(importField.text || "").trim() !== ""
                    onClicked: {
                      edifier.importEqProfile(importField.text)
                      importField.text = ""
                      keyCatcher.forceActiveFocus()
                    }
                  }
                }
              }
            }

            PanelSeparator { width: parent.width; foreground: root.foreground }

            // ---------- Acoustic Tuning ----------
            Column {
              width: parent.width
              spacing: Style.space(8)

              SectionTitle { text: strings.t("section.acousticTuning") }

              // Low cutoff slider
              Column {
                width: parent.width
                spacing: Style.space(2)

                RowLayout {
                  width: parent.width
                  spacing: Style.space(8)

                  Txt {
                    Layout.fillWidth: true
                    text: strings.t("tuning.lowCutoff")
                    font.pixelSize: Style.font.bodySmall
                  }

                  Txt {
                    text: edifier.lowCutoffFreq >= 0
                      ? strings.t("tuning.hzValue").arg(Commons.I18n.formatNumber(Math.round(lowCutoffSlider.liveValue / 5) * 5))
                      : "—"
                    color: root.dim
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                  }
                }

                ScrollSafeSlider {
                  id: lowCutoffSlider
                  width: parent.width
                  minimum: 20
                  maximum: 100
                  step: 5
                  value: edifier.lowCutoffFreq >= 0 ? edifier.lowCutoffFreq : 20
                  enabled: edifier.connected && edifier.lowCutoffFreq >= 0
                  onReleased: function(v) { edifier.setAcousticTuning({ freq: Math.round(v / 5) * 5 }) }
                }
              }

              // Slope row
              SettingRow {
                label: strings.t("tuning.slope")
                hint: strings.t("tuning.slopeHint")

                Segmented {
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  fontSize: Style.font.caption
                  padY: Style.space(3)
                  enabled: edifier.connected && edifier.lowCutoffFreq >= 0
                  value: edifier.lowCutoffSlope >= 0 ? String(edifier.lowCutoffSlope) : ""
                  options: [
                    { value: "0", label: "-6" },
                    { value: "1", label: "-12" },
                    { value: "2", label: "-18" },
                    { value: "3", label: "-24" }
                  ]
                  onPicked: function(v) { edifier.setAcousticTuning({ slope: parseInt(v, 10) }) }
                }
              }

              // Acoustic space row
              SettingRow {
                label: strings.t("tuning.acousticSpace")
                hint: strings.t("tuning.acousticSpaceHint")

                Segmented {
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  fontSize: Style.font.caption
                  padY: Style.space(3)
                  enabled: edifier.connected && edifier.lowCutoffFreq >= 0
                  value: edifier.acousticSpace >= 0 ? String(edifier.acousticSpace) : ""
                  options: [
                    { value: "0", label: "0" },
                    { value: "1", label: "-1" },
                    { value: "2", label: "-2" },
                    { value: "3", label: "-3" },
                    { value: "4", label: "-4" }
                  ]
                  onPicked: function(v) { edifier.setAcousticTuning({ space: parseInt(v, 10) }) }
                }
              }

              // Desktop control toggle row
              SettingRow {
                label: strings.t("tuning.desktopControl")
                hint: strings.t("tuning.desktopControlHint")
                clickable: edifier.connected && edifier.lowCutoffFreq >= 0
                onActivated: edifier.setAcousticTuning({ desktop: !edifier.desktopControl })

                ToggleSwitch {
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  checked: edifier.desktopControl
                  interactive: false
                  enabled: edifier.connected && edifier.lowCutoffFreq >= 0
                  trackHeight: Style.space(20)
                  foreground: root.foreground
                  accent: root.accent
                }
              }
            }

            PanelSeparator { width: parent.width; foreground: root.foreground }

            // ---------- Connection ----------
            Column {
              width: parent.width
              spacing: Style.space(6)

              Item {
                width: parent.width
                implicitHeight: connHeaderRow.implicitHeight

                RowLayout {
                  id: connHeaderRow
                  anchors.fill: parent
                  spacing: Style.space(6)

                  SectionTitle {
                    Layout.fillWidth: true
                    text: strings.t("section.connection")
                  }

                  Txt {
                    visible: edifier.connectionBusy
                    text: root.statusText()
                    color: root.accent
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }

                  Txt {
                    visible: edifier.connected && !edifier.connectionBusy
                    text: root.showConnectionControls ? "\u{f0143}" : "\u{f0140}"
                    color: root.dim
                    font.pixelSize: Style.font.bodySmall
                  }
                }

                MouseArea {
                  anchors.fill: parent
                  enabled: edifier.connected && !edifier.connectionBusy
                  cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: root.connectionExpanded = !root.connectionExpanded
                }
              }

              RowLayout {
                visible: root.showConnectionControls
                width: parent.width
                spacing: Style.space(6)

                PanelButton {
                  Layout.fillWidth: true
                  text: strings.t("conn.reconnect")
                  bordered: true
                  enabled: !edifier.connectionBusy
                  onClicked: edifier.reconnect()
                }

                PanelButton {
                  Layout.fillWidth: true
                  text: strings.t("conn.rescan")
                  tooltipText: strings.t("conn.rescanTooltip")
                  bordered: true
                  enabled: !edifier.connectionBusy
                  onClicked: edifier.rescan()
                }

                PanelButton {
                  Layout.fillWidth: true
                  text: strings.t("conn.hardReconnect")
                  tooltipText: strings.t("conn.hardReconnectTooltip")
                  bordered: true
                  enabled: !edifier.connectionBusy
                  onClicked: edifier.hardReconnect()
                }
              }
            }
          }
        }
      }
    }

    ConfirmDialog {
      anchors.fill: parent
      opened: root.deleteTargetProfile !== ""
      message: strings.t("eq.deleteConfirm").arg(root.deleteTargetProfile)
      cancelText: strings.t("eq.cancel")
      confirmText: strings.t("eq.delete")
      background: root.background
      foreground: root.foreground
      onCanceled: root.deleteTargetProfile = ""
      onConfirmed: {
        edifier.deleteEqProfile(root.deleteTargetProfile)
        root.deleteTargetProfile = ""
      }
    }
  }

  // ---------- Inline components ----------

  component Txt: Text {
    textFormat: Text.PlainText
    color: root.foreground
    font.family: root.fontFamily
    font.pixelSize: Style.font.body
    elide: Text.ElideRight
  }

  component SectionTitle: PanelSectionHeader {
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  component PanelButton: Button {
    foreground: root.foreground
    background: root.background
    accent: root.accent
    fontFamily: root.fontFamily
    fontSize: Style.font.caption
    horizontalPadding: Style.spacing.controlPaddingX
    verticalPadding: Style.spacing.controlPaddingY
  }

  component PanelTextField: TextField {
    foreground: root.foreground
    accent: root.accent
  }

  component Segmented: Row {
    id: seg
    property var options: []
    property string value: ""
    property real fontSize: Style.font.bodySmall
    property real padY: Style.spacing.controlPaddingY
    readonly property int chipWidth: options.length > 0
      ? Math.floor((width - spacing * (options.length - 1)) / options.length)
      : 0

    signal picked(string value)

    spacing: Style.spacing.sm

    Repeater {
      model: seg.options

      delegate: Button {
        required property var modelData
        required property int index
        width: index === seg.options.length - 1
          ? seg.width - (seg.chipWidth + seg.spacing) * index
          : seg.chipWidth
        text: modelData.label
        selected: modelData.value === seg.value
        bordered: true
        enabled: seg.enabled
        horizontalPadding: Style.space(4)
        verticalPadding: seg.padY
        foreground: root.foreground
        background: root.background
        accent: root.accent
        fontFamily: root.fontFamily
        fontSize: seg.fontSize
        onClicked: seg.picked(modelData.value)
      }
    }
  }

  component SettingRow: Item {
    id: row
    property string label: ""
    property string hint: ""
    property bool clickable: false
    default property alias control: slot.data

    signal activated()

    width: parent ? parent.width : 0
    implicitHeight: root.rowHeight

    MouseArea {
      id: rowMouse
      anchors.fill: parent
      enabled: row.clickable
      hoverEnabled: row.hint !== ""
      cursorShape: row.clickable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: row.activated()
    }

    HoverHandler {
      id: rowHover
    }

    Txt {
      anchors.left: parent.left
      anchors.right: slot.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      text: row.label
      font.pixelSize: Style.font.bodySmall
    }

    Item {
      id: slot
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: root.controlColumn
    }

    PanelToolTip {
      visible: row.hint !== "" && rowHover.hovered
      text: row.hint
      fontFamily: root.fontFamily
    }
  }

  // PanelSlider handles the wheel itself, so scrolling the panel with the
  // cursor over a slider would change its value instead of scrolling.
  component ScrollSafeSlider: Item {
    id: wrap
    property int minimum: 0
    property int maximum: 100
    property int step: 1
    property real value: 0
    readonly property alias liveValue: inner.liveValue
    signal moved(real v)
    signal released(real v)

    implicitHeight: inner.implicitHeight
    height: implicitHeight

    PanelSlider {
      id: inner
      bar: root.bar
      anchors.fill: parent
      minimum: wrap.minimum
      maximum: wrap.maximum
      step: wrap.step
      integer: true
      value: wrap.value
      enabled: wrap.enabled
      onMoved: function(v) { wrap.moved(v) }
      onReleased: function(v) { wrap.released(v) }
    }

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.NoButton
      onWheel: function(wheel) { wheel.accepted = false }
    }
  }

  component EqBandSlider: Column {
    id: bandCol
    property int bandIndex: 0
    property int freq: 0
    property int gain: 0
    property int maxGain: 20
    readonly property bool hot: bandMouse.containsMouse || bandMouse.pressed

    spacing: Style.space(4)

    function freqLabel() {
      return freq >= 1000 ? Math.round(freq / 1000) + "k" : String(freq)
    }

    Txt {
      anchors.horizontalCenter: parent.horizontalCenter
      text: Commons.I18n.formatNumber(bandCol.gain)
      color: bandCol.hot ? root.foreground : root.dim
      font.pixelSize: Style.space(9)
      font.bold: bandCol.hot
    }

    Item {
      id: bandTrack
      width: parent.width
      height: 92
      anchors.horizontalCenter: parent.horizontalCenter

      Rectangle {
        anchors.horizontalCenter: parent.horizontalCenter
        width: 3
        height: parent.height
        radius: 1.5
        color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
      }

      Rectangle {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        width: 3
        radius: 1.5
        color: root.accent
        height: Math.max(2, (bandCol.gain / bandCol.maxGain) * parent.height)
      }

      Rectangle {
        width: bandCol.hot ? 13 : 11
        height: width
        radius: width / 2
        color: root.accent
        border.color: root.foreground
        border.width: bandCol.hot ? 1.5 : 1
        anchors.horizontalCenter: parent.horizontalCenter
        y: parent.height - (bandCol.gain / bandCol.maxGain) * parent.height - height / 2

        Behavior on width { NumberAnimation { duration: Style.duration(100); easing.type: Easing.OutCubic } }
      }

      MouseArea {
        id: bandMouse
        anchors.fill: parent
        anchors.leftMargin: -2
        anchors.rightMargin: -2
        anchors.topMargin: -6
        anchors.bottomMargin: -6
        hoverEnabled: true
        cursorShape: edifier.connected ? Qt.PointingHandCursor : Qt.ArrowCursor
        enabled: edifier.connected
        onPressed: function(mouse) { updateFromY(mouse.y) }
        onPositionChanged: function(mouse) { if (pressed) updateFromY(mouse.y) }

        function updateFromY(y) {
          var ratio = 1 - Math.max(0, Math.min(1, y / bandTrack.height))
          edifier.setCustomEqBand(bandCol.bandIndex, ratio * bandCol.maxGain)
        }
      }
    }

    Txt {
      anchors.horizontalCenter: parent.horizontalCenter
      text: bandCol.freqLabel()
      color: bandCol.hot ? root.foreground : root.dim
      font.pixelSize: Style.space(9)
    }
  }
}
