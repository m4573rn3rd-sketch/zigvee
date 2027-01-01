// Zigvee desktop features around the chat: tools and approvals, sub-conversations, voice, token ledger, history,
// models, trainer, storage, studio extras. Loaded before app.js, whose helpers ($, api, state, …) are used at run time only.
"use strict";

const MEMORY_TOOLS = new Set(["save_memory", "read_memory", "list_memories", "forget_memory"]);
const FOLDER_ICONS = { folder: "📁", briefcase: "💼", terminal: "💻", sparkles: "✨", book: "📖", music: "🎵", photo: "🖼️", flask: "🧪", star: "⭐", house: "🏠" };
const folderIcon = (folder) => FOLDER_ICONS[folder.icon] || FOLDER_ICONS.folder;

// ---------- small DOM helpers ----------
function h(tag, props = {}, ...children) {
  const el = document.createElement(tag);
  for (const [key, value] of Object.entries(props || {})) {
    if (value === undefined || value === null) continue;
    if (key === "class") el.className = value;
    else if (key.startsWith("on")) el.addEventListener(key.slice(2), value);
    else if (key in el) el[key] = value;
    else el.setAttribute(key, value);
  }
  el.append(...children.flat().filter((child) => child !== null && child !== undefined && child !== false));
  return el;
}
function button(text, action, cls = "btn") { return h("button", { class: cls, type: "button", textContent: text, onclick: (event) => action(event.currentTarget) }); }
/// Delete-style button that needs a second click.
function armedButton(text, action) {
  return button(text, (el) => {
    if (el.dataset.armed) { el.dataset.armed = ""; el.textContent = text; action(); return; }
    el.dataset.armed = "1";
    el.textContent = "Really?";
    setTimeout(() => { el.dataset.armed = ""; el.textContent = text; }, 3000);
  }, "btn btn-danger");
}
function checkbox(text, checked, onchange) {
  return h("label", { class: "check" }, h("input", { type: "checkbox", checked, onchange: (event) => onchange(event.target.checked) }), " " + text);
}
const dialogs = {};
/// Creates (once) a dialog with a title, optional tabs and a Done button.
function dialog(id, title, cls = "") {
  if (dialogs[id]) return dialogs[id];
  const tabs = h("div", { class: "tabs", hidden: true });
  const extra = h("div", { class: "row" });
  const body = h("div", { class: "settings-body" });
  const el = h("dialog", { class: "modal " + cls, id }, h("header", { class: "modal-head" }, h("h1", { textContent: title }), tabs, h("span", { class: "spacer" }), extra,
    button("Done", () => el.close(), "btn btn-strong")), body);
  document.body.appendChild(el);
  return (dialogs[id] = { el, body, tabs, extra });
}
function showTabs(d, entries, active, onpick) {
  d.tabs.hidden = false;
  d.tabs.replaceChildren(...entries.map(([key, text]) => h("button", { class: "tab" + (key === active ? " on" : ""), textContent: text, onclick: () => onpick(key) })));
}
function fmtBytes(n) { return n >= 1e9 ? (n / 1e9).toFixed(2) + " GB" : n >= 1e6 ? (n / 1e6).toFixed(1) + " MB" : fmtInt(Math.ceil(n / 1000)) + " KB"; }
function fmtCount(n) { return n >= 1e6 ? (n / 1e6).toFixed(2) + "M" : n >= 1e4 ? (n / 1e3).toFixed(1) + "K" : fmtInt(n); }
function download(blob, name) {
  const link = h("a", { href: URL.createObjectURL(blob), download: name });
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 30000);
}
const safeName = (text) => (text || "chat").replace(/[\\/:*?"<>|\u0000-\u001f]/g, " ").trim().slice(0, 60) || "chat";
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/// The key arrives in the window address and is kept for this window only.
function sessionKey() {
  const params = new URLSearchParams(location.hash.slice(1));
  if (params.get("key")) {
    sessionStorage.setItem("zigvee-key", params.get("key"));
    params.delete("key");
    history.replaceState(null, "", location.pathname + (params.size ? "#" + params : ""));
  }
  return sessionStorage.getItem("zigvee-key") || "";
}

// ---------- local tools ----------
const DENIED = JSON.stringify({ error: "User denied execution of this tool. Do not retry this tool call; reply directly to the user." });
function toolPreview(name, args) {
  if (name === "run_command") return `${args.cwd ? "Folder: " + args.cwd + "\n" : ""}${args.command || ""}`;
  if (name === "write_file") return `${args.path || ""}\n\n${args.content || ""}`;
  return Object.entries(args).map(([key, value]) => `${key}: ${typeof value === "string" ? value : JSON.stringify(value)}`).join("\n") || "(no arguments)";
}
/// Resolves to "once" | "always" | "deny" | "cancel".
function askApproval(name, preview, signal) {
  return new Promise((resolve) => {
    const d = dialog("approvalModal", "Allow this tool?", "modal-approval");
    let answer = "deny"; // closing with Esc denies
    const pick = (value) => () => { answer = value; d.el.close(); };
    const deny = button("Deny", pick("deny"));
    d.el.querySelector(".modal-head").lastElementChild.hidden = true;
    d.body.replaceChildren(
      h("div", {}, h("strong", { textContent: name }), " wants to run on this PC:"),
      h("pre", { class: "approval-preview", textContent: preview }),
      h("div", { class: "row" }, button("Stop reply", pick("cancel")), h("span", { class: "spacer" }), deny,
        button("Always allow in this window", pick("always")), button("Allow once", pick("once"), "btn btn-strong")));
    const abort = () => { answer = "cancel"; d.el.close(); };
    signal.addEventListener("abort", abort);
    d.el.addEventListener("close", () => { signal.removeEventListener("abort", abort); resolve(answer); }, { once: true });
    d.el.showModal();
    deny.focus(); // so a key pressed while typing never approves anything
  });
}
async function runToolCall(call, controller) {
  const name = call.function.name;
  const message = { role: "tool", name, content: "", status: "", preview: "", output: "", result: "" };
  let args;
  try { args = JSON.parse(call.function.arguments || "{}"); } catch { args = null; }
  if (!args || typeof args !== "object" || Array.isArray(args)) {
    return { ...message, content: "invalid arguments", status: "Error", isError: true, result: JSON.stringify({ error: "The tool arguments were not valid JSON." }) };
  }
  message.preview = toolPreview(name, args).slice(0, 4000);
  let decision = "auto";
  if (controller.signal.aborted) decision = "cancel";
  else if (!state.approvedTools.has(name) && !(MEMORY_TOOLS.has(name) && state.settings.autoApproveMemory !== false)) decision = await askApproval(name, toolPreview(name, args), controller.signal);
  if (decision === "always") state.approvedTools.add(name);
  if (decision === "deny" || decision === "cancel") {
    if (decision === "cancel") controller.abort();
    message.status = decision === "deny" ? "Denied" : "Cancelled";
    message.content = message.status.toLowerCase();
    message.result = DENIED;
  } else {
    message.status = decision === "auto" ? "Auto-approved" : "Allowed";
    try {
      if (name === "generate_image") {
        const item = await generatePicture(args.prompt || "", args.aspect_ratio, controller.signal);
        message.imageId = item.id;
        message.content = "saved " + item.file;
        message.result = JSON.stringify({ ok: true, file: item.file, model: item.modelName });
      } else {
        const outcome = await api("tools/execute", { method: "POST", key: true, body: { name, args }, signal: controller.signal });
        message.content = (outcome.summary || "").replace(/\u001b\[[0-9;]*m/g, "");
        message.result = outcome.result;
        message.isError = outcome.isError || undefined;
      }
    } catch (error) {
      message.content = "error: " + error.message;
      message.isError = true;
      message.result = JSON.stringify({ error: error.message });
    }
    message.output = message.result.slice(0, 800);
  }
  api("tool-log", { method: "POST", body: { toolName: name, preview: message.preview, status: message.status, summary: message.content } }).catch(() => {});
  return message;
}

// ---------- pictures inside the chat ----------
async function pictureEngine() {
  if (!studio.catalog) studio.catalog = await api("studio/catalog");
  const saved = studio.catalog.image.find((m) => m.id === state.settings.studioImageModel);
  if (saved && studioRequirementMet(saved)) return saved.id;
  return (await api("tools")).imageEngine;
}
async function generatePicture(prompt, aspect, signal, onProgress = () => {}) {
  const model = await pictureEngine();
  if (!model) throw new Error("No picture engine is ready. Add a Gemini key or an MCP server in Settings, or a local image model in Models → Pictures.");
  const { jobId } = await api("studio/generate", { method: "POST", body: { kind: "image", model, prompt, aspect: aspect || "1:1" } });
  for (;;) {
    if (signal.aborted) { api("studio/cancel/" + jobId, { method: "POST", body: {} }).catch(() => {}); throw new Error("Cancelled."); }
    const { job } = await api("studio/jobs/" + jobId);
    if (job.error) throw new Error(job.error);
    if (job.done) return job.item;
    onProgress(job);
    await wait(900);
  }
}
async function sendPicture(prompt) {
  if (!prompt) { showBanner("Describe the picture first."); return; }
  if (!state.current) newChat();
  const convo = state.current;
  const reply = { role: "assistant", content: "Starting…", pending: true, modelLabel: "Picture" };
  convo.messages.push({ role: "user", content: prompt }, reply);
  titleFrom(convo, prompt);
  $("composerInput").value = "";
  renderMessages();
  const controller = new AbortController();
  setStreaming(controller);
  const started = Date.now();
  try {
    const item = await generatePicture(prompt, null, controller.signal, (job) => {
      reply.content = `${job.stage || "Working"} — ${Math.round((job.fraction || 0) * 100)}% · ${Math.round((Date.now() - started) / 1000)}s`;
      refreshLastMessage();
    });
    reply.content = "Here is the picture.";
    reply.imageId = item.id;
    reply.modelLabel = "Picture · " + (item.modelName || item.model);
  } catch (error) { reply.content = ""; reply.error = error.message; }
  delete reply.pending;
  setStreaming(null);
  renderMessages();
  await persistCurrent(convo);
}
function setPictureMode(on) {
  state.pictureMode = on;
  $("pictureModeBtn").classList.toggle("on", on);
  $("pictureModeBtn").setAttribute("aria-pressed", on);
  $("composerInput").placeholder = on ? "Describe a picture to draw…" : "Message Zigvee…";
}
function libraryImage(id, cls = "") {
  const img = h("img", { class: "library-image zoomable " + cls, alt: "Picture from the library", onclick: () => openLightbox(studio.library.find((i) => i.id === id) || { id, title: "Picture", file: "picture.png" }) });
  mediaBlobURL({ id }).then((url) => { img.src = url; }).catch(() => img.replaceWith(h("span", { class: "dim small", textContent: "(picture was deleted from the library)" })));
  return img;
}
async function openLightbox(item) {
  const d = dialog("lightboxModal", "Picture", "modal-studio");
  d.el.querySelector("h1").textContent = item.title || item.file || "Picture";
  const url = await mediaBlobURL(item);
  let zoom = 1;
  const img = h("img", { src: url, alt: item.prompt || item.title || "Picture" });
  const setZoom = (value) => { zoom = Math.max(1, Math.min(8, value)); img.style.width = zoom === 1 ? "" : zoom * 100 + "%"; img.classList.toggle("zoomed", zoom > 1); };
  const blob = async () => (await api("studio/file/" + item.id, { raw: true })).blob();
  d.extra.replaceChildren(
    button("−", () => setZoom(zoom / 1.4)), button("+", () => setZoom(zoom * 1.4)),
    button("Attach to chat", async () => { await addFiles([new File([await blob()], item.file || "picture.png", { type: (await blob()).type })]); d.el.close(); if ($("studioModal").open) $("studioModal").close(); }),
    button("Copy", async (el) => {
      const bitmap = await createImageBitmap(await blob());
      const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
      canvas.getContext("2d").drawImage(bitmap, 0, 0);
      await navigator.clipboard.write([new ClipboardItem({ "image/png": await canvas.convertToBlob({ type: "image/png" }) })]);
      el.textContent = "Copied";
    }),
    button("Save As…", async () => download(await blob(), item.file || "picture.png")));
  d.body.replaceChildren(h("div", { class: "lightbox", onwheel: (event) => { if (event.ctrlKey) { event.preventDefault(); setZoom(zoom * (event.deltaY < 0 ? 1.15 : 0.87)); } } }, img));
  if (!d.el.open) d.el.showModal();
}

// ---------- sub-conversations ----------
const subchat = { convo: null, parent: null };
const subView = { box: () => $("subMessages"), list: () => (subchat.parent ? subchat.parent.subMessages : []) };
function openSubchat(parent) {
  if (!(parent.content || "").trim()) return;
  subchat.convo = state.current;
  subchat.parent = parent;
  parent.subMessages = parent.subMessages || [];
  const d = dialog("subchatModal", "Sub-Conversation", "modal-studio");
  if (!$("subMessages")) {
    const input = h("textarea", { id: "subInput", rows: 1, placeholder: "Ask about this reply…", onkeydown: (event) => { if (event.key === "Enter" && !event.shiftKey && !event.isComposing) { event.preventDefault(); sendSub(); } } });
    d.body.className = "subchat-body";
    d.body.replaceChildren(h("div", { class: "sub-anchor", id: "subAnchor" }), h("section", { class: "messages", id: "subMessages" }),
      h("footer", { class: "composer" }, input, h("button", { class: "send-btn", id: "subSend", onclick: () => (state.streaming ? state.streaming.abort() : sendSub()) })));
    d.extra.replaceChildren(
      armedButton("Clear", () => { if (state.streaming) return; subchat.parent.subMessages = []; delete subchat.parent.agyConversationId; delete subchat.parent.claudeSessionId; persistCurrent(subchat.convo); renderSubchat(); }),
      button("Add Recap to Main", () => addRecap()));
    d.el.querySelector(".modal-head").lastElementChild.textContent = "Return to Main";
    d.el.addEventListener("close", () => { renderMessages(); saveWorkspace(); });
  }
  setStreaming(state.streaming);
  renderSubchat();
  if (!d.el.open) d.el.showModal();
  $("subInput").focus();
  saveWorkspace();
}
function renderSubchat() {
  const box = $("subMessages");
  if (!box || !subchat.parent) return;
  $("subAnchor").innerHTML = renderMarkdown(splitThinking(subchat.parent.content).content);
  box.replaceChildren(...subView.list().map((message) => messageElement(message, subView)));
  if (!box.childElementCount) box.append(h("div", { class: "empty", textContent: "Ask a follow-up about the reply above. The main chat stays as it is, and the model still sees all of it." }));
  box.scrollTop = box.scrollHeight;
}
async function sendSub(text = $("subInput").value.trim()) {
  const { convo, parent } = subchat;
  if (state.streaming || !text) return;
  if (!currentModel()) { showBanner("No model selected."); return; }
  if (convo.provider !== state.providerId) { delete parent.agyConversationId; delete parent.claudeSessionId; }
  convo.provider = state.providerId;
  convo.model = currentModel();
  parent.subMessages.push({ role: "user", content: text });
  $("subInput").value = "";
  renderSubchat();
  await runTurn({ convo, list: parent.subMessages, session: parent, view: subView, focus: splitThinking(parent.content).content, before: convo.messages });
  await persistCurrent(convo);
}
async function addRecap() {
  const { convo, parent } = subchat;
  const thread = parent.subMessages.filter((m) => (m.role === "user" || m.role === "assistant") && !m.error && splitThinking(m.content || "").content.trim());
  if (state.streaming || !thread.length) return;
  const lines = thread.slice(-4).map((m) => {
    const text = splitThinking(m.content).content;
    return `**${m.role === "user" ? "Follow-up" : "Sub-reply"}:** ${text.length > 600 ? text.slice(0, 600) + "…" : text}`;
  });
  convo.messages.push({ role: "assistant", content: "From sub-conversation thread:\n\n" + lines.join("\n\n"), modelLabel: "Sub-chat Recap" });
  await persistCurrent(convo);
  dialogs.subchatModal.el.close();
}

// ---------- voice ----------
const voice = {
  spoken: 0, recognition: null, silence: 0, prefix: "",
  clean(text) {
    return text.replace(/```[\s\S]*?```/g, " (code snippet omitted) ").replace(/\[([^\]]+)\]\([^)]+\)/g, "$1").replace(/[`]|\*\*|__/g, "")
      .replace(/^\s{0,3}#{1,6}\s+/gm, "").replace(/^\s*[-*•]\s+/gm, "").replace(/\s+/g, " ").trim();
  },
  say(text) {
    const clean = this.clean(text);
    if (!clean || !window.speechSynthesis) return;
    const utterance = new SpeechSynthesisUtterance(clean);
    const chosen = speechSynthesis.getVoices().find((v) => v.name === state.settings.voiceName);
    if (chosen) { utterance.voice = chosen; utterance.lang = chosen.lang; }
    utterance.rate = Number(state.settings.voiceRate) || 1;
    utterance.onstart = () => { $("stopSpeaking").hidden = false; };
    utterance.onend = utterance.onerror = () => { if (!speechSynthesis.pending) $("stopSpeaking").hidden = true; };
    speechSynthesis.speak(utterance);
  },
  speak(text) { this.stop(); this.say(text); },
  stop() { if (window.speechSynthesis) speechSynthesis.cancel(); $("stopSpeaking").hidden = true; },
  /// Speaks finished sentences while the reply is still streaming; code blocks are held back until they close.
  stream(content) {
    if (!state.settings.speakReplies) return;
    this.pendingText = content;
    const rest = content.slice(this.spoken);
    if ((rest.match(/```/g) || []).length % 2) return;
    let end = 0;
    for (const match of rest.matchAll(/\n\s*\n|[.!?](?=\s)/g)) if (match.index + match[0].length >= 12) end = match.index + match[0].length;
    if (end) { this.say(rest.slice(0, end)); this.spoken += end; }
  },
  finish(cancelled) {
    if (state.settings.speakReplies && !cancelled && this.pendingText) this.say(this.pendingText.slice(this.spoken));
    this.spoken = 0;
    this.pendingText = "";
  },
  listen() {
    if (this.recognition) { this.recognition.stop(); return; }
    const Recognition = window.SpeechRecognition || window.webkitSpeechRecognition;
    if (!Recognition) { showBanner("Voice input is not available in this window."); return; }
    this.stop();
    const input = $("composerInput");
    this.prefix = input.value.trim();
    const recognition = new Recognition();
    recognition.lang = navigator.language || "en-US";
    recognition.continuous = true;
    recognition.interimResults = true;
    recognition.onresult = (event) => {
      const text = [...event.results].map((r) => r[0].transcript).join("").trim();
      input.value = [this.prefix, text].filter(Boolean).join(" ");
      autoGrow();
      clearTimeout(this.silence);
      if (state.settings.voiceAutoSend && text) this.silence = setTimeout(() => { recognition.stop(); send(); }, 1800);
    };
    recognition.onerror = (event) => {
      if (event.error === "not-allowed") showBanner("Microphone access is blocked. Allow it for Zigvee in Windows Settings → Privacy → Microphone.");
      else if (!["aborted", "no-speech"].includes(event.error)) showBanner("Voice input stopped: " + event.error);
    };
    recognition.onend = () => { clearTimeout(this.silence); this.recognition = null; $("micBtn").classList.remove("on"); $("micBtn").setAttribute("aria-pressed", "false"); };
    this.recognition = recognition;
    $("micBtn").classList.add("on");
    $("micBtn").setAttribute("aria-pressed", "true");
    recognition.start();
  },
};

// ---------- token ledger ----------
function emptyLedger() {
  const zero = () => ({ promptTokens: 0, completionTokens: 0, requests: 0 });
  return { local: zero(), cloudTotal: zero(), cloudByProvider: {} };
}
async function loadUsage() {
  try { state.usage.allTime = (await api("usage")).usage; } catch { /* shown as zero */ }
  renderUsage();
}
function recordUsage(providerId, prompt, completion) {
  const add = (counter) => { counter.promptTokens += prompt; counter.completionTokens += completion; counter.requests += 1; };
  const session = state.usage.session;
  if (providerId === "local") add(session.local);
  else {
    const key = providerId.startsWith("mcp:") ? "mcp" : providerId;
    add(session.cloudTotal);
    add(session.cloudByProvider[key] = session.cloudByProvider[key] || { promptTokens: 0, completionTokens: 0, requests: 0 });
  }
  api("usage", { method: "POST", body: { provider: providerId, prompt, completion } }).then((data) => { state.usage.allTime = data.usage; renderUsage(); }).catch(() => {});
  renderUsage();
}
function renderUsage() {
  const ledger = state.usage[state.usageScope];
  const names = { gemini: "Gemini", openai: "OpenAI", claude: "Claude API", mcp: "MCP servers", agy: "Antigravity CLI", claudecli: "Claude CLI" };
  const row = (name, c) => h("div", { class: "row", title: `${fmtInt(c.requests)} replies` }, h("span", { textContent: name }), h("strong", { textContent: `${fmtCount(c.promptTokens)} in · ${fmtCount(c.completionTokens)} out` }));
  const scope = (key, text) => h("button", { class: "tab" + (state.usageScope === key ? " on" : ""), textContent: text, onclick: () => { state.usageScope = key; renderUsage(); } });
  $("usageCard").replaceChildren(
    h("div", { class: "row" }, h("div", { class: "tabs" }, scope("session", "Session"), scope("allTime", "All time")),
      armedButton("Reset", async () => {
        if (state.usageScope === "session") state.usage.session = emptyLedger();
        else state.usage.allTime = (await api("usage", { method: "DELETE" })).usage;
        renderUsage();
      })),
    row("On this PC / local server", ledger.local), row("Cloud & remote", ledger.cloudTotal),
    ...Object.entries(ledger.cloudByProvider).map(([key, c]) => row("  " + (names[key] || key), c)));
}

// ---------- workspace, sidebar, search ----------
let workspaceTimer = 0;
function saveWorkspace() {
  clearTimeout(workspaceTimer);
  workspaceTimer = setTimeout(() => {
    const convo = state.current;
    const open = dialogs.subchatModal && dialogs.subchatModal.el.open && subchat.convo === convo;
    const app = $("app").classList;
    api("workspace", { method: "PUT", body: { chatId: convo && convo.messages.length ? convo.id : "", subIndex: open ? convo.messages.indexOf(subchat.parent) : -1, draft: $("composerInput").value,
      filterFolder: state.filterFolder, collapsed: state.workspace.collapsed, noControls: app.contains("no-controls"), noSidebar: app.contains("no-sidebar") } }).catch(() => {});
  }, 500);
}
async function restoreWorkspace(linked) {
  let saved = {};
  try { saved = (await api("workspace")).workspace || {}; } catch { /* start fresh */ }
  state.workspace.collapsed = Array.isArray(saved.collapsed) ? saved.collapsed : [];
  $("app").classList.toggle("no-sidebar", !!saved.noSidebar);
  if (saved.noControls) toggleControls(false);
  if (folderById(saved.filterFolder) || saved.filterFolder === "unfiled") state.filterFolder = saved.filterFolder;
  renderFilters();
  renderChatList();
  const fresh = new URLSearchParams(location.hash.slice(1)).has("new");
  const wanted = linked || (fresh ? "" : saved.chatId);
  if (wanted && state.conversations.some((c) => c.id === wanted)) {
    await openConversation(wanted);
    const parent = !linked && state.current.messages[saved.subIndex];
    if (parent && parent.role === "assistant") openSubchat(parent);
  }
  if (!fresh && saved.draft && !$("composerInput").value) { $("composerInput").value = saved.draft; autoGrow(); }
}
function toggleSidebar() { $("app").classList.toggle("no-sidebar"); saveWorkspace(); }
function newWindow() {
  const key = sessionKey();
  window.open(`${location.origin}/#new=1${key ? "&key=" + key : ""}`, "_blank", "popup,width=1200,height=820");
}
function folderHeader(list, folder, count) {
  const id = folder ? folder.id : "unfiled";
  const collapsed = state.workspace.collapsed.includes(id);
  const head = h("div", { class: "folder-head" },
    h("button", { class: "folder-toggle", "aria-expanded": String(!collapsed), onclick: () => {
      state.workspace.collapsed = collapsed ? state.workspace.collapsed.filter((x) => x !== id) : [...state.workspace.collapsed, id];
      saveWorkspace();
      renderChatList();
    } }, h("span", { class: "chevron", textContent: collapsed ? "▸" : "▾" }), folder ? `${folderIcon(folder)} ${folder.name}` : "Unfiled", h("span", { class: "dim small", textContent: " " + count })),
    folder && h("button", { class: "icon-btn", title: "New chat in " + folder.name, "aria-label": "New chat in " + folder.name, textContent: "+", onclick: () => newChat(folder.id) }));
  if (folder && folder.colorHex) head.style.borderLeftColor = folder.colorHex;
  list.appendChild(head);
  return !collapsed;
}
let searchTimer = 0;
function searchBodies() {
  clearTimeout(searchTimer);
  const query = state.search.trim();
  if (query.length < 2 || query.startsWith("#")) { state.bodyMatches = null; return; }
  searchTimer = setTimeout(async () => {
    try {
      const { ids } = await api("search?q=" + encodeURIComponent(query));
      if (state.search.trim() !== query) return;
      state.bodyMatches = new Set(ids);
      renderChatList();
    } catch { /* title search still works */ }
  }, 250);
}

// ---------- history, import and export ----------
const APPLE_EPOCH = 978307200; // the Mac app stores dates as seconds since 2001
function chatToMac(convo) {
  const message = (m) => ({
    id: uuid().toUpperCase(), role: m.role, content: m.error ? "" : splitThinking(m.content || "").content, thinking: m.thinking || splitThinking(m.content || "").thinking,
    stats: m.stats || "", toolName: m.name || null, modelLabel: m.modelLabel || null,
    contextContent: m.output ? `${m.content} | output: ${m.output}` : null, generatedImagePaths: [], subMessages: (m.subMessages || []).map(message),
  });
  return { id: convo.id, title: convo.title, createdAt: convo.createdAt / 1000 - APPLE_EPOCH, updatedAt: convo.updatedAt / 1000 - APPLE_EPOCH, modelName: convo.model || "",
    messages: convo.messages.filter((m) => !m.error).map(message), isPinned: !!convo.pinned, hasCustomTitle: !!convo.titleLocked, tags: convo.tags || [], agyConversationID: convo.agyConversationId || null };
}
function chatToMarkdown(convo) {
  const lines = ["# Zigvee Conversation", "", `- Model: \`${convo.model || "unknown"}\``, `- Title: ${convo.title}`, ""];
  for (const m of convo.messages) {
    if (m.error) continue;
    const parts = m.thinking ? { thinking: m.thinking, content: m.content || "" } : splitThinking(m.content || "");
    lines.push(m.role === "user" ? "## User" : m.role === "tool" ? `## Tool (\`${m.name}\`)` : "## Assistant", "");
    if (m.role === "assistant" && parts.thinking.trim()) lines.push("<details><summary>Thinking</summary>", "", parts.thinking.trim(), "", "</details>", "");
    for (const file of m.files || []) lines.push(`*Attached: ${file.name}*`, "");
    lines.push(parts.content.trim(), "");
  }
  return lines.join("\n");
}
function chatsFromFile(name, text) {
  if (/\.(md|markdown|txt)$/i.test(name)) {
    const messages = [];
    const model = (text.match(/^- Model: `([^`]*)`/m) || [])[1] || "";
    for (const section of text.split(/^(?=## (?:User|Assistant|Tool \(`[^`]*`\))\s*$)/m)) {
      const head = section.match(/^## (User|Assistant|Tool) ?(?:\(`([^`]*)`\))?\s*\n/);
      if (!head) continue;
      let content = section.slice(head[0].length);
      let thinking = "";
      content = content.replace(/^\s*<details><summary>Thinking<\/summary>([\s\S]*?)<\/details>/, (_, t) => { thinking = t.trim(); return ""; }).trim();
      const message = { role: head[1].toLowerCase(), content };
      if (thinking) message.thinking = thinking;
      if (head[2]) message.name = head[2];
      messages.push(message);
    }
    return messages.length ? [{ title: (text.match(/^- Title: (.+)$/m) || [])[1] || name.replace(/\.\w+$/, ""), model, messages }] : [];
  }
  const data = JSON.parse(text);
  const list = Array.isArray(data) ? (data[0] && data[0].messages ? data : [{ messages: data }]) : data.sessions || data.conversations || [data];
  const convert = (m) => {
    if (!m || !["user", "assistant", "tool"].includes(m.role) || typeof m.content !== "string") return null;
    const out = { role: m.role, content: m.content };
    if (m.thinking) out.thinking = String(m.thinking);
    if (m.stats) out.stats = String(m.stats);
    if (m.modelLabel) out.modelLabel = String(m.modelLabel);
    if (m.role === "tool") { out.name = String(m.toolName || m.name || "tool"); out.output = String(m.contextContent || m.output || "").slice(0, 800); }
    if (Array.isArray(m.files)) out.files = m.files.filter((f) => f && typeof f.text === "string").map((f) => ({ name: String(f.name), text: f.text }));
    if (Array.isArray(m.images)) out.images = m.images.filter((i) => i && /^image\/[a-z]+$/.test(i.mime) && /^[A-Za-z0-9+/=]+$/.test(i.base64)).map((i) => ({ mime: i.mime, base64: i.base64 }));
    const sub = (Array.isArray(m.subMessages) ? m.subMessages : []).map(convert).filter(Boolean);
    if (sub.length) out.subMessages = sub;
    return out;
  };
  const date = (value) => (typeof value === "number" ? (value > 1e11 ? value : (value + APPLE_EPOCH) * 1000) : Date.parse(value) || Date.now());
  return list.filter((s) => s && Array.isArray(s.messages)).map((s) => ({
    title: String(s.title || name.replace(/\.\w+$/, "")), model: String(s.modelName || s.model || ""), createdAt: s.createdAt && date(s.createdAt), updatedAt: s.updatedAt && date(s.updatedAt),
    tags: normalizeTags(Array.isArray(s.tags) ? s.tags : []), pinned: !!(s.isPinned || s.pinned), messages: s.messages.map(convert).filter(Boolean),
  })).filter((s) => s.messages.length);
}
async function importChats(files) {
  let count = 0;
  const problems = [];
  for (const file of files) {
    try {
      const chats = chatsFromFile(file.name, await file.text());
      if (!chats.length) throw new Error("no chat found");
      for (const chat of chats) {
        const id = uuid(); // always a new chat, so an import never replaces an existing one
        await api("conversations/" + id, { method: "PUT", body: { provider: "local", createdAt: Date.now(), updatedAt: Date.now(), ...JSON.parse(JSON.stringify(chat)), id, titleLocked: true } });
        count++;
      }
    } catch (error) { problems.push(`${file.name}: ${error.message}`); }
  }
  await loadConversations();
  return `Imported ${count} chat${count === 1 ? "" : "s"}.${problems.length ? " Skipped " + problems.join("; ") : ""}`;
}
function savePDF(data, name) {
  const bytes = Uint8Array.from(atob(data.pdf), (c) => c.charCodeAt(0));
  download(new Blob([bytes], { type: "application/pdf" }), safeName(name) + ".pdf");
  if (data.missing) showBanner(`The PDF was saved, but ${fmtInt(data.missing)} character${data.missing === 1 ? "" : "s"} (such as emoji or non-Latin letters) had to be replaced with "?".`);
}
async function exportChat(id, format) {
  if (format === "pdf") { savePDF(await api("chat-pdf/" + id), ((state.conversations.find((c) => c.id === id)) || {}).title); return; }
  const convo = state.current && state.current.id === id ? state.current : (await api("conversations/" + id)).conversation;
  if (format === "md") download(new Blob([chatToMarkdown(convo)], { type: "text/markdown" }), safeName(convo.title) + ".md");
  else download(new Blob([JSON.stringify(chatToMac(convo), null, 2)], { type: "application/json" }), safeName(convo.title) + ".json");
}
async function openHistory(tab = "chats") {
  const d = dialog("historyModal", "History", "modal-wide");
  showTabs(d, [["chats", "Conversations"], ["tools", "Tool log"]], tab, openHistory);
  if (!d.el.open) d.el.showModal();
  const status = h("span", { class: "dim small" });
  if (tab === "tools") {
    const { records } = await api("tool-log");
    d.extra.replaceChildren(armedButton("Clear log", async () => { await api("tool-log", { method: "DELETE" }); openHistory("tools"); }));
    d.body.replaceChildren(...(records.length ? records.map((r) => h("details", { class: "log-row" },
      h("summary", {}, h("strong", { textContent: r.toolName }), h("span", { class: "dim", textContent: ` ${r.summary} ` }), h("span", { class: "pill", textContent: r.status }),
        h("span", { class: "dim small", textContent: " " + new Date(r.timestamp).toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" }) })),
      h("pre", { textContent: r.preview }))) : [h("div", { class: "list-empty", textContent: "No tool has been used yet." })]));
    return;
  }
  const picker = h("input", { type: "file", multiple: true, accept: ".json,.md,.markdown", hidden: true, onchange: async (event) => { const text = await importChats([...event.target.files]); await openHistory("chats"); $("historyStatus").textContent = text; } });
  d.extra.replaceChildren(picker, button("Import…", () => picker.click()), button("Export all", async () => {
    const all = [];
    for (const c of state.conversations) all.push(chatToMac((await api("conversations/" + c.id)).conversation));
    download(new Blob([JSON.stringify(all, null, 2)], { type: "application/json" }), "zigvee-history.json");
  }));
  status.id = "historyStatus";
  d.body.replaceChildren(h("div", { class: "row" }, h("span", { class: "dim small", textContent: "Import .json or .md chats, including exports from the Mac app." }), status),
    ...sortedConversations(state.conversations).map((c) => h("div", { class: "list-row" },
      h("div", { class: "grow" }, h("strong", { textContent: c.title || "New chat" }), h("div", { class: "dim small", textContent: `${c.model || ""} · ${c.messageCount} messages · ${timeLabel(c.updatedAt)}` })),
      button("Open", () => { d.el.close(); openConversation(c.id); }), button("Markdown", () => exportChat(c.id, "md")), button("PDF", () => exportChat(c.id, "pdf").catch((error) => { status.textContent = error.message; })), button("JSON", () => exportChat(c.id, "json")),
      armedButton("Delete", async () => { await api("conversations/" + c.id, { method: "DELETE" }); if (state.current && state.current.id === c.id) newChat(); await loadConversations(); openHistory("chats"); }))));
}

// ---------- settings: storage, tools, voice ----------
async function renderSettingsExtras() {
  const box = $("settingsExtras");
  const status = h("div", { class: "dim small" });
  let storage = [];
  try { storage = (await api("storage")).storage; } catch (error) { status.textContent = error.message; }
  const change = async (key, value) => {
    try {
      state.settings = (await api("settings", { method: "PUT", body: { [key]: value } })).settings;
      await renderSettingsExtras();
      if (key === "chatsDirectory") loadConversations();
    } catch (error) { status.textContent = error.message; }
  };
  const voices = window.speechSynthesis ? speechSynthesis.getVoices() : [];
  const rate = h("input", { type: "range", min: 0.5, max: 2, step: 0.1, value: state.settings.voiceRate || 1, oninput: (event) => { rateOut.textContent = Number(event.target.value).toFixed(1) + "×"; saveSettings({ voiceRate: Number(event.target.value) }); } });
  const rateOut = h("output", { textContent: Number(state.settings.voiceRate || 1).toFixed(1) + "×" });
  const voiceSelect = selectOf([["", "Windows default"], ...voices.map((v) => [v.name, v.name])], state.settings.voiceName || "");
  voiceSelect.addEventListener("change", () => saveSettings({ voiceName: voiceSelect.value }, true));
  box.replaceChildren(
    h("h2", { textContent: "Local Tools" }),
    h("div", { class: "dim small", textContent: "Models can run commands, read and write files, use Markdown memory and draw pictures. You see each use first and choose whether to allow it." }),
    checkbox("Run memory tools without asking", state.settings.autoApproveMemory !== false, (on) => saveSettings({ autoApproveMemory: on }, true)),
    h("div", { class: "row" }, button("Reset tool approvals", (el) => { state.approvedTools.clear(); el.textContent = "Approvals reset"; }),
      h("span", { class: "dim small", textContent: state.approvedTools.size ? "Always allowed now: " + [...state.approvedTools].join(", ") : "Nothing is always allowed." })),
    h("h2", { textContent: "Voice" }),
    checkbox("Read replies aloud", !!state.settings.speakReplies, (on) => { saveSettings({ speakReplies: on }, true); if (!on) voice.stop(); }),
    checkbox("Send voice input after a pause", !!state.settings.voiceAutoSend, (on) => saveSettings({ voiceAutoSend: on }, true)),
    field("Voice", voiceSelect),
    h("label", { class: "slider" }, h("span", { textContent: "Speed" }), rateOut, rate),
    h("div", { class: "row" }, button("Test voice", () => voice.speak("Hello! Zigvee spoken responses are enabled on your PC.")), button("Stop", () => voice.stop())),
    h("div", { class: "dim small", textContent: "Voice input uses Edge speech recognition, which sends the recorded audio to Microsoft. Voices marked “Online” send the reply text to Microsoft too." }),
    h("h2", { textContent: "Storage" }),
    ...storage.map((entry) => h("div", { class: "list-row" }, h("div", { class: "grow" }, h("strong", { textContent: entry.title }), h("div", { class: "mono dim", textContent: entry.path })),
      button("Choose…", async (el) => {
        if (state.info.platform !== "windows") { const path = await askText(entry.title, { hint: "Full folder path", value: entry.path }); if (path) change(entry.key, path); return; }
        el.disabled = true;
        try { state.settings = (await api("storage/" + entry.key, { method: "POST", body: { action: "pick" } })).settings; await renderSettingsExtras(); if (entry.key === "chatsDirectory") loadConversations(); } catch (error) { status.textContent = error.message; el.disabled = false; }
      }), button("Open", () => api("storage/" + entry.key, { method: "POST", body: { action: "reveal" } })), entry.custom && button("Reset", () => change(entry.key, "")))),
    h("div", { class: "dim small", textContent: "Changing a folder does not move the files already in the old one." }), status);
}

// ---------- folders opened to the Claude CLI ----------
function renderClaudeFolders(problem = "") {
  const folders = state.settings.claudeCliFolders || [];
  const save = async (list) => {
    try { state.settings = (await api("settings", { method: "PUT", body: { claudeCliFolders: list } })).settings; renderClaudeFolders(); } catch (error) { renderClaudeFolders(error.message); }
  };
  const input = h("input", { type: "text", placeholder: "D:\\ or a folder path", spellcheck: false, "aria-label": "Folder path", onkeydown: (event) => { if (event.key === "Enter" && input.value.trim()) save([...folders, input.value]); } });
  $("claudeFolders").replaceChildren(
    ...folders.map((path) => h("div", { class: "row" }, h("span", { class: "mono", textContent: path }), button("Remove", () => save(folders.filter((f) => f !== path))))),
    input, h("div", { class: "row" }, button("Add folder", () => { if (input.value.trim()) save([...folders, input.value]); }, "btn btn-strong"),
      state.info.platform === "windows" && button("Browse…", async (el) => { el.disabled = true; try { const { path } = await api("pick-folder", { method: "POST", body: {} }); if (path) await save([...folders, path]); } catch (error) { renderClaudeFolders(error.message); } el.disabled = false; })),
    problem ? h("div", { class: "status-bad small", textContent: problem }) : "");
}

// ---------- remote MCP tools ----------
async function openMcpTools(server) {
  const d = dialog("mcpToolsModal", "MCP Tools");
  d.el.querySelector("h1").textContent = "Tools on " + server.name;
  d.body.replaceChildren(h("div", { class: "dim", textContent: "Loading…" }));
  if (!d.el.open) d.el.showModal();
  try {
    const { tools } = await api(`mcp-servers/${server.id}/tools`);
    d.body.replaceChildren(...(tools.length ? tools.map((tool) => {
      const schema = (tool.inputSchema && tool.inputSchema.properties) || {};
      const args = h("textarea", { rows: 3, class: "mono", value: JSON.stringify(Object.fromEntries(Object.keys(schema).map((key) => [key, schema[key].type === "number" || schema[key].type === "integer" ? 0 : ""])), null, 2) });
      const output = h("pre", { class: "approval-preview", hidden: true });
      return h("details", { class: "log-row" }, h("summary", {}, h("strong", { textContent: tool.name }), h("span", { class: "dim", textContent: " " + (tool.description || "").slice(0, 160) })),
        field("Arguments (JSON)", args), button("Run", async (el) => {
          el.disabled = true;
          output.hidden = false;
          output.textContent = "Running…";
          try {
            const { result } = await api(`mcp-servers/${server.id}/call`, { method: "POST", body: { name: tool.name, args: JSON.parse(args.value || "{}") } });
            output.textContent = ((result.content || []).map((c) => c.text || `[${c.type}]`).join("\n") || JSON.stringify(result, null, 2)).slice(0, 20000);
          } catch (error) { output.textContent = error.message; }
          el.disabled = false;
        }, "btn btn-strong"), output);
    }) : [h("div", { class: "dim", textContent: "This server offers no tools." })]));
  } catch (error) { d.body.replaceChildren(h("div", { class: "status-bad", textContent: error.message })); }
}

// ---------- model manager ----------
const models = { tab: "get", data: null, timer: 0, query: "", results: null, repo: "", files: null, memory: 0 };
async function openModels(tab = models.tab) {
  models.tab = tab;
  const d = dialog("modelsModal", "Models", "modal-wide");
  showTabs(d, [["get", "Download"], ["chat", "On this PC"], ["music", "Music"], ["image", "Pictures"], ["share", "Share over MCP"]], tab, openModels);
  if (!d.el.open) d.el.showModal();
  try { models.data = await api("model-manager"); renderModels(); } catch (error) { d.body.replaceChildren(h("div", { class: "status-bad", textContent: error.message })); }
  watchTransfers();
}
async function modelAction(path, body, done) {
  const status = $("modelsStatus");
  status.textContent = "";
  try {
    const result = await api("model-manager/" + path, { method: "POST", body });
    if (result.catalog) models.data = result; else models.data = await api("model-manager");
    renderModels();
    if (done) $("modelsStatus").textContent = done(result);
    watchTransfers();
    return result;
  } catch (error) { $("modelsStatus").textContent = error.message; }
}
function watchTransfers() {
  clearTimeout(models.timer);
  const active = () => models.data && (models.data.transfers.some((t) => !t.done) || models.data.llama.status === "starting");
  if (!active()) return;
  models.timer = setTimeout(async () => {
    try {
      const { transfers, llama } = await api("model-manager/transfers");
      const finished = transfers.filter((t) => t.done).length !== models.data.transfers.filter((t) => t.done).length || llama.status !== models.data.llama.status;
      models.data.transfers = transfers;
      if (finished) {
        models.data = await api("model-manager");
        if (dialogs.modelsModal.el.open) renderModels();
        await loadProviders();
        if ($("studioModal").open && !studio.jobs[studio.kind]) renderStudioForm();
        if (state.providerId === "local" && !state.streaming) loadModels();
      } else renderTransfers();
    } catch { /* try again */ }
    watchTransfers();
  }, 1000);
}
function renderTransfers() {
  const box = $("modelTransfers");
  if (!box) return;
  const list = models.data.transfers;
  box.replaceChildren(...list.map((t) => h("div", { class: "progress" },
    h("div", { class: "row" }, h("strong", { textContent: t.name }), h("span", { class: "spacer" }), !t.done && button("Cancel", () => modelAction("cancel", { id: t.id })),
      t.done && !t.error && t.kind === "ollama" && button("Use", () => useLocalModel(/:[^/]+$/.test(t.name) ? t.name : t.name + ":latest"), "btn btn-strong")),
    !t.done && h("progress", { max: t.total || 1, value: t.total ? t.received : 0 }),
    h("div", { class: "small " + (t.error ? "status-bad" : "dim"), textContent: t.error || (t.done ? "Complete" + (t.kind === "llm" ? ": it is under On this PC." : "") : `${t.status}${t.total ? ` · ${fmtBytes(t.received)} of ${fmtBytes(t.total)}` : ""}`) }))),
    list.some((t) => t.done) ? button("Clear finished", () => modelAction("clear", {})) : "");
}
function useLocalModel(name) {
  dialogs.modelsModal.el.close();
  return setProvider("local").then(() => { selectModelValue(state.models.find((m) => m.toLowerCase() === name.toLowerCase()) || name); onModelChange(); });
}
async function searchModels(query) {
  models.query = query.trim();
  if (!models.query) return;
  models.results = null; models.repo = ""; models.searching = true;
  renderModels();
  try { models.results = (await api("model-manager/search?q=" + encodeURIComponent(models.query))).results; models.problem = ""; } catch (error) { models.problem = error.message; }
  models.searching = false;
  renderModels();
}
async function openRepo(id) {
  if (models.repo === id) { models.repo = ""; renderModels(); return; }
  models.repo = id; models.files = null; models.problem = "";
  renderModels();
  try {
    const found = await api("model-manager/repo?id=" + encodeURIComponent(id));
    if (models.repo !== id) return;
    models.files = found.files; models.memory = found.memory;
  } catch (error) { models.files = []; models.problem = error.message; }
  renderModels();
}
/// The buttons that fetch one model: straight into Ollama when it is running, otherwise as a file.
function getButtons(m, installed) {
  const data = models.data, busy = data.transfers.some((t) => !t.done && (t.name === m.ollama || t.name === m.file));
  if (busy) return [h("span", { class: "pill", textContent: "Downloading" })];
  const ollama = data.ollama.reachable && m.ollama;
  return [
    ollama && (installed.has(m.ollama.toLowerCase()) ? h("span", { class: "pill", textContent: "Installed" }) : button("Download", () => modelAction("pull", { name: m.ollama }), "btn btn-strong")),
    data.files.some((f) => f.file === m.file) ? h("span", { class: "pill", textContent: "File saved" }) : button(ollama ? "File only" : "Download file", () => modelAction("download", { kind: "llm", url: m.url, file: m.file }), ollama ? "btn" : "btn btn-strong")];
}
function renderModels() {
  const d = dialogs.modelsModal, data = models.data, image = models.tab === "image";
  const row = (title, detail, ...actions) => h("div", { class: "list-row" }, h("div", { class: "grow" }, h("strong", { textContent: title }), h("div", { class: "dim small", textContent: detail })), ...actions);
  const status = h("div", { class: "dim small", id: "modelsStatus", role: "status" });
  const transfers = h("div", { class: "stack", id: "modelTransfers" });
  const url = h("input", { type: "url", placeholder: "https://…/model.gguf", spellcheck: false });
  const custom = h("div", { class: "row" }, url, button("Download", () => modelAction("download", { kind: image ? "image" : "llm", url: url.value.trim() })));
  const parts = [status, transfers];
  const installed = new Set(data.ollama.models.map((m) => m.name.toLowerCase()));
  if (models.tab === "get") {
    const query = h("input", { type: "search", value: models.query, placeholder: "Search Hugging Face, e.g. qwen, coder, mistral", spellcheck: false, "aria-label": "Search for models", onkeydown: (event) => { if (event.key === "Enter") searchModels(query.value); } });
    const pull = h("input", { type: "text", placeholder: "Ollama model name, e.g. qwen2.5:7b", spellcheck: false });
    if (!data.ollama.reachable) parts.push(h("div", { class: "hint", textContent: "Ollama is not running, so models are saved as files. Start Ollama (ollama.com) to download models you can chat with right away." }));
    parts.push(h("div", { class: "row" }, query, button("Search", () => searchModels(query.value), "btn btn-strong")));
    if (models.problem) parts.push(h("div", { class: "status-bad small", textContent: models.problem }));
    if (models.searching) parts.push(h("div", { class: "dim small", textContent: "Searching…" }));
    if (models.results) {
      parts.push(h("div", { class: "row" }, h("h2", { textContent: models.results.length ? "Search results" : "Nothing found" }), h("span", { class: "spacer" }), button("Clear search", () => { models.results = null; models.query = ""; models.repo = ""; models.problem = ""; renderModels(); })));
      for (const m of models.results) {
        const open = models.repo === m.id;
        parts.push(row(m.id, `${fmtCount(m.downloads)} downloads · ${fmtCount(m.likes)} likes${m.gated ? " · needs a Hugging Face sign-in, so it cannot be downloaded here" : ""}`, !m.gated && button(open ? "Hide sizes" : "Choose size", () => openRepo(m.id))));
        if (open) parts.push(h("div", { class: "model-files" },
          !models.files ? h("div", { class: "dim small", textContent: "Loading sizes…" }) : models.files.length ? "" : h("div", { class: "dim small", textContent: "No single-file models here. Try another result." }),
          ...(models.files || []).map((f) => row(f.file, fmtBytes(f.size) + (f.size > models.memory * 0.9 ? " · too big for this PC's memory" : /Q4_K_M/i.test(f.file) ? " · good balance of size and quality" : ""), ...getButtons(f, installed)))));
      }
    } else parts.push(h("h2", { textContent: "Recommended models" }), ...data.catalog.map((m) => row(m.name, `${m.provider} · ${m.size} · ${m.summary}`, ...getButtons(m, installed))));
    parts.push(h("h2", { textContent: "By name or link" }));
    if (data.ollama.reachable) parts.push(h("div", { class: "row" }, pull, button("Download", () => modelAction("pull", { name: pull.value.trim() }))));
    parts.push(custom);
  } else if (models.tab === "chat") {
    parts.push(h("h2", { textContent: "Installed in Ollama" }));
    if (!data.ollama.reachable) parts.push(h("div", { class: "hint", textContent: "Ollama is not answering at the address in Settings. Start it, or use a downloaded .gguf with llama-server below." }));
    parts.push(...data.ollama.models.map((m) => row(m.name, [m.parameters, m.quantization, fmtBytes(m.size)].filter(Boolean).join(" · "),
      button("Use", () => useLocalModel(m.name)), armedButton("Delete", () => modelAction("delete", { kind: "ollama", name: m.name }).then(() => state.providerId === "local" && loadModels())))));
    parts.push(h("h2", { textContent: "Model files (.gguf)" }), h("div", { class: "mono dim", textContent: data.modelsDirectory }),
      ...data.files.map((f) => {
        const serving = data.llama.file === f.file && ["starting", "running"].includes(data.llama.status);
        return row(f.file, fmtBytes(f.size) + (serving ? ` · llama-server ${data.llama.status}` : ""),
          data.ollama.cli && button("Add to Ollama", async (el) => { el.disabled = true; el.textContent = "Adding…"; const r = await modelAction("register", { name: f.file }, (x) => `Added as ${x.model}.`); if (r && state.providerId === "local") loadModels(); }),
          data.llamaServerFound && (serving ? button("Stop", () => modelAction("stop-serving", {}).then(() => loadModels())) : button("Serve", () => modelAction("serve", { name: f.file, contextSize: 4096 }))),
          armedButton("Delete", () => modelAction("delete", { kind: "llm", name: f.file })));
      }),
      data.llama.status.startsWith("Error") ? h("div", { class: "status-bad small", textContent: data.llama.status }) : "",
      !data.llamaServerFound && h("div", { class: "dim small", textContent: "llama-server (llama.cpp) is not installed, so files run through Ollama." }));
  } else if (models.tab === "music") {
    const music = data.music, have = new Set(music.files.map((f) => f.file));
    const busy = (file) => data.transfers.some((t) => !t.done && t.name === file);
    const get = (m) => modelAction("download", { kind: "music", url: m.url, file: m.file });
    const missing = music.parts.filter((m) => m.standard && !have.has(m.file) && !busy(m.file));
    const partRow = (m) => row(m.name, `${m.size} · ${m.summary}`,
      have.has(m.file) ? h("span", { class: "pill", textContent: "Installed" }) : busy(m.file) ? h("span", { class: "pill", textContent: "Downloading" }) : button("Download", () => get(m)),
      have.has(m.file) && armedButton("Delete", () => modelAction("delete", { kind: "music", name: m.file }).then(loadProviders)));
    parts.push(h("h2", { textContent: "ACE-Step 1.5" }), h("div", { class: "dim", textContent: "Makes full songs with vocals from a style and lyrics, on this PC. Nothing is sent anywhere." }));
    if (!music.engine) parts.push(h("div", { class: "hint", textContent: "This copy of Zigvee does not include the music engine, so downloaded models cannot be used yet." }));
    if (music.ready) parts.push(h("div", { class: "row" }, h("span", { class: "status-ok", textContent: "Ready to use" }), h("span", { class: "spacer" }), button("Open Music Studio", () => { dialogs.modelsModal.el.close(); if (!$("studioModal").open) openStudio("music"); }, "btn btn-strong")));
    else if (missing.length) parts.push(h("div", { class: "row" }, h("span", { class: "grow", textContent: "All four parts are needed: about 5.7 GB in total." }), button(missing.length === 4 ? "Download all" : "Download the rest", async () => { for (const m of missing) await get(m); }, "btn btn-strong")));
    parts.push(h("h2", { textContent: "Needed parts" }), ...music.parts.filter((m) => m.standard).map(partRow),
      h("h2", { textContent: "Optional" }), ...music.parts.filter((m) => !m.standard).map(partRow), h("div", { class: "mono dim", textContent: music.directory }));
  } else if (image) {
    const path = h("input", { type: "text", value: state.settings.sdCliPath || "", placeholder: "Full path to sd-cli.exe (or add it to PATH)", spellcheck: false });
    parts.push(h("h2", { textContent: "Generator" }), h("div", { class: data.sdCli.found ? "status-ok small" : "dim small", textContent: data.sdCli.found ? "sd-cli found: " + data.sdCli.path : "sd-cli was not found. Get a Windows build from the stable-diffusion.cpp project and enter its path." }),
      h("div", { class: "row" }, path, button("Save", async () => { state.settings = (await api("settings", { method: "PUT", body: { sdCliPath: path.value.trim().replace(/^"|"$/g, "") } })).settings; await loadProviders(); openModels("image"); })),
      h("h2", { textContent: "Image models" }), ...data.imageCatalog.map((m) => row(m.name, `${m.provider} · ${m.size} · ${m.summary}`,
        data.imageFiles.some((f) => f.file === m.file) ? h("span", { class: "pill", textContent: "Installed" }) : button("Download", () => modelAction("download", { kind: "image", url: m.url, file: m.file }), "btn btn-strong"))),
      h("h2", { textContent: "Files" }), h("div", { class: "mono dim", textContent: data.imageModelsDirectory }),
      ...data.imageFiles.map((f) => row(f.file, fmtBytes(f.size), armedButton("Delete", () => modelAction("delete", { kind: "image", name: f.file })))), custom);
  } else {
    const host = data.mcpHost;
    const port = h("input", { type: "number", min: 1024, max: 65535, value: host.port || 8090 });
    const key = h("input", { type: "password", placeholder: "API key (needed on the network)", autocomplete: "off" });
    const lan = h("input", { type: "checkbox", checked: !!host.lan });
    parts.push(h("div", { class: "dim", textContent: "Lets other apps use this PC's model server, tools and memory over MCP and an OpenAI-compatible API while Zigvee is open." }),
      host.running
        ? row("Running", `http://${host.lan ? "<this PC>" : "127.0.0.1"}:${host.port}/mcp${host.hasKey ? " · key required" : ""}`, button("Stop", () => modelAction("mcp-host", { run: false })))
        : h("div", { class: "stack" }, field("Port", port), field("API key", key), h("label", { class: "check" }, lan, " Allow other computers on the network"),
          h("div", { class: "hint", textContent: "Anyone who can reach this server with the key can use its tools, including running commands on this PC." }),
          button("Start server", () => modelAction("mcp-host", { run: true, port: Number(port.value), apiKey: key.value, lan: lan.checked }), "btn btn-strong")));
  }
  d.body.replaceChildren(...parts.filter(Boolean));
  renderTransfers();
}

// ---------- trainer ----------
const trainer = { form: { modelName: "my-custom-llama", preset: "tiny", contextLength: 256, seqLen: 64, steps: 120, learningRate: 0.003, samplePrompt: "User: Hello!", dataset: "", resume: "" }, losses: [], timer: 0, status: { running: false } };
async function openTrainer() {
  const d = dialog("trainerModal", "Train a Small Model", "modal-studio");
  if (!d.el.open) d.el.showModal();
  try { trainer.files = (await api("model-manager")).files; } catch { trainer.files = []; }
  renderTrainer();
  pollTrainer();
}
function renderTrainer() {
  const d = dialogs.trainerModal, form = trainer.form, running = trainer.status.running;
  d.body.className = "studio-body";
  const input = (key, props) => h("input", { value: form[key], oninput: (event) => { form[key] = event.target.type === "number" ? Number(event.target.value) : event.target.value; }, ...props });
  const pick = (key, options) => { const el = selectOf(options, form[key]); el.addEventListener("change", () => { form[key] = typeof form[key] === "number" ? Number(el.value) : el.value; }); return el; };
  const dataset = h("textarea", { rows: 9, class: "mono", placeholder: "User: Hi\nAssistant: Hello!\n\nPaste example text or conversations…", value: form.dataset, oninput: () => { form.dataset = dataset.value; size.textContent = fmtInt(dataset.value.length) + " characters"; } });
  const size = h("span", { class: "dim small", textContent: fmtInt(form.dataset.length) + " characters" });
  const add = (text) => { if (!text.trim()) { trainer.message = "Nothing to import there."; renderTrainer(); return; } form.dataset = [form.dataset.trim(), text.trim()].filter(Boolean).join("\n\n"); trainer.message = ""; renderTrainer(); };
  const picker = h("input", { type: "file", multiple: true, hidden: true, accept: ".txt,.md,.jsonl,.json,.csv,.swift,.py,.js", onchange: async (event) => {
    for (const file of event.target.files) {
      try { const text = await file.text(); add(/\.jsonl$/i.test(file.name) ? (await api("trainer/jsonl", { method: "POST", body: { text } })).text : text); } catch (error) { trainer.message = error.message; renderTrainer(); }
    }
  } });
  const from = (source) => async () => add((await api("trainer/dataset?source=" + source)).text);
  d.body.replaceChildren(h("div", { class: "studio-form" },
    field("Model name", input("modelName", { type: "text" })),
    field("Size", pick("preset", [["micro", "Micro — about 0.15M parameters"], ["tiny", "Tiny — about 0.5M parameters"], ["small", "Small — about 4M parameters (slow)"]])),
    h("div", { class: "grid2" }, field("Context", pick("contextLength", [[128, 128], [256, 256], [512, 512]])), field("Training window", pick("seqLen", [[32, 32], [64, 64], [128, 128]])),
      field("Steps", input("steps", { type: "number", min: 1, max: 5000 })), field("Learning rate", input("learningRate", { type: "number", min: 0.00001, max: 0.05, step: 0.0005 }))),
    field("Continue from", pick("resume", [["", "A new model"], ...(trainer.files || []).map((f) => [f.file, f.file])])),
    field("Test prompt", input("samplePrompt", { type: "text" })),
    field("Training text", dataset), h("div", { class: "row" }, picker, button("Files…", () => picker.click()), button("My chats", from("chats")), button("My memory", from("memory")), h("span", { class: "spacer" }), size),
    running ? button("Stop and save", () => api("trainer/stop", { method: "POST", body: {} }), "btn btn-danger") : button("Start training", startTraining, "btn btn-strong"),
    trainer.message ? h("div", { class: "error", textContent: trainer.message }) : "",
    h("div", { class: "dim small", textContent: "Trains from scratch on this PC's processor. The result is a toy model that imitates your text; it will not answer questions like the downloaded models." })),
    h("div", { class: "studio-library", id: "trainerOutput" }));
  renderTrainerOutput();
}
function renderTrainerOutput() {
  const box = $("trainerOutput"), s = trainer.status;
  if (!box) return;
  const total = s.totalSteps || trainer.form.steps;
  const last = trainer.losses[trainer.losses.length - 1];
  box.replaceChildren(h("h2", { textContent: "Loss" }), lossChart(trainer.losses, total),
    h("div", { class: "dim", textContent: s.error ? "" : last === undefined ? "Loss falls as the model learns." : `${s.status} · step ${fmtInt(trainer.losses.length)} of ${fmtInt(total)} · loss ${last.toFixed(3)} · ${fmtInt(Math.round(s.tokensPerSecond || 0))} tokens/s · ${fmtInt(s.parameters)} parameters` }),
    s.error ? h("div", { class: "status-bad", textContent: s.error }) : "",
    s.sample ? h("div", {}, h("h2", { textContent: "Sample" }), h("pre", { class: "approval-preview", textContent: s.sample })) : "",
    s.file ? h("div", { class: "row" }, h("strong", { textContent: s.file }), h("span", { class: "dim", textContent: fmtBytes(s.bytes) }), h("span", { class: "spacer" }), button("Open in Models", () => { dialogs.trainerModal.el.close(); openModels("chat"); }, "btn btn-strong")) : "");
}
async function startTraining() {
  trainer.message = "";
  try {
    await api("trainer/start", { method: "POST", body: trainer.form });
    trainer.losses = [];
    trainer.status = { running: true, status: "Preparing…" };
  } catch (error) { trainer.message = error.message; }
  renderTrainer();
  pollTrainer();
}
async function pollTrainer() {
  clearTimeout(trainer.timer);
  try {
    const wasRunning = trainer.status.running;
    const data = await api("trainer/status?since=" + trainer.losses.length);
    trainer.losses.push(...data.losses);
    trainer.status = data;
    if (wasRunning !== data.running) { trainer.files = (await api("model-manager")).files; renderTrainer(); } else renderTrainerOutput();
  } catch { /* try again */ }
  if (trainer.status.running && dialogs.trainerModal.el.open) trainer.timer = setTimeout(pollTrainer, 700);
}
/// One series, so no legend: the heading names it. The crosshair shows exact values.
function lossChart(values, total) {
  const W = 640, H = 260, L = 44, R = 12, T = 12, B = 28, NS = "http://www.w3.org/2000/svg";
  const svg = (tag, attributes, text) => { const el = document.createElementNS(NS, tag); for (const [k, v] of Object.entries(attributes)) el.setAttribute(k, v); if (text !== undefined) el.textContent = text; return el; };
  const root = svg("svg", { viewBox: `0 0 ${W} ${H}`, class: "loss-chart", role: "img", "aria-label": values.length ? `Training loss, from ${values[0].toFixed(2)} to ${values[values.length - 1].toFixed(2)} after ${values.length} steps` : "Training loss, no data yet" });
  const max = Math.max(1, Math.ceil(values.reduce((a, b) => Math.max(a, b), values.length ? 0 : 6)));
  const steps = Math.max(2, total || values.length);
  const x = (i) => L + (W - L - R) * i / (steps - 1), y = (v) => T + (H - T - B) * (1 - v / max);
  for (let i = 0; i <= 3; i++) {
    const v = max * i / 3;
    root.append(svg("line", { x1: L, x2: W - R, y1: y(v), y2: y(v), class: "grid" }), svg("text", { x: L - 8, y: y(v) + 4, "text-anchor": "end" }, v.toFixed(max < 3 ? 1 : 0)));
  }
  root.append(svg("text", { x: L, y: H - 8 }, "step 1"), svg("text", { x: W - R, y: H - 8, "text-anchor": "end" }, "step " + fmtInt(steps)));
  if (values.length) {
    const stride = Math.max(1, Math.floor(values.length / 600));
    const points = values.map((v, i) => [i, v]).filter(([i]) => i % stride === 0 || i === values.length - 1);
    root.append(svg("polyline", { points: points.map(([i, v]) => `${x(i).toFixed(1)},${y(v).toFixed(1)}`).join(" "), class: "line" }));
    const hover = svg("g", { visibility: "hidden" });
    const rule = svg("line", { y1: T, y2: H - B, class: "rule" }), dot = svg("circle", { r: 4.5, class: "dot" }), label = svg("text", { y: T + 12, class: "value" });
    hover.append(rule, dot, label);
    root.append(hover);
    root.addEventListener("pointermove", (event) => {
      const at = (event.clientX - root.getBoundingClientRect().left) * W / root.clientWidth;
      const i = Math.max(0, Math.min(values.length - 1, Math.round((at - L) / (W - L - R) * (steps - 1))));
      rule.setAttribute("x1", x(i)); rule.setAttribute("x2", x(i));
      dot.setAttribute("cx", x(i)); dot.setAttribute("cy", y(values[i]));
      const right = x(i) > W * 0.7;
      label.setAttribute("x", x(i) + (right ? -8 : 8));
      label.setAttribute("text-anchor", right ? "end" : "start");
      label.textContent = `step ${fmtInt(i + 1)} · loss ${values[i].toFixed(3)}`;
      hover.setAttribute("visibility", "visible");
    });
    root.addEventListener("pointerleave", () => hover.setAttribute("visibility", "hidden"));
  }
  return root;
}

// ---------- studio extras ----------
async function renderSingerRow(box, values) {
  const slot = h("div", {});
  box.appendChild(slot);
  if (!studio.singers) { try { studio.singers = (await api("singers")).singers; } catch { studio.singers = []; } }
  const save = async (list) => { studio.singers = (await api("singers", { method: "PUT", body: { singers: list } })).singers; renderStudioForm(); };
  const select = selectOf([["", "None"], ...studio.singers.map((s) => [s.id, s.name])], values.singerId || "");
  select.addEventListener("change", () => {
    const singer = studio.singers.find((s) => s.id === select.value);
    values.singerId = select.value;
    if (singer) Object.assign(values, { vocalGender: singer.vocalGender, vocalLanguage: singer.vocalLanguage, instrumental: false, prompt: singer.styleHint || values.prompt });
    renderStudioForm();
  });
  slot.append(field("Singer profile", select), h("div", { class: "row" }, button("Save as singer…", async () => {
    const name = await askText("New singer profile", { hint: "Keeps the current style, vocals and language.", placeholder: "Name" });
    if (name) { values.singerId = uuid(); save([...studio.singers, { id: values.singerId, name, styleHint: values.prompt || "", vocalGender: values.vocalGender || "", vocalLanguage: values.vocalLanguage || "en" }]); }
  }), values.singerId && armedButton("Delete singer", () => { const id = values.singerId; values.singerId = ""; save(studio.singers.filter((s) => s.id !== id)); })));
}
function lyricsButton(values) {
  return button("Write lyrics with the chat model", async (el) => {
    if (!currentModel()) { showBanner("Pick a chat model first."); return; }
    el.disabled = true;
    el.textContent = "Writing…";
    const reply = { role: "assistant", content: "", thinking: "", pending: true };
    const convo = { provider: state.providerId, model: currentModel() };
    await streamReply({ convo, session: {}, reply, view: { silent: true, box: () => null, list: () => [] }, controller: new AbortController(), useTools: false,
      messages: [{ role: "user", content: `Write original song lyrics${values.title ? ` for a song called "${values.title}"` : ""}. Style: ${values.prompt || "upbeat pop"}. Language: ${LANGUAGES[values.vocalLanguage] || "English"}. Use [verse], [chorus] and [bridge] section tags on their own lines, at most 24 lines. Answer with the lyrics only.` }] });
    if (reply.error) showBanner(reply.error); else values.lyrics = splitThinking(reply.content).content.replace(/```\w*/g, "").trim();
    renderStudioForm();
  });
}
function renderVideoPresets(box, values) {
  const select = selectOf([["", "Choose a scene preset…"], ...STORYBOARD.presets.map((p) => [p.id, p.name])], "");
  select.addEventListener("change", () => {
    const preset = STORYBOARD.presets.find((p) => p.id === select.value);
    if (!preset) return;
    Object.assign(values, { prompt: preset.prompt, aspect: preset.aspect, motion: preset.motion, duration: preset.duration });
    renderStudioForm();
  });
  box.appendChild(field("Preset", select));
}
function renderStoryboardOptions(box, grid, values, bind) {
  grid.append(field("Camera", bind(selectOf(STORYBOARD.motions, values.motion || "zoom_in"), "motion")),
    field("Frame rate", bind(selectOf([[24, "24 fps"], [30, "30 fps"], [60, "60 fps"]], values.fps || 30), "fps", (c) => Number(c.value))));
  const tracks = studio.library.filter((i) => i.kind === "music");
  box.appendChild(field("Soundtrack", bind(selectOf([["", "None"], ...tracks.map((t) => [t.id, t.title])], values.soundtrackId || ""), "soundtrackId")));
  const pictures = studio.library.filter((i) => i.kind === "image");
  values.pictureIds = (values.pictureIds || []).filter((id) => pictures.some((p) => p.id === id));
  box.appendChild(h("div", { class: "field" }, h("span", { textContent: pictures.length ? "Pictures, in the order you pick them (none = animated gradient)" : "No pictures in the library yet: the video uses an animated gradient" }),
    h("div", { class: "picture-picks" }, ...pictures.slice(0, 60).map((p) => {
      const place = values.pictureIds.indexOf(p.id);
      const pick = h("button", { type: "button", class: "picture-pick" + (place >= 0 ? " on" : ""), title: p.title, "aria-pressed": String(place >= 0), onclick: () => {
        values.pictureIds = place >= 0 ? values.pictureIds.filter((id) => id !== p.id) : [...values.pictureIds, p.id];
        renderStudioForm();
      } }, place >= 0 ? h("b", { textContent: place + 1 }) : "");
      mediaBlobURL(p).then((url) => { pick.style.backgroundImage = `url("${url}")`; }).catch(() => {});
      return pick;
    }))));
  box.appendChild(h("div", { class: "dim small", textContent: "Recording runs in real time, so a 30-second video takes 30 seconds. Keep this window open and visible." }));
}
async function startStoryboard(values) {
  const controller = new AbortController();
  const job = (studio.jobs.video = { stage: "Loading pictures", fraction: 0.01, cancel: () => controller.abort() });
  renderStudioForm();
  try {
    const file = async (id) => (await api("studio/file/" + id, { raw: true })).blob();
    const pictures = [];
    for (const id of values.pictureIds || []) pictures.push(await createImageBitmap(await file(id)));
    const short = values.resolution === "1080p" ? 1080 : 720, long = short * 16 / 9;
    const [width, height] = values.aspect === "9:16" ? [short, long] : values.aspect === "1:1" ? [short, short] : [long, short];
    let shown = 0;
    const { blob, ext } = await renderStoryboard({ duration: Math.max(2, Math.min(60, values.duration)), motion: values.motion, title: (values.title || "").trim(), hue: storyboardHue(values.prompt || "zigvee"), width, height, fps: values.fps || 30 },
      pictures, values.soundtrackId ? await file(values.soundtrackId) : null, (fraction) => {
        if (performance.now() - shown < 300) return;
        shown = performance.now();
        Object.assign(job, { stage: "Recording", fraction, detail: `${(fraction * values.duration).toFixed(1)}s of ${values.duration}s` });
        if (studio.kind === "video") renderStudioStatus();
      }, controller.signal);
    pictures.forEach((p) => p.close());
    const title = (values.title || "").trim() || "Storyboard";
    const item = await uploadToLibrary("video", ext, title, blob, { prompt: values.prompt || "", model: "local-storyboard", modelName: "Zigvee Storyboard", meta: { duration: values.duration, aspect: values.aspect, resolution: values.resolution, motion: values.motion, fps: values.fps } });
    studio.jobs.video = { done: true, item };
    await loadStudioLibrary();
  } catch (error) { studio.jobs.video = { done: true, error: error.message }; }
  if (studio.kind === "video" && $("studioModal").open) { renderStudioForm(); renderStudioLibrary(studio.jobs.video.item && studio.jobs.video.item.id); }
}
async function uploadToLibrary(kind, ext, title, blob, fields) {
  const response = await api(`studio/upload?kind=${kind}&ext=${ext}&title=${encodeURIComponent(title)}&fields=${encodeURIComponent(JSON.stringify(fields))}`, { method: "POST", raw: true, body: blob });
  const data = await response.json();
  if (!response.ok) throw new Error(data.error || "Could not save the file.");
  return data.item;
}
async function editItem(item, changes) {
  try { await api("studio/library/" + item.id, { method: "PUT", body: changes }); await loadStudioLibrary(); renderStudioLibrary(); } catch (error) { showBanner(error.message); }
}
function addLibraryActions(box, item) {
  const star = button(item.favorite ? "★" : "☆", () => editItem(item, { favorite: !item.favorite }));
  star.title = item.favorite ? "Remove from favorites" : "Add to favorites";
  star.setAttribute("aria-label", star.title);
  box.append(star, button("Rename", async () => { const name = await askText("Rename", { value: item.title }); if (name) editItem(item, { title: name }); }));
  if (item.kind === "music") {
    box.append(button("Cover…", () => pickCover(item)), button("Fades…", () => openFades(item)));
  }
  if (item.kind === "image") box.append(button("Attach to chat", async () => {
    const blob = await (await api("studio/file/" + item.id, { raw: true })).blob();
    await addFiles([new File([blob], item.file, { type: blob.type })]);
    $("studioModal").close();
  }));
}
function pickCover(item) {
  const d = dialog("coverModal", "Cover Art");
  const pictures = studio.library.filter((i) => i.kind === "image");
  d.body.replaceChildren(h("div", { class: "row" }, button("Draw a cover", async (el) => {
    el.disabled = true;
    el.textContent = "Drawing…";
    try {
      const picture = await generatePicture(`Album cover art for "${item.title}". ${item.prompt || ""}. No text.`, "1:1", new AbortController().signal);
      await loadStudioLibrary();
      await editItem(item, { coverId: picture.id });
      d.el.close();
    } catch (error) { el.disabled = false; el.textContent = "Draw a cover"; showCoverError(error.message); }
  }, "btn btn-strong"), item.coverId && button("Remove cover", () => { editItem(item, { coverId: "" }); d.el.close(); })),
  h("div", { class: "status-bad small", id: "coverError" }),
  pictures.length ? h("div", { class: "picture-picks" }, ...pictures.map((p) => {
    const pick = h("button", { class: "picture-pick", title: p.title, onclick: () => { editItem(item, { coverId: p.id }); d.el.close(); } });
    mediaBlobURL(p).then((url) => { pick.style.backgroundImage = `url("${url}")`; }).catch(() => {});
    return pick;
  })) : h("div", { class: "dim", textContent: "The picture library is empty." }));
  d.el.showModal();
}
function showCoverError(text) { $("coverError").textContent = text; }
function openFades(item) {
  const d = dialog("fadesModal", "Export With Fades");
  const slider = (label, value) => {
    const out = h("output", { textContent: value + "s" });
    const input = h("input", { type: "range", min: 0, max: 15, step: 0.5, value, oninput: () => { out.textContent = input.value + "s"; } });
    return { input, el: h("label", { class: "slider" }, h("span", { textContent: label }), out, input) };
  };
  const into = slider("Fade in", 0), out = slider("Fade out", 1.5), status = h("div", { class: "dim small" });
  const make = async (use) => {
    status.textContent = "Rendering…";
    try {
      const blob = await exportWithFades(await (await api("studio/file/" + item.id, { raw: true })).blob(), Number(into.input.value), Number(out.input.value));
      await use(blob);
      status.textContent = "Done.";
    } catch (error) { status.textContent = "Could not export: " + (error.message || error); }
  };
  d.body.replaceChildren(h("strong", { textContent: item.title }), into.el, out.el, h("div", { class: "row" },
    button("Save as WAV…", () => make((blob) => download(blob, safeName(item.title) + ".wav")), "btn btn-strong"),
    button("Add to library", () => make(async (blob) => { await uploadToLibrary("music", "wav", item.title + " (faded)", blob, { prompt: item.prompt, lyrics: item.lyrics, model: item.model, modelName: item.modelName, meta: item.meta, coverId: item.coverId }); await loadStudioLibrary(); renderStudioLibrary(); }))), status);
  d.el.showModal();
}

// ---------- help ----------
const SHORTCUTS = [["Ctrl+N or Ctrl+K", "New chat"], ["Ctrl+Shift+N", "New window"], ["Ctrl+F", "Search chats"], ["Ctrl+B", "Show or hide the chat list"], ["Ctrl+\\", "Show or hide model controls"],
  ["Ctrl+1 / 2 / 3", "Music, Picture and Video Studio"], ["Ctrl+M", "Markdown memory"], ["Ctrl+Shift+G", "Models"], ["Ctrl+Shift+T", "Train a small model"], ["Ctrl+Shift+H", "History, import and export"],
  ["Ctrl+Shift+I", "Picture mode in the chat"], ["Ctrl+U", "Attach files"], ["Ctrl+L or Ctrl+Shift+V", "Voice input"], ["Ctrl+Shift+D", "Dark or light"], ["Ctrl+,", "Settings"], ["Esc or Ctrl+.", "Stop the reply, or stop speaking"], ["F1", "This help"]];
function openHelp() {
  const d = dialog("helpModal", "Zigvee Help", "modal-wide");
  const topic = (title, text) => [h("h2", { textContent: title }), h("div", { textContent: text })];
  d.body.replaceChildren(
    ...topic("Models", "Pick a provider and a model at the top of the chat. Models → Chat models downloads local ones. Cloud keys and MCP servers go in Settings."),
    ...topic("Local tools", "Models that support tools can run commands, read and write files, and use memory in your working folder. You see the exact command or file first and choose Allow once, Always allow in this window, or Deny."),
    ...topic("Sub-conversations", "Double-click a reply, or press Sub-chat, to dig into it without filling the main chat. Add Recap to Main brings the result back."),
    ...topic("Attachments", "Attach, paste or drop pictures, PDFs, text and code. Pictures need a vision model. Scanned PDFs have no text to read."),
    ...topic("Organizing", "Use folders, tags and pins. The search box looks through titles, tags and messages; #tag finds a tag."),
    ...topic("Studios", "Music, pictures and video use your cloud keys or an MCP server. Storyboard videos are made on this PC from library pictures. Local pictures need sd-cli (Models → Pictures)."),
    ...topic("Privacy", "Chats, memory and keys stay on this PC. What you send goes only to the provider you picked. Voice input uses Microsoft's online speech service."),
    h("h2", { textContent: "Keyboard shortcuts" }), h("div", { class: "shortcuts" }, ...SHORTCUTS.flatMap(([keys, what]) => [h("kbd", { textContent: keys }), h("span", { textContent: what })])),
    h("h2", { textContent: "About" }), h("div", { class: "dim", textContent: $("aboutLine").textContent || `${state.info.app} ${state.info.version} — Copyright © 2026 Zigvee LLC (Brandon McClain · m3573rn3rd@gmail.com · zigvee.com).` }));
  if (!d.el.open) d.el.showModal();
}
/// Returns true when the key was used. Called with Ctrl held.
function handleShortcut(key, event) {
  if (key === ".") { if (state.streaming) state.streaming.abort(); voice.stop(); return true; }
  if (document.querySelector("dialog[open]")) return key === "n" || key === "k"; // no stacking of windows, and no new chat behind one
  const plain = { u: () => $("attachInput").click(), l: () => voice.listen(), f: () => $("searchInput").focus(), b: toggleSidebar, 1: () => openStudio("music"), 2: () => openStudio("image"), 3: () => openStudio("video") };
  const shifted = { n: newWindow, g: () => openModels(), t: openTrainer, h: () => openHistory(), i: () => setPictureMode(!state.pictureMode), v: () => voice.listen() };
  const action = (event.shiftKey ? shifted : plain)[key];
  if (!action || event.altKey) return false;
  action();
  return true;
}
function openOptimizerModal() {
  const modal = $("optimizerModal");
  if (!modal) return;
  modal.showModal();
  loadOptimizerState();
}

async function loadOptimizerState() {
  try {
    const [opt, rag] = await Promise.all([
      api("GET", "optimizer/models"),
      api("GET", "rag/stats")
    ]);
    const sel = $("optModelSelect");
    sel.innerHTML = "";
    const models = opt.models || [];
    if (!models.length) {
      const o = document.createElement("option");
      o.value = "";
      o.textContent = "No .gguf models in Models folder yet";
      sel.appendChild(o);
    } else {
      for (const m of models) {
        const o = document.createElement("option");
        o.value = m.file || m.path || "";
        o.textContent = `${m.file || m.name} (${((m.bytes || 0) / 1048576).toFixed(1)} MB)`;
        sel.appendChild(o);
      }
    }
    $("ragStatsBox").textContent = `${rag.documents || 0} docs / ${rag.chunks || 0} chunks (${rag.fts5Available ? "FTS5 BM25" : "LIKE"})`;
  } catch (err) {
    $("optInspectBox").textContent = err.message || String(err);
  }
}

async function inspectSelectedGGUF() {
  const path = $("optModelSelect").value;
  if (!path) return;
  $("optInspectBox").textContent = "Inspecting GGUF header…";
  try {
    const res = await api("POST", "optimizer/inspect", { path });
    const r = res.report;
    $("optInspectBox").textContent = `${r.fitRating} • ${r.architecture} (GGUF v${r.ggufVersion}, ${r.dominantQuantType}, ${r.fileSizeMB.toFixed(1)} MB, ${r.tensorCount} tensors) • Est. RAM ${(r.estimatedTotalRAMMB / 1024).toFixed(2)} GB / ${r.hostRAMGB.toFixed(1)} GB • Auto-tuned: --ctx-size ${r.recommendedCtxSize}, threads=${r.recommendedThreads}, gpu=${r.recommendedGPULayers}. ${r.recommendationNote}`;
  } catch (err) {
    $("optInspectBox").textContent = `Error: ${err.message || err}`;
  }
}

async function runDesktopOptimize() {
  const path = $("optModelSelect").value;
  if (!path) return;
  const format = $("optFormatSelect").value;
  const pruneRatio = Math.max(0, Math.min(0.4, (Number($("optPruneInput").value) || 0) / 100));
  $("optResultBox").textContent = "Optimizing model…";
  try {
    const res = await api("POST", "optimizer/optimize", { path, format, pruneRatio });
    const r = res.result;
    $("optResultBox").textContent = `Saved ${r.outputPath} (${r.originalMB.toFixed(2)} MB -> ${r.optimizedMB.toFixed(2)} MB, ${r.savingsPercent.toFixed(1)}% smaller, ${r.compressionRatio.toFixed(2)}x, ${r.weightsPruned} weights pruned via ${r.engineUsed}).`;
    loadOptimizerState();
  } catch (err) {
    $("optResultBox").textContent = `Error: ${err.message || err}`;
  }
}

async function syncDesktopRAG() {
  const path = ($("ragFolderInput").value || "").trim();
  $("ragStatsBox").textContent = "Indexing…";
  try {
    const res = await api("POST", "rag/index", path ? { path } : {});
    const s = res.summary;
    $("ragStatsBox").textContent = `${s.totalDocuments} docs / ${s.totalChunks} chunks (${s.memoryNotesIndexed} mem, ${s.conversationsIndexed} chats, ${s.filesIndexed} files)`;
  } catch (err) {
    $("ragStatsBox").textContent = `Error: ${err.message || err}`;
  }
}

async function searchDesktopRAG() {
  const q = ($("ragQueryInput").value || "").trim();
  const source = $("ragSourceSelect").value || "all";
  const box = $("ragResultsBox");
  box.innerHTML = "";
  if (!q) return;
  try {
    const res = await api("GET", `rag/search?q=${encodeURIComponent(q)}&source=${encodeURIComponent(source)}&limit=12`);
    const hits = res.hits || [];
    if (!hits.length) {
      box.textContent = "No matching chunks in zigvee.db.";
      return;
    }
    for (const h of hits) {
      const card = document.createElement("div");
      card.className = "small";
      card.style.padding = "8px";
      card.style.border = "1px solid var(--border)";
      card.style.borderRadius = "8px";
      const head = document.createElement("strong");
      head.textContent = `[${(h.sourceType || "").toUpperCase()}] ${h.title} (score ${(h.score || 0).toFixed(2)})`;
      const snip = document.createElement("div");
      snip.textContent = h.snippet || "";
      const p = document.createElement("div");
      p.className = "dim";
      p.textContent = h.path || "";
      card.append(head, snip, p);
      box.appendChild(card);
    }
  } catch (err) {
    box.textContent = `Error: ${err.message || err}`;
  }
}

function wireFeatures() {
  sessionKey();
  $("modelsBtn").addEventListener("click", () => openModels("get"));
  $("getModels2").addEventListener("click", () => openModels("get"));
  $("trainerBtn").addEventListener("click", openTrainer);
  if ($("optimizerBtn")) $("optimizerBtn").addEventListener("click", openOptimizerModal);
  if ($("optimizerDone")) $("optimizerDone").addEventListener("click", () => $("optimizerModal").close());
  if ($("optInspectBtn")) $("optInspectBtn").addEventListener("click", inspectSelectedGGUF);
  if ($("optRunBtn")) $("optRunBtn").addEventListener("click", runDesktopOptimize);
  if ($("ragSyncBtn")) $("ragSyncBtn").addEventListener("click", syncDesktopRAG);
  if ($("ragSearchBtn")) $("ragSearchBtn").addEventListener("click", searchDesktopRAG);
  if ($("ragQueryInput")) $("ragQueryInput").addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); searchDesktopRAG(); } });
  $("historyBtn").addEventListener("click", () => openHistory());
  $("helpBtn").addEventListener("click", openHelp);
  $("papersBtn").addEventListener("click", () => openPapers());
  $("flyerBtn").addEventListener("click", openFlyer);
  $("micBtn").addEventListener("click", () => voice.listen());
  $("pictureModeBtn").addEventListener("click", () => setPictureMode(!state.pictureMode));
  $("stopSpeaking").addEventListener("click", () => voice.stop());
  $("studioSearch").addEventListener("input", (event) => { studio.search = event.target.value; renderStudioLibrary(); });
  $("studioFavorites").addEventListener("change", (event) => { studio.favorites = event.target.checked; renderStudioLibrary(); });
  document.addEventListener("keydown", (event) => {
    if (event.key === "F1") { event.preventDefault(); openHelp(); }
    if (event.key === "Escape" && !state.streaming) voice.stop();
  });
}

// ---------- papers, internet lookups, earlier files, flyers (all worked out in Swift) ----------
const LOOKUP_NEXT = { auto: "on", on: "off", off: "auto" };
const LOOKUP_LABEL = { auto: "Auto", on: "On", off: "Off" };
function renderAssist() {
  const s = state.settings;
  const agent = ["agy", "cli"].includes((provider() || {}).kind);
  const mode = (key, name, hint) => h("button", { class: "tag" + (s[key] === "off" ? "" : " on"), disabled: agent, title: agent ? "This agent does its own lookups." : hint, textContent: `${name}: ${LOOKUP_LABEL[s[key]] || "Auto"}`,
    onclick: () => { saveSettings({ [key]: LOOKUP_NEXT[s[key]] || "on" }, true); renderAssist(); if (state.current && !state.current.messages.length) renderMessages(); } });
  $("assistRow").replaceChildren(
    mode("libraryMode", "My papers", "Auto: use your papers when they fit the question. On: always look. Off: never."),
    mode("webMode", "Internet", "Auto: search when a question needs current information. On: always search. Off: never. Only your question is sent."),
    h("button", { class: "tag" + (s.youDecide ? " on" : ""), title: "The AI offers drafts and options and leaves big decisions to you.", textContent: "You decide: " + (s.youDecide ? "On" : "Off"), onclick: () => { saveSettings({ youDecide: !s.youDecide }, true); renderAssist(); } }),
    h("button", { class: "tag tag-add", textContent: "Earlier file…", title: "Attach a file from an earlier chat", onclick: openPastFiles }));
  const same = s.reasoningProvider === state.providerId;
  const models = [...new Set([...(same && s.reasoningModel ? [s.reasoningModel] : []), ...state.models])];
  $("autoModelBox").replaceChildren(
    checkbox("Use a reasoning model for analysis", !!s.autoModel, (on) => { saveSettings({ autoModel: on }, true); renderAssist(); }),
    s.autoModel ? h("select", { "aria-label": "Reasoning model", onchange: (event) => saveSettings({ reasoningModel: event.target.value, reasoningProvider: state.providerId }, true) },
      new Option("Pick the reasoning model…", ""), ...models.map((m) => new Option(state.modelLabels[m] || m, m, false, same && m === s.reasoningModel))) : null,
    s.autoModel ? h("div", { class: "dim small", textContent: "Everyday questions use the model at the top. Analysis, long questions and attached documents use this one." }) : null);
}
function sourcesElement(message) {
  return h("div", { class: "sources small" }, message.note ? h("div", { class: "dim", textContent: message.note }) : null,
    (message.sources || []).map((source) => h("div", {}, `[${source.number}] `, /^https?:/.test(source.link || "") ? h("a", { href: source.link, target: "_blank", rel: "noopener noreferrer", textContent: source.title }) : source.title,
      h("span", { class: "dim", textContent: source.kind === "paper" ? " · My papers" : " · Internet" }))));
}
async function openPapers() {
  const d = dialog("papersModal", "My Papers", "modal-wide");
  const status = h("span", { class: "dim small" });
  const work = async (text, action) => { status.textContent = text; try { await action(); } catch (error) { status.textContent = error.message; } };
  const show = (data) => {
    const m = data.meaning;
    d.body.replaceChildren(
      h("div", { class: "dim small", textContent: "Add PDF, Word and text files to ask questions about. Their text is kept on this PC. If you chat with a cloud model, the passages that fit your question are sent to it." }), status,
      !m.supported ? null : h("div", { class: "card" }, h("strong", { textContent: "Search by meaning" }),
        m.ready ? h("div", { class: "dim small", textContent: m.waiting ? `Reading: ${fmtInt(m.waiting)} passages to go.` : "On. Finds passages that say the same thing in other words." })
          : h("div", { class: "row" }, h("span", { class: "dim small", textContent: "Needs a small model (25 MB, downloaded once from Hugging Face). Without it, papers are searched by words." }),
            button("Download", () => work("Downloading…", async () => { show(await api("papers/meaning", { method: "POST" })); })))),
      ...(data.papers.length ? data.papers.map((p) => h("div", { class: "list-row" }, h("div", { class: "grow" }, h("strong", { textContent: p.title }), h("div", { class: "dim small", textContent: `${fmtInt(p.passages)} passage${p.passages === 1 ? "" : "s"}` })),
        armedButton("Remove", () => work("Removing…", async () => { show(await api("papers/" + encodeURIComponent(p.title), { method: "DELETE" })); status.textContent = ""; })))) : [h("div", { class: "list-empty", textContent: "No papers yet." })]));
  };
  const picker = h("input", { type: "file", multiple: true, accept: ".pdf,.docx,.txt,.md,.markdown,.csv,.html,.tex,.rtf,.json", hidden: true, onchange: async (event) => {
    const problems = [];
    for (const file of [...event.target.files]) {
      status.textContent = `Reading ${file.name}…`;
      try { show(await api("papers?name=" + encodeURIComponent(file.name), { method: "POST", body: file })); } catch (error) { problems.push(error.message); }
    }
    event.target.value = "";
    status.textContent = problems.join(" ");
  } });
  d.extra.replaceChildren(picker, button("Add papers…", () => picker.click(), "btn btn-strong"));
  if (!d.el.open) d.el.showModal();
  await work("", async () => show(await api("papers")));
}
async function openPastFiles() {
  const d = dialog("pastFilesModal", "Files from Earlier Chats");
  d.body.replaceChildren(h("div", { class: "list-empty", textContent: "Looking…" }));
  d.el.showModal();
  try {
    const { files } = await api("past-files");
    d.body.replaceChildren(...(files.length ? files.map((f) => h("div", { class: "list-row" }, h("div", { class: "grow" }, h("strong", { textContent: f.name }), h("div", { class: "dim small", textContent: `${f.chat} · ${fmtInt(f.characters)} characters` })),
      button("Attach", async () => {
        if (state.pendingImages.length + state.pendingFiles.length >= 8) { showBanner("Up to 8 attachments per message."); d.el.close(); return; }
        try { state.pendingFiles.push(await api(`past-files/${f.conversationId}/${f.message}/${f.file}`)); renderAttachments(); } catch (error) { showBanner(error.message); }
        d.el.close();
      })))
      : [h("div", { class: "list-empty", textContent: "No files have been attached to a saved chat yet." })]));
  } catch (error) { d.body.replaceChildren(h("div", { class: "list-empty", textContent: error.message })); }
}
function openFlyer() {
  const isNew = !dialogs.flyerModal;
  const d = dialog("flyerModal", "Flyer");
  if (isNew) {
    const title = h("input", { type: "text", placeholder: "Yard Sale" }), body = h("textarea", { rows: 6, placeholder: "What, when and where" }), footer = h("input", { type: "text", placeholder: "Phone, email or website" });
    const color = h("input", { type: "color", value: "#2F80ED" }), picture = h("input", { type: "file", accept: "image/*" }), status = h("span", { class: "dim small" });
    d.body.append(field("Title", title), field("Text", body), field("Contact line", footer), field("Color", color), field("Picture (optional)", picture), status);
    d.extra.append(button("Save as PDF", async () => {
      status.textContent = "Making the PDF…";
      try {
        const image = picture.files[0] ? (await readPicture(picture.files[0], true)).base64 : "";
        savePDF(await api("flyer", { method: "POST", body: { title: title.value, body: body.value, footer: footer.value, color: color.value, picture: image } }), title.value);
        status.textContent = "Saved to your Downloads folder.";
      } catch (error) { status.textContent = error.message; }
    }, "btn btn-strong"));
  }
  d.el.showModal();
}
