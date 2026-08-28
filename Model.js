.pragma library

// Pure parsing/formatting helpers for the Proton VPN WireGuard bar widget.
// No QML state lives here so everything is unit-testable with node
// (see tests/model.test.js).
//
// Stats/formatting helpers (parseIpAddrStats, tunnelStatsState, formatBytes,
// formatRate, formatDuration, lastMessageLine) follow the approach of
// nameless312/protonvpn-plugin-omarchy (MIT).

// Output of the config-dir scan run by Panel.qml:
//   ===omarchy-US.conf===
//   # US-FREE#58
//   Endpoint = 146.70.202.2:51820
//   ===omarchy-JP.conf===
//   ...
// Only comment and Endpoint lines are ever emitted (private keys never leave
// the file). Returns { name: { name, server, endpoint, countryCode, free } }.
function parseConfDump(raw) {
  var lines = String(raw || "").split("\n")
  var out = {}
  var current = null
  var body = []
  function flush() {
    if (current === null) return
    var parsed = parseConf(body.join("\n"), current)
    parsed.name = current
    out[current] = parsed
    current = null
    body = []
  }
  for (var i = 0; i < lines.length; i++) {
    var m = /^===(.+)===$/.exec(lines[i])
    if (m) {
      flush()
      current = m[1].replace(/\.conf$/, "")
      continue
    }
    if (current !== null) body.push(lines[i])
  }
  flush()
  return out
}

// `ip -j link show type wireguard` -> ["omarchy-US"]. When no interface
// matches, iproute2 prints one empty object per skipped link; skip those.
function parseActiveInterfaces(raw) {
  var arr
  try { arr = JSON.parse(String(raw || "")) } catch (e) { return [] }
  if (!arr || typeof arr.length !== "number") return []
  var out = []
  for (var i = 0; i < arr.length; i++) {
    var name = arr[i] && arr[i].ifname
    if (name) out.push(String(name))
  }
  return out
}

// Proton server names: US-FREE#58, NL#12, US-CA#3, CH-US#1 (Secure Core:
// entry-exit). Exit country is the last two-letter code before "#".
var SERVER_NAME_RE = /^#\s*([A-Z]{2}(?:-[A-Z]{2,6})*#\d+)\s*$/

function countryFromServerName(server) {
  var head = String(server || "").split("#")[0]
  var parts = head.split("-")
  for (var i = parts.length - 1; i >= 0; i--) {
    if (/^[A-Z]{2}$/.test(parts[i]) && parts[i] !== "FREE") return parts[i]
  }
  return ""
}

// "omarchy-US" -> "US", "omarchy-us-2" -> "US", "random" -> "".
function countryFromConfName(name) {
  var m = /(?:^|[-_])([A-Za-z]{2})(?:[-_]\d+)?$/.exec(String(name || ""))
  return m ? m[1].toUpperCase() : ""
}

// Reads the interesting bits of a WireGuard conf. Only the [Peer] section
// comment (Proton writes the server name there) and Endpoint are used; the
// PrivateKey is never touched.
function parseConf(text, confName) {
  var lines = String(text || "").split("\n")
  var server = ""
  var endpoint = ""
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i].trim()
    if (!server) {
      var sm = SERVER_NAME_RE.exec(line)
      if (sm) { server = sm[1]; continue }
    }
    var em = /^Endpoint\s*=\s*(.+)$/.exec(line)
    if (em) endpoint = em[1].trim()
  }
  var countryCode = countryFromServerName(server) || countryFromConfName(confName)
  return {
    server: server,
    endpoint: endpoint,
    countryCode: countryCode,
    free: /-FREE#/.test(server)
  }
}

var COUNTRY_NAMES = {
  AE: "United Arab Emirates", AL: "Albania", AR: "Argentina", AT: "Austria", AU: "Australia",
  BA: "Bosnia and Herzegovina", BE: "Belgium", BG: "Bulgaria", BR: "Brazil", CA: "Canada",
  CH: "Switzerland", CL: "Chile", CO: "Colombia", CR: "Costa Rica", CY: "Cyprus", CZ: "Czechia",
  DE: "Germany", DK: "Denmark", EE: "Estonia", EG: "Egypt", ES: "Spain", FI: "Finland",
  FR: "France", GB: "United Kingdom", GE: "Georgia", GR: "Greece", HK: "Hong Kong", HR: "Croatia",
  HU: "Hungary", ID: "Indonesia", IE: "Ireland", IL: "Israel", IN: "India", IS: "Iceland",
  IT: "Italy", JP: "Japan", KH: "Cambodia", KR: "South Korea", LT: "Lithuania", LU: "Luxembourg",
  LV: "Latvia", MD: "Moldova", MX: "Mexico", MY: "Malaysia", NG: "Nigeria", NL: "Netherlands",
  NO: "Norway", NZ: "New Zealand", PE: "Peru", PH: "Philippines", PL: "Poland", PT: "Portugal",
  RO: "Romania", RS: "Serbia", SE: "Sweden", SG: "Singapore", SI: "Slovenia", SK: "Slovakia",
  TH: "Thailand", TR: "Turkey", TW: "Taiwan", UA: "Ukraine", UK: "United Kingdom",
  US: "United States", VN: "Vietnam", ZA: "South Africa"
}

function countryName(code) {
  var c = String(code || "").toUpperCase()
  if (!c) return ""
  return COUNTRY_NAMES[c] || c
}

// Two regional-indicator symbols; "" for anything that isn't a 2-letter code.
function flagEmoji(code) {
  var c = String(code || "").toUpperCase()
  if (!/^[A-Z]{2}$/.test(c)) return ""
  var base = 0x1F1E6 - 65
  return String.fromCodePoint(base + c.charCodeAt(0), base + c.charCodeAt(1))
}

// "🇺🇸 United States — US-FREE#58 · omarchy-US"
function configLabel(cfg) {
  var name = String((cfg && cfg.name) || "")
  var server = String((cfg && cfg.server) || "")
  var code = String((cfg && cfg.countryCode) || "")
  var head = code ? (flagEmoji(code) + " " + countryName(code)).trim() : ""
  if (head && server) return head + " — " + server + " · " + name
  if (head) return head + " · " + name
  if (server) return server + " · " + name
  return name
}

// SearchableDropdown options, grouped by country then config name.
function configOptions(configs) {
  var list = (configs || []).slice()
  list.sort(function(a, b) {
    var ca = countryName(a.countryCode), cb = countryName(b.countryCode)
    if (ca !== cb) return ca < cb ? -1 : 1
    return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0)
  })
  return list.map(function(cfg) {
    return {
      value: cfg.name,
      label: configLabel(cfg),
      description: cfg.free ? "Free" : ""
    }
  })
}

// Compact error banner from a command's output. wg-quick prefixes every
// command it runs with "[#] " and, on failure, echoes its rollback
// (`ip link delete ...`) last — skip those echoes so the banner is the
// actual error. If every line is a "[#] " echo, fall back to the last line.
function lastMessageLine(raw) {
  var lines = String(raw || "").split("\n").map(function(l) { return l.trim() }).filter(function(l) { return l !== "" })
  for (var i = lines.length - 1; i >= 0; i--) {
    if (lines[i].indexOf("[#] ") !== 0) return lines[i]
  }
  return lines.length > 0 ? lines[lines.length - 1] : ""
}

// `ip -j -s addr show <dev>` -> { ifname, ipv4, rxBytes, txBytes } or null.
function parseIpAddrStats(raw) {
  try {
    var arr = JSON.parse(raw)
    if (!arr || !arr.length) return null
    var iface = arr[0]
    var ipv4 = ""
    var addrs = iface.addr_info || []
    for (var i = 0; i < addrs.length; i++) {
      if (addrs[i].family === "inet") { ipv4 = addrs[i].local; break }
    }
    var rx = (iface.stats64 && iface.stats64.rx && iface.stats64.rx.bytes) || 0
    var tx = (iface.stats64 && iface.stats64.tx && iface.stats64.tx.bytes) || 0
    return { ifname: iface.ifname || "", ipv4: ipv4, rxBytes: rx, txBytes: tx }
  } catch (e) {
    return null
  }
}

// New throughput sample from the previous one. Counters going backwards
// (interface recreated) yield a 0 rate for this tick; the lower counters
// still become the next baseline.
function tunnelStatsState(prev, next, nowSeconds) {
  var downloadRate = 0
  var uploadRate = 0
  if (prev.sampleTime > 0 && next.rxBytes >= prev.rxBytes && next.txBytes >= prev.txBytes) {
    var dt = nowSeconds - prev.sampleTime
    if (dt > 0) {
      downloadRate = (next.rxBytes - prev.rxBytes) / dt
      uploadRate = (next.txBytes - prev.txBytes) / dt
    }
  }
  return {
    rxBytes: next.rxBytes,
    txBytes: next.txBytes,
    sampleTime: nowSeconds,
    downloadRate: downloadRate,
    uploadRate: uploadRate
  }
}

function formatBytes(bytes) {
  var value = Number(bytes) || 0
  if (value <= 0) return "0 B"
  var units = ["B", "KB", "MB", "GB", "TB"]
  var i = 0
  while (value >= 1024 && i < units.length - 1) { value /= 1024; i++ }
  return (i === 0 ? value.toFixed(0) : value.toFixed(1)) + " " + units[i]
}

function formatRate(bytesPerSec) {
  return formatBytes(bytesPerSec) + "/s"
}

function formatDuration(seconds) {
  var s = Math.floor(Number(seconds) || 0)
  if (s < 0) return "--"
  var h = Math.floor(s / 3600)
  var m = Math.floor((s % 3600) / 60)
  var sec = s % 60
  if (h > 0) return h + "h " + m + "m"
  if (m > 0) return m + "m " + sec + "s"
  return sec + "s"
}
