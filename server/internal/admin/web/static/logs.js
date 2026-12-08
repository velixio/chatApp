import { api, el, clear, ready, notice, showError, formatTime, formatNumber, table, emptyState, badge, withBusy } from "./common.js";

const list = document.getElementById("logs-list");
const count = document.getElementById("count");
const form = document.getElementById("logs-form");
const search = document.getElementById("q");
const deviceSelect = document.getElementById("device");
const pageParams = new URLSearchParams(window.location.search);
const id = pageParams.get("id");
const since = pageParams.get("since"); // set by the errors page: lines from this time on

function render(logs) {
  clear(list);
  list.removeAttribute("aria-busy");
  if (logs.length === 0) {
    list.appendChild(emptyState("No log lines", "Nothing matches, or the app has not sent any yet", "audit"));
    count.textContent = "";
    return;
  }
  const rows = logs.map((l) => [
    formatTime(l.at, false, true),
    badge(l.level, l.level === "error" || l.level === "fault" ? "bad" : undefined),
    l.cat,
    l.msg,
  ]);
  const wrap = table("App log lines, newest first", ["Time", "Level", "Category", "Message"], rows);
  wrap.querySelector("table").classList.add("logs-table");
  list.appendChild(wrap);
  count.textContent = "Showing " + formatNumber(logs.length) + " newest first";
}

async function load() {
  const params = new URLSearchParams({ limit: "1000" });
  if (search.value.trim()) params.set("q", search.value.trim());
  if (deviceSelect.value) params.set("device", deviceSelect.value);
  if (since) params.set("since", since);
  try {
    render((await api("GET", "/admin/api/accounts/" + encodeURIComponent(id) + "/logs?" + params)).logs);
  } catch (err) {
    showError(list, err, load);
  }
}

async function loadDevices() {
  try {
    const acc = await api("GET", "/admin/api/accounts/" + encodeURIComponent(id));
    document.title = "Logs for " + acc.username + " - Server admin";
    for (const d of acc.devices || []) deviceSelect.appendChild(el("option", { value: d.id }, d.name));
  } catch (err) {
    notice("Could not load the device list.", true);
  }
}

form.addEventListener("submit", (e) => {
  e.preventDefault();
  const button = form.querySelector("button[type=submit]");
  withBusy(button, load);
});

await ready;
if (!id) {
  clear(list);
  notice("No account chosen.", true);
} else {
  document.getElementById("back").href = "account.html?id=" + encodeURIComponent(id);
  await loadDevices();
  const dev = pageParams.get("device");
  if (dev && [...deviceSelect.options].some((o) => o.value === dev)) deviceSelect.value = dev;
  await load();
}
