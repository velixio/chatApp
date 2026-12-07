import { avatar, api, el, clear, ready, notice, showError, formatTime, formatNumber, table, emptyState, badge, loading, withBusy, latestRelease, appVersionText } from "./common.js";

const list = document.getElementById("results");
const more = document.getElementById("more");
const count = document.getElementById("count");
const input = document.getElementById("q");
const clearBtn = document.getElementById("clear-search");

let rows = [];
let next = null;
let query = "";

let latest = "";
let loaded = false;

// appsCell lists the app versions an account's devices run, e.g.
// "iPhone 0.4.3 · Mac 0.4.2", and "Unknown" for devices that report none.
function appsCell(a) {
  const parts = (a.apps || []).map((x) => {
    const v = appVersionText(x.platform, x.version, "", latest);
    return x.os ? el("span", {}, v, el("span", { className: "muted" }, " on " + x.os)) : v;
  });
  if (a.unknownApps > 0) parts.push("Unknown");
  if (parts.length === 0) return "—";
  const out = [];
  parts.forEach((p, i) => {
    if (i > 0) out.push(" · ");
    out.push(p);
  });
  return el("span", {}, out);
}

function render() {
  clear(list);
  list.removeAttribute("aria-busy");
  if (rows.length === 0) {
    list.appendChild(
      query === ""
        ? emptyState("No accounts yet", null, "accounts")
        : emptyState("No matching account", "No username starts with “" + query + "”.", "accounts"),
    );
  } else {
    const body = rows.map((a) => [
      el(
        "span",
        { className: "name-cell" },
        avatar(a, 32),
        el("a", { href: "account.html?id=" + encodeURIComponent(a.id) }, a.username),
        a.suspended ? " " : null,
        a.suspended ? badge("Suspended", "warn") : null,
      ),
      a.displayName || "—",
      a.email || "—",
      formatTime(a.createdAt),
      String(a.devices),
      appsCell(a),
    ]);
    list.appendChild(table("Accounts", ["Username", "Display name", "Email", "Created", "Devices", "App"], body));
  }
  count.textContent = rows.length === 0 ? "" : "Showing " + formatNumber(rows.length) + (next === null ? "" : " so far");
  more.hidden = next === null;
  clearBtn.hidden = query === "";
}

async function load(append) {
  const params = new URLSearchParams();
  if (query !== "") params.set("q", query);
  if (append && next) params.set("after", next);
  try {
    const data = await api("GET", "/admin/api/accounts?" + params.toString());
    rows = append ? rows.concat(data.accounts || []) : data.accounts || [];
    next = data.next || null;
    loaded = true;
    render();
  } catch (err) {
    if (append) notice(err.message, true);
    else showError(list, err, () => load(false));
  }
}

function search(q) {
  notice("");
  query = q.trim().toLowerCase();
  clear(list).appendChild(loading());
  more.hidden = true;
  return load(false);
}

document.getElementById("search-form").addEventListener("submit", (event) => {
  event.preventDefault();
  search(input.value);
});
clearBtn.addEventListener("click", () => {
  input.value = "";
  search("");
  input.focus();
});

more.addEventListener("click", () => withBusy(more, () => load(true)));

await ready;
if (new URLSearchParams(window.location.search).get("deleted") === "1") {
  notice("Account deleted.");
}
latestRelease().then((v) => {
  latest = v;
  if (v && loaded) render();
});
await load(false);
