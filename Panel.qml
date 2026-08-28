import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import "Model.js" as Model

// Proton VPN bar widget backed by plain WireGuard configs + wg-quick.
//
// Every subprocess is an argv vector; the two bash snippets below are
// constant strings that only ever read their inputs from positional
// parameters, so config names and paths are never re-tokenized.
Panel {
  id: root
  moduleName: "io.github.lajosdeme.protonvpn-wireguard"
  ipcTarget: "io.github.lajosdeme.protonvpn-wireguard"
  // Own IPC handler so tunnels can be driven from keybindings/scripts:
  //   omarchy-shell io.github.lajosdeme.protonvpn-wireguard toggleVpn
  manageIpc: false

  readonly property string configDir: String(root.setting("configDir", "/etc/wireguard"))
  readonly property int refreshIntervalSec: Math.max(3, Number(root.setting("refreshIntervalSec", 15)) || 15)
  // "Omarchy" keeps systemd-resolved (Cloudflare/Google/DHCP/custom).
  // "Proton" uses the DNS = servers from the WireGuard config via resolvectl.
  // The tunnel itself is the same either way.
  readonly property string dnsMode: {
    var v = String(root.setting("dns", "Omarchy")).toLowerCase()
    return v === "proton" ? "proton" : "omarchy"
  }
  readonly property string stateFile: Quickshell.env("HOME") + "/.local/state/protonvpn-omarchy-wg/last"
  // The only privileged command. install.sh puts this root-owned wrapper in
  // place and grants it (and nothing else) to wheel via sudoers; it accepts
  // `up|down <name>` for root-owned configs in the config dir and refuses paths.
  readonly property string toggleHelper: "/usr/local/lib/protonvpn-omarchy-wg/protonvpn-wg-toggle"

  // name -> { name, server, endpoint, countryCode, free }
  property var configs: ({})
  property bool configsLoaded: false
  readonly property var configOptions: Model.configOptions(Object.keys(root.configs).map(function(k) { return root.configs[k] }))
  readonly property int configCount: Object.keys(root.configs).length

  property var activeInterfaces: []
  readonly property string activeName: root.activeInterfaces.length > 0 ? String(root.activeInterfaces[0]) : ""
  readonly property bool connected: root.activeName !== ""
  readonly property var activeConfig: root.configs[root.activeName] || null

  property string selectedName: ""
  property string lastName: ""
  property string errorText: ""
  property string pendingAction: ""   // "connect" | "disconnect" while actionProc runs
  property string pendingName: ""
  readonly property bool busy: actionProc.running

  // Live tunnel stats read straight from the interface via `ip`.
  property string tunnelIp: ""
  property real tunnelRxBytes: 0
  property real tunnelTxBytes: 0
  property real tunnelSampleTime: 0
  property real downloadRate: 0
  property real uploadRate: 0
  property real connectedSince: 0
  property int elapsedTick: 0

  // The config the Connect buttons and right-click toggle will use.
  readonly property string targetName: root.selectedName || root.lastName
    || (root.configOptions.length > 0 ? root.configOptions[0].value : "")

  function labelFor(name) {
    var cfg = root.configs[name]
    return cfg ? Model.configLabel(cfg) : String(name || "")
  }

  function shortLabelFor(name) {
    var cfg = root.configs[name]
    if (!cfg) return String(name || "")
    var head = cfg.countryCode ? (Model.flagEmoji(cfg.countryCode) + " " + Model.countryName(cfg.countryCode)).trim() : ""
    var server = cfg.server || cfg.name
    return head ? head + " · " + server : server
  }

  function refreshStatus() {
    if (statusProc.running) return
    statusProc.running = true
  }

  function refreshConfigs() {
    if (scanProc.running) return
    scanProc.running = true
  }

  function refreshTunnelStats() {
    if (!root.activeName || ipStatsProc.running) return
    ipStatsProc.command = ["ip", "-j", "-s", "addr", "show", root.activeName]
    ipStatsProc.running = true
  }

  function refreshAll() {
    root.errorText = ""
    refreshConfigs()
    refreshStatus()
  }

  function selectConfig(name) {
    root.selectedName = String(name || "")
  }

  // Brings `name` up, taking any other active tunnel down first. A single
  // constant script so the down/up pair is atomic from the widget's view.
  function connectTo(name) {
    var target = String(name || "")
    if (root.busy || !target) return
    root.errorText = ""
    root.pendingAction = "connect"
    root.pendingName = target
    actionProc.command = ["bash", "-c",
      'set -e; helper="$1"; cur="$2"; target="$3"; dns="$4"; '
      + 'if [ -n "$cur" ] && [ "$cur" != "$target" ]; then sudo -n "$helper" down "$cur"; fi; '
      + 'if [ "$cur" != "$target" ]; then sudo -n "$helper" up "$target" "$dns"; fi',
      "bash", root.toggleHelper, root.activeName, target, root.dnsMode]
    actionProc.running = true
  }

  function connectTarget() { connectTo(root.targetName) }

  function disconnectVpn() {
    if (root.busy || !root.activeName) return
    root.errorText = ""
    root.pendingAction = "disconnect"
    root.pendingName = root.activeName
    actionProc.command = ["sudo", "-n", root.toggleHelper, "down", root.activeName]
    actionProc.running = true
  }

  function toggleVpn() {
    if (root.connected) disconnectVpn()
    else connectTarget()
  }

  function notify(title, body) {
    Quickshell.execDetached(["notify-send", "-a", "Proton VPN", "-i", "network-vpn", title, body])
  }

  function rememberLast(name) {
    root.lastName = name
    saveLastProc.command = ["bash", "-c",
      'mkdir -p -- "$(dirname -- "$1")" && printf "%s" "$2" > "$1"',
      "bash", root.stateFile, name]
    saveLastProc.running = true
  }

  function resetTunnelStats() {
    root.tunnelIp = ""
    root.tunnelRxBytes = 0
    root.tunnelTxBytes = 0
    root.tunnelSampleTime = 0
    root.downloadRate = 0
    root.uploadRate = 0
    root.connectedSince = 0
  }

  onOpenedChanged: {
    if (root.opened) {
      refreshAll()
      // Pre-select whatever is active (or last used) so Connect is one click.
      if (!root.selectedName) {
        var pick = root.activeName || root.lastName
        if (pick) { root.selectedName = pick; destinationDropdown.value = pick }
      }
    }
  }

  onActiveNameChanged: {
    if (root.activeName) {
      if (root.connectedSince <= 0) root.connectedSince = Date.now() / 1000
      refreshTunnelStats()
    } else {
      resetTunnelStats()
    }
  }

  Component.onCompleted: {
    loadLastProc.running = true
    refreshConfigs()
    refreshStatus()
  }

  IpcHandler {
    target: root.ipcTarget

    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function toggleVpn(): void { root.toggleVpn() }
    function disconnect(): void { root.disconnectVpn() }
    function connect(name: string): void { root.connectTo(name || root.targetName) }
    function refresh(): void { root.refreshAll() }
    function status(): string { return root.connected ? root.activeName : "" }
  }

  // ------------------------------------------------------------ processes

  Process {
    id: statusProc
    command: ["ip", "-j", "link", "show", "type", "wireguard"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.activeInterfaces = Model.parseActiveInterfaces(text)
        if (root.activeName) root.refreshTunnelStats()
      }
    }
  }

  Process {
    id: scanProc
    // Emits only comment and Endpoint lines per config — never the keys.
    command: ["bash", "-c",
      'shopt -s nullglob; for f in "$1"/*.conf; do printf "===%s===\\n" "${f##*/}"; grep -E "^(#|Endpoint)" -- "$f" || true; done',
      "bash", root.configDir]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.configs = Model.parseConfDump(text)
        root.configsLoaded = true
      }
    }
  }

  Process {
    id: actionProc
    stdout: StdioCollector { id: actionStdout; waitForEnd: true }
    stderr: StdioCollector { id: actionStderr; waitForEnd: true }
    onExited: function(exitCode) {
      var action = root.pendingAction
      var name = root.pendingName
      root.pendingAction = ""
      root.pendingName = ""
      if (exitCode !== 0) {
        var msg = Model.lastMessageLine(actionStderr.text) || Model.lastMessageLine(actionStdout.text)
          || ("wg-quick failed (exit " + exitCode + ")")
        // sudo -n / helper failures only — not wg-quick's own
        // "resolvconf: command not found" (or locale equivalents).
        if (/password is required|a terminal is required|not allowed to execute|sudo:.*(?:command not found|No such file)/i.test(msg)) {
          msg = "The privileged helper isn't installed or allowed — run install.sh from the plugin directory."
        }
        root.errorText = msg
        root.notify("Proton VPN error", msg)
      } else if (action === "connect") {
        root.rememberLast(name)
        root.notify("Proton VPN connected", root.shortLabelFor(name))
      } else if (action === "disconnect") {
        root.notify("Proton VPN disconnected", root.shortLabelFor(name))
      }
      root.refreshStatus()
    }
  }

  Process {
    id: ipStatsProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Model.parseIpAddrStats(text)
        if (!parsed) return
        root.tunnelIp = parsed.ipv4
        var state = Model.tunnelStatsState(
          { rxBytes: root.tunnelRxBytes, txBytes: root.tunnelTxBytes, sampleTime: root.tunnelSampleTime },
          { rxBytes: parsed.rxBytes, txBytes: parsed.txBytes },
          Date.now() / 1000)
        root.tunnelRxBytes = state.rxBytes
        root.tunnelTxBytes = state.txBytes
        root.tunnelSampleTime = state.sampleTime
        root.downloadRate = state.downloadRate
        root.uploadRate = state.uploadRate
      }
    }
  }

  Process {
    id: loadLastProc
    command: ["cat", root.stateFile]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var v = String(text || "").trim()
        if (v) root.lastName = v
      }
    }
    stderr: StdioCollector { waitForEnd: true }   // missing file on first run: ignore
  }

  Process {
    id: saveLastProc
    stderr: StdioCollector { waitForEnd: true }
  }

  // ------------------------------------------------------------ timers

  Timer {
    interval: root.opened ? 4000 : root.refreshIntervalSec * 1000
    running: true
    repeat: true
    onTriggered: root.refreshStatus()
  }

  Timer {
    interval: 1000
    running: root.opened && root.connected
    repeat: true
    onTriggered: root.elapsedTick++
  }

  // ------------------------------------------------------------ bar button

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    tooltipText: root.connected
      ? "Proton VPN: " + root.shortLabelFor(root.activeName)
      : (root.targetName
        ? "Proton VPN: Disconnected · right-click to connect " + root.shortLabelFor(root.targetName)
        : "Proton VPN: no WireGuard configs")
    iconComponent: Component {
      Item {
        ProtonIcon {
          anchors.centerIn: parent
          iconSize: Style.space(15)
          color: root.barForeground
          opacity: root.connected ? 1.0 : 0.45
          Behavior on opacity { NumberAnimation { duration: 160 } }
        }
      }
    }
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) root.toggleVpn()
      else if (buttonCode === Qt.MiddleButton) root.refreshAll()
      else root.toggle()
    }
  }

  // ------------------------------------------------------------ popup

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(360))
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        PanelHero {
          width: parent.width
          title: root.connected
            ? ((root.activeConfig && root.activeConfig.server) || root.activeName)
            : "Disconnected"
          meta: root.connected
            ? ((root.activeConfig && root.activeConfig.countryCode
                ? Model.flagEmoji(root.activeConfig.countryCode) + " " + Model.countryName(root.activeConfig.countryCode) + " · "
                : "") + "WireGuard · " + root.activeName)
            : "Not connected to Proton VPN"
          detail: root.connected && root.activeConfig ? root.activeConfig.endpoint : ""
          foreground: root.barForeground
          fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
          iconComponent: Component {
            ProtonIcon {
              iconSize: Style.font.display
              color: root.barForeground
              opacity: root.connected ? 1.0 : 0.45
              Behavior on opacity { NumberAnimation { duration: 160 } }
            }
          }
          trailingControl: Component {
            PanelActionButton {
              iconText: ""
              tooltipText: "Refresh"
              foreground: root.barForeground
              onClicked: root.refreshAll()
            }
          }
        }

        Text {
          visible: root.errorText !== ""
          width: parent.width
          text: root.errorText
          color: root.bar ? root.bar.urgent : Color.urgent
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }

        PanelSeparator { visible: root.connected; foreground: root.barForeground }

        PanelSectionHeader { visible: root.connected; text: "Connection stats"; foreground: root.barForeground }

        GridLayout {
          visible: root.connected
          width: parent.width
          columns: 2
          columnSpacing: Style.space(20)
          rowSpacing: Style.spacing.labelGap

          Text {
            text: "Connected for"
            color: Qt.darker(root.barForeground, 1.4)
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }
          Text {
            text: { var _tick = root.elapsedTick; return root.connectedSince > 0 ? Model.formatDuration(Date.now() / 1000 - root.connectedSince) : "--" }
            color: root.barForeground
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
          }

          Text {
            text: "Tunnel IP"
            color: Qt.darker(root.barForeground, 1.4)
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }
          Text {
            text: root.tunnelIp || "--"
            color: root.barForeground
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
          }

          Text {
            text: "Download"
            color: Qt.darker(root.barForeground, 1.4)
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }
          Text {
            text: Model.formatRate(root.downloadRate) + " · " + Model.formatBytes(root.tunnelRxBytes) + " total"
            color: root.barForeground
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
          }

          Text {
            text: "Upload"
            color: Qt.darker(root.barForeground, 1.4)
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }
          Text {
            text: Model.formatRate(root.uploadRate) + " · " + Model.formatBytes(root.tunnelTxBytes) + " total"
            color: root.barForeground
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.body
          }
        }

        PanelSeparator { foreground: root.barForeground }

        PanelSectionHeader { text: "Quick connect"; foreground: root.barForeground }

        RowLayout {
          width: parent.width
          spacing: Style.space(8)

          Button {
            visible: !root.connected
            text: root.busy && root.pendingAction === "connect"
              ? "Connecting…"
              : (root.targetName ? "Connect " + root.shortLabelFor(root.targetName) : "No configs")
            iconText: ""
            foreground: root.barForeground
            fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
            bordered: true
            enabled: !root.busy && root.targetName !== ""
            onClicked: root.connectTarget()
          }

          Button {
            visible: root.connected
            text: root.busy && root.pendingAction === "disconnect" ? "Disconnecting…" : "Disconnect"
            iconText: ""
            foreground: root.barForeground
            fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
            bordered: true
            enabled: !root.busy
            onClicked: root.disconnectVpn()
          }

          Item { Layout.fillWidth: true }
        }

        PanelSeparator { foreground: root.barForeground }

        PanelSectionHeader { text: "Choose a destination"; foreground: root.barForeground }

        SearchableDropdown {
          id: destinationDropdown
          visible: root.configOptions.length > 0
          width: parent.width
          value: root.selectedName
          options: root.configOptions
          showLabel: true
          label: "Server config"
          placeholderText: "Search countries or servers…"
          triggerLabel: root.configsLoaded ? "" : "Loading configs…"
          foreground: root.barForeground
          fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
          enabled: !root.busy
          onChanged: function(value) { root.selectConfig(value) }
        }

        Column {
          visible: root.configsLoaded && root.configOptions.length === 0
          width: parent.width
          spacing: Style.space(6)

          Text {
            width: parent.width
            wrapMode: Text.WordWrap
            text: "No WireGuard configs found in " + root.configDir + "."
            color: root.bar ? root.bar.urgent : Color.urgent
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }

          Text {
            width: parent.width
            wrapMode: Text.WordWrap
            text: "Download configs from account.protonvpn.com → Downloads → WireGuard configuration (GNU/Linux), install them as root:wheel 640 into " + root.configDir + ", then refresh. If the directory is not readable, run install.sh from the plugin repo."
            color: Qt.darker(root.barForeground, 1.4)
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }
        }

        Column {
          visible: root.configOptions.length > 0
          width: parent.width
          spacing: Style.space(10)

          Text {
            width: parent.width
            wrapMode: Text.WordWrap
            text: root.selectedName
              ? "Will connect to: " + root.labelFor(root.selectedName)
              : "Pick a config above, or use Quick connect."
            color: Qt.darker(root.barForeground, 1.4)
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }

          Button {
            width: parent.width
            text: root.busy && root.pendingAction === "connect"
              ? "Connecting…"
              : (root.connected && root.selectedName === root.activeName ? "Connected" : "Connect")
            iconText: ""
            foreground: root.barForeground
            fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
            bordered: true
            enabled: !root.busy && root.selectedName !== "" && root.selectedName !== root.activeName
            onClicked: root.connectTo(root.selectedName)
          }
        }

        Text {
          width: parent.width
          text: root.configCount + (root.configCount === 1 ? " config" : " configs") + " in " + root.configDir
            + " · DNS: " + (root.dnsMode === "proton" ? "Proton" : "Omarchy")
          color: Qt.darker(root.barForeground, 1.6)
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.caption
          horizontalAlignment: Text.AlignRight
        }
      }
    }
  }
}
