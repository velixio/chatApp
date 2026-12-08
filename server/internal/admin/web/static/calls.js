import { api, el, clear, ready, showError, formatTime, formatNumber, table, emptyState, badge } from "./common.js";

const summary = document.getElementById("summary");
const list = document.getElementById("call-list");
const count = document.getElementById("count");
const more = document.getElementById("more");
const filters = ["platform", "version", "outcome", "path", "video", "device"].map((id) => document.getElementById(id));
const days = document.getElementById("days");

const PLATFORMS = { iphone: "iPhone", mac: "Mac", android: "Android" };
const OUTCOMES = { connected: "Connected", failed: "Failed", missed: "Missed", declined: "Declined", cancelled: "Cancelled", busy: "Busy" };
const OUTCOME_KIND = { connected: "ok", failed: "bad" };
const REASONS = {
  hangup: "Hung up here", remoteHangup: "Other side hung up", iceFailed: "Could not connect", timeout: "Timed out",
  signalingLost: "Lost the server", localError: "Error on this device", other: "Other",
};
const NETWORKS = { wifi: "Wi-Fi", cellular: "Mobile data", wired: "Cable", other: "Other" };

let page = 1;

function pct(v) {
  return typeof v === "number" ? v.toFixed(1) + "%" : "—";
}
function ms(v) {
  return typeof v === "number" ? formatNumber(Math.round(v)) + " ms" : "—";
}
function route(c) {
  if (!c.pathLocal && !c.pathRemote) return "—";
  return c.pathLocal === "relay" || c.pathRemote === "relay" ? "Through our server" : "Direct";
}
function shortId(id) {
  return id.slice(0, 8);
}

function listQuery() {
  const p = new URLSearchParams({ page: String(page) });
  for (const f of filters) {
    const v = f.value.trim();
    if (v) p.set(f.id, v);
  }
  return p;
}

async function loadSummary() {
  try {
    const res = await api("GET", "/admin/api/calls/summary?days=" + encodeURIComponent(days.value));
    clear(summary);
    summary.removeAttribute("aria-busy");
    if (res.rows.length === 0) {
      summary.appendChild(emptyState("No calls", "Nothing was recorded in this period", "check"));
      return;
    }
    const version = document.getElementById("version");
    for (const v of new Set(res.rows.map((r) => r.appVersion))) {
      if (![...version.options].some((o) => o.value === v)) version.appendChild(el("option", { value: v }, v));
    }
    const rows = res.rows.map((r) => [
      PLATFORMS[r.platform] || r.platform, r.appVersion, formatNumber(r.calls), pct(r.connectedPct),
      ms(r.setupMedianMs), ms(r.setupP90Ms), pct(r.relayPct), pct(r.freezeCallsPct),
    ]);
    summary.appendChild(table("Call quality by platform and version",
      ["Platform", "Version", "Calls", "Connected", "Median connect time", "Slowest 10% connect time", "Through our server", "Calls with freezes"], rows));
  } catch (err) {
    showError(summary, err, loadSummary);
  }
}

function row(c) {
  return [
    formatTime(c.startedAt),
    PLATFORMS[c.platform] || c.platform,
    c.appVersion,
    badge(OUTCOMES[c.outcome] || c.outcome, OUTCOME_KIND[c.outcome] || "warn"),
    REASONS[c.endReason] || c.endReason,
    c.video ? "Video" : "Voice",
    typeof c.setupMs === "number" ? ms(c.setupMs) : "—",
    formatNumber(c.durationS) + " s",
    route(c),
    typeof c.rttMs === "number" ? ms(c.rttMs) : "—",
    formatNumber(c.freezeCount),
    NETWORKS[c.network] || c.network,
    el("span", {}, el("a", { href: "account.html?id=" + encodeURIComponent(c.accountID) }, "account"), " · ",
      el("a", { href: "logs.html?id=" + encodeURIComponent(c.accountID) + "&device=" + encodeURIComponent(c.deviceID) +
        "&since=" + encodeURIComponent(new Date(new Date(c.startedAt).getTime() - 5 * 60000).toISOString()) }, shortId(c.deviceID))),
  ];
}

const HEADERS = ["Started", "Platform", "Version", "Result", "How it ended", "Kind", "Connect time", "Length", "Route", "Delay", "Freezes", "Network", "Account and device"];
let shown = [];

async function loadList(append) {
  if (!append) { page = 1; shown = []; }
  try {
    const res = await api("GET", "/admin/api/calls?" + listQuery());
    shown = shown.concat(res.calls);
    clear(list);
    list.removeAttribute("aria-busy");
    if (shown.length === 0) {
      list.appendChild(emptyState("No calls", "No call matches these filters", "check"));
      count.textContent = "";
    } else {
      list.appendChild(table("Calls, newest first", HEADERS, shown.map(row)));
      count.textContent = formatNumber(shown.length) + " calls shown";
    }
    more.hidden = !res.hasMore;
  } catch (err) {
    showError(list, err, () => loadList(append));
  }
}

for (const f of filters) f.addEventListener("change", () => loadList(false));
days.addEventListener("change", loadSummary);
more.addEventListener("click", () => { page += 1; loadList(true); });
document.getElementById("filter-form").addEventListener("submit", (e) => { e.preventDefault(); loadList(false); });

await ready;
await Promise.all([loadSummary(), loadList(false)]);
