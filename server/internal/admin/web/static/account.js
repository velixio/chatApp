import { avatar, api, el, clear, ready, fail, notice, showError, formatTime, definitionList, table, panel, emptyState, badge, confirmDialog, withBusy, focusOn, latestRelease, appVersionText } from "./common.js";

const root = document.getElementById("account");
const id = new URLSearchParams(window.location.search).get("id");

const REASONS = [
  ["user_request", "The user asked"],
  ["abuse", "Abuse"],
  ["other", "Other"],
];
const PLATFORMS = { iphone: "iPhone", mac: "Mac", android: "Android" };

async function signOutDevice(acc, dev, button) {
  const ok = await confirmDialog(
    "Remove " + dev.name + "? It is signed out and stops getting messages and calls.",
    null,
    { title: "Remove this device", confirmLabel: "Remove device", danger: true },
  );
  if (!ok) return;
  await withBusy(button, async () => {
    try {
      await api("POST", "/admin/api/accounts/" + encodeURIComponent(acc.id) + "/devices/" + encodeURIComponent(dev.id) + "/revoke");
      notice("Device removed.");
      await load();
      focusOn(document.getElementById("devices-title"));
    } catch (err) {
      fail(err);
    }
  });
}

async function deleteAccount(acc, button) {
  const select = el("select", { id: "delete-reason" }, REASONS.map(([v, l]) => el("option", { value: v }, l)));
  const extra = el("div", { className: "field" }, el("label", { for: "delete-reason" }, "Reason"), select);
  const ok = await confirmDialog(
    "Delete " + acc.username + " and all its devices? This can't be undone.",
    acc.username,
    { title: "Delete account", confirmLabel: "Delete account", extra, danger: true },
  );
  if (!ok) return;
  await withBusy(button, async () => {
    try {
      await api("POST", "/admin/api/accounts/" + encodeURIComponent(acc.id) + "/delete", {
        confirmUsername: acc.username,
        reason: select.value,
      });
      window.location.href = "accounts.html?deleted=1";
    } catch (err) {
      fail(err);
    }
  });
}

async function suspendAccount(acc, button) {
  const select = el("select", { id: "suspend-reason" }, REASONS.map(([v, l]) => el("option", { value: v }, l)));
  const extra = el("div", { className: "field" }, el("label", { for: "suspend-reason" }, "Reason"), select);
  const ok = await confirmDialog(
    acc.username + " can't use the server until you lift this. Nothing is deleted.",
    null,
    { title: "Suspend account", confirmLabel: "Suspend account", extra, danger: true },
  );
  if (!ok) return;
  await withBusy(button, async () => {
    try {
      await api("POST", "/admin/api/accounts/" + encodeURIComponent(acc.id) + "/suspend", { reason: select.value });
      notice("Account suspended.");
      await load();
      window.scrollTo(0, 0);
      focusOn(root.querySelector(".suspended-notice h2"));
    } catch (err) {
      fail(err);
    }
  });
}

async function liftSuspension(acc, button) {
  const ok = await confirmDialog(
    acc.username + " can use the server again, on the same devices.",
    null,
    { title: "Lift suspension", confirmLabel: "Lift suspension" },
  );
  if (!ok) return;
  await withBusy(button, async () => {
    try {
      await api("POST", "/admin/api/accounts/" + encodeURIComponent(acc.id) + "/unsuspend", {});
      notice("Suspension lifted.");
      await load();
      window.scrollTo(0, 0);
      focusOn(root.querySelector("h2"));
    } catch (err) {
      fail(err);
    }
  });
}

let latest = "";
let current = null;

function appCell(d) {
  return d.appVersion ? appVersionText(d.appPlatform, d.appVersion, d.appBuild, latest) : "Unknown";
}

// osCell shows "iOS 27.1 · iPhone15,2" (text nodes, so values are escaped).
function osCell(d) {
  return [d.osVersion, d.deviceModel].filter(Boolean).join(" · ") || "Unknown";
}

function render(acc) {
  current = acc;
  clear(root);
  root.removeAttribute("aria-busy");
  document.title = acc.username + " - Server admin";
  const heading = document.querySelector(".topbar h1");
  if (heading) heading.textContent = acc.username;
  const devices = acc.devices || [];
  if (acc.suspended) {
    const lift = el("button", { type: "button", className: "primary" }, "Lift suspension");
    lift.addEventListener("click", () => liftSuspension(acc, lift));
    root.appendChild(
      el(
        "section",
        { className: "panel suspended-notice", role: "status" },
        el("h2", {}, "Suspended since " + formatTime(acc.suspendedAt)),
        el("p", {}, "Can't use the server. Nothing is deleted."),
        el("div", { className: "actions start" }, lift),
      ),
    );
  }
  root.appendChild(
    panel(
      "Details",
      el("div", { className: "account-photo" }, avatar(acc, 96)),
      definitionList([
        ["Username", acc.suspended ? el("span", {}, acc.username, " ", badge("Suspended", "warn")) : acc.username],
        ["Display name", acc.displayName],
        ["Email", acc.email],
        ["Created", formatTime(acc.createdAt)],
        ["Devices", String(devices.length)],
      ]),
    ),
  );
  const devPanel = el("section", { className: "panel flush" }, el("h2", { className: "panel-title", id: "devices-title" }, "Devices"));
  if (devices.length === 0) {
    devPanel.appendChild(emptyState("No devices", "Not signed in anywhere", "server"));
  } else {
    const body = devices.map((d) => {
      const b = el("button", { type: "button", className: "secondary", "aria-label": "Remove device: " + d.name }, "Remove device");
      b.addEventListener("click", () => signOutDevice(acc, d, b));
      return [d.name, badge(PLATFORMS[d.platform] || d.platform), formatTime(d.createdAt), el("span", {}, formatTime(d.lastSeenAt), " ", d.active ? badge("Active", "ok") : badge("Stale", "warn")), appCell(d), osCell(d), b];
    });
    devPanel.appendChild(table("Devices", ["Name", "Type", "Added", "Last seen", "App", "System", "Action"], body));
  }
  root.appendChild(devPanel);
  root.appendChild(
    el(
      "section",
      { className: "panel" },
      el("h2", {}, "Logs"),
      el("p", { className: "muted" }, "The app's own technical log from this account's devices, kept 30 days."),
      el("div", { className: "actions start" }, el("a", { href: "logs.html?id=" + encodeURIComponent(acc.id) }, "View logs")),
    ),
  );
  if (!acc.suspended) {
    const sus = el("button", { type: "button", className: "secondary" }, "Suspend account");
    sus.addEventListener("click", () => suspendAccount(acc, sus));
    root.appendChild(
      el(
        "section",
        { className: "panel" },
        el("h2", {}, "Suspend account"),
        el("p", { className: "muted" }, "Nothing is deleted. You can lift it later."),
        el("div", { className: "actions start" }, sus),
      ),
    );
  }
  const del = el("button", { type: "button", className: "danger" }, "Delete account");
  del.addEventListener("click", () => deleteAccount(acc, del));
  root.appendChild(
    el(
      "section",
      { className: "panel danger-zone" },
      el("h2", {}, "Delete account"),
      el("p", { className: "muted" }, "Removes it and its devices for good."),
      el("div", { className: "actions start" }, del),
    ),
  );
}

async function load() {
  try {
    render(await api("GET", "/admin/api/accounts/" + encodeURIComponent(id)));
  } catch (err) {
    showError(root, err.status === 404 ? Object.assign(err, { message: "No such account." }) : err, load);
  }
}

await ready;
if (!id) {
  clear(root);
  notice("No account chosen.", true);
} else {
  latestRelease().then((v) => {
    latest = v;
    if (v && current) render(current);
  });
  await load();
}
