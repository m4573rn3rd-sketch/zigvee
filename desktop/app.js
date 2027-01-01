// Zigvee desktop UI (Windows / Linux). Talks only to the local `zigvee --gui` backend at /desktop-api/*.
"use strict";

const $ = (id) => document.getElementById(id);
const state = {
  settings: {},
  info: {},
  models: [],
  modelLabels: {},
  providers: [],        // [{ id, kind: local|api|mcp|agy, name, ready, hasKey, model }]
  providerId: "",
  providerOK: false,
  mcpServers: [],
  agy: { found: false },
  claudeCli: { found: false },
  folders: [],
  filterFolder: "all",  // "all" | "unfiled" | folder id
  filterTags: new Set(),
  pendingImages: [],
  pendingFiles: [],     // [{ name, text }]
  pictureMode: false,
  approvedTools: new Set(), // "Always allow" for this window
  noTools: new Set(),   // "provider|model" that refused tools
  workspace: { collapsed: [] },
  bodyMatches: null,    // ids of chats whose text matches the search
  conversations: [],
  current: null,        // { id, title, model, createdAt, updatedAt, messages: [...] }
  streaming: null,      // AbortController while a reply is being generated
  search: "",
  sdCli: {},
  music: {},
  usageScope: "session",
  usage: { session: emptyLedger(), allTime: emptyLedger() },
  memoryTopic: "memory",
};

// ---------- backend ----------
async function api(path, options = {}) {
  const headers = { "X-Zigvee-Desktop": "1", ...(options.headers || {}) };
  let body = options.body;
  if (body !== undefined && typeof body !== "string" && !(body instanceof Blob)) {
    body = JSON.stringify(body);
    headers["Content-Type"] = "application/json";
  }
  if (options.key) headers["X-Zigvee-Key"] = sessionKey();
  const response = await fetch("/desktop-api/" + path, { ...options, headers, body });
  if (options.raw) return response;
  let data = {};
  try { data = await response.json(); } catch { /* empty body */ }
  if (!response.ok) throw new Error(data.error || `Request failed (HTTP ${response.status})`);
  return data;
}

let settingsTimer = null;
function saveSettings(patch, immediate = false) {
  Object.assign(state.settings, patch);
  const send = () => api("settings", { method: "PUT", body: patch }).catch(() => {});
  if (immediate) return send();
  clearTimeout(settingsTimer);
  settingsTimer = setTimeout(send, 350);
}

// ---------- safe markdown ----------
function esc(text) {
  return text.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}
function inlineMd(text) {
  const codes = [];
  let out = esc(text).replace(/`([^`\n]+)`/g, (_, code) => { codes.push(code); return `\u0000${codes.length - 1}\u0000`; });
  out = out
    .replace(/\*\*([^*\n]+)\*\*/g, "<strong>$1</strong>")
    .replace(/(^|[\s(])\*([^*\s][^*\n]*)\*/g, "$1<em>$2</em>")
    .replace(/(^|[\s(])_([^_\s][^_\n]*)_(?=[\s).,!?]|$)/g, "$1<em>$2</em>")
    .replace(/~~([^~\n]+)~~/g, "<del>$1</del>")
    .replace(/\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)/g, '<a href="$2" target="_blank" rel="noopener noreferrer">$1</a>');
  return out.replace(/\u0000(\d+)\u0000/g, (_, i) => `<code>${codes[Number(i)]}</code>`);
}
function renderMarkdown(source) {
  const lines = source.replace(/\r\n?/g, "\n").split("\n");
  const html = [];
  let paragraph = [];
  let list = null; // { type, items }
  const flushParagraph = () => { if (paragraph.length) { html.push(`<p>${inlineMd(paragraph.join("\n")).replace(/\n/g, "<br>")}</p>`); paragraph = []; } };
  const flushList = () => { if (list) { html.push(`<${list.type}>${list.items.map((i) => `<li>${inlineMd(i)}</li>`).join("")}</${list.type}>`); list = null; } };
  const flush = () => { flushParagraph(); flushList(); };

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const fence = line.match(/^\s*```\s*([\w+#.-]*)\s*$/);
    if (fence) {
      flush();
      const code = [];
      i++;
      while (i < lines.length && !/^\s*```\s*$/.test(lines[i])) { code.push(lines[i]); i++; }
      const lang = fence[1] ? `<span class="lang">${esc(fence[1])}</span>` : "";
      html.push(`<pre>${lang}<code>${esc(code.join("\n"))}</code></pre>`);
      continue;
    }
    if (/^\s*\|.*\|\s*$/.test(line) && i + 1 < lines.length && /^\s*\|?[\s:|-]+\|\s*$/.test(lines[i + 1]) && lines[i + 1].includes("-")) {
      flush();
      const cells = (row) => row.trim().replace(/^\||\|$/g, "").split("|").map((c) => c.trim());
      const head = cells(line);
      i += 2;
      const rows = [];
      while (i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i])) { rows.push(cells(lines[i])); i++; }
      i--;
      html.push(`<table><thead><tr>${head.map((c) => `<th>${inlineMd(c)}</th>`).join("")}</tr></thead><tbody>${rows.map((r) => `<tr>${r.map((c) => `<td>${inlineMd(c)}</td>`).join("")}</tr>`).join("")}</tbody></table>`);
      continue;
    }
    const heading = line.match(/^(#{1,6})\s+(.*)$/);
    if (heading) { flush(); const level = Math.min(5, heading[1].length + 2); html.push(`<h${level}>${inlineMd(heading[2])}</h${level}>`); continue; }
    if (/^\s*([-*_])\s*\1\s*\1[\s\1]*$/.test(line)) { flush(); html.push("<hr>"); continue; }
    const quote = line.match(/^\s*>\s?(.*)$/);
    if (quote) { flush(); html.push(`<blockquote>${inlineMd(quote[1])}</blockquote>`); continue; }
    const bullet = line.match(/^\s*[-*+]\s+(.*)$/);
    const numbered = line.match(/^\s*\d+[.)]\s+(.*)$/);
    if (bullet || numbered) {
      flushParagraph();
      const type = bullet ? "ul" : "ol";
      if (!list || list.type !== type) { flushList(); list = { type, items: [] }; }
      list.items.push((bullet || numbered)[1]);
      continue;
    }
    if (!line.trim()) { flush(); continue; }
    if (list && /^\s{2,}\S/.test(line)) { list.items[list.items.length - 1] += " " + line.trim(); continue; }
    flushList();
    paragraph.push(line);
  }
  flush();
  return html.join("");
}

// Models that inline their reasoning as <think>…</think> get it split out here.
function splitThinking(raw) {
  const open = raw.indexOf("<think>");
  if (open === -1 || raw.slice(0, open).trim()) return { thinking: "", content: raw };
  const close = raw.indexOf("</think>", open);
  if (close === -1) return { thinking: raw.slice(open + 7), content: "" };
  return { thinking: raw.slice(open + 7, close), content: raw.slice(close + 8).replace(/^\s+/, "") };
}

// ---------- helpers ----------
function uuid() {
  return crypto.randomUUID ? crypto.randomUUID() : "c-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2, 10);
}
function timeLabel(ms) {
  if (!ms) return "";
  const date = new Date(ms);
  const sameDay = date.toDateString() === new Date().toDateString();
  return sameDay ? date.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" }) : date.toLocaleDateString([], { month: "short", day: "numeric" });
}
function fmtInt(n) { return Number(n || 0).toLocaleString(); }
function hostLabel(url) { try { return new URL(url).host; } catch { return url || "not configured"; } }

// ---------- sidebar ----------
function sortedConversations(list) {
  const order = state.settings.sortOrder || "newest";
  const by = {
    newest: (a, b) => b.updatedAt - a.updatedAt,
    oldest: (a, b) => a.updatedAt - b.updatedAt,
    titleAZ: (a, b) => (a.title || "").localeCompare(b.title || ""),
    titleZA: (a, b) => (b.title || "").localeCompare(a.title || ""),
    mostMessages: (a, b) => b.messageCount - a.messageCount || b.updatedAt - a.updatedAt,
  }[order] || ((a, b) => b.updatedAt - a.updatedAt);
  return [...list].sort((a, b) => (b.pinned ? 1 : 0) - (a.pinned ? 1 : 0) || by(a, b));
}
function matchesFilters(convo) {
  if (!!convo.archived !== (state.filterFolder === "archived")) return false;
  const inFolder = !!folderById(convo.folderId);
  if (state.filterFolder === "unfiled" && inFolder) return false;
  if (!["all", "unfiled", "archived"].includes(state.filterFolder) && convo.folderId !== state.filterFolder) return false;
  const tags = (convo.tags || []).map((t) => t.toLowerCase());
  for (const wanted of state.filterTags) if (!tags.includes(wanted.toLowerCase())) return false;
  const needle = state.search.trim().toLowerCase();
  if (!needle) return true;
  if (state.bodyMatches && state.bodyMatches.has(convo.id)) return true;
  if (needle.startsWith("#")) return tags.some((t) => t.startsWith(needle.slice(1)));
  return (convo.title || "").toLowerCase().includes(needle) || (convo.model || "").toLowerCase().includes(needle) || tags.some((t) => t.includes(needle));
}
function renderChatList() {
  const list = $("chatList");
  list.textContent = "";
  const visible = sortedConversations(state.conversations.filter(matchesFilters));
  const filtered = state.search.trim() || state.filterTags.size || state.filterFolder !== "all";
  if (!visible.length) {
    const empty = document.createElement("div");
    empty.className = "list-empty";
    empty.textContent = filtered ? "No chats match the current search or filters." : "No chats yet. Start one below.";
    list.appendChild(empty);
  }
  const grouped = !filtered && state.folders.length;
  if (grouped) {
    for (const folder of [...state.folders, null]) {
      const chats = visible.filter((c) => (folder ? c.folderId === folder.id : !folderById(c.folderId)));
      if (!folder && !chats.length) continue;
      const open = folderHeader(list, folder, chats.length);
      if (open) chats.forEach((convo) => list.appendChild(chatItem(convo)));
    }
  } else visible.forEach((convo) => list.appendChild(chatItem(convo)));
  const total = state.conversations.filter((c) => !c.archived).length;
  $("chatCount").textContent = state.filterFolder === "archived" ? `${visible.length} archived` : filtered ? `${visible.length} of ${total} chats` : `${total} chat${total === 1 ? "" : "s"}`;
}
function chatItem(convo) {
    const item = document.createElement("div");
    item.className = "chat-item" + (state.current && state.current.id === convo.id ? " active" : "");
    item.tabIndex = 0;
    item.setAttribute("role", "button");
    const folder = folderById(convo.folderId);
    if (folder && folder.colorHex) item.style.borderLeftColor = folder.colorHex;
    item.innerHTML = `
      <div class="top"><span class="pin" hidden>★</span><span class="title"></span><span class="time"></span></div>
      <div class="meta"><span class="model"></span><span class="count"></span></div>
      <div class="tags"></div>
      <div class="item-actions"><button data-act="pin"></button><button data-act="tag">Tag</button><button data-act="rename">Rename</button><button data-act="archive"></button><button data-act="delete">Delete</button></div>`;
    item.querySelector(".pin").hidden = !convo.pinned;
    item.querySelector(".title").textContent = convo.title || "New chat";
    item.querySelector(".time").textContent = timeLabel(convo.updatedAt);
    item.querySelector(".model").textContent = (folder ? `${folderIcon(folder)} ${folder.name} · ` : "") + (convo.model || "");
    item.querySelector(".count").textContent = `${convo.messageCount || 0} msg`;
    item.querySelector('[data-act="pin"]').textContent = convo.pinned ? "Unpin" : "Pin";
    item.querySelector('[data-act="archive"]').textContent = convo.archived ? "Unarchive" : "Archive";
    for (const tag of convo.tags || []) item.querySelector(".tags").appendChild(tagChip(tag));
    item.addEventListener("click", (event) => {
      const act = event.target.dataset && event.target.dataset.act;
      if (act === "delete") return confirmDelete(event.target, convo);
      if (act === "rename") return beginRename(item, convo);
      if (act === "pin") return patchConversation(convo.id, (c) => { c.pinned = !c.pinned; });
      if (act === "archive") return patchConversation(convo.id, (c) => { if (c.archived) delete c.archived; else c.archived = true; });
      if (act === "tag") return addTagsTo(convo.id, convo.tags);
      if (event.target.classList.contains("rename")) return;
      openConversation(convo.id);
    });
    item.addEventListener("keydown", (event) => { if (event.key === "Enter" && event.target === item) openConversation(convo.id); });
    return item;
}
function confirmDelete(button, convo) {
  if (!button.classList.contains("confirm")) {
    button.classList.add("confirm");
    button.textContent = "Really delete?";
    setTimeout(() => { button.classList.remove("confirm"); button.textContent = "Delete"; }, 3000);
    return;
  }
  api("conversations/" + convo.id, { method: "DELETE" }).then(async () => {
    if (state.current && state.current.id === convo.id) newChat();
    await loadConversations();
  }).catch((error) => showBanner(error.message));
}
function beginRename(item, convo) {
  const title = item.querySelector(".title");
  const input = document.createElement("input");
  input.type = "text";
  input.className = "rename";
  input.value = convo.title || "";
  title.replaceWith(input);
  input.focus();
  input.select();
  let done = false;
  const finish = async (commit) => {
    if (done) return;
    done = true;
    const name = input.value.trim();
    if (commit && name && name !== convo.title) {
      try {
        const full = state.current && state.current.id === convo.id ? state.current : (await api("conversations/" + convo.id)).conversation;
        full.title = name;
        full.titleLocked = true;
        await api("conversations/" + convo.id, { method: "PUT", body: full });
      } catch (error) { showBanner(error.message); }
    }
    await loadConversations();
  };
  input.addEventListener("keydown", (event) => {
    if (event.key === "Enter") finish(true);
    if (event.key === "Escape") finish(false);
    event.stopPropagation();
  });
  input.addEventListener("blur", () => finish(true));
}
async function loadConversations() {
  try {
    state.conversations = (await api("conversations")).conversations || [];
  } catch (error) { showBanner(error.message); }
  renderFilters();
  renderChatList();
}

// ---------- conversation ----------
function newChat(folderId) {
  if (state.streaming) return;
  state.current = { id: uuid(), title: "New chat", provider: state.providerId, model: currentModel(), createdAt: Date.now(), updatedAt: Date.now(), tags: [], messages: [] };
  const folder = folderById(folderId) || folderById(state.filterFolder);
  if (folder) state.current.folderId = folder.id;
  state.pendingImages = [];
  state.pendingFiles = [];
  renderAttachments();
  renderChatMeta();
  renderMessages();
  renderChatList();
  api("greeting").then((data) => { if (data.greeting !== state.info.greeting) { state.info.greeting = data.greeting; if (!state.current.messages.length) renderMessages(); } }).catch(() => {});
  $("composerInput").focus();
}
async function openConversation(id) {
  if (state.streaming) return;
  try {
    const convo = (await api("conversations/" + id)).conversation;
    convo.messages = Array.isArray(convo.messages) ? convo.messages : [];
    convo.tags = Array.isArray(convo.tags) ? convo.tags : [];
    state.current = convo;
    const wanted = convo.provider || "local";
    if (wanted !== state.providerId && provider(wanted)) await setProvider(wanted, { remember: false });
    if (wanted === state.providerId) selectModelValue(convo.model);
    updateActiveModel();
    renderChatMeta();
    renderMessages();
    renderChatList();
    saveWorkspace();
  } catch (error) { showBanner(error.message); }
}
async function persistCurrent(convo = state.current, quiet = false) {
  if (!convo || !convo.messages.length) return;
  convo.updatedAt = Date.now();
  try {
    await api("conversations/" + convo.id, { method: "PUT", body: convo });
    if (!quiet) { await loadConversations(); saveWorkspace(); }
  } catch (error) { showBanner("Could not save this chat: " + error.message); }
}

// A view is one message list on screen: the main chat, or the sub-conversation window.
const mainView = { box: () => $("messages"), list: () => (state.current ? state.current.messages : []) };

function toolMessageElement(message) {
  const el = document.createElement("div");
  el.className = "msg tool";
  const details = document.createElement("details");
  const summary = document.createElement("summary");
  const name = document.createElement("strong");
  name.textContent = message.name;
  const line = document.createElement("span");
  line.className = "dim";
  line.textContent = ` ${message.content || ""}`;
  const status = document.createElement("span");
  status.className = "pill";
  status.textContent = message.status || "";
  summary.append(name, line, status);
  const body = document.createElement("pre");
  body.textContent = `${message.preview || ""}\n\n${message.output || ""}`.trim();
  details.append(summary, body);
  el.appendChild(details);
  if (message.imageId) el.appendChild(libraryImage(message.imageId));
  return el;
}
function footButton(foot, label, title, action) {
  const button = document.createElement("button");
  button.textContent = label;
  button.title = title;
  button.addEventListener("click", () => action(button));
  foot.appendChild(button);
  return button;
}
function messageElement(message, view = mainView) {
  if (message.role === "tool") return toolMessageElement(message);
  const el = document.createElement("div");
  if (message.role === "user") {
    el.className = "msg user";
    if (Array.isArray(message.images) && message.images.length) {
      const strip = document.createElement("div");
      strip.className = "msg-images";
      for (const image of message.images) {
        const img = document.createElement("img");
        img.src = `data:${image.mime};base64,${image.base64}`;
        img.alt = image.name || "Attached image";
        strip.appendChild(img);
      }
      el.appendChild(strip);
    }
    for (const file of message.files || []) {
      const chip = document.createElement("span");
      chip.className = "file-chip";
      chip.textContent = `${file.name} · ${fmtInt(file.text.length)} characters`;
      el.appendChild(chip);
    }
    el.appendChild(document.createTextNode(message.content || ""));
    return el;
  }
  el.className = "msg assistant" + (message.error ? " error" : "");
  const parts = message.thinking ? { thinking: message.thinking, content: message.content || "" } : splitThinking(message.content || "");
  const showsThinking = parts.thinking.trim() && state.settings.showThinking !== false;
  if (!message.pending && !message.error && !message.imageId && !parts.content.trim() && !showsThinking && message.toolCalls) { el.hidden = true; return el; }
  if (message.modelLabel) {
    const label = document.createElement("div");
    label.className = "msg-label";
    label.textContent = message.modelLabel;
    el.appendChild(label);
  }
  if (showsThinking) {
    const details = document.createElement("details");
    details.className = "thinking";
    details.open = !!message.pending && !parts.content;
    details.innerHTML = `<summary>Thinking</summary><div class="think-body"></div>`;
    details.querySelector(".think-body").textContent = parts.thinking.trim();
    el.appendChild(details);
  }
  const body = document.createElement("div");
  body.className = "md" + (message.pending ? " cursor" : "");
  if (message.error) body.textContent = message.error;
  else body.innerHTML = renderMarkdown(parts.content);
  el.appendChild(body);
  if (message.imageId) el.appendChild(libraryImage(message.imageId));

  if (!message.error && ((message.sources || []).length || message.note)) el.appendChild(sourcesElement(message));
  if (!message.pending) {
    const foot = document.createElement("div");
    foot.className = "foot";
    const stats = document.createElement("span");
    stats.className = "stats";
    stats.textContent = message.stats || (message.stopped ? "[stopped]" : "");
    foot.appendChild(stats);
    if (!message.error && parts.content.trim()) {
      if (view === mainView) {
        const count = (message.subMessages || []).filter((m) => m.role === "user").length;
        footButton(foot, count ? `Sub-chat (${count})` : "Sub-chat", "Discuss this reply on its own (or double-click it)", () => openSubchat(message));
        el.addEventListener("dblclick", (event) => { if (!event.target.closest("button, summary, a, pre")) openSubchat(message); });
      }
      footButton(foot, "Read aloud", "Speak this reply", () => voice.speak(parts.content));
      footButton(foot, "Copy", "Copy this reply", async (copy) => {
        await navigator.clipboard.writeText(parts.content);
        copy.textContent = "Copied";
        setTimeout(() => { copy.textContent = "Copy"; }, 1200);
      });
    }
    el.appendChild(foot);
  }
  return el;
}
function renderMessages() {
  const box = $("messages");
  box.textContent = "";
  const messages = state.current ? state.current.messages : [];
  if (!messages.length) {
    const empty = document.createElement("div");
    empty.className = "empty";
    empty.innerHTML = `<img src="logo.svg" alt=""><h2></h2><div></div>`;
    empty.querySelector("h2").textContent = state.info.greeting || "Zigvee";
    empty.lastElementChild.textContent = state.models.length
      ? (state.providerId === "local"
        ? `Chat privately with ${currentModel() || "a local model"}. Your conversations and Markdown memory stay on this PC.${state.settings.webMode === "off" ? "" : " When a question needs the internet, only that question is sent to a search service."}`
        : `Chat with ${state.modelLabels[currentModel()] || currentModel()} via ${(provider() || {}).name || "your provider"}. Conversations are saved on this PC.`)
      : "Pick a model provider above, or connect one in Settings, to start chatting.";
    box.appendChild(empty);
    return;
  }
  for (const message of messages) box.appendChild(messageElement(message));
  box.scrollTop = box.scrollHeight;
}
const frames = new Map();
function refreshLastMessage(view = mainView) {
  if (frames.has(view)) return;
  frames.set(view, requestAnimationFrame(() => {
    frames.delete(view);
    const box = view.box();
    const messages = view.list();
    if (!box || !messages.length) return;
    const nearBottom = box.scrollHeight - box.scrollTop - box.clientHeight < 140;
    const wasOpen = box.lastElementChild && box.lastElementChild.querySelector("details.thinking");
    const keepOpen = wasOpen ? wasOpen.open : null;
    const last = messages[messages.length - 1];
    const fresh = messageElement(last, view);
    const details = fresh.querySelector("details.thinking");
    if (details && keepOpen !== null && last.pending) details.open = keepOpen || details.open;
    if (box.lastElementChild) box.lastElementChild.replaceWith(fresh); else box.appendChild(fresh);
    if (nearBottom) box.scrollTop = box.scrollHeight;
  }));
}

// ---------- chat streaming ----------
function currentModel() {
  const value = $("modelSelect").value;
  return value === "__custom__" || value === "__download__" ? "" : value;
}

async function send() {
  const input = $("composerInput");
  const text = input.value.trim();
  const images = state.pendingImages;
  const files = state.pendingFiles;
  if (state.streaming || (!text && !images.length && !files.length)) return;
  if (state.pictureMode) return sendPicture(text);
  if (!currentModel()) { showBanner("No model selected. Pick a provider and model at the top of the chat."); return; }
  if (!state.current) newChat();
  const convo = state.current;
  if (convo.provider !== state.providerId) { delete convo.agyConversationId; delete convo.claudeSessionId; }
  convo.provider = state.providerId;
  convo.model = currentModel();
  const userMessage = { role: "user", content: text };
  if (images.length) userMessage.images = images;
  if (files.length) userMessage.files = files;
  convo.messages.push(userMessage);
  state.pendingImages = [];
  state.pendingFiles = [];
  renderAttachments();
  titleFrom(convo, text || (files.length ? files[0].name : "Image chat"));
  input.value = "";
  autoGrow();
  renderMessages();
  const first = convo.messages.length === 1;
  const reply = await runTurn({ convo, list: convo.messages, session: convo, view: mainView });
  // First turn failed outright: keep it on screen but do not save an empty chat.
  if (first && reply.error && convo.messages.length === 2) return;
  await persistCurrent(convo);
  renderChatMeta();
}
function titleFrom(convo, text) {
  if (!convo.titleLocked && convo.messages.filter((m) => m.role === "user").length === 1) convo.title = text.replace(/\s+/g, " ").slice(0, 60);
}

const NO_TOOL_SUPPORT = /(not|n't) support.{0,40}(tool|function)|tools?\b.{0,60}(not supported|unsupported|requires? --jinja)/i;

/// One user turn: streams the reply, runs approved tools and repeats until the model answers in plain text.
/// `list` receives the messages, `session` keeps CLI agent ids, `focus` anchors a sub-conversation to one reply.
async function runTurn({ convo, list, session, view, focus, before = [] }) {
  const controller = new AbortController();
  setStreaming(controller);
  const past = outgoingMessages([...before, ...list], convo.provider);
  const turn = [];             // raw assistant tool calls and tool results of this turn
  const modelKey = convo.provider + "|" + convo.model;
  const canUseTools = state.settings.toolsEnabled !== false && !["agy", "cli"].includes((provider(convo.provider) || {}).kind);
  let useTools = canUseTools && !state.noTools.has(modelKey);
  let lastSignature = "", memoryRounds = 0, errorRounds = 0;
  let reply = null;
  let label;
  for (let round = 1; ; round++) {
    reply = { role: "assistant", content: "", thinking: "", pending: true, modelLabel: label };
    list.push(reply);
    if (view.box()) view.box().appendChild(messageElement(reply, view));
    const calls = await streamReply({ convo, session, reply, view, controller, focus, useTools,
      messages: useTools || !turn.length ? [...past, ...turn] : [...past, { role: "user", content: plainResults(turn) }] });
    if (reply.unsupportedTools) { // this model cannot take tools: ask again without them and remember that
      const used = reply.usedModel || convo.model;
      state.noTools.add(convo.provider + "|" + used);
      useTools = false;
      label = `${used} cannot use tools, so it only answers in text: it did not run commands or change files.`;
      list.pop();
      if (view.box() && view.box().lastElementChild) view.box().lastElementChild.remove();
      continue;
    }
    if (!calls.length || reply.error || reply.stopped) break;
    reply.toolCalls = calls.map((call) => ({ name: call.function.name, arguments: call.function.arguments }));
    turn.push({ role: "assistant", content: splitThinking(reply.content).content, tool_calls: calls });
    refreshLastMessage(view);

    const signature = JSON.stringify(reply.toolCalls);
    let failures = 0;
    for (const call of calls) {
      const message = await runToolCall(call, controller);
      if (message.isError) failures++;
      list.push(message);
      turn.push({ role: "tool", tool_call_id: call.id, content: message.result });
      delete message.result;
      if (view.box()) { view.box().appendChild(messageElement(message, view)); view.box().scrollTop = view.box().scrollHeight; }
    }
    if (controller.signal.aborted) { reply.stopped = true; break; }
    await persistCurrent(convo, true);
    memoryRounds = calls.every((call) => MEMORY_TOOLS.has(call.function.name)) ? memoryRounds + 1 : 0;
    errorRounds = failures === calls.length ? errorRounds + 1 : 0;
    if (signature === lastSignature || memoryRounds >= 2 || errorRounds >= 2 || round >= 10) useTools = false;
    lastSignature = signature;
  }
  setStreaming(null);
  voice.finish(reply.stopped || reply.error);
  renderMessages();
  if (view !== mainView) renderSubchat();
  renderUsage();
  return reply;
}
function plainResults(turn) {
  const results = turn.filter((m) => m.role === "tool").map((m) => m.content.slice(0, 6000)).join("\n\n");
  return `[Tool results]\n${results}\n\nUsing these results, reply to my last request in plain text. Do not call any more tools.`;
}

/// Streams one model reply into `reply` and returns its tool calls.
async function streamReply({ convo, session, reply, view, controller, focus, useTools, messages }) {
  const started = performance.now();
  let firstToken = 0;
  let usage = null;
  const calls = [];
  try {
    const response = await api("chat", {
      method: "POST",
      raw: true,
      signal: controller.signal,
      body: {
        provider: convo.provider,
        model: convo.model,
        agyConversationId: session.agyConversationId || undefined,
        claudeSessionId: session.claudeSessionId || undefined,
        messages,
        focus,
        tools: useTools,
        temperature: state.settings.temperature,
        top_p: state.settings.topP,
        max_tokens: state.settings.maxTokens,
      },
    });
    if (!response.ok) {
      let message = `Request failed (HTTP ${response.status})`;
      try { const data = await response.json(); message = data.error || message; reply.usedModel = data.model; } catch { /* keep default */ }
      throw new Error(message);
    }
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });
      let newline;
      while ((newline = buffer.indexOf("\n")) !== -1) {
        const line = buffer.slice(0, newline).trim();
        buffer = buffer.slice(newline + 1);
        if (!line.startsWith("data:")) continue;
        const data = line.slice(5).trim();
        if (!data || data === "[DONE]") continue;
        let event;
        try { event = JSON.parse(data); } catch { continue; }
        if (event.error) throw new Error(event.error.message || String(event.error));
        if (event.usage) usage = event.usage;
        if (event.zigvee && event.zigvee.agyConversationId) session.agyConversationId = event.zigvee.agyConversationId;
        if (event.zigvee && event.zigvee.claudeSessionId) session.claudeSessionId = event.zigvee.claudeSessionId;
        if (event.zigvee) {
          if (event.zigvee.sources) reply.sources = event.zigvee.sources;
          if (event.zigvee.note) reply.note = event.zigvee.note;
          if (event.zigvee.model && !reply.modelLabel) reply.modelLabel = `Answered by ${event.zigvee.model}, your reasoning model`;
        }
        const delta = event.choices && event.choices[0] && event.choices[0].delta;
        if (!delta) continue;
        for (const piece of delta.tool_calls || []) {
          const index = piece.index ?? calls.length;
          const call = calls[index] || (calls[index] = { id: "", type: "function", function: { name: "", arguments: "" } });
          if (piece.id) call.id = piece.id;
          if (piece.thought_signature) call.thought_signature = piece.thought_signature;
          if (piece.function && piece.function.name) call.function.name = piece.function.name;
          if (piece.function && piece.function.arguments) call.function.arguments += piece.function.arguments;
        }
        const thought = delta.reasoning_content || delta.reasoning || "";
        if (thought || delta.content) {
          if (!firstToken) firstToken = performance.now();
          reply.thinking += thought;
          reply.content += delta.content || "";
          if (!view.silent) voice.stream(splitThinking(reply.content).content);
          refreshLastMessage(view);
        }
      }
    }
    if (!reply.content && !reply.thinking && !calls.length) throw new Error("The model returned an empty reply.");
  } catch (error) {
    if (error.name === "AbortError") reply.stopped = true;
    else if (reply.content || reply.thinking) reply.stats = "[interrupted: " + error.message + "]";
    else if (useTools && NO_TOOL_SUPPORT.test(error.message)) reply.unsupportedTools = true;
    else reply.error = error.message;
    if (!reply.stats) calls.length = 0;
  }
  delete reply.pending;
  if (usage && (usage.completion_tokens || usage.prompt_tokens)) {
    const seconds = Math.max(0.001, (performance.now() - (firstToken || started)) / 1000);
    reply.stats = `[${fmtInt(usage.completion_tokens)} tok @ ${((usage.completion_tokens || 0) / seconds).toFixed(1)} tok/s | prompt ${fmtInt(usage.prompt_tokens)} tok]` + (reply.stopped ? " [stopped]" : "");
    recordUsage(convo.provider, usage.prompt_tokens || 0, usage.completion_tokens || 0);
  }
  if (!reply.thinking) delete reply.thinking;
  return calls.filter((call) => call && call.function.name).map((call) => ({ ...call, id: call.id || uuid(), function: { ...call.function, arguments: call.function.arguments || "{}" } }));
}
function setStreaming(controller) {
  state.streaming = controller;
  for (const button of [$("sendBtn"), $("subSend")].filter(Boolean)) {
    button.classList.toggle("stop", !!controller);
    button.title = controller ? "Stop generating (Esc)" : "Send (Enter)";
    button.setAttribute("aria-label", controller ? "Stop generating" : "Send");
    button.innerHTML = controller
      ? '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="7" y="7" width="10" height="10" rx="1.5" fill="currentColor" stroke="none"/></svg>'
      : '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 19V5M6 11l6-6 6 6"/></svg>';
  }
  $("statusDot").className = "status-dot " + (controller ? "busy" : state.providerOK ? "ok" : "bad");
}

// ---------- models & settings ----------
function showBanner(text) { $("bannerText").textContent = text; $("banner").hidden = false; }
function hideBanner() { $("banner").hidden = true; }

function applyTheme(theme) {
  document.documentElement.dataset.theme = theme === "light" ? "light" : "dark";
}
function applySettingsToControls() {
  const s = state.settings;
  $("tempRange").value = s.temperature; $("tempOut").textContent = Number(s.temperature).toFixed(2);
  $("topPRange").value = s.topP; $("topPOut").textContent = Number(s.topP).toFixed(2);
  $("maxTokRange").value = s.maxTokens; $("maxTokOut").textContent = fmtInt(s.maxTokens);
  $("systemPrompt").value = s.systemPrompt || "";
  $("includeMemory").checked = s.includeMemory !== false;
  $("showThinking").checked = s.showThinking !== false;
  $("topKRange").value = s.topK ?? 40; $("topKOut").textContent = s.topK ? s.topK : "Off";
  $("enableThinking").checked = s.enableThinking !== false;
  $("toolsEnabled").checked = s.toolsEnabled !== false;
  renderAssist();
  applyTheme(s.theme);
}
function openSettings() {
  $("setBaseURL").value = state.settings.baseURL || "";
  $("setApiKey").value = "";
  $("setApiKey").placeholder = state.settings.hasApiKey ? "Saved (hidden) — type to replace" : "Not set";
  $("settingsStatus").textContent = "";
  $("setDataDir").textContent = `Settings, logs & folders: ${state.info.dataDirectory}\nAPI keys & MCP servers: ${state.info.secretsDirectory}`;
  renderSettingsExtras();
  renderApiKeyRows();
  renderMcpList();
  $("mcpStatus").textContent = "";
  $("agyStatus").textContent = state.agy.found
    ? `Found at ${state.agy.path} — pick "Antigravity (agy CLI)" in the provider list.`
    : "Not installed on this PC. Install the agy CLI to use it as a chat provider.";
  $("claudeCliStatus").textContent = state.claudeCli.found
    ? `Found at ${state.claudeCli.path} — pick "Claude (claude CLI)" in the provider list.`
    : "Not installed on this PC. Install Claude Code (the claude CLI) and sign in to use it as a chat provider.";
  $("setDataDir").style.whiteSpace = "pre-wrap";
  $("aboutLine").textContent = `${state.info.app} ${state.info.version} for ${state.info.platform === "windows" ? "Windows" : state.info.platform} — Copyright © 2026 Zigvee LLC (Brandon McClain · m3573rn3rd@gmail.com · zigvee.com).`;
  $("settingsModal").showModal();
}
async function saveServerSettings() {
  const patch = { baseURL: $("setBaseURL").value.trim() };
  const key = $("setApiKey").value;
  if (key) patch.apiKey = key;
  $("settingsStatus").textContent = "Testing…";
  try {
    state.settings = (await api("settings", { method: "PUT", body: patch })).settings;
    $("setApiKey").value = "";
    $("setApiKey").placeholder = state.settings.hasApiKey ? "Saved (hidden) — type to replace" : "Not set";
    if (state.providerId === "local") {
      const result = await loadModels();
      $("settingsStatus").textContent = result.error ? result.error : `Connected — ${state.models.length} model(s) found.`;
    } else {
      const result = await api("models?provider=local");
      $("settingsStatus").textContent = result.error ? result.error : `Connected — ${(result.models || []).length} model(s) found.`;
    }
  } catch (error) {
    $("settingsStatus").textContent = error.message;
  }
}

// ---------- memory manager ----------
async function loadMemory(selectTopic) {
  const data = await api("memory");
  $("memoryDir").textContent = data.directory;
  const files = data.files || [];
  if (selectTopic) state.memoryTopic = selectTopic;
  if (!files.some((f) => f.topic === state.memoryTopic)) state.memoryTopic = files.length ? files[0].topic : "memory";
  const list = $("memoryList");
  list.textContent = "";
  if (!files.length) {
    const empty = document.createElement("div");
    empty.className = "list-empty";
    empty.textContent = "No memory files yet. Add a quick note to create MEMORY.md.";
    list.appendChild(empty);
  }
  for (const file of files) {
    const button = document.createElement("button");
    button.className = "memory-file" + (file.topic === state.memoryTopic ? " active" : "");
    button.innerHTML = `<span></span><small></small>`;
    button.firstElementChild.textContent = file.name;
    button.lastElementChild.textContent = `${fmtInt(file.bytes)} bytes`;
    button.addEventListener("click", () => loadMemory(file.topic).catch(memoryError));
    list.appendChild(button);
  }
  const exists = files.some((f) => f.topic === state.memoryTopic);
  $("memoryText").value = exists ? (await api("memory/" + encodeURIComponent(state.memoryTopic))).content : "";
  const fileName = state.memoryTopic === "memory" ? "MEMORY.md" : state.memoryTopic + ".md";
  $("memoryQuick").placeholder = `Quick note to append to ${fileName}…`;
  $("memoryDelete").disabled = !exists;
  $("memoryStatus").textContent = "";
}
function memoryError(error) { $("memoryStatus").textContent = error.message; }
async function openMemory() {
  $("memoryModal").showModal();
  try { await loadMemory(); } catch (error) { memoryError(error); }
}

// ---------- small text prompt ----------
function askText(title, { hint = "", placeholder = "", value = "" } = {}) {
  return new Promise((resolve) => {
    const modal = $("askModal");
    $("askTitle").textContent = title;
    $("askHint").textContent = hint;
    const input = $("askInput");
    input.placeholder = placeholder;
    input.value = value;
    let result = null;
    const submit = (event) => { event.preventDefault(); result = input.value.trim(); modal.close(); };
    const cancel = () => modal.close();
    const closed = () => {
      $("askForm").removeEventListener("submit", submit);
      $("askCancel").removeEventListener("click", cancel);
      resolve(result || null);
    };
    $("askForm").addEventListener("submit", submit);
    $("askCancel").addEventListener("click", cancel);
    modal.addEventListener("close", closed, { once: true });
    modal.showModal();
    input.focus();
    input.select();
  });
}

// ---------- tags, folders, pins ----------
function normalizeTags(list) {
  const seen = new Set();
  const out = [];
  for (const raw of list) {
    const tag = String(raw).trim().replace(/^#+|#+$/g, "").trim().slice(0, 32);
    if (!tag || seen.has(tag.toLowerCase())) continue;
    seen.add(tag.toLowerCase());
    out.push(tag);
  }
  return out.slice(0, 16);
}
function folderById(id) { return state.folders.find((f) => f.id === id) || null; }

// Applies a change to any conversation's metadata (tags / folder / pin) without touching its timestamp.
async function patchConversation(id, mutate) {
  try {
    if (state.current && state.current.id === id) {
      mutate(state.current);
      if (state.current.messages.length) await api("conversations/" + id, { method: "PUT", body: state.current });
    } else {
      const full = (await api("conversations/" + id)).conversation;
      mutate(full);
      await api("conversations/" + id, { method: "PUT", body: full });
    }
  } catch (error) { showBanner(error.message); }
  await loadConversations();
  renderChatMeta();
}
async function addTagsTo(id, existing) {
  const text = await askText("Add tags", { hint: "Separate several tags with commas.", placeholder: "work, ideas, follow-up" });
  if (!text) return;
  await patchConversation(id, (c) => { c.tags = normalizeTags([...(c.tags || existing || []), ...text.split(",")]); });
}
function tagChip(tag, onRemove) {
  const chip = document.createElement("span");
  chip.className = "tag";
  chip.textContent = "#" + tag;
  if (onRemove) {
    const x = document.createElement("button");
    x.className = "x";
    x.textContent = "×";
    x.title = "Remove tag";
    x.setAttribute("aria-label", "Remove tag " + tag);
    x.addEventListener("click", (event) => { event.stopPropagation(); onRemove(); });
    chip.appendChild(x);
  }
  return chip;
}
function renderChatMeta() {
  const bar = $("chatMeta");
  bar.textContent = "";
  const convo = state.current;
  if (!convo) return;
  const pin = document.createElement("button");
  pin.className = "pin-btn" + (convo.pinned ? " on" : "");
  pin.textContent = convo.pinned ? "★ Pinned" : "☆ Pin";
  pin.addEventListener("click", () => patchConversation(convo.id, (c) => { c.pinned = !c.pinned; }));
  bar.appendChild(pin);

  const folder = document.createElement("select");
  folder.setAttribute("aria-label", "Folder for this chat");
  folder.appendChild(new Option("No folder", ""));
  for (const f of state.folders) folder.appendChild(new Option(f.name, f.id));
  folder.appendChild(new Option("New folder…", "__new__"));
  folder.value = folderById(convo.folderId) ? convo.folderId : "";
  folder.addEventListener("change", async () => {
    let target = folder.value;
    if (target === "__new__") {
      const created = await createFolder();
      target = created ? created.id : (convo.folderId || "");
    }
    await patchConversation(convo.id, (c) => { if (target) c.folderId = target; else delete c.folderId; });
  });
  bar.appendChild(folder);

  for (const tag of convo.tags || []) {
    bar.appendChild(tagChip(tag, () => patchConversation(convo.id, (c) => { c.tags = (c.tags || []).filter((t) => t !== tag); })));
  }
  const add = document.createElement("button");
  add.className = "tag tag-add";
  add.textContent = "+ Tag";
  add.addEventListener("click", () => addTagsTo(convo.id, convo.tags));
  bar.appendChild(add);
  if (convo.messages.length) {
    bar.appendChild(h("button", { class: "tag tag-add", textContent: convo.archived ? "Unarchive" : "Archive", onclick: () => patchConversation(convo.id, (c) => { if (c.archived) delete c.archived; else c.archived = true; }) }));
    bar.appendChild(h("button", { class: "tag tag-add", textContent: "Save as PDF", onclick: () => exportChat(convo.id, "pdf").catch((error) => showBanner(error.message)) }));
  }
}
function renderFilters() {
  const select = $("folderFilter");
  select.textContent = "";
  select.appendChild(new Option("All chats", "all"));
  select.appendChild(new Option("Unfiled", "unfiled"));
  for (const f of state.folders) select.appendChild(new Option(`${folderIcon(f)} ${f.name}`, f.id));
  if (!["all", "unfiled", "archived"].includes(state.filterFolder) && !folderById(state.filterFolder)) state.filterFolder = "all";
  select.appendChild(new Option("Archived", "archived"));
  select.value = state.filterFolder;
  $("sortSelect").value = state.settings.sortOrder || "newest";

  const counts = new Map();
  for (const convo of state.conversations) for (const tag of convo.tags || []) counts.set(tag, (counts.get(tag) || 0) + 1);
  for (const tag of [...state.filterTags]) if (!counts.has(tag)) state.filterTags.delete(tag);
  const box = $("tagFilter");
  box.textContent = "";
  box.hidden = counts.size === 0;
  for (const [tag, count] of [...counts].sort((a, b) => a[0].localeCompare(b[0]))) {
    const chip = document.createElement("button");
    chip.className = "tag" + (state.filterTags.has(tag) ? " on" : "");
    chip.textContent = `#${tag} ${count}`;
    chip.title = "Show only chats tagged #" + tag;
    chip.setAttribute("aria-pressed", state.filterTags.has(tag) ? "true" : "false");
    chip.addEventListener("click", () => {
      if (state.filterTags.has(tag)) state.filterTags.delete(tag); else state.filterTags.add(tag);
      renderFilters();
      renderChatList();
    });
    box.appendChild(chip);
  }
}
const FOLDER_COLORS = [["Blue", "#2F80ED"], ["Indigo", "#5856D6"], ["Purple", "#AF52DE"], ["Pink", "#FF2D55"], ["Red", "#E5484D"],
  ["Orange", "#FF9500"], ["Amber", "#D99B00"], ["Green", "#30A46C"], ["Teal", "#12A594"], ["Slate", "#64748B"]];
async function saveFolders(folders) {
  try {
    state.folders = (await api("folders", { method: "PUT", body: { folders } })).folders;
  } catch (error) { showBanner(error.message); }
  renderFilters();
  renderChatList();
  renderChatMeta();
  renderFoldersModal();
}
async function createFolder(name) {
  const title = name || await askText("New folder", { placeholder: "Folder name" });
  if (!title) return null;
  const folder = { id: uuid(), name: title, colorHex: FOLDER_COLORS[state.folders.length % FOLDER_COLORS.length][1] };
  await saveFolders([...state.folders, folder]);
  return folderById(folder.id);
}
function renderFoldersModal() {
  const list = $("foldersList");
  list.textContent = "";
  if (!state.folders.length) {
    const empty = document.createElement("div");
    empty.className = "dim";
    empty.textContent = "No folders yet.";
    list.appendChild(empty);
  }
  for (const folder of state.folders) {
    const row = document.createElement("div");
    row.className = "folder-row";
    const swatch = document.createElement("span");
    swatch.className = "swatch";
    swatch.style.background = folder.colorHex || "";
    const name = document.createElement("input");
    name.type = "text";
    name.value = folder.name;
    name.setAttribute("aria-label", "Folder name");
    name.addEventListener("change", () => {
      const next = name.value.trim();
      if (next) saveFolders(state.folders.map((f) => (f.id === folder.id ? { ...f, name: next } : f)));
    });
    const color = document.createElement("select");
    color.setAttribute("aria-label", "Folder color");
    for (const [label, hex] of FOLDER_COLORS) color.appendChild(new Option(label, hex));
    color.value = folder.colorHex || FOLDER_COLORS[0][1];
    color.addEventListener("change", () => saveFolders(state.folders.map((f) => (f.id === folder.id ? { ...f, colorHex: color.value } : f))));
    const remove = document.createElement("button");
    remove.className = "btn btn-danger";
    remove.textContent = "Delete";
    remove.addEventListener("click", () => saveFolders(state.folders.filter((f) => f.id !== folder.id)));
    const icon = document.createElement("select");
    icon.setAttribute("aria-label", "Folder icon");
    for (const [id, glyph] of Object.entries(FOLDER_ICONS)) icon.appendChild(new Option(glyph, id));
    icon.value = FOLDER_ICONS[folder.icon] ? folder.icon : "folder";
    icon.addEventListener("change", () => saveFolders(state.folders.map((f) => (f.id === folder.id ? { ...f, icon: icon.value } : f))));
    row.append(swatch, icon, name, color, remove);
    list.appendChild(row);
  }
}

// ---------- attachments ----------
function renderAttachments() {
  const box = $("attachments");
  box.textContent = "";
  box.hidden = !state.pendingImages.length && !state.pendingFiles.length;
  const add = (list, index, content) => {
    const wrap = document.createElement("div");
    wrap.className = "attachment";
    const remove = document.createElement("button");
    remove.textContent = "×";
    remove.setAttribute("aria-label", "Remove attachment");
    remove.addEventListener("click", () => { list.splice(index, 1); renderAttachments(); });
    wrap.append(content, remove);
    box.appendChild(wrap);
  };
  state.pendingImages.forEach((image, index) => {
    const img = document.createElement("img");
    img.src = `data:${image.mime};base64,${image.base64}`;
    img.alt = image.name || "Attached image";
    add(state.pendingImages, index, img);
  });
  state.pendingFiles.forEach((file, index) => {
    const chip = document.createElement("div");
    chip.className = "file-chip";
    chip.textContent = `${file.name} · ${fmtInt(file.text.length)} characters`;
    add(state.pendingFiles, index, chip);
  });
}
async function addFiles(files) {
  for (const file of files) {
    if (state.pendingImages.length + state.pendingFiles.length >= 8) { showBanner("Up to 8 attachments per message."); break; }
    try {
      if (/^image\/(png|jpeg|webp|gif|bmp|avif)$/.test(file.type)) state.pendingImages.push(await readPicture(file));
      else state.pendingFiles.push({ name: file.name, text: (await api("document-text?name=" + encodeURIComponent(file.name), { method: "POST", body: file })).text });
    } catch (error) { showBanner(error.message); }
  }
  renderAttachments();
}
function attachedText(files, limit) {
  let budget = limit;
  return files.map((file) => {
    const text = file.text.length > budget ? file.text.slice(0, budget) + "\n… (cut to fit the model)" : file.text;
    budget = Math.max(0, budget - text.length);
    const fence = file.text.includes("```") ? "~~~~" : "```";
    return `[Attached file: ${file.name}]\n${fence}${(file.name.split(".").pop() || "").toLowerCase().replace(/[^a-z0-9]/g, "").slice(0, 10)}\n${text}\n${fence}`;
  }).join("\n\n");
}
/// History for the next request, readable by any model: earlier tool results become short notes in front of the next reply,
/// neighbouring messages of one role are merged, errors are skipped. The newest images win when there are many.
function outgoingMessages(messages, providerId = state.providerId) {
  let budget = 12 * 1024 * 1024;
  const keep = new Set();
  for (let i = messages.length - 1; i >= 0; i--) {
    for (const image of messages[i].images || []) if (image.base64.length <= budget) { budget -= image.base64.length; keep.add(image); }
  }
  const out = [];
  const push = (entry) => {
    const last = out[out.length - 1];
    if (!last || last.role !== entry.role) { out.push(entry); return; }
    last.content = [last.content, entry.content].filter(Boolean).join("\n\n");
    if (entry.images) last.images = [...(last.images || []), ...entry.images];
  };
  let notes = [];
  for (const m of messages) {
    if (m.error) continue;
    if (m.role === "tool") {
      notes.push(`[Previous tool call — ${m.name}: ${`${m.content || ""}${m.output ? " | output: " + m.output : ""}`.slice(0, 1200)}]`);
    } else if (m.role === "user") {
      if (notes.length) { push({ role: "assistant", content: notes.join("\n") }); notes = []; }
      const files = (m.files || []).length ? attachedText(m.files, providerId === "local" ? 8000 : 36000) : "";
      const entry = { role: "user", content: [m.content, files].filter(Boolean).join("\n\n") };
      const images = (m.images || []).filter((image) => keep.has(image)).map((image) => ({ mime: image.mime, base64: image.base64 }));
      if (images.length) entry.images = images;
      if (entry.content || images.length) push(entry);
    } else {
      const content = [...notes, splitThinking(m.content || "").content].filter(Boolean).join("\n");
      notes = [];
      if (content.trim()) push({ role: "assistant", content });
    }
  }
  if (notes.length) push({ role: "assistant", content: notes.join("\n") });
  return out;
}

// ---------- providers & models ----------
function provider(id = state.providerId) { return state.providers.find((p) => p.id === id) || null; }
function renderProviderSelect() {
  const select = $("providerSelect");
  select.textContent = "";
  for (const p of state.providers) select.appendChild(new Option(p.ready ? p.name : `${p.name} — add key`, p.id));
  if (!provider()) state.providerId = "local";
  select.value = state.providerId;
}
async function loadProviders() {
  try {
    const data = await api("providers");
    state.providers = data.providers || [];
    state.mcpServers = data.mcpServers || [];
    state.agy = data.agy || { found: false };
    state.claudeCli = data.claudeCli || { found: false };
    state.sdCli = data.sdCli || {};
    state.music = data.music || {};
    if (!state.providerId) state.providerId = data.selected || "local";
  } catch (error) { showBanner(error.message); }
  renderProviderSelect();
}
function applyProviderState(data) {
  state.providers = data.providers || state.providers;
  state.mcpServers = data.mcpServers || state.mcpServers;
  state.agy = data.agy || state.agy;
  state.claudeCli = data.claudeCli || state.claudeCli;
  renderProviderSelect();
}
function fillModelSelect(models, labels, selected) {
  const select = $("modelSelect");
  const kind = (provider() || {}).kind;
  select.textContent = "";
  if (!models.length) select.appendChild(new Option("No models available", ""));
  for (const name of models) select.appendChild(new Option(labels[name] || name, name));
  if (kind === "api" || kind === "mcp") select.appendChild(new Option("Custom model ID…", "__custom__"));
  if (kind === "local") select.appendChild(new Option("Download more models…", "__download__"));
  select.value = models.includes(selected) ? selected : (models[0] || "");
}
function rememberSelection() {
  const model = currentModel();
  if (state.providerId === "local") state.settings.model = model;
  state.settings.provider = state.providerId;
  return api("select-model", { method: "POST", body: { provider: state.providerId, model } }).catch(() => {});
}
async function loadModels({ remember = true } = {}) {
  const p = provider();
  let result = { models: [], error: null, labels: {}, selected: "" };
  try { result = await api("models?provider=" + encodeURIComponent(state.providerId)); } catch (error) { result.error = error.message; }
  state.models = result.models || [];
  state.modelLabels = result.labels || {};
  const preferred = (state.current && state.current.provider === state.providerId && state.current.model) || result.selected;
  fillModelSelect(state.models, state.modelLabels, preferred);
  if (result.error) showBanner(result.error);
  else if (!state.models.length) showBanner(state.providerId === "local" ? "No models are installed yet. Click Get models at the top left to download one." : "This provider did not list any models.");
  else hideBanner();
  state.providerOK = !!(state.models.length && p && p.ready && !(result.error && state.providerId === "local"));
  $("statusDot").className = "status-dot " + (state.providerOK ? "ok" : "bad");
  if (remember && currentModel()) rememberSelection();
  updateActiveModel();
  if (state.current && !state.current.messages.length) renderMessages();
  return result;
}
async function setProvider(id, options) {
  if (!provider(id)) return;
  state.providerId = id;
  $("providerSelect").value = id;
  await loadModels(options);
}
function selectModelValue(model) {
  const select = $("modelSelect");
  if (!model) return;
  if (![...select.options].some((o) => o.value === model)) {
    const kind = (provider() || {}).kind;
    if (kind !== "api" && kind !== "mcp") return;
    select.insertBefore(new Option(model, model), select.firstChild);
    state.models.unshift(model);
  }
  select.value = model;
}
async function onModelChange() {
  const select = $("modelSelect");
  if (select.value === "__download__") {
    select.value = (state.current && state.models.includes(state.current.model) && state.current.model) || (state.models.includes(state.settings.model) ? state.settings.model : state.models[0]) || "";
    openModels("get");
    return;
  }
  if (select.value === "__custom__") {
    const p = provider();
    const id = await askText("Custom model ID", { hint: `Exact model name for ${p ? p.name : "this provider"}.`, placeholder: p && p.model ? p.model : "model-id" });
    select.value = state.models[0] || "";
    if (id) selectModelValue(id);
  }
  rememberSelection();
  if (state.current) { state.current.model = currentModel(); state.current.provider = state.providerId; }
  updateActiveModel();
  if (state.current && !state.current.messages.length) renderMessages();
}
function updateActiveModel() {
  renderAssist();
  const p = provider() || { kind: "local", name: "Local model server" };
  const host = hostLabel(state.settings.baseURL);
  const labels = { local: `${host} · OpenAI-compatible`, api: "Cloud API · your key", mcp: "External MCP server", agy: "Local agy CLI agent", cli: "Local Claude CLI agent" };
  $("providerLabel").textContent = labels[p.kind] || "";
  $("activeProvider").textContent = p.kind === "local" ? (/^(127\.0\.0\.1|localhost)/.test(host) ? "Local model server" : "Remote model server") : p.name;
  $("activeCount").textContent = `${state.models.length} model${state.models.length === 1 ? "" : "s"}`;
  $("activeModel").textContent = state.modelLabels[currentModel()] || currentModel() || "—";
  $("openSettings2").textContent = p.kind === "local" ? "Server…" : "Settings…";
  $("agyControls").hidden = p.kind !== "agy";
  $("agyMode").value = state.settings.agyMode || "plan";
  $("agyEffort").value = state.settings.agyEffort || "medium";
  $("claudeCliControls").hidden = p.kind !== "cli";
  $("claudeCliMode").value = state.settings.claudeCliMode || "manual";
  renderClaudeFolders();
  $("claudeCliEffort").value = state.settings.claudeCliEffort || "default";
  const chips = { local: [["blue", "Streaming chat"], ["orange", "Reasoning"], ["green", "Markdown memory"], ["teal", "OpenAI-compatible"]],
    api: [["blue", "Streaming chat"], ["orange", "Reasoning"], ["green", "Markdown memory"], ["teal", "Vision (images)"]],
    mcp: [["blue", "Streaming chat"], ["orange", "Remote compute"], ["green", "Markdown memory"], ["teal", "MCP"]],
    agy: [["blue", "Streaming chat"], ["orange", "Agent steps"], ["green", "Own history"], ["teal", "CLI agent"]],
    cli: [["blue", "Streaming chat"], ["orange", "Thinking & tools"], ["green", "Own history"], ["teal", "CLI agent"]] };
  const box = $("capChips");
  box.textContent = "";
  for (const [color, text] of chips[p.kind] || chips.local) {
    const chip = document.createElement("span");
    chip.className = "chip chip-" + color;
    chip.textContent = text;
    box.appendChild(chip);
  }
}

// ---------- settings: external APIs & MCP servers ----------
function renderApiKeyRows() {
  const box = $("apiKeyRows");
  box.textContent = "";
  for (const p of state.providers.filter((x) => x.kind === "api")) {
    const row = document.createElement("div");
    row.className = "api-row";
    const label = document.createElement("div");
    label.innerHTML = `<strong></strong><div class="small"></div>`;
    label.firstElementChild.textContent = p.name.replace(" (API)", "");
    label.lastElementChild.textContent = p.hasKey ? "Key saved" : "No key";
    label.lastElementChild.className = "small " + (p.hasKey ? "status-ok" : "dim");
    const input = document.createElement("input");
    input.type = "password";
    input.autocomplete = "off";
    input.spellcheck = false;
    input.placeholder = p.hasKey ? "Saved (hidden) — type to replace" : p.keyPlaceholder || "API key";
    input.setAttribute("aria-label", p.name + " API key");
    const save = document.createElement("button");
    save.className = "btn btn-strong";
    save.textContent = "Save";
    const update = async (apiKey) => {
      try {
        applyProviderState(await api("providers/" + p.id, { method: "PUT", body: { apiKey } }));
        renderApiKeyRows();
        if (state.providerId === p.id) await loadModels();
        if ($("studioModal").open) renderStudioForm();
      } catch (error) { label.lastElementChild.textContent = error.message; label.lastElementChild.className = "small status-bad"; }
    };
    save.addEventListener("click", () => { if (input.value.trim()) update(input.value.trim()); });
    input.addEventListener("keydown", (event) => { if (event.key === "Enter" && input.value.trim()) update(input.value.trim()); });
    const remove = document.createElement("button");
    remove.className = "btn";
    remove.textContent = "Remove";
    remove.disabled = !p.hasKey;
    remove.addEventListener("click", () => update(""));
    row.append(label, input, save, remove);
    box.appendChild(row);
  }
}
async function testMcpServer(id, status) {
  status.textContent = "Testing…";
  status.className = "small dim";
  try {
    const result = await api(`mcp-servers/${id}/test`, { method: "POST", body: {} });
    if (result.state) applyProviderState(result.state);
    if (result.online) {
      status.textContent = `Online — ${result.serverInfo} · ${(result.models || []).length} model(s) · ${(result.tools || []).length} tool(s)`;
      status.className = "small status-ok";
    } else {
      status.textContent = "Offline — " + (result.error || "no answer");
      status.className = "small status-bad";
    }
  } catch (error) { status.textContent = error.message; status.className = "small status-bad"; }
}
function renderMcpList(testID) {
  const box = $("mcpList");
  box.textContent = "";
  if (!state.mcpServers.length) {
    const empty = document.createElement("div");
    empty.className = "dim";
    empty.textContent = "No MCP servers configured.";
    box.appendChild(empty);
  }
  for (const server of state.mcpServers) {
    const row = document.createElement("div");
    row.className = "mcp-row";
    const info = document.createElement("div");
    info.className = "info";
    info.innerHTML = `<strong></strong><div class="mono dim"></div><div class="small dim"></div>`;
    info.children[0].textContent = server.name + (server.hasKey ? " · key saved" : "");
    info.children[1].textContent = server.url;
    info.children[2].textContent = server.modelName ? "Model: " + server.modelName : "Not tested yet";
    const test = document.createElement("button");
    test.className = "btn";
    test.textContent = "Test";
    test.addEventListener("click", () => testMcpServer(server.id, info.children[2]));
    const remove = document.createElement("button");
    remove.className = "btn btn-danger";
    remove.textContent = "Remove";
    remove.addEventListener("click", async () => {
      try {
        applyProviderState(await api("mcp-servers/" + server.id, { method: "DELETE" }));
        if (!provider()) await setProvider("local");
        renderMcpList();
      } catch (error) { $("mcpStatus").textContent = error.message; }
    });
    const run = document.createElement("button");
    run.className = "btn";
    run.textContent = "Tools…";
    run.addEventListener("click", () => openMcpTools(server));
    row.append(info, test, run, remove);
    box.appendChild(row);
    if (testID === server.id) testMcpServer(server.id, info.children[2]);
  }
}
async function addMcpServer() {
  const body = { name: $("mcpName").value.trim(), url: $("mcpURL").value.trim() };
  if ($("mcpKey").value) body.apiKey = $("mcpKey").value;
  $("mcpStatus").textContent = "";
  if (!body.url) { $("mcpStatus").textContent = "Enter the MCP server URL."; return; }
  try {
    const data = await api("mcp-servers", { method: "POST", body });
    applyProviderState(data);
    $("mcpName").value = $("mcpURL").value = $("mcpKey").value = "";
    renderMcpList(data.id);
  } catch (error) { $("mcpStatus").textContent = error.message; }
}

// ---------- studios (Music / Picture / Video) ----------
const STUDIO = {
  music: { title: "Music Studio", noun: "track", modelKey: "studioMusicModel", promptLabel: "Style & mood", promptHint: "Genre, instruments, mood, production…" },
  image: { title: "Picture Studio", noun: "picture", modelKey: "studioImageModel", promptLabel: "Prompt", promptHint: "Describe the picture…" },
  video: { title: "Video Studio", noun: "video", modelKey: "studioVideoModel", promptLabel: "Prompt", promptHint: "Describe the scene, camera move and lighting…" },
};
const studio = { kind: "music", catalog: null, library: [], jobs: {}, blobs: new Map(), form: { music: {}, image: {}, video: {} } };
const LANGUAGES = { en: "English", es: "Spanish", fr: "French", de: "German", it: "Italian", pt: "Portuguese", ja: "Japanese", ko: "Korean", zh: "Chinese", hi: "Hindi", unknown: "Auto" };

function studioRequirementMet(model) {
  if (model.requires === "none") return true;
  if (model.requires === "sdcli") return !!state.sdCli.ready;
  if (model.requires === "music") return !!state.music.ready;
  if (model.requires === "mcp") return state.mcpServers.some((s) => s.isEnabled !== false);
  const p = provider(model.requires);
  return !!(p && p.hasKey);
}
function studioRequirementText(model) {
  if (model.requires === "music") return state.music.engine ? "Download the music model first (about 5.7 GB). After that it works offline." : "This copy of Zigvee does not include the music engine.";
  if (model.requires === "sdcli") return `This engine needs ${state.sdCli.found ? "an image model" : "stable-diffusion.cpp (sd-cli) and an image model"}. Set it up in Models → Pictures.`;
  if (model.requires === "mcp") return "This engine needs an MCP server. Add one in Settings → MCP Servers.";
  return `This engine needs your ${model.requires === "gemini" ? "Google Gemini" : "OpenAI"} API key. Add it in Settings → External APIs.`;
}
function field(label, control) {
  const wrap = document.createElement("label");
  wrap.className = "field";
  const span = document.createElement("span");
  span.textContent = label;
  wrap.append(span, control);
  return wrap;
}
function selectOf(options, value) {
  const select = document.createElement("select");
  for (const [v, text] of options) select.appendChild(new Option(text, v));
  if (options.some(([v]) => String(v) === String(value))) select.value = value;
  return select;
}
function renderStudioForm() {
  const kind = studio.kind;
  const info = STUDIO[kind];
  const values = studio.form[kind];
  const models = studio.catalog[kind];
  const box = $("studioForm");
  box.textContent = "";
  const saved = values.model || state.settings[info.modelKey];
  const model = models.find((m) => m.id === saved) || models.find(studioRequirementMet) || models[0];
  values.model = model.id;

  const modelSelect = selectOf(models.map((m) => [m.id, m.name]), model.id);
  modelSelect.addEventListener("change", () => { values.model = modelSelect.value; saveSettings({ [info.modelKey]: modelSelect.value }, true); renderStudioForm(); });
  box.appendChild(field("Engine", modelSelect));
  const subtitle = document.createElement("div");
  subtitle.className = "dim small";
  subtitle.textContent = model.subtitle;
  box.appendChild(subtitle);

  const ready = studioRequirementMet(model);
  if (!ready) {
    const hint = document.createElement("div");
    hint.className = "hint";
    hint.textContent = studioRequirementText(model) + " ";
    const link = document.createElement("button");
    link.className = "text-btn";
    const modelTab = { sdcli: "image", music: "music" }[model.requires];
    link.textContent = modelTab ? "Get models" : "Open Settings";
    link.addEventListener("click", () => (modelTab ? openModels(modelTab) : openSettings()));
    hint.appendChild(link);
    box.appendChild(hint);
  }
  if (model.requires === "mcp" && state.mcpServers.length) {
    const servers = selectOf(state.mcpServers.filter((s) => s.isEnabled !== false).map((s) => [s.id, s.name]), values.mcpServerId);
    values.mcpServerId = servers.value;
    servers.addEventListener("change", () => { values.mcpServerId = servers.value; });
    box.appendChild(field("MCP server", servers));
  }

  // Each control writes straight into studio.form[kind]; `bind` also seeds the value so defaults are sent.
  const bind = (control, key, read = (c) => c.value) => {
    const update = () => { values[key] = read(control); };
    control.addEventListener("input", update);
    control.addEventListener("change", update);
    update();
    return control;
  };
  const textInput = (key, placeholder) => {
    const input = document.createElement("input");
    input.type = "text";
    input.placeholder = placeholder;
    input.value = values[key] || "";
    return bind(input, key);
  };
  const textArea = (key, placeholder, rows) => {
    const area = document.createElement("textarea");
    area.rows = rows;
    area.placeholder = placeholder;
    area.value = values[key] || "";
    return bind(area, key);
  };

  if (kind === "music") {
    const presets = selectOf([["", "Choose a style preset…"], ...studio.catalog.musicPresets.map((p) => [p.id, p.name])], "");
    presets.addEventListener("change", () => {
      const preset = studio.catalog.musicPresets.find((p) => p.id === presets.value);
      if (!preset) return;
      Object.assign(values, { prompt: preset.caption, lyrics: preset.lyrics || values.lyrics || "", bpm: preset.bpm, keyScale: preset.keyScale, title: values.title || preset.name });
      renderStudioForm();
    });
    box.appendChild(field("Preset", presets));
  }
  if (kind === "music") renderSingerRow(box, values);
  if (kind === "video") renderVideoPresets(box, values);
  box.appendChild(field("Title", textInput("title", `Name for this ${info.noun} (optional)`)));
  box.appendChild(field(info.promptLabel, textArea("prompt", info.promptHint, 4)));

  if (kind === "music") {
    const instrumental = document.createElement("input");
    instrumental.type = "checkbox";
    instrumental.checked = !!values.instrumental;
    instrumental.addEventListener("change", () => { values.instrumental = instrumental.checked; renderStudioForm(); });
    const check = document.createElement("label");
    check.className = "check";
    check.append(instrumental, " Instrumental (no vocals)");
    box.appendChild(check);
    if (!values.instrumental) {
      box.appendChild(field("Lyrics", textArea("lyrics", "[verse]\n…\n\n[chorus]\n…", 6)));
      box.appendChild(lyricsButton(values));
    }

    if (model.requires === "music") {
      if (!values.instrumental) box.appendChild(h("div", { class: "dim small", textContent: "Leave the lyrics empty and the model writes its own." }));
      for (const [key, label, list] of [["planner", "Song planner", state.music.planners || []], ["generator", "Music generator", state.music.generators || []]]) {
        if (list.length > 1) box.appendChild(field(label, bind(selectOf(list.map((m) => [m.file, m.name]), values[key] || list[0].file), key)));
      }
    }

    if (values.duration === undefined) values.duration = 30;
    values.duration = Math.max(model.minSeconds, Math.min(model.maxSeconds, Number(values.duration)));
    const duration = document.createElement("input");
    duration.type = "range";
    duration.min = model.minSeconds; duration.max = model.maxSeconds; duration.step = 5; duration.value = values.duration;
    const out = document.createElement("output");
    out.textContent = values.duration + "s";
    duration.addEventListener("input", () => { values.duration = Number(duration.value); out.textContent = duration.value + "s"; });
    const slider = document.createElement("label");
    slider.className = "slider";
    const text = document.createElement("span");
    text.textContent = "Duration";
    slider.append(text, out, duration);
    box.appendChild(slider);

    const grid = document.createElement("div");
    grid.className = "grid2";
    const bpm = document.createElement("input");
    bpm.type = "number"; bpm.min = 0; bpm.max = 240; bpm.value = values.bpm ?? 120;
    grid.appendChild(field("BPM (0 = auto)", bind(bpm, "bpm", (c) => Number(c.value))));
    grid.appendChild(field("Key", bind(selectOf(studio.catalog.keyScales.map((k) => [k, k || "Auto"]), values.keyScale ?? "A Minor"), "keyScale")));
    grid.appendChild(field("Time signature", bind(selectOf(studio.catalog.timeSignatures.map((t) => [t, t]), values.timeSignature || "4/4"), "timeSignature")));
    if (!values.instrumental) {
      grid.appendChild(field("Vocals", bind(selectOf(studio.catalog.vocalGenders.map((g) => [g, g ? g[0].toUpperCase() + g.slice(1) : "Auto"]), values.vocalGender || ""), "vocalGender")));
      grid.appendChild(field("Language", bind(selectOf(studio.catalog.vocalLanguages.map((l) => [l, LANGUAGES[l] || l]), values.vocalLanguage || "en"), "vocalLanguage")));
    }
    box.appendChild(grid);
  } else if (kind === "image") {
    box.appendChild(field("Aspect ratio", bind(selectOf(studio.catalog.imageAspects.map((a) => [a, a]), values.aspect || "1:1"), "aspect")));
    if (model.requires === "sdcli") {
      box.appendChild(field("Image model", bind(selectOf((state.sdCli.models || []).map((f) => [f, f]), values.localModel), "localModel")));
    }
    if (model.requires === "mcp" || model.requires === "sdcli") box.appendChild(field("Negative prompt (optional)", textInput("negativePrompt", "What to avoid…")));
  } else {
    const grid = document.createElement("div");
    grid.className = "grid2";
    grid.appendChild(field("Aspect ratio", bind(selectOf(studio.catalog.videoAspects.map((a) => [a, a]), values.aspect || "16:9"), "aspect")));
    grid.appendChild(field("Resolution", bind(selectOf(studio.catalog.videoResolutions.map((r) => [r, r]), values.resolution || "720p"), "resolution")));
    const durations = model.durations.length ? model.durations : [4, 8];
    if (!durations.includes(Number(values.duration))) values.duration = durations[durations.length - 1];
    grid.appendChild(field("Duration", bind(selectOf(durations.map((d) => [d, d + " seconds"]), values.duration), "duration", (c) => Number(c.value))));
    box.appendChild(grid);
    if (model.requires === "none") renderStoryboardOptions(box, grid, values, bind);
    if (model.requires === "gemini") {
      const pictures = studio.library.filter((item) => item.kind === "image");
      const reference = selectOf([["", "None (text-to-video)"], ...pictures.map((p) => [p.id, p.title])], values.referenceImageId || "");
      box.appendChild(field("Start from a Picture Studio image (optional)", bind(reference, "referenceImageId")));
    }
  }

  const job = studio.jobs[kind];
  const generate = document.createElement("button");
  generate.className = "btn btn-strong";
  generate.textContent = job && !job.done ? "Generating…" : `Generate ${info.noun}`;
  generate.disabled = !ready || !!(job && !job.done);
  generate.addEventListener("click", () => startStudioJob(kind));
  box.appendChild(generate);

  const status = document.createElement("div");
  status.id = "studioStatus";
  box.appendChild(status);
  renderStudioStatus();
}
function renderStudioStatus() {
  const box = $("studioStatus");
  if (!box) return;
  box.textContent = "";
  const job = studio.jobs[studio.kind];
  if (!job) return;
  if (job.error) {
    const error = document.createElement("div");
    error.className = "error";
    error.textContent = job.error;
    box.appendChild(error);
    return;
  }
  if (job.done) return;
  const wrap = document.createElement("div");
  wrap.className = "progress";
  wrap.innerHTML = `<div class="row"><strong></strong><span class="spacer"></span><button class="btn">Cancel</button></div><div class="bar"><i></i></div><div class="dim small"></div>`;
  wrap.querySelector("strong").textContent = job.stage || "Starting";
  wrap.querySelector("i").style.width = Math.round((job.fraction || 0) * 100) + "%";
  wrap.lastElementChild.textContent = job.detail || "";
  wrap.querySelector("button").addEventListener("click", () => (job.cancel ? job.cancel() : api(`studio/cancel/${job.id}`, { method: "POST", body: {} }).catch(() => {})));
  box.appendChild(wrap);
}
async function startStudioJob(kind) {
  const values = studio.form[kind];
  if (kind === "video" && values.model === "local-storyboard") return startStoryboard(values);
  try {
    const { jobId } = await api("studio/generate", { method: "POST", body: { ...values, kind } });
    studio.jobs[kind] = { id: jobId, stage: "Starting", fraction: 0.02 };
    if (studio.kind === kind) renderStudioForm();
    pollStudioJob(kind, jobId);
  } catch (error) {
    studio.jobs[kind] = { done: true, error: error.message };
    if (studio.kind === kind) renderStudioForm();
  }
}
async function pollStudioJob(kind, jobId) {
  for (;;) {
    await new Promise((resolve) => setTimeout(resolve, 1200));
    let job;
    try { job = (await api("studio/jobs/" + jobId)).job; } catch (error) { job = { id: jobId, done: true, error: error.message }; }
    studio.jobs[kind] = job;
    if (job.done) break;
    if (studio.kind === kind) renderStudioStatus();
  }
  await loadStudioLibrary();
  if (studio.kind === kind && $("studioModal").open) { renderStudioForm(); renderStudioLibrary(studio.jobs[kind].item && studio.jobs[kind].item.id); }
}
async function loadStudioLibrary() {
  try { studio.library = (await api("studio/library")).items || []; } catch (error) { showBanner(error.message); }
}
async function mediaBlobURL(item) {
  if (studio.blobs.has(item.id)) return studio.blobs.get(item.id);
  const response = await api("studio/file/" + item.id, { raw: true });
  if (!response.ok) throw new Error("The file is missing from the library folder.");
  const url = URL.createObjectURL(await response.blob());
  studio.blobs.set(item.id, url);
  return url;
}
function mediaSummary(item) {
  const meta = item.meta || {};
  const bits = [(item.modelName || item.model || "").replace(/ \(.*\)$/, "")];
  if (item.kind === "music") {
    bits.push(`${meta.duration || "?"}s`, meta.bpm ? `${meta.bpm} BPM` : "Auto BPM", meta.keyScale || "Auto key", meta.instrumental ? "Instrumental" : "Vocals");
  } else if (item.kind === "image") {
    bits.push(meta.aspect || "");
  } else {
    bits.push(`${meta.duration || "?"}s`, meta.aspect || "", meta.resolution || "");
  }
  bits.push(timeLabel(item.createdAt));
  return bits.filter(Boolean).join(" · ");
}
function renderStudioLibrary(autoShowID) {
  const kind = studio.kind;
  const all = studio.library.filter((item) => item.kind === kind);
  const wanted = (studio.search || "").trim().toLowerCase();
  const items = all.filter((item) => (!studio.favorites || item.favorite) && (!wanted || `${item.title} ${item.prompt} ${item.lyrics || ""} ${item.modelName || ""}`.toLowerCase().includes(wanted)))
    .sort((a, b) => (b.favorite ? 1 : 0) - (a.favorite ? 1 : 0));
  $("studioLibraryTitle").textContent = { music: "Tracks", image: "Pictures", video: "Videos" }[kind];
  $("studioLibraryCount").textContent = `${items.length} saved`;
  const list = $("studioLibrary");
  list.textContent = "";
  if (!items.length) {
    const empty = document.createElement("div");
    empty.className = "list-empty";
    empty.textContent = all.length ? "Nothing matches the search." : `Nothing here yet. Generate your first ${STUDIO[kind].noun} on the left.`;
    list.appendChild(empty);
  }
  items.forEach((item, index) => {
    const card = document.createElement("div");
    card.className = "media-card";
    const title = document.createElement("div");
    title.className = "title";
    title.textContent = item.title || item.file;
    title.title = item.file;
    const sub = document.createElement("div");
    sub.className = "dim small";
    sub.textContent = mediaSummary(item);
    const media = document.createElement("div");
    const show = async (autoplay) => {
      try {
        const url = await mediaBlobURL(item);
        media.textContent = "";
        const el = document.createElement(kind === "music" ? "audio" : kind === "video" ? "video" : "img");
        el.src = url;
        if (kind === "image") el.alt = item.prompt || item.title || "Generated picture";
        else { el.controls = true; el.autoplay = !!autoplay; }
        if (kind === "image") { el.className = "zoomable"; el.addEventListener("click", () => openLightbox(item)); }
        media.appendChild(el);
      } catch (error) { media.textContent = error.message; media.className = "dim small"; }
    };
    if (kind === "image" ? index < 24 : item.id === autoShowID) show(false);
    else {
      const load = document.createElement("button");
      load.className = "btn";
      load.textContent = kind === "image" ? "Show picture" : kind === "music" ? "▶ Play" : "▶ Load video";
      load.addEventListener("click", () => show(true));
      media.appendChild(load);
    }
    const prompt = document.createElement("div");
    prompt.className = "prompt";
    prompt.textContent = item.prompt || "";
    prompt.title = item.prompt || "";
    const actions = document.createElement("div");
    actions.className = "actions";
    const save = document.createElement("button");
    save.className = "btn";
    save.textContent = "Save As…";
    save.addEventListener("click", async () => {
      try {
        const link = document.createElement("a");
        link.href = await mediaBlobURL(item);
        link.download = item.file;
        link.click();
      } catch (error) { showBanner(error.message); }
    });
    const reuse = document.createElement("button");
    reuse.className = "btn";
    reuse.textContent = "Reuse settings";
    reuse.addEventListener("click", () => {
      Object.assign(studio.form[kind], item.meta || {}, { prompt: item.prompt || "", lyrics: item.lyrics || "", model: item.model, title: "" });
      renderStudioForm();
    });
    const remove = document.createElement("button");
    remove.className = "btn btn-danger";
    remove.textContent = "Delete";
    remove.addEventListener("click", async () => {
      if (remove.dataset.armed !== "1") {
        remove.dataset.armed = "1";
        remove.textContent = "Really delete?";
        setTimeout(() => { remove.dataset.armed = ""; remove.textContent = "Delete"; }, 3000);
        return;
      }
      try {
        await api("studio/library/" + item.id, { method: "DELETE" });
        if (studio.blobs.has(item.id)) { URL.revokeObjectURL(studio.blobs.get(item.id)); studio.blobs.delete(item.id); }
        await loadStudioLibrary();
        renderStudioLibrary();
      } catch (error) { showBanner(error.message); }
    });
    actions.append(save, reuse);
    addLibraryActions(actions, item);
    actions.append(remove);
    card.append(title, sub, media, prompt, actions);
    if (item.coverId) card.prepend(libraryImage(item.coverId, "cover"));
    list.appendChild(card);
  });
}
function showStudioTab(kind) {
  studio.kind = kind;
  $("studioTitle").textContent = STUDIO[kind].title;
  document.querySelectorAll("[data-studio-tab]").forEach((tab) => {
    tab.classList.toggle("on", tab.dataset.studioTab === kind);
    tab.setAttribute("aria-selected", tab.dataset.studioTab === kind ? "true" : "false");
  });
  renderStudioForm();
  renderStudioLibrary();
}
async function openStudio(kind) {
  try {
    if (!studio.catalog) studio.catalog = await api("studio/catalog");
    await Promise.all([loadStudioLibrary(), loadProviders()]);
  } catch (error) { showBanner(error.message); return; }
  if (!$("studioModal").open) $("studioModal").showModal();
  showStudioTab(kind);
}

// ---------- wiring ----------
function autoGrow() {
  const input = $("composerInput");
  input.style.height = "auto";
  input.style.height = Math.min(200, input.scrollHeight) + "px";
}
function toggleControls(show) {
  const app = $("app");
  const hidden = show === undefined ? !app.classList.contains("no-controls") : !show;
  app.classList.toggle("no-controls", hidden);
}
function toggleTheme() {
  const next = document.documentElement.dataset.theme === "light" ? "dark" : "light";
  applyTheme(next);
  saveSettings({ theme: next }, true);
}

function wire() {
  $("newChatBtn").addEventListener("click", () => newChat());
  $("searchInput").addEventListener("input", (event) => { state.search = event.target.value; renderChatList(); searchBodies(); });
  $("memoryBtn").addEventListener("click", openMemory);
  $("settingsBtn").addEventListener("click", openSettings);
  $("openSettings2").addEventListener("click", openSettings);
  $("bannerSettings").addEventListener("click", openSettings);
  $("bannerRetry").addEventListener("click", () => loadModels());
  $("refreshModels").addEventListener("click", () => loadModels());
  $("themeBtn").addEventListener("click", toggleTheme);
  $("controlsBtn").addEventListener("click", () => toggleControls());
  $("controlsClose").addEventListener("click", () => toggleControls(false));
  $("modelSelect").addEventListener("change", onModelChange);
  $("providerSelect").addEventListener("change", async (event) => {
    await setProvider(event.target.value);
    if (state.current && !state.current.messages.length) { state.current.provider = state.providerId; state.current.model = currentModel(); }
  });
  $("agyMode").addEventListener("change", (event) => saveSettings({ agyMode: event.target.value }, true));
  $("agyEffort").addEventListener("change", (event) => saveSettings({ agyEffort: event.target.value }, true));
  $("claudeCliMode").addEventListener("change", (event) => saveSettings({ claudeCliMode: event.target.value }, true));
  $("claudeCliEffort").addEventListener("change", (event) => saveSettings({ claudeCliEffort: event.target.value }, true));

  // sidebar filters, folders, studios
  $("folderFilter").addEventListener("change", (event) => { state.filterFolder = event.target.value; renderChatList(); });
  $("sortSelect").addEventListener("change", (event) => { saveSettings({ sortOrder: event.target.value }, true); renderChatList(); });
  $("foldersBtn").addEventListener("click", () => { renderFoldersModal(); $("foldersModal").showModal(); });
  $("foldersDone").addEventListener("click", () => $("foldersModal").close());
  const addFolder = async () => {
    const name = $("folderNewName").value.trim();
    if (!name) return;
    $("folderNewName").value = "";
    await createFolder(name);
  };
  $("folderAdd").addEventListener("click", addFolder);
  $("folderNewName").addEventListener("keydown", (event) => { if (event.key === "Enter") addFolder(); });
  document.querySelectorAll("[data-studio]").forEach((button) => button.addEventListener("click", () => openStudio(button.dataset.studio)));
  document.querySelectorAll("[data-studio-tab]").forEach((tab) => tab.addEventListener("click", () => showStudioTab(tab.dataset.studioTab)));
  $("studioDone").addEventListener("click", () => $("studioModal").close());
  $("studioOpenFolder").addEventListener("click", () => api("studio/reveal", { method: "POST", body: { kind: studio.kind } }).catch((error) => showBanner(error.message)));
  $("mcpAdd").addEventListener("click", addMcpServer);

  // image attachments: button, paste, drag & drop
  $("attachBtn").addEventListener("click", () => $("attachInput").click());
  $("attachInput").addEventListener("change", async (event) => { await addFiles([...event.target.files]); event.target.value = ""; });
  $("composerInput").addEventListener("paste", (event) => {
    const files = [...(event.clipboardData ? event.clipboardData.files : [])];
    if (files.length) { event.preventDefault(); addFiles(files); }
  });
  const chatPane = document.querySelector(".chat");
  chatPane.addEventListener("dragover", (event) => { if (event.dataTransfer && [...event.dataTransfer.types].includes("Files")) event.preventDefault(); });
  chatPane.addEventListener("drop", (event) => {
    const files = [...(event.dataTransfer ? event.dataTransfer.files : [])];
    if (files.length) { event.preventDefault(); addFiles(files); }
  });

  $("sendBtn").addEventListener("click", () => (state.streaming ? state.streaming.abort() : send()));
  const input = $("composerInput");
  input.addEventListener("input", () => { autoGrow(); saveWorkspace(); });
  input.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing) { event.preventDefault(); send(); }
  });

  const bindRange = (rangeId, outId, key, format) => {
    $(rangeId).addEventListener("input", (event) => {
      const value = Number(event.target.value);
      $(outId).textContent = format(value);
      saveSettings({ [key]: value });
    });
  };
  bindRange("tempRange", "tempOut", "temperature", (v) => v.toFixed(2));
  bindRange("topPRange", "topPOut", "topP", (v) => v.toFixed(2));
  bindRange("topKRange", "topKOut", "topK", (v) => (v ? String(v) : "Off"));
  $("enableThinking").addEventListener("change", (event) => saveSettings({ enableThinking: event.target.checked }, true));
  $("toolsEnabled").addEventListener("change", (event) => saveSettings({ toolsEnabled: event.target.checked }, true));
  bindRange("maxTokRange", "maxTokOut", "maxTokens", fmtInt);
  $("systemPrompt").addEventListener("input", (event) => saveSettings({ systemPrompt: event.target.value }));
  $("includeMemory").addEventListener("change", (event) => saveSettings({ includeMemory: event.target.checked }, true));
  $("showThinking").addEventListener("change", (event) => { saveSettings({ showThinking: event.target.checked }, true); renderMessages(); });

  // settings modal
  $("settingsDone").addEventListener("click", () => $("settingsModal").close());
  $("settingsSave").addEventListener("click", saveServerSettings);
  $("settingsClearKey").addEventListener("click", async () => {
    state.settings = (await api("settings", { method: "PUT", body: { apiKey: "" } })).settings;
    $("setApiKey").placeholder = "Not set";
    $("settingsStatus").textContent = "Saved API key removed.";
  });
  document.querySelectorAll("[data-theme-choice]").forEach((button) => button.addEventListener("click", () => {
    applyTheme(button.dataset.themeChoice);
    saveSettings({ theme: button.dataset.themeChoice }, true);
  }));

  // memory modal
  $("memoryDone").addEventListener("click", () => $("memoryModal").close());
  $("memoryOpenFolder").addEventListener("click", () => api("open-memory-folder", { method: "POST", body: {} }).catch(memoryError));
  $("memorySave").addEventListener("click", async () => {
    try {
      await api("memory/" + encodeURIComponent(state.memoryTopic), { method: "PUT", body: { content: $("memoryText").value } });
      await loadMemory();
      $("memoryStatus").textContent = "Saved.";
    } catch (error) { memoryError(error); }
  });
  $("memoryDelete").addEventListener("click", async (event) => {
    const button = event.currentTarget;
    if (button.dataset.armed !== "1") {
      button.dataset.armed = "1";
      button.textContent = "Really delete?";
      setTimeout(() => { button.dataset.armed = ""; button.textContent = "Delete"; }, 3000);
      return;
    }
    button.dataset.armed = "";
    button.textContent = "Delete";
    try {
      await api("memory/" + encodeURIComponent(state.memoryTopic), { method: "DELETE" });
      await loadMemory("memory");
    } catch (error) { memoryError(error); }
  });
  const remember = async () => {
    const entry = $("memoryQuick").value.trim();
    if (!entry) return;
    try {
      await api("memory-append", { method: "POST", body: { topic: state.memoryTopic, entry } });
      $("memoryQuick").value = "";
      await loadMemory();
    } catch (error) { memoryError(error); }
  };
  $("memoryRemember").addEventListener("click", remember);
  $("memoryQuick").addEventListener("keydown", (event) => { if (event.key === "Enter") remember(); });
  $("memoryNewBtn").addEventListener("click", async () => {
    const topic = $("memoryNewTopic").value.trim();
    if (!topic) return;
    try {
      const title = topic.replace(/[-_]+/g, " ").replace(/\b\w/g, (c) => c.toUpperCase());
      const saved = await api("memory/" + encodeURIComponent(topic), { method: "PUT", body: { content: `# ${title}\n` } });
      $("memoryNewTopic").value = "";
      await loadMemory(saved.name.replace(/\.md$/i, "").replace(/^MEMORY$/, "memory"));
    } catch (error) { memoryError(error); }
  });

  wireFeatures();
  document.addEventListener("keydown", (event) => {
    const mod = event.ctrlKey || event.metaKey;
    if (event.key === "Escape" && state.streaming && !document.querySelector("dialog[open]")) { state.streaming.abort(); return; }
    if (!mod) return;
    const key = event.key.toLowerCase();
    if (handleShortcut(key, event)) { event.preventDefault(); return; }
    if ((key === "n" || key === "k") && !event.shiftKey) { event.preventDefault(); newChat(); }
    else if (key === "m" && !event.shiftKey) { event.preventDefault(); openMemory(); }
    else if (key === ",") { event.preventDefault(); openSettings(); }
    else if (key === "d" && event.shiftKey) { event.preventDefault(); toggleTheme(); }
    else if (key === "\\") { event.preventDefault(); toggleControls(); }
  });
}

async function boot() {
  wire();
  try {
    state.info = await api("state");
    state.settings = state.info.settings;
  } catch (error) {
    showBanner("Zigvee backend is not responding: " + error.message);
    return;
  }
  applySettingsToControls();
  await loadUsage();
  if (window.innerWidth < 1180) toggleControls(false);
  state.providerId = state.settings.provider || "local";
  try { state.folders = (await api("folders")).folders || []; } catch { state.folders = []; }
  await loadProviders();
  await Promise.all([loadModels({ remember: false }), loadConversations()]);
  newChat();
  // Deep link: http://127.0.0.1:<port>/#chat=<id> reopens a saved conversation.
  await restoreWorkspace(new URLSearchParams(location.hash.slice(1)).get("chat"));
}
boot();
