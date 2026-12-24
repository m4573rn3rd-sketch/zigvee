const GALLERY_ITEMS = [
  {
    id: "walkthrough",
    label: "Full Walkthrough (GIF)",
    src: "/assets/zigvee-walkthrough.gif",
    caption: "Animated tour of Zigvee.app — Dark & Light modes, Media Mode, Media Manager, Settings, and Memory."
  },
  {
    id: "themes",
    label: "Dark & Light Mode (GIF)",
    src: "/assets/zigvee-themes.gif",
    caption: "Collapsible 3-pane workspace with nested color-coded folders, #tag grouping, and instant Light/Dark switching (⇧⌘D)."
  },
  {
    id: "media",
    label: "Media Mode & Studio (GIF)",
    src: "/assets/zigvee-media-workflow.gif",
    caption: "One-click Media Mode toggle for inline image generation + dedicated Media Manager studio (⇧⌘I)."
  },
  {
    id: "settings",
    label: "Settings & Storage",
    src: "/assets/zigvee-settings.gif",
    caption: "Configure custom save folders, Voice & Mic, External APIs (Gemini/ChatGPT/Claude), Antigravity (agy), MCP, and GGUF downloads (⌘,)."
  },
  {
    id: "memory",
    label: "Markdown Memory",
    src: "/assets/zigvee-memory.gif",
    caption: "Human-readable persistent MEMORY.md and topic .md files auto-recalled across GUI and CLI sessions (⌘M)."
  }
];

function initTheme() {
  const root = document.documentElement;
  const saved = localStorage.getItem("zigvee-theme");
  if (saved === "light" || saved === "dark") {
    root.setAttribute("data-theme", saved);
  }
  const btn = document.getElementById("theme-toggle");
  if (!btn) return;

  const syncLabel = () => {
    const isLight = root.getAttribute("data-theme") === "light";
    btn.textContent = isLight ? "Dark Mode" : "Light Mode";
  };
  syncLabel();

  btn.addEventListener("click", () => {
    const next = root.getAttribute("data-theme") === "light" ? "dark" : "light";
    root.setAttribute("data-theme", next);
    localStorage.setItem("zigvee-theme", next);
    syncLabel();
  });
}

function initGallery() {
  const tabsEl = document.getElementById("gallery-tabs");
  const imgEl = document.getElementById("gallery-img");
  const capEl = document.getElementById("gallery-caption");
  const stageEl = document.getElementById("gallery-stage");
  const lightbox = document.getElementById("lightbox");
  const lightboxImg = document.getElementById("lightbox-img");
  const lightboxClose = document.getElementById("lightbox-close");

  if (!tabsEl || !imgEl || !capEl) return;

  let active = GALLERY_ITEMS[0];

  const render = (item) => {
    active = item;
    imgEl.src = item.src;
    imgEl.alt = item.label;
    capEl.textContent = item.caption;
    tabsEl.querySelectorAll(".tab-btn").forEach((b) => {
      b.classList.toggle("active", b.dataset.id === item.id);
    });
  };

  GALLERY_ITEMS.forEach((item) => {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "tab-btn";
    btn.dataset.id = item.id;
    btn.textContent = item.label;
    btn.addEventListener("click", () => render(item));
    tabsEl.appendChild(btn);
  });

  render(GALLERY_ITEMS[0]);

  if (stageEl && lightbox && lightboxImg) {
    stageEl.addEventListener("click", () => {
      lightboxImg.src = active.src;
      lightboxImg.alt = active.label;
      lightbox.classList.add("open");
    });
    const close = () => lightbox.classList.remove("open");
    if (lightboxClose) lightboxClose.addEventListener("click", close);
    lightbox.addEventListener("click", (e) => {
      if (e.target === lightbox) close();
    });
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape") close();
    });
  }
}

function initControlsFilter() {
  const input = document.getElementById("controls-search");
  const rows = Array.from(document.querySelectorAll("#controls-table tbody tr"));
  if (!input || rows.length === 0) return;

  input.addEventListener("input", () => {
    const q = input.value.trim().toLowerCase();
    rows.forEach((row) => {
      const match = !q || row.textContent.toLowerCase().includes(q);
      row.style.display = match ? "" : "none";
    });
  });
}

function initCopyButtons() {
  document.querySelectorAll(".copy-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const targetId = btn.dataset.copy;
      if (!targetId) return;
      const codeEl = document.getElementById(targetId);
      if (!codeEl) return;
      try {
        await navigator.clipboard.writeText(codeEl.textContent.trim());
        const prev = btn.textContent;
        btn.textContent = "Copied!";
        setTimeout(() => { btn.textContent = prev; }, 1400);
      } catch {
        btn.textContent = "Select & Copy";
      }
    });
  });
}

async function initDownloadPage() {
  const cards = document.querySelectorAll(".download-card[data-platform]");
  if (cards.length === 0) return;

  const ua = (navigator.userAgent || "").toLowerCase();
  const detected = ua.includes("win")
    ? "windows"
    : (ua.includes("mac") ? "macos" : (ua.includes("linux") ? "linux" : null));
  if (detected) {
    cards.forEach((card) => {
      if (card.dataset.platform === detected) {
        card.classList.add("recommended");
        const pill = card.querySelector(".rec-pill");
        if (pill) pill.hidden = false;
      }
    });
  }

  try {
    const res = await fetch("/downloads/SHA256SUMS.txt");
    if (!res.ok) return;
    const text = await res.text();
    text.split(/\r?\n/).forEach((line) => {
      const m = line.trim().match(/^([a-fA-F0-9]{64})\s+\*?(.+)$/);
      if (!m) return;
      const hash = m[1];
      const file = m[2].trim().toLowerCase();
      if (file.endsWith(".dmg")) {
        const el = document.getElementById("sha-macos");
        if (el) el.textContent = hash;
      } else if (file.endsWith(".exe")) {
        const el = document.getElementById("sha-windows-exe");
        if (el) el.textContent = hash;
      } else if (file.includes("windows") && file.endsWith(".zip")) {
        const el = document.getElementById("sha-windows-zip");
        if (el) el.textContent = hash;
      } else if (file.endsWith(".zip")) {
        const el = document.getElementById("sha-linux");
        if (el) el.textContent = hash;
      }
    });
  } catch {
    // Keep inline fallback text
  }
}

async function checkServerHealth() {
  const el = document.getElementById("server-health");
  if (!el) return;
  try {
    const res = await fetch("/_health");
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const data = await res.json();
    el.textContent = `${data.server} v${data.version} • online`;
  } catch {
    el.textContent = "zigvee-webserver • static mode";
  }
}

document.addEventListener("DOMContentLoaded", () => {
  initTheme();
  initGallery();
  initControlsFilter();
  initCopyButtons();
  initDownloadPage();
  checkServerHealth();
});
