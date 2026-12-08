import { api, el, clear, ready, showError, formatTime, formatNumber, table, emptyState, badge } from "./common.js";

const list = document.getElementById("error-list");
const count = document.getElementById("count");
const platform = document.getElementById("platform");
const version = document.getElementById("version");
const days = document.getElementById("days");
const detail = document.getElementById("detail");
const detailTitle = document.getElementById("detail-title");
const detailBody = document.getElementById("detail-body");

const KINDS = { crash: "Crash", error: "Error", fault: "Serious error" };
const PLATFORMS = { iphone: "iPhone", mac: "Mac", android: "Android" };

function query(extra) {
  const p = new URLSearchParams({ days: days.value });
  if (platform.value) p.set("platform", platform.value);
  if (version.value) p.set("version", version.value);
  for (const [k, v] of Object.entries(extra || {})) p.set(k, v);
  return p;
}

async function showOccurrences(g) {
  detail.hidden = false;
  detailTitle.textContent = "Latest occurrences: " + g.signature;
  clear(detailBody);
  try {
    const res = await api("GET", "/admin/api/errors/occurrences?" + query({ key: g.key, platform: g.platform }));
    if (res.occurrences.length === 0) {
      detailBody.appendChild(emptyState("Nothing found", null, "audit"));
      return;
    }
    for (const o of res.occurrences) {
      detailBody.appendChild(
        el("article", { className: "occurrence" },
          el("p", {}, formatTime(o.at, false, true) + " · version " + o.appVersion + (o.osVersion || o.deviceModel ? " · " + [o.deviceModel, o.osVersion].filter(Boolean).join(", ") : "") + " · ",
            el("a", { href: "account.html?id=" + encodeURIComponent(o.accountID) }, "account"),
            " · ", el("a", { href: o.logsLink }, "logs around this time")),
          el("pre", { className: "logs-table" }, o.msg)),
      );
    }
    detail.scrollIntoView({ block: "nearest" });
  } catch (err) {
    showError(detailBody, err, () => showOccurrences(g));
  }
}

function render(groups) {
  clear(list);
  list.removeAttribute("aria-busy");
  if (groups.length === 0) {
    list.appendChild(emptyState("No errors", "Nothing was reported in this period", "check"));
    count.textContent = "";
    return;
  }
  const rows = groups.map((g) => [
    badge(KINDS[g.kind] || g.kind, g.kind === "crash" ? "bad" : "warn"),
    el("button", { type: "button", className: "link-button" }, g.signature),
    PLATFORMS[g.platform] || g.platform,
    g.appVersions.join(", "),
    formatNumber(g.count),
    formatNumber(g.devices),
    formatNumber(g.accounts),
    formatTime(g.firstSeen),
    formatTime(g.lastSeen),
  ]);
  const wrap = table("App crashes and errors, crashes first", ["Kind", "What", "Platform", "Versions", "Times", "Devices", "Accounts", "First seen", "Last seen"], rows);
  wrap.querySelectorAll("tbody tr").forEach((tr, i) => {
    tr.querySelector("button").addEventListener("click", () => showOccurrences(groups[i]));
  });
  list.appendChild(wrap);
  count.textContent = formatNumber(groups.length) + " kinds of problem";
}

let versionsFilled = false;
async function load() {
  detail.hidden = true;
  try {
    const res = await api("GET", "/admin/api/errors?" + query());
    if (!versionsFilled || version.options.length <= 1) {
      for (const v of res.versions) version.appendChild(el("option", { value: v }, v));
      versionsFilled = true;
    }
    render(res.groups);
  } catch (err) {
    showError(list, err, load);
  }
}

platform.addEventListener("change", () => { clear(version); version.appendChild(el("option", { value: "" }, "All versions")); versionsFilled = false; load(); });
version.addEventListener("change", load);
days.addEventListener("change", () => { clear(version); version.appendChild(el("option", { value: "" }, "All versions")); versionsFilled = false; load(); });
document.getElementById("filter-form").addEventListener("submit", (e) => e.preventDefault());

await ready;
await load();
