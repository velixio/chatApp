import { api, el, clear, ready, notice, showError, formatTime, formatDuration, formatNumber, table, panel, badge, definitionList, setActions } from "./common.js";

const root = document.getElementById("overview");

function card(label, value, off) {
  return el("div", { className: "card" }, el("div", { className: "label" }, label), el("div", { className: off ? "value off" : "value" }, value));
}

// safeLink makes a link only for a well-formed https address, else plain text.
function safeLink(href, text) {
  try {
    if (new URL(href).protocol === "https:") {
      return el("a", { href, rel: "noopener noreferrer", target: "_blank" }, text);
    }
  } catch (e) {
    // fall through to plain text
  }
  return null;
}

// updateNotice only tells the admin that a newer version exists; nothing here
// changes the server.
function updateNotice(u) {
  if (!u || !u.available) return null;
  const links = [safeLink(u.url, "Release notes"), safeLink(u.upgradeUrl, "How to upgrade")].filter(Boolean);
  const box = el(
    "section",
    { className: "panel", role: "status" },
    el("h2", {}, "Update available"),
    el("p", {}, "Version " + u.latest + " is available. This server runs " + u.current + "."),
  );
  if (links.length > 0) {
    box.appendChild(el("p", {}, links.flatMap((l, i) => (i === 0 ? [l] : [" · ", l]))));
  }
  return box;
}

// setupNotice lists settings that stop people from signing in (passkey app lists).
function setupNotice(problems) {
  if (!Array.isArray(problems) || problems.length === 0) return null;
  return el(
    "section",
    { className: "panel", role: "alert" },
    el("h2", {}, "Sign-in needs attention"),
    el("ul", {}, problems.map((p) => el("li", {}, String(p)))),
    el("p", { className: "muted" }, "Set these in the server's .env and restart it."),
  );
}

function render(o) {
  clear(root);
  root.removeAttribute("aria-busy");
  const setup = setupNotice(o.setupProblems);
  if (setup) root.appendChild(setup);
  const upd = updateNotice(o.update);
  if (upd) root.appendChild(upd);
  const c = o.counts || {};
  const push = o.push || {};
  const calls = o.calls || {};
  const healthy = o.database === "ok";
  root.appendChild(
    el(
      "div",
      { className: "cards" },
      card("Accounts", formatNumber(c.accounts)),
      card("Devices", formatNumber(c.devices)),
      card("Conversations", formatNumber(c.conversations)),
      card("Messages today", formatNumber(c.messagesToday)),
      card("Live connections", formatNumber(o.connections)),
      card("Pushes sent", push.enabled ? formatNumber(push.sent) : "Off", !push.enabled),
      card("Pushes failed", push.enabled ? formatNumber(push.failed) : "Off", !push.enabled),
      card("Call servers", calls.enabled ? formatNumber((calls.relays || []).length) : "Off", !calls.enabled),
    ),
  );
  root.appendChild(
    panel(
      "Server",
      definitionList([
        ["Health", badge(healthy ? "Working" : "Database not answering", healthy ? "ok" : "bad")],
        ["Version", o.version || "unknown"],
        ["Go version", o.goVersion || "unknown"],
        ["Started", formatTime(o.startedAt)],
        ["Uptime", formatDuration(o.uptimeSeconds || 0)],
      ]),
    ),
  );
  const relays = el("section", { className: "panel" }, el("h2", {}, "Call servers"));
  if (!calls.enabled) {
    relays.appendChild(el("p", { className: "muted" }, "Calls are off."));
  } else if ((calls.relays || []).length === 0) {
    relays.appendChild(el("p", { className: "muted" }, "No call servers set up."));
  } else {
    const rows = calls.relays.map((r) => [
      r.host,
      r.region || "—",
      badge(r.healthy ? "Working" : "Not answering", r.healthy ? "ok" : "bad"),
      r.healthy && typeof r.rttMs === "number" ? r.rttMs + " ms" : "—",
    ]);
    relays.appendChild(table("Call servers", ["Host", "Region", "State", "Reply time"], rows));
  }
  root.appendChild(relays);
  root.appendChild(el("p", { className: "muted" }, "Updated " + formatTime(new Date().toISOString(), true)));
}

async function load(background) {
  try {
    render(await api("GET", "/admin/api/overview", undefined, { background }));
    notice("");
  } catch (err) {
    if (background && root.children.length > 0 && !root.querySelector(".state")) {
      notice(err.message || "Could not refresh.", true);
    } else {
      showError(root, err, () => load(false));
    }
  }
}

await ready;
const refresh = el("button", { type: "button", className: "secondary" }, "Refresh");
refresh.addEventListener("click", () => load(false));
setActions(refresh);
await load(false);
window.setInterval(() => {
  if (document.visibilityState === "visible") load(true);
}, 30000);
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible") load(true);
});
