"use strict";

const $ = (id) => document.getElementById(id);
const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" });
const dates = new Intl.DateTimeFormat(undefined, {
  month: "short",
  day: "numeric",
  year: "numeric",
});
const sizeUnits = ["B", "KB", "MB", "GB", "TB"];
let currentPath = "";
let entries = [];
let listState = "loading";
let listRequest;
let sortKey = "name";
let sortDirection = 1;
let menuAnchor;
let dialogAction;
let toastTimer;

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function icon(name) {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("class", "icon");
  const use = document.createElementNS(svg.namespaceURI, "use");
  use.setAttribute("href", "#i-" + name);
  svg.append(use);
  return svg;
}

function button(label, className, action) {
  const node = element("button", className, label);
  node.type = "button";
  node.addEventListener("click", action);
  return node;
}

function notify(message) {
  clearTimeout(toastTimer);
  $("toast").textContent = message;
  $("toast").hidden = false;
  toastTimer = setTimeout(() => {
    $("toast").hidden = true;
  }, 3500);
}

const join = (folder, name) => (folder ? folder + "/" + name : name);
const folderURL = (path) => (path ? "#path=" + encodeURIComponent(path) : "#");
const locationLabel = (path) => ["Documents", ...path.split("/").filter(Boolean)].join(" / ");
const downloadURL = (path) => "/file/" + path.split("/").map(encodeURIComponent).join("/");

function pathFromLocation() {
  const path = new URLSearchParams(location.hash.slice(1)).get("path") || "";
  return path.split("/").some((part) => part === "." || part === ".." || part.includes("\0"))
    ? ""
    : path;
}

async function post(route, payload, controller = new AbortController()) {
  const timer = setTimeout(() => controller.abort(), 20_000);
  try {
    const response = await fetch(route, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
      signal: controller.signal,
      cache: "no-store",
    });
    if (!response.ok)
      throw Object.assign(new Error("Minip returned HTTP " + response.status + "."), {
        status: response.status,
      });
    if (route === "/files") return await response.json();
  } finally {
    clearTimeout(timer);
  }
}

function setConnection(online) {
  $("connection").classList.toggle("online", online);
  $("connection-label").textContent = online ? "Connected" : "Disconnected";
}

function renderLocation() {
  const parts = currentPath.split("/").filter(Boolean);
  const breadcrumbs = $("breadcrumbs");
  const device = element("span", "", "Device storage");
  device.prepend(icon("device"));
  breadcrumbs.replaceChildren(device);
  let parent = "";
  for (const [index, part] of parts.entries()) {
    const divider = icon("chevron");
    divider.classList.add("separator");
    const link = element("a", "", index === 0 ? "Documents" : parts[index - 1]);
    link.href = folderURL(parent);
    breadcrumbs.append(divider, link);
    parent = join(parent, part);
  }
  const title = parts.at(-1) || "Documents";
  $("folder-title").textContent = title;
  $("destination").textContent = locationLabel(currentPath);
  $("destination").title = locationLabel(currentPath);
  document.title = title + " · Minip File Transfer";
}

function showListState(title, detail = "", action = "", onClick) {
  $("file-list").replaceChildren();
  $("list-state").hidden = false;
  $("state-title").textContent = title;
  $("state-detail").textContent = detail;
  $("state-detail").hidden = !detail;
  $("state-action").textContent = action;
  $("state-action").hidden = !action;
  $("state-action").onclick = onClick || null;
}

function setListState(value) {
  listState = value;
  for (const id of ["filter", "new-item", "choose-files"]) $(id).disabled = value !== "ready";
}

async function loadFiles(background = false) {
  const path = pathFromLocation();
  const changed = path !== currentPath;
  listRequest?.abort();
  const controller = new AbortController();
  listRequest = controller;
  closeMenu();
  currentPath = path;
  if (changed) $("filter").value = "";
  renderLocation();
  if (!background || changed || listState !== "ready") {
    setListState("loading");
    $("folder-summary").textContent = "";
    showListState("Loading folder…");
  }
  try {
    const files = await post("/files", { path }, controller);
    if (listRequest !== controller) return;
    entries = files;
    setConnection(true);
    setListState("ready");
    renderFiles();
  } catch (error) {
    if (listRequest !== controller) return;
    entries = [];
    setConnection(Boolean(error.status));
    setListState("error");
    $("folder-summary").textContent = "";
    showListState(
      error.status ? "Folder unavailable" : "Couldn’t reach Minip",
      error.status
        ? "This folder may have moved or been deleted."
        : "Open the File Server screen in Minip and check your Wi-Fi connection.",
      "Try again",
      () => loadFiles(),
    );
  }
}

function sizeParts(raw) {
  return /^(\d+(?:\.\d+)?)\s*(B|KB|MB|GB|TB)$/i.exec(raw);
}

function byteSize(entry) {
  const parts = sizeParts(entry.size);
  return parts ? Number(parts[1]) * 1024 ** sizeUnits.indexOf(parts[2].toUpperCase()) : -1;
}

function formatSize(bytes) {
  if (!bytes) return "0 B";
  const index = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), sizeUnits.length - 1);
  return `${Number((bytes / 1024 ** index).toFixed(1))} ${sizeUnits[index]}`;
}

function compareFiles(a, b) {
  if (a.type !== b.type) return a.type === "folder" ? -1 : 1;
  let order = 0;
  if (sortKey === "size") order = byteSize(a) - byteSize(b);
  if (sortKey === "modified") order = a.modified.localeCompare(b.modified);
  return (order || collator.compare(a.name, b.name)) * sortDirection;
}

function fileImage(entry) {
  const folder = entry.type === "folder";
  const holder = element("span", "file-icon");
  const image = element("img");
  image.src = folder ? "/assets/folder.png" : "/assets/file.png";
  image.alt = "";
  holder.append(image);
  const match = !folder && /\.(\w{1,4})$/.exec(entry.name);
  if (match) {
    const ext = match[1].toLowerCase();
    const badge = element("span", "extension", ext.toUpperCase());
    if (["js", "ts", "css", "html", "json", "py"].includes(ext)) badge.classList.add("code");
    if (["png", "jpg", "jpeg", "gif", "svg", "webp", "mov", "mp4"].includes(ext))
      badge.classList.add("media");
    if (["zip", "gz", "rar", "7z", "tar"].includes(ext)) badge.classList.add("archive");
    holder.append(badge);
  }
  return holder;
}

function fileRow(entry) {
  const folder = entry.type === "folder";
  const path = join(currentPath, entry.name);
  const date = new Date(entry.modified.replace(" ", "T"));
  const hasDate = !Number.isNaN(date.getTime());
  const dateLabel = hasDate
    ? dates.format(date)
    : entry.modified === "unknown"
      ? "—"
      : entry.modified;
  const time = hasDate ? entry.modified.slice(11, 16) : "";
  const parts = sizeParts(entry.size);
  const sizeLabel = parts ? Number(parts[1]) + " " + parts[2] : "—";
  const row = element("tr");
  const first = element("td");
  const link = element("a", "file-link");
  link.href = folder ? folderURL(path) : downloadURL(path);
  if (!folder) {
    link.target = "_blank";
    link.rel = "noopener";
  }
  link.title = entry.name;
  const copy = element("span", "file-copy");
  copy.append(
    element("span", "file-name", entry.name),
    element("span", "file-meta", [dateLabel, time].filter(Boolean).join(" · ")),
  );
  link.append(fileImage(entry), copy);
  first.append(link);
  const modified = element("td", "date-col", dateLabel);
  modified.title = entry.modified;
  if (time) modified.append(element("span", "file-time", time));
  const actions = element("td", "action-col");
  const more = button("", "icon-button more", () => showItemMenu(more, entry));
  more.title = "Actions for " + entry.name;
  more.append(icon("more"));
  actions.append(more);
  row.append(first, modified, element("td", "size-col", sizeLabel), actions);
  return row;
}

function renderFiles() {
  if (listState !== "ready") return;
  const filter = $("filter").value.trim().toLocaleLowerCase();
  const visible = entries
    .filter((file) => file.name.toLocaleLowerCase().includes(filter))
    .sort(compareFiles);
  const folders = entries.filter((file) => file.type === "folder").length;
  const files = entries.length - folders;
  $("folder-summary").textContent = filter
    ? `${visible.length} of ${entries.length} items`
    : `${folders} ${folders === 1 ? "folder" : "folders"} · ${files} ${files === 1 ? "file" : "files"}`;
  for (const header of document.querySelectorAll("[data-sort]")) {
    header.querySelector("span").textContent =
      header.dataset.sort === sortKey ? (sortDirection === 1 ? "↑" : "↓") : "";
  }
  if (!visible.length) {
    if (filter)
      showListState("No matching files", "", "Clear filter", () => {
        $("filter").value = "";
        renderFiles();
      });
    else
      showListState("This folder is empty", "Upload files or use New to create your first item.");
    return;
  }
  $("list-state").hidden = true;
  const rows = document.createDocumentFragment();
  for (const entry of visible) rows.append(fileRow(entry));
  $("file-list").replaceChildren(rows);
}

function closeMenu() {
  $("menu").hidden = true;
  menuAnchor?.classList.remove("is-open");
  menuAnchor = null;
}

function menuAction(label, symbol, action, className = "") {
  const node = button(label, className, () => {
    closeMenu();
    action();
  });
  node.prepend(icon(symbol));
  return node;
}

function showMenu(anchor, items) {
  const alreadyOpen = menuAnchor === anchor;
  closeMenu();
  if (alreadyOpen) return;
  menuAnchor = anchor;
  anchor.classList.add("is-open");
  const menu = $("menu");
  menu.replaceChildren(...items);
  menu.hidden = false;
  const rect = anchor.getBoundingClientRect();
  const left = Math.min(rect.right - menu.offsetWidth, innerWidth - menu.offsetWidth - 8);
  const top =
    rect.bottom + 5 + menu.offsetHeight <= innerHeight
      ? rect.bottom + 5
      : rect.top - menu.offsetHeight - 5;
  menu.style.left = Math.max(8, left) + "px";
  menu.style.top = Math.max(8, top) + "px";
}

function showItemMenu(anchor, entry) {
  const items = [];
  if (entry.type === "file") {
    const download = element("a", "", "Download");
    download.href = downloadURL(join(currentPath, entry.name));
    download.download = entry.name;
    download.prepend(icon("download"));
    download.addEventListener("click", closeMenu);
    items.push(download);
  }
  items.push(
    menuAction("Rename", "pencil", () => openDialog("rename", entry)),
    menuAction("Delete", "trash", () => openDialog("delete", entry), "destructive"),
  );
  showMenu(anchor, items);
}

function openDialog(action, entry) {
  const removing = action === "delete";
  const renaming = action === "rename";
  dialogAction = { action, entry, path: currentPath };
  $("dialog-title").textContent = removing
    ? `Delete ${entry.type}?`
    : renaming
      ? `Rename ${entry.type}`
      : `New ${action}`;
  $("dialog-message").textContent = removing ? `“${entry.name}” will be permanently deleted.` : "";
  $("dialog-message").hidden = !removing;
  $("name-field").hidden = removing;
  $("item-name").value = renaming ? entry.name : "";
  $("dialog-error").hidden = true;
  $("dialog-confirm").textContent = removing ? "Delete" : renaming ? "Rename" : "Create";
  $("dialog-confirm").className = removing ? "button danger-button" : "button primary";
  $("item-dialog").showModal();
  if (!removing) {
    $("item-name").focus();
    $("item-name").select();
  }
}

function validateName(name, creating) {
  if (!name) return "Enter a name.";
  if (name === "." || name === ".." || /[\/\u0000-\u001f]/.test(name))
    return "Enter a name without path separators or control characters.";
  if (creating && /[`!@#$%^&*()+=[\]{};':"\\|,<>?~]/.test(name))
    return "The name cannot contain special characters.";
  return "";
}

$("item-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  if ($("dialog-confirm").disabled) return;
  const { action, entry, path } = dialogAction;
  const name = $("item-name").value.trim();
  const creating = action === "file" || action === "folder";
  if (action === "rename" && name === entry.name) {
    $("item-dialog").close();
    return;
  }
  if (action !== "delete") {
    const message = validateName(name, creating);
    if (message) {
      $("dialog-error").textContent = message;
      $("dialog-error").hidden = false;
      return;
    }
  }
  $("dialog-confirm").disabled = true;
  $("dialog-cancel").disabled = true;
  $("dialog-error").hidden = true;
  try {
    if (creating) await post("/create", { path, file: name, type: action });
    else if (action === "rename") await post("/rename", { path, file: entry.name, rename: name });
    else await post("/delete", { path, file: entry.name });
    $("item-dialog").close();
    notify(
      creating
        ? `Created “${name}”`
        : action === "rename"
          ? `Renamed to “${name}”`
          : `Deleted “${entry.name}”`,
    );
    if (path === currentPath) loadFiles(true);
  } catch (error) {
    setConnection(Boolean(error.status));
    let message = "Couldn’t reach Minip. Check your connection and try again.";
    if (error.status) {
      const duplicate =
        action !== "delete" && path === currentPath && entries.some((item) => item.name === name);
      message = duplicate
        ? "An item with this name already exists."
        : "The change could not be saved. Refresh the folder and try again.";
    }
    $("dialog-error").textContent = message;
    $("dialog-error").hidden = false;
  } finally {
    $("dialog-confirm").disabled = false;
    $("dialog-cancel").disabled = false;
  }
});

$("new-item").addEventListener("click", () =>
  showMenu($("new-item"), [
    menuAction("New file", "file", () => openDialog("file")),
    menuAction("New folder", "folder", () => openDialog("folder")),
  ]),
);
$("dialog-cancel").addEventListener("click", () => $("item-dialog").close());
$("item-dialog").addEventListener("cancel", (event) => {
  if ($("dialog-confirm").disabled) event.preventDefault();
});
document.addEventListener("click", (event) => {
  if (menuAnchor && !menuAnchor.contains(event.target) && !$("menu").contains(event.target))
    closeMenu();
});
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape") closeMenu();
});
window.addEventListener("resize", closeMenu);
window.addEventListener("scroll", closeMenu);
$("filter").addEventListener("input", renderFiles);
$("refresh").addEventListener("click", () => loadFiles());
for (const header of document.querySelectorAll("[data-sort]")) {
  header.addEventListener("click", () => {
    sortDirection = header.dataset.sort === sortKey ? -sortDirection : 1;
    sortKey = header.dataset.sort;
    renderFiles();
  });
}
window.addEventListener("hashchange", () => loadFiles());
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) loadFiles(true);
});

const jobs = [];
let pumping = false;
let activeUpload;

function enqueue(files) {
  if (listState !== "ready") return;
  for (const file of files) {
    const job = { file, name: file.name, size: file.size, path: currentPath };
    job.row = element("li", "job");
    job.detail = element("p", "job-detail");
    job.actions = element("div", "job-actions");
    job.progress = element("progress");
    job.progress.max = file.size || 1;
    const line = element("div", "job-line");
    line.append(element("span", "job-name", file.name), job.actions);
    job.row.append(
      line,
      job.detail,
      job.progress,
      element("p", "job-path", locationLabel(job.path)),
    );
    jobs.push(job);
    $("jobs").append(job.row);
    updateJob(job, "queued");
  }
  updateQueueSummary();
  pumpUploads();
}

function updateQueueSummary() {
  const done = jobs.filter((job) => job.status === "done").length;
  const paused = jobs.some((job) => job.status === "failed");
  $("queue-summary").hidden = jobs.length < 2;
  $("queue-summary").textContent =
    `${paused ? "Queue paused · " : ""}${done} of ${jobs.length} uploaded`;
  $("clear-transfers").hidden = !done && !jobs.some((job) => job.status === "canceled");
  $("transfers").hidden = jobs.length === 0;
}

function updateJob(job, status, message) {
  job.status = status;
  job.row.dataset.status = status;
  job.actions.replaceChildren();
  if (status === "failed") {
    job.actions.append(
      button("Retry", "text-button", () => {
        updateJob(job, "queued");
        pumpUploads();
      }),
    );
  }
  if (["queued", "uploading", "failed"].includes(status)) {
    job.actions.append(
      button("Cancel", "text-button", () => {
        if (job.status === "uploading") activeUpload?.abort();
        else {
          updateJob(job, "canceled");
          pumpUploads();
        }
      }),
    );
  }
  if (status === "done" || status === "canceled") job.file = null;
  const labels = {
    queued: "Queued",
    uploading: "Uploading…",
    saving: "Waiting for Minip to save…",
    done: "Uploaded",
    canceled: "Canceled",
  };
  job.detail.textContent = message || labels[status];
  job.progress.hidden = status !== "uploading" && status !== "saving";
  if (status === "saving") job.progress.value = job.progress.max;
  if (status === "uploading") job.progress.value = 0;
  if (status !== "queued") updateQueueSummary();
}

async function pumpUploads() {
  if (pumping) return;
  pumping = true;
  try {
    while (true) {
      const job = jobs.find((item) => item.status === "queued" || item.status === "failed");
      if (!job || job.status === "failed") break;
      updateJob(job, "uploading");
      try {
        await sendUpload(job);
        updateJob(job, "done");
      } catch (error) {
        if (error.name === "AbortError") updateJob(job, "canceled");
        else updateJob(job, "failed", error.message);
      } finally {
        activeUpload = null;
      }
      if (job.path === currentPath && job.status !== "failed") loadFiles(true);
    }
  } finally {
    pumping = false;
  }
}

function sendUpload(job) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    activeUpload = xhr;
    xhr.open(
      "POST",
      `/upload?dir=${encodeURIComponent(job.path)}&filename=${encodeURIComponent(job.name)}&size=${job.size}`,
    );
    xhr.setRequestHeader("Content-Type", "application/octet-stream");
    xhr.timeout = 60 * 60 * 1000;
    let idleTimer;
    let stalled = false;
    function watchProgress() {
      clearTimeout(idleTimer);
      idleTimer = setTimeout(() => {
        stalled = true;
        xhr.abort();
      }, 30_000);
    }
    xhr.upload.onprogress = (event) => {
      watchProgress();
      job.progress.value = event.loaded;
      const percent = job.size ? Math.round((event.loaded * 100) / job.size) : 0;
      job.detail.textContent = `${percent}% · ${formatSize(event.loaded)} / ${formatSize(job.size)}`;
    };
    xhr.upload.onload = () => {
      clearTimeout(idleTimer);
      updateJob(job, "saving");
    };
    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) resolve();
      else if (xhr.status === 507) reject(new Error("There is not enough space on the device."));
      else reject(new Error(`Minip could not save the file (HTTP ${xhr.status}).`));
    };
    xhr.onerror = () => {
      setConnection(false);
      reject(new Error("Connection lost. Check that the file server is still running."));
    };
    xhr.ontimeout = () => reject(new Error("The upload timed out."));
    xhr.onabort = () =>
      reject(
        stalled
          ? new Error("No upload progress for 30 seconds. Check your connection and retry.")
          : new DOMException("Upload canceled", "AbortError"),
      );
    xhr.onloadend = () => clearTimeout(idleTimer);
    xhr.send(job.file);
    if (job.size > 0) watchProgress();
  });
}

$("choose-files").addEventListener("click", () => $("file-input").click());
$("file-input").addEventListener("change", (event) => {
  enqueue(event.target.files);
  event.target.value = "";
});
$("clear-transfers").addEventListener("click", () => {
  for (let i = jobs.length - 1; i >= 0; i--) {
    if (jobs[i].status !== "done" && jobs[i].status !== "canceled") continue;
    jobs[i].row.remove();
    jobs.splice(i, 1);
  }
  updateQueueSummary();
});

const uploadCard = document.querySelector(".upload-card");
let dragDepth = 0;
document.addEventListener("dragenter", (event) => {
  if (!event.dataTransfer.types.includes("Files")) return;
  event.preventDefault();
  if (++dragDepth === 1 && listState === "ready") uploadCard.classList.add("dragging");
});
document.addEventListener("dragover", (event) => {
  if (event.dataTransfer.types.includes("Files")) event.preventDefault();
});
document.addEventListener("dragleave", () => {
  dragDepth = Math.max(0, dragDepth - 1);
  if (!dragDepth) uploadCard.classList.remove("dragging");
});
document.addEventListener("drop", (event) => {
  if (!event.dataTransfer.types.includes("Files")) return;
  event.preventDefault();
  dragDepth = 0;
  uploadCard.classList.remove("dragging");
  if (listState !== "ready") {
    notify("Open a folder before uploading.");
    return;
  }
  if ([...event.dataTransfer.items].some((item) => item.webkitGetAsEntry?.()?.isDirectory)) {
    notify("Choose individual files to upload.");
    return;
  }
  enqueue(event.dataTransfer.files);
});
window.addEventListener("beforeunload", (event) => {
  if (jobs.some((job) => ["uploading", "saving", "queued"].includes(job.status))) {
    event.preventDefault();
    event.returnValue = "";
  }
});

loadFiles();
