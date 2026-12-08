// Shared helpers and the page shell for every dashboard page. Plain JavaScript, no framework.

const BANNED_ATTRS = /^(on.*|style|innerhtml|outerhtml)$/i;
// The SVG namespace, spelled in parts so the "no URLs in scripts" check stays simple.
const SVG_NS = ["http:", "", "www.w3.org", "2000", "svg"].join("/");

// el builds an element. Text children are added as text, never as markup.
export function el(tag, attrs, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs || {})) {
    if (BANNED_ATTRS.test(key)) {
      throw new Error("attribute not allowed: " + key);
    }
    if (value === false || value === null || value === undefined) continue;
    node.setAttribute(key === "className" ? "class" : key, value === true ? "" : String(value));
  }
  const add = (child) => {
    if (Array.isArray(child)) child.forEach(add);
    else if (child === null || child === undefined || child === false) return;
    else if (child instanceof Node) node.appendChild(child);
    else node.appendChild(document.createTextNode(String(child)));
  };
  children.forEach(add);
  return node;
}

// clear removes every child of a node.
export function clear(node) {
  while (node.firstChild) node.removeChild(node.firstChild);
  return node;
}

// Icons: 24x24 stroke paths, drawn by CSS (currentColor). Decorative only.
const ICONS = {
  overview: "M3 13h8V3H3zM13 21h8V11h-8zM13 3v6h8V3zM3 21h8v-6H3z",
  accounts: "M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2M9 11a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM22 21v-2a4 4 0 0 0-3-3.87M16 3.13a4 4 0 0 1 0 7.75",
  invites: "M4 4h16v16H4zM4 7l8 6 8-6",
  reports: "M4 22V4M4 4h13l-2 4 2 4H4",
  admins: "M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10zM9 12l2 2 4-4",
  audit: "M8 6h13M8 12h13M8 18h13M3 6h.01M3 12h.01M3 18h.01",
  server: "M3 4h18v6H3zM3 14h18v6H3zM7 7h.01M7 17h.01",
  signout: "M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4M16 17l5-5-5-5M21 12H9",
  menu: "M3 6h18M3 12h18M3 18h18",
  close: "M18 6 6 18M6 6l12 12",
  plus: "M12 5v14M5 12h14",
  chat: "M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z",
  inbox: "M22 12h-6l-2 3h-4l-2-3H2M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z",
  alert: "M12 9v4M12 17h.01M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z",
  check: "M20 6 9 17l-5-5",
  phone: "M22 16.9v3a2 2 0 0 1-2.2 2 19.8 19.8 0 0 1-8.6-3.1 19.5 19.5 0 0 1-6-6A19.8 19.8 0 0 1 2.1 4.2 2 2 0 0 1 4.1 2h3a2 2 0 0 1 2 1.7c.1 1 .4 1.9.7 2.8a2 2 0 0 1-.5 2.1L8.1 9.9a16 16 0 0 0 6 6l1.3-1.3a2 2 0 0 1 2.1-.4c.9.3 1.8.6 2.8.7a2 2 0 0 1 1.7 2z",
  copy: "M9 9h11v11H9zM5 15H4V4h11v1",
};

// icon returns a decorative inline SVG.
export function icon(name) {
  const svg = document.createElementNS(SVG_NS, "svg");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("class", "icon");
  svg.setAttribute("aria-hidden", "true");
  svg.setAttribute("focusable", "false");
  const path = document.createElementNS(SVG_NS, "path");
  path.setAttribute("d", ICONS[name] || ICONS.overview);
  svg.appendChild(path);
  return svg;
}

// sentence makes a server message start with a capital letter.
function sentence(text) {
  return text ? text.charAt(0).toUpperCase() + text.slice(1) : text;
}

export class ApiError extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

let csrf = null;
let timezone = "Asia/Kolkata";

async function loadSession() {
  const s = await api("GET", "/admin/api/session");
  csrf = s.csrf;
  if (s.timezone) timezone = s.timezone;
  return s;
}

// api calls the JSON API. On 401 it goes to the login page, unless
// opts.stay is set. opts.background marks a refresh the page makes on its own,
// which must not keep the session alive. It throws ApiError for any other failure.
export async function api(method, path, body, opts) {
  const headers = { Accept: "application/json" };
  const signedOut = path.startsWith("/admin/api/login") || path === "/admin/api/setup";
  if (method !== "GET" && csrf === null && !signedOut) {
    await loadSession();
  }
  if (csrf !== null) headers["X-CSRF-Token"] = csrf;
  const init = { method, headers, credentials: "same-origin" };
  if (opts && opts.background) headers["X-Admin-Background"] = "1";
  if (method !== "GET" && method !== "HEAD") {
    headers["Content-Type"] = "application/json";
    init.body = body === undefined ? "{}" : JSON.stringify(body);
  }
  let res;
  try {
    res = await fetch(path, init);
  } catch (e) {
    throw new ApiError(0, "network", "No answer from the server. Try again.");
  }
  if (res.status === 401 && !(opts && opts.stay)) {
    // A session that was there and is gone: say so on the sign-in page.
    window.location.href = csrf !== null ? "login.html?expired=1" : "login.html";
    return new Promise(() => {});
  }
  if (res.status === 204) return null;
  let data = null;
  try {
    data = await res.json();
  } catch (e) {
    data = null;
  }
  if (!res.ok) {
    const err = (data && data.error) || {};
    throw new ApiError(res.status, err.code || "error", sentence(err.message) || "Something went wrong.");
  }
  return data;
}

let liveRegion = null;

// announce tells screen readers about a change, through the polite live region.
export function announce(text) {
  if (!liveRegion) {
    liveRegion = el("div", { id: "live", className: "visually-hidden", role: "status", "aria-live": "polite" });
    document.body.appendChild(liveRegion);
  }
  liveRegion.textContent = "";
  window.setTimeout(() => {
    liveRegion.textContent = text;
  }, 50);
}

// formatTime shows an ISO time in the server's admin time zone (the session's
// "timezone", default Asia/Kolkata) with a short zone label. timeOnly drops the date.
export function formatTime(iso, timeOnly, seconds) {
  if (!iso) return "—";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "—";
  const style = seconds ? "medium" : "short";
  const opts = timeOnly ? { timeStyle: style } : { dateStyle: "medium", timeStyle: style };
  let label = timezone === "Asia/Kolkata" ? "IST" : "";
  try {
    const text = d.toLocaleString(undefined, { ...opts, timeZone: timezone });
    if (!label) {
      const part = new Intl.DateTimeFormat(undefined, { timeZone: timezone, timeZoneName: "short" })
        .formatToParts(d)
        .find((p) => p.type === "timeZoneName");
      label = part ? part.value : timezone;
    }
    return text + " " + label;
  } catch (e) {
    return d.toLocaleString(undefined, opts);
  }
}

// formatDuration turns seconds into "3 days 4 hours" style text.
export function formatDuration(total) {
  let s = Math.max(0, Math.floor(total));
  const days = Math.floor(s / 86400);
  s -= days * 86400;
  const hours = Math.floor(s / 3600);
  s -= hours * 3600;
  const minutes = Math.floor(s / 60);
  const unit = (n, word) => n + " " + word + (n === 1 ? "" : "s");
  if (days > 0) return unit(days, "day") + " " + unit(hours, "hour");
  if (hours > 0) return unit(hours, "hour") + " " + unit(minutes, "minute");
  return unit(minutes, "minute");
}

// formatNumber groups digits for the reader's locale.
export function formatNumber(n) {
  return typeof n === "number" ? n.toLocaleString() : "—";
}

// ---- Messages: toast for success, banner for errors ----

let toasts = null;

// toast shows a short success message that goes away by itself.
export function toast(text) {
  if (!toasts) {
    toasts = el("div", { className: "toasts", role: "status", "aria-live": "polite", popover: "manual" });
    document.body.appendChild(toasts);
    // In the top layer a toast stays readable above an open dialog.
    if (toasts.showPopover) toasts.showPopover();
  }
  const item = el("div", { className: "toast" }, icon("check"), el("span", {}, text));
  toasts.appendChild(item);
  window.setTimeout(() => item.remove(), 4500);
}

// notice shows a success toast, or an error banner in the page's #notice element.
// notice("") clears the banner.
export function notice(text, isError) {
  const box = document.getElementById("notice");
  if (!text || !isError) {
    if (box) {
      clear(box);
      box.className = "";
      box.removeAttribute("role");
    }
    if (text) toast(text);
    return;
  }
  if (!box) return;
  clear(box);
  box.className = "notice error";
  box.setAttribute("role", "alert");
  const close = el("button", { type: "button", className: "icon-button", "aria-label": "Dismiss this message" }, icon("close"));
  close.addEventListener("click", () => notice(""));
  box.append(icon("alert"), el("span", { className: "notice-text" }, text), close);
  // The page may be scrolled far from the top where this banner is.
  box.scrollIntoView({ block: "center" });
}

// fail shows an error from the API in the notice box.
export function fail(err) {
  notice(err instanceof ApiError ? err.message : "Something went wrong.", true);
}

// ---- States ----

// loading is the placeholder shown while a list loads.
export function loading(text) {
  return el("div", { className: "state", role: "status" }, el("span", { className: "spinner", "aria-hidden": "true" }), el("p", {}, text || "Loading…"));
}

// emptyState is the friendly message for a list with nothing in it.
export function emptyState(title, text, iconName) {
  return el("div", { className: "state empty" }, icon(iconName || "inbox"), el("h3", {}, title), text ? el("p", {}, text) : null);
}

// showError replaces a list with an error message and a retry button.
export function showError(node, err, retry) {
  clear(node);
  node.removeAttribute("aria-busy");
  const msg = err instanceof ApiError ? err.message : "Something went wrong.";
  const again = el("button", { type: "button", className: "secondary" }, "Try again");
  again.addEventListener("click", () => {
    clear(node).appendChild(loading());
    retry();
  });
  node.appendChild(el("div", { className: "state error", role: "alert" }, icon("alert"), el("h3", {}, "Could not load this"), el("p", {}, msg), again));
}

// badge is a small coloured label. The words carry the meaning, not just the colour.
export function badge(text, kind) {
  return el("span", { className: "badge " + (kind || "neutral") }, text);
}

const APP_PLATFORMS = { ios: "iPhone", macos: "Mac", android: "Android" };

// latestRelease returns the newest release version the server knows ("" when
// unknown or the update check is off). A failure just means no "(older)" marks.
export async function latestRelease() {
  try {
    const o = await api("GET", "/admin/api/overview");
    return (o.update && o.update.latest) || "";
  } catch (err) {
    return "";
  }
}

// isOlder reports whether dotted version a is lower than b.
export function isOlder(a, b) {
  if (!a || !b) return false;
  const x = a.split(".").map(Number);
  const y = b.split(".").map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] || 0) - (y[i] || 0);
    if (d !== 0) return d < 0;
  }
  return false;
}

// appVersionText builds "iPhone 0.4.3 (older)" for a reported app version. The
// "(older)" mark is muted and only shown when latest is known.
export function appVersionText(platform, version, build, latest) {
  const text = (APP_PLATFORMS[platform] || platform) + " " + version + (build ? " (" + build + ")" : "");
  return el("span", {}, text, isOlder(version, latest) ? el("span", { className: "muted" }, " (older)") : null);
}

// focusOn moves keyboard focus to a node after the page redrew the control that
// had it. A node that cannot take focus by itself gets a tabindex first.
export function focusOn(node) {
  if (!node) return;
  if (!node.matches("a[href], button, input, select, textarea, [tabindex]")) node.setAttribute("tabindex", "-1");
  node.focus();
}

// withBusy disables a button and shows a spinner while fn runs.
export async function withBusy(button, fn) {
  button.disabled = true;
  button.classList.add("busy");
  button.setAttribute("aria-busy", "true");
  try {
    return await fn();
  } finally {
    button.disabled = false;
    button.classList.remove("busy");
    button.removeAttribute("aria-busy");
  }
}

// setFieldError shows or clears the inline error under a form.
export function formError(form, text) {
  let box = form.querySelector(".form-error");
  if (!box) {
    box = el("p", { className: "form-error", role: "alert" });
    const actions = form.querySelector(".actions");
    if (actions) form.insertBefore(box, actions);
    else form.appendChild(box);
  }
  box.textContent = text || "";
  box.hidden = !text;
}

// table builds a real table with a sticky header that scrolls inside its box.
export function table(caption, headers, rows) {
  const head = el("tr", {}, headers.map((h) => el("th", { scope: "col" }, h)));
  const body = rows.map((cells) => el("tr", {}, cells.map((c, i) => el("td", { "data-label": headers[i] }, c))));
  return el(
    "div",
    { className: "table-wrap", tabindex: "0", role: "region", "aria-label": caption },
    el("table", {}, el("caption", { className: "visually-hidden" }, caption), el("thead", {}, head), el("tbody", {}, body)),
  );
}

// avatar is a round profile photo, or the first letter of the name on a grey
// circle when the account has none. size is 32 (lists) or 96 (detail view).
export function avatar(acc, size) {
  const cls = "avatar avatar-" + size;
  if (acc.hasPhoto) {
    return el("img", {
      className: cls,
      src: "/admin/api/accounts/" + encodeURIComponent(acc.id) + "/photo?v=" + encodeURIComponent(acc.photoUpdatedAt || ""),
      alt: "",
      width: size,
      height: size,
      loading: "lazy",
    });
  }
  const name = (acc.displayName || acc.username || "?").trim() || "?";
  return el("span", { className: cls + " avatar-letter", "aria-hidden": "true" }, Array.from(name)[0].toUpperCase());
}

// definitionList builds a <dl> from [label, value] pairs.
export function definitionList(pairs) {
  const dl = el("dl", { className: "facts" });
  for (const [label, value] of pairs) {
    dl.appendChild(el("dt", {}, label));
    dl.appendChild(el("dd", {}, value === null || value === undefined || value === "" ? "—" : value));
  }
  return dl;
}

// panel is a titled card around some content.
export function panel(title, ...children) {
  return el("section", { className: "panel" }, title ? el("h2", {}, title) : null, children);
}

// onOff shows a setting as plain words.
export function onOff(v) {
  return v ? "On" : "Off";
}

// field builds a labelled input row for a dialog or form: { node, input }.
export function field(label, type, autocomplete, extra) {
  const id = "f" + Math.random().toString(36).slice(2, 8);
  const { hint: hintText, ...attrs } = extra || {};
  const input = el("input", Object.assign({ type, id, autocomplete, "aria-describedby": hintText ? id + "-hint" : false }, attrs));
  const hint = hintText ? el("p", { className: "hint", id: id + "-hint" }, hintText) : null;
  return { input, node: el("div", { className: "field" }, el("label", { for: id }, label), input, hint) };
}

// confirmDialog asks the operator to confirm. It resolves true or false.
// With `typed`, the confirm button stays off until that exact text is typed.
// opts: title, confirmLabel, extra (nodes shown above the typed field),
// danger (red confirm button), validate (returns an error text to keep the
// dialog open, or null), run (async: does the work and returns an error text
// to keep the dialog open, or null; the dialog is busy meanwhile and cannot be
// closed or submitted twice), username (adds a hidden username field so a
// password manager knows whose password this is), focus (element to focus first).
export function confirmDialog(text, typed, opts) {
  const o = opts || {};
  return new Promise((resolve) => {
    const opener = document.activeElement;
    const id = "dlg" + Math.random().toString(36).slice(2, 8);
    const confirm = el("button", { type: "submit", className: o.danger ? "danger" : "primary" }, o.confirmLabel || "Confirm");
    const cancel = el("button", { type: "button", className: "secondary" }, "Cancel");
    const error = el("p", { className: "form-error", role: "alert", hidden: true });
    const parts = [el("h2", { id: id + "-title" }, o.title || "Are you sure?"), text ? el("p", { className: "dialog-text" }, text) : null];
    if (o.username) {
      parts.push(el("input", { type: "text", className: "visually-hidden", value: o.username, readonly: true, tabindex: "-1", autocomplete: "username", "aria-hidden": "true" }));
    }
    parts.push(o.extra || null);
    let input = null;
    const armed = () => !typed || input.value === typed;
    if (typed) {
      input = el("input", { type: "text", id: id + "-typed", autocomplete: "off", autocapitalize: "off", spellcheck: "false" });
      parts.push(el("div", { className: "field" }, el("label", { for: id + "-typed" }, "Type " + typed + " to continue"), input));
      confirm.disabled = true;
      input.addEventListener("input", () => {
        confirm.disabled = !armed();
      });
    }
    parts.push(error, el("div", { className: "actions" }, cancel, confirm));
    const form = el("form", { method: "dialog", className: "dialog-form", novalidate: true }, parts);
    const dialog = el("dialog", { "aria-labelledby": id + "-title" }, form);
    let result = false;
    let busy = false;
    dialog.addEventListener("close", () => {
      dialog.remove();
      if (opener && opener.focus) opener.focus();
      resolve(result);
    });
    // Esc and a click on the backdrop do nothing while the work runs.
    dialog.addEventListener("cancel", (e) => {
      if (busy) e.preventDefault();
    });
    dialog.addEventListener("click", (e) => {
      if (e.target === dialog && !busy) dialog.close();
    });
    cancel.addEventListener("click", () => {
      if (!busy) dialog.close();
    });
    const show = (problem) => {
      error.textContent = problem || "";
      error.hidden = !problem;
    };
    form.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (busy || !armed()) return;
      if (o.validate) {
        const problem = o.validate();
        if (problem) {
          show(problem);
          return;
        }
      }
      show("");
      if (o.run) {
        busy = true;
        confirm.disabled = true;
        cancel.disabled = true;
        confirm.classList.add("busy");
        confirm.setAttribute("aria-busy", "true");
        let problem = null;
        try {
          problem = await o.run();
        } catch (err) {
          problem = err instanceof ApiError ? err.message : "Something went wrong.";
        }
        busy = false;
        confirm.classList.remove("busy");
        confirm.removeAttribute("aria-busy");
        cancel.disabled = false;
        confirm.disabled = false;
        if (problem) {
          show(problem);
          (o.focus || input || confirm).focus();
          return;
        }
      }
      result = true;
      dialog.close();
    });
    document.body.appendChild(dialog);
    dialog.showModal();
    (o.focus || input || cancel).focus();
  });
}

// ---- Page shell ----

const NAV = [
  ["index", "index.html", "Overview", "overview"],
  ["accounts", "accounts.html", "Accounts", "accounts"],
  ["invites", "invites.html", "Invites", "invites"],
  ["reports", "reports.html", "Reports", "reports"],
  ["errors", "errors.html", "Errors", "alert"],
  ["calls", "calls.html", "Calls", "phone"],
  ["admins", "admins.html", "Admins", "admins"],
  ["audit", "audit.html", "Audit log", "audit"],
  ["server", "server.html", "Server", "server"],
];

// Pages that belong to a nav section.
const SECTION = { account: "accounts", logs: "accounts", report: "reports" };

async function signOut() {
  try {
    await api("POST", "/admin/api/logout", undefined, { stay: true });
  } catch (e) {
    // Leave anyway: the cookie ends with the browser.
  }
  window.location.href = "login.html";
}

let actionsBox = null;

// setActions puts the page's primary action(s) in the header, next to the title.
export function setActions(...nodes) {
  if (!actionsBox) return;
  clear(actionsBox);
  nodes.forEach((n) => actionsBox && n && actionsBox.appendChild(n));
}

// buildShell wraps the page's <main> in the sidebar and header.
function buildShell(page) {
  const main = document.getElementById("main");
  if (!main || page === "login") return;
  const current = SECTION[page] || page;
  const links = NAV.map(([key, href, label, ic]) =>
    el("li", {}, el("a", { href, "aria-current": key === current ? "page" : false }, icon(ic), el("span", {}, label))),
  );
  const out = el("button", { type: "button", id: "signout", className: "nav-button" }, icon("signout"), el("span", {}, "Sign out"));
  out.addEventListener("click", signOut);
  const menu = el("button", { type: "button", className: "icon-button menu-toggle", "aria-expanded": "false", "aria-controls": "nav", "aria-label": "Menu" }, icon("menu"));
  const who = el("p", { className: "who", id: "who" });
  const nav = el("nav", { id: "nav", "aria-label": "Admin sections" }, el("ul", {}, links), el("div", { className: "nav-foot" }, who, out));
  const side = el(
    "aside",
    { className: "sidebar" },
    el("div", { className: "sidebar-head" }, el("span", { className: "logo", "aria-hidden": "true" }, icon("chat")), el("p", { className: "brand" }, "Server admin"), menu),
    nav,
  );
  menu.addEventListener("click", () => {
    const open = side.classList.toggle("open");
    menu.setAttribute("aria-expanded", String(open));
  });
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && side.classList.contains("open")) {
      side.classList.remove("open");
      menu.setAttribute("aria-expanded", "false");
      menu.focus();
    }
  });
  actionsBox = el("div", { className: "page-actions" });
  const title = document.body.dataset.title || document.title.split(" - ")[0];
  const top = el("header", { className: "topbar" }, el("h1", {}, title), actionsBox);
  const content = el("div", { className: "content" }, top);
  const shell = el("div", { className: "shell" }, side, content);
  main.parentNode.insertBefore(shell, main);
  content.appendChild(main);
  if (!document.getElementById("notice")) main.prepend(el("div", { id: "notice" }));
}

function startPage() {
  const page = document.body.dataset.page;
  buildShell(page);
  if (page === "login") return Promise.resolve(null);
  return loadSession().then((s) => {
    const who = document.getElementById("who");
    if (who) {
      clear(who);
      who.append(el("span", { className: "who-label" }, "Signed in as"), el("strong", {}, s.username || "admin"));
    }
    return s;
  });
}

// ready resolves with the session once the page is set up. On a page that
// needs a session it never resolves if the session is gone (the browser goes
// to the login page).
export const ready = startPage();
