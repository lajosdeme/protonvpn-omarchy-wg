// Unit tests for Model.js — run with `node --test tests/model.test.js`.
// Model.js is a QML JS library (`.pragma library`), so we strip that directive
// and evaluate the file in a vm sandbox to get at its functions.
const test = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")
const vm = require("node:vm")

function loadModel() {
  const src = fs.readFileSync(path.join(__dirname, "..", "Model.js"), "utf8")
  const stripped = src.replace(/^\s*\.pragma\s+library\s*$/m, "")
  const sandbox = {}
  vm.createContext(sandbox)
  // Each top-level `function name(...)` becomes a property of the sandbox.
  vm.runInContext(stripped + "\n" + exportFunctions(stripped), sandbox)
  // Results come from the sandbox realm (different Array/Object prototypes),
  // which trips strict deepEqual; clone them back into this realm.
  const exported = {}
  for (const name of Object.keys(sandbox.__exports)) {
    exported[name] = (...args) => structuredClone(sandbox.__exports[name](...args))
  }
  return exported
}

function exportFunctions(src) {
  const names = [...src.matchAll(/^function\s+([A-Za-z_$][\w$]*)\s*\(/gm)].map(m => m[1])
  return "var __exports = {" + names.map(n => n + ": " + n).join(",") + "};"
}

const M = loadModel()

// ---------------------------------------------------------------- configs

const SAMPLE_DUMP = `===omarchy-US.conf===
# Key for omarchyus
# Bouncing = 2
# US-FREE#58
Endpoint = 146.70.202.2:51820
===omarchy-JP.conf===
# JP-FREE#10
Endpoint = 5.6.7.8:51820
===plain.conf===
Endpoint = 9.9.9.9:51820
`

test("parseConfDump turns the config-dir scan into one parsed config per file", () => {
  const cfgs = M.parseConfDump(SAMPLE_DUMP)
  assert.deepEqual(Object.keys(cfgs).sort(), ["omarchy-JP", "omarchy-US", "plain"])
  assert.equal(cfgs["omarchy-US"].name, "omarchy-US")
  assert.equal(cfgs["omarchy-US"].server, "US-FREE#58")
  assert.equal(cfgs["omarchy-US"].endpoint, "146.70.202.2:51820")
  assert.equal(cfgs["omarchy-US"].countryCode, "US")
  assert.equal(cfgs["omarchy-JP"].free, true)
  assert.equal(cfgs["plain"].server, "")
  assert.equal(cfgs["plain"].countryCode, "")
})

test("parseConfDump returns an empty object for empty or junk output", () => {
  assert.deepEqual(M.parseConfDump(""), {})
  assert.deepEqual(M.parseConfDump(null), {})
  assert.deepEqual(M.parseConfDump("garbage without headers\n"), {})
})

test("parseActiveInterfaces returns wireguard interface names", () => {
  const raw = JSON.stringify([{ ifindex: 9, ifname: "omarchy-US", link_type: "none" }])
  assert.deepEqual(M.parseActiveInterfaces(raw), ["omarchy-US"])
})

test("parseActiveInterfaces tolerates the empty-object rows `ip -j` prints when none exist", () => {
  assert.deepEqual(M.parseActiveInterfaces("[{},{},{}]"), [])
  assert.deepEqual(M.parseActiveInterfaces(""), [])
  assert.deepEqual(M.parseActiveInterfaces("not json"), [])
})

// ---------------------------------------------------------------- conf file

const SAMPLE_CONF = `[Interface]
# Key for omarchyus
# Bouncing = 2
# NAT-PMP (Port Forwarding) = off
# VPN Accelerator = on
PrivateKey = REDACTED
Address = 10.2.0.2/32
# DNS = 10.2.0.1
PreUp = tailscale down
PostUp = resolvectl dns %i 10.2.0.1

[Peer]
# US-FREE#58
PublicKey = wP/7Xi9sTiO1XMpLXf/OUJiJc1E0PA3KyskMtGajEFA=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 146.70.202.2:51820
`

test("parseConf extracts Proton server name, endpoint and country from a Proton conf", () => {
  const parsed = M.parseConf(SAMPLE_CONF, "omarchy-US")
  assert.equal(parsed.server, "US-FREE#58")
  assert.equal(parsed.endpoint, "146.70.202.2:51820")
  assert.equal(parsed.countryCode, "US")
  assert.equal(parsed.free, true)
})

test("parseConf handles paid server names and secure-core names", () => {
  assert.equal(M.parseConf("[Peer]\n# NL#12\nEndpoint = 1.2.3.4:51820\n", "x").server, "NL#12")
  assert.equal(M.parseConf("[Peer]\n# NL#12\n", "x").free, false)
  const sc = M.parseConf("[Peer]\n# CH-US#1\n", "x")
  assert.equal(sc.server, "CH-US#1")
  assert.equal(sc.countryCode, "US", "secure core: exit country is the second code")
})

test("parseConf falls back to the config name for the country when no server comment exists", () => {
  assert.equal(M.parseConf("[Peer]\nEndpoint = 1.2.3.4:51820\n", "omarchy-JP").countryCode, "JP")
  assert.equal(M.parseConf("", "omarchy-us-2").countryCode, "US")
  assert.equal(M.parseConf("", "random").countryCode, "")
  assert.equal(M.parseConf("", "random").server, "")
})

// ---------------------------------------------------------------- labels

test("countryName maps ISO codes and falls back to the code", () => {
  assert.equal(M.countryName("US"), "United States")
  assert.equal(M.countryName("nl"), "Netherlands")
  assert.equal(M.countryName("ZZ"), "ZZ")
  assert.equal(M.countryName(""), "")
})

test("flagEmoji builds a regional-indicator flag from an ISO code", () => {
  assert.equal(M.flagEmoji("US"), "🇺🇸")
  assert.equal(M.flagEmoji("jp"), "🇯🇵")
  assert.equal(M.flagEmoji(""), "")
  assert.equal(M.flagEmoji("USA"), "")
})

test("configLabel renders flag, country, server and config name", () => {
  const cfg = { name: "omarchy-US", server: "US-FREE#58", countryCode: "US", free: true }
  assert.equal(M.configLabel(cfg), "🇺🇸 United States — US-FREE#58 · omarchy-US")
})

test("configLabel degrades gracefully without server/country info", () => {
  assert.equal(M.configLabel({ name: "wg0", server: "", countryCode: "", free: false }), "wg0")
  assert.equal(M.configLabel({ name: "wg0", server: "", countryCode: "DE", free: false }), "🇩🇪 Germany · wg0")
})

test("configOptions builds SearchableDropdown options sorted by country then name", () => {
  const opts = M.configOptions([
    { name: "omarchy-US", server: "US-FREE#58", countryCode: "US", free: true },
    { name: "omarchy-JP", server: "JP-FREE#10", countryCode: "JP", free: true },
    { name: "omarchy-us-2", server: "US-FREE#120", countryCode: "US", free: true }
  ])
  assert.deepEqual(opts.map(o => o.value), ["omarchy-JP", "omarchy-US", "omarchy-us-2"])
  assert.equal(opts[0].label, "🇯🇵 Japan — JP-FREE#10 · omarchy-JP")
  assert.equal(opts[0].description, "Free")
})

// ---------------------------------------------------------------- stats

test("parseIpAddrStats extracts ipv4 and byte counters", () => {
  const raw = JSON.stringify([{
    ifname: "omarchy-US",
    addr_info: [{ family: "inet", local: "10.2.0.2" }],
    stats64: { rx: { bytes: 1000 }, tx: { bytes: 500 } }
  }])
  assert.deepEqual(M.parseIpAddrStats(raw), { ifname: "omarchy-US", ipv4: "10.2.0.2", rxBytes: 1000, txBytes: 500 })
})

test("parseIpAddrStats returns null on garbage or empty output", () => {
  assert.equal(M.parseIpAddrStats(""), null)
  assert.equal(M.parseIpAddrStats("[]"), null)
  assert.equal(M.parseIpAddrStats("nope"), null)
})

test("tunnelStatsState computes rates from consecutive samples", () => {
  const prev = { rxBytes: 1000, txBytes: 500, sampleTime: 100 }
  const next = M.tunnelStatsState(prev, { rxBytes: 3000, txBytes: 1500 }, 102)
  assert.equal(next.downloadRate, 1000)
  assert.equal(next.uploadRate, 500)
  assert.equal(next.rxBytes, 3000)
  assert.equal(next.sampleTime, 102)
})

test("tunnelStatsState reports zero rate when counters reset or on first sample", () => {
  assert.equal(M.tunnelStatsState({ rxBytes: 0, txBytes: 0, sampleTime: 0 }, { rxBytes: 10, txBytes: 10 }, 5).downloadRate, 0)
  const reset = M.tunnelStatsState({ rxBytes: 5000, txBytes: 100, sampleTime: 10 }, { rxBytes: 20, txBytes: 5 }, 12)
  assert.equal(reset.downloadRate, 0)
  assert.equal(reset.rxBytes, 20, "lower counters become the new baseline")
})

test("formatBytes / formatRate / formatDuration produce compact human strings", () => {
  assert.equal(M.formatBytes(0), "0 B")
  assert.equal(M.formatBytes(512), "512 B")
  assert.equal(M.formatBytes(1536), "1.5 KB")
  assert.equal(M.formatBytes(3 * 1024 * 1024), "3.0 MB")
  assert.equal(M.formatRate(2048), "2.0 KB/s")
  assert.equal(M.formatDuration(45), "45s")
  assert.equal(M.formatDuration(125), "2m 5s")
  assert.equal(M.formatDuration(3700), "1h 1m")
  assert.equal(M.formatDuration(-3), "--")
})

test("lastMessageLine returns the final non-empty trimmed line", () => {
  assert.equal(M.lastMessageLine("[#] ip link add\n\nwg-quick: `omarchy-US' already exists\n\n"), "wg-quick: `omarchy-US' already exists")
  assert.equal(M.lastMessageLine(""), "")
  assert.equal(M.lastMessageLine(null), "")
})

test("lastMessageLine skips wg-quick [#] command echoes so rollback is not the banner", () => {
  const transcript = [
    "[#] ip link set mtu 1420 up dev omarchy-ES",
    "[#] resolvconf -a omarchy-ES -m 0 -x",
    "/usr/bin/wg-quick: line 32: resolvconf: orden no encontrada",
    "[#] ip link delete dev omarchy-ES",
    ""
  ].join("\n")
  assert.equal(M.lastMessageLine(transcript), "/usr/bin/wg-quick: line 32: resolvconf: orden no encontrada")
})

test("lastMessageLine falls back to the last [#] echo when that is all wg-quick printed", () => {
  assert.equal(
    M.lastMessageLine("[#] ip link add dev omarchy-ES type wireguard\n[#] wg setconf omarchy-ES /dev/fd/63\n"),
    "[#] wg setconf omarchy-ES /dev/fd/63"
  )
})
