(function applySavedZigveeTheme() {
  try {
    const saved = localStorage.getItem("zigvee-theme");
    if (saved === "light" || saved === "dark") {
      document.documentElement.setAttribute("data-theme", saved);
    }
  } catch (_) {}
})();

function initZigveeThemeToggle() {
  const root = document.documentElement;
  const btns = document.querySelectorAll("[data-theme-toggle]");
  const refresh = () => {
    const isLight = root.getAttribute("data-theme") === "light";
    btns.forEach((b) => { b.textContent = isLight ? "Dark Mode" : "Light Mode"; });
  };
  refresh();
  btns.forEach((b) => {
    b.addEventListener("click", () => {
      const next = root.getAttribute("data-theme") === "light" ? "dark" : "light";
      root.setAttribute("data-theme", next);
      try { localStorage.setItem("zigvee-theme", next); } catch (_) {}
      refresh();
    });
  });
}

document.addEventListener("DOMContentLoaded", () => {
  initZigveeThemeToggle();
  initNavbar();
  initNavClock();
  initLogoutButtons();

  const page = document.body.dataset.page;
  if (page === "login") {
    initAuthPage();
  } else if (page === "user-home") {
    startPresenceHeartbeat();
    initUserDashboard();
  } else if (page === "sysadmin-home") {
    startPresenceHeartbeat();
    initSysadminHome();
  } else if (page === "webmail") {
    startPresenceHeartbeat();
    initWebmail();
  } else if (page === "chat") {
    startPresenceHeartbeat();
    initChatPage();
  } else if (page === "tickets") {
    startPresenceHeartbeat();
    initTicketsPage();
  } else if (page === "timeclock") {
    startPresenceHeartbeat();
    initTimeClockPage();
  } else if (page === "files") {
    startPresenceHeartbeat();
    initFilesPage();
  } else if (page === "calendar") {
    startPresenceHeartbeat();
    initCalendarPage();
  } else if (page === "security") {
    startPresenceHeartbeat();
    initSecurityPage();
  }
});

function startPresenceHeartbeat() {
  const beat = () => {
    if (document.hidden) return;
    fetch("/api/chat/heartbeat", { method: "POST", credentials: "same-origin" }).catch(() => {});
  };
  const goOffline = () => {
    if (navigator.sendBeacon) {
      navigator.sendBeacon("/api/chat/offline");
    } else {
      fetch("/api/chat/offline", {
        method: "POST",
        credentials: "same-origin",
        keepalive: true,
      }).catch(() => {});
    }
  };
  beat();
  setInterval(beat, 12000);
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) beat();
  });
  window.addEventListener("pagehide", goOffline);
}

function initNavbar() {
  const toggle = document.querySelector(".nav-toggle");
  const menu = document.getElementById("nav-menu");
  if (!toggle || !menu) return;

  const closeMenu = () => {
    toggle.setAttribute("aria-expanded", "false");
    menu.classList.remove("is-open");
  };

  toggle.addEventListener("click", () => {
    const expanded = toggle.getAttribute("aria-expanded") === "true";
    toggle.setAttribute("aria-expanded", String(!expanded));
    menu.classList.toggle("is-open", !expanded);
  });

  menu.querySelectorAll("a, button").forEach((el) => {
    el.addEventListener("click", closeMenu);
  });

  window.addEventListener("resize", () => {
    if (window.innerWidth > 768) {
      closeMenu();
    }
  });
}

function initNavClock() {
  const navInner = document.querySelector(".nav-inner");
  if (!navInner) return;

  let clockEl = document.getElementById("nav-clock");
  if (!clockEl) {
    clockEl = document.createElement("span");
    clockEl.id = "nav-clock";
    clockEl.className = "nav-clock";
    clockEl.setAttribute("aria-label", "Current time");
    navInner.appendChild(clockEl);
  }

  const updateClock = () => {
    const now = new Date();
    const rawHours = now.getHours();
    const period = rawHours >= 12 ? "PM" : "AM";
    const hours = rawHours % 12 || 12;
    const mins = String(now.getMinutes()).padStart(2, "0");
    const secs = String(now.getSeconds()).padStart(2, "0");
    clockEl.textContent = `${hours}:${mins}:${secs} ${period}`;
  };

  updateClock();
  setInterval(updateClock, 1000);
}

function initLogoutButtons() {
  document.querySelectorAll("[data-logout]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      try {
        await fetch("/api/logout", { method: "POST", credentials: "same-origin" });
      } finally {
        window.location.href = "/portal.html";
      }
    });
  });
}

function formatBytes(bytes) {
  const n = Number(bytes) || 0;
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / (1024 * 1024)).toFixed(1)} MB`;
}

async function initAuthPage() {
  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (res.ok) {
      document.querySelectorAll("[data-auth-only]").forEach((el) => (el.hidden = false));
      document.querySelectorAll("[data-guest-only]").forEach((el) => (el.hidden = true));
    }
  } catch {
    // ignore
  }

  const tabs = document.querySelectorAll(".auth-tab");
  const form = document.getElementById("auth-form");
  const heading = document.getElementById("auth-heading");
  const subtitle = document.getElementById("auth-subtitle");
  const submitBtn = document.getElementById("auth-submit");
  const passwordInput = document.getElementById("password");
  const messageEl = document.getElementById("auth-message");

  if (!form) return;

  let mode = "login";

  const showError = (msg) => {
    messageEl.textContent = msg;
    messageEl.classList.remove("is-success");
    messageEl.hidden = false;
  };

  const clearError = () => {
    messageEl.textContent = "";
    messageEl.hidden = true;
  };

  tabs.forEach((tab) => {
    tab.addEventListener("click", () => {
      mode = tab.dataset.mode || "login";
      tabs.forEach((t) => {
        const active = t === tab;
        t.classList.toggle("is-active", active);
        t.setAttribute("aria-selected", String(active));
      });
      clearError();

      if (mode === "register") {
        heading.textContent = "Create account";
        subtitle.textContent = "Choose a username and password to get started.";
        submitBtn.textContent = "Create Account";
        passwordInput.autocomplete = "new-password";
        form.action = "/api/register";
      } else {
        heading.textContent = "Welcome back";
        subtitle.textContent = "Sign in to access your zigvee.com dashboard.";
        submitBtn.textContent = "Sign In";
        passwordInput.autocomplete = "current-password";
        form.action = "/api/login";
      }
    });
  });

  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    clearError();

    const username = form.username.value.trim();
    const password = form.password.value;

    if (username.length < 3) {
      showError("Username must be at least 3 characters.");
      return;
    }
    if (password.length < 6) {
      showError("Password must be at least 6 characters.");
      return;
    }

    submitBtn.disabled = true;
    const originalLabel = submitBtn.textContent;
    submitBtn.textContent = mode === "register" ? "Creating..." : "Signing in...";

    try {
      const endpoint = mode === "register" ? "/api/register" : "/api/login";
      const res = await fetch(endpoint, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify({ username, password }),
      });

      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        showError(data.error || "Authentication failed. Please try again.");
        submitBtn.disabled = false;
        submitBtn.textContent = originalLabel;
        return;
      }

      if (data.pending) {
        messageEl.textContent =
          data.message || "Account request submitted. Waiting for sysadmin approval.";
        messageEl.classList.add("is-success");
        messageEl.hidden = false;
        form.reset();
        submitBtn.disabled = false;
        submitBtn.textContent = originalLabel;
        return;
      }

      window.location.href = data.redirect || "/users/home.html";
    } catch {
      showError("Could not reach the server. Please try again.");
      submitBtn.disabled = false;
      submitBtn.textContent = originalLabel;
    }
  });
}

async function initUserDashboard() {
  const navUserEl = document.getElementById("nav-username");
  const homeUserEl = document.getElementById("home-username");
  const homeEmailEl = document.getElementById("home-email");
  const composePopoutBtn = document.getElementById("home-compose-popout");

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await res.json();
    const email = me.email || me.username;
    if (navUserEl) navUserEl.textContent = email;
    if (homeUserEl) homeUserEl.textContent = me.username || email;
    if (homeEmailEl) homeEmailEl.textContent = email;
    if (me.is_admin) {
      document.querySelectorAll("[data-admin-only]").forEach((el) => (el.hidden = false));
    }
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const refreshStats = async () => {
    try {
      const res = await fetch("/api/emails?folder=inbox", { credentials: "same-origin" });
      if (!res.ok) return;
      const data = await res.json();
      const c = data.counts || {};
      const setVal = (id, val) => {
        const el = document.getElementById(id);
        if (el) el.textContent = String(val || 0);
      };
      setVal("stat-unread", c.inbox_unread);
      setVal("stat-inbox", c.inbox);
      setVal("stat-sent", c.sent);
      setVal("stat-drafts", c.drafts);
    } catch {
      // ignore
    }
  };

  if (composePopoutBtn) {
    composePopoutBtn.addEventListener("click", () => {
      const win = window.open(
        "/users/mail.html?popout=compose",
        `zigvee_compose_${Date.now()}`,
        "width=780,height=680,resizable=yes,scrollbars=yes"
      );
      if (win) win.focus();
    });
  }

  if (typeof BroadcastChannel !== "undefined") {
    const ch = new BroadcastChannel("zigvee-mail");
    ch.addEventListener("message", (ev) => {
      if (ev.data && ev.data.type === "refresh") refreshStats();
    });
  }

  await refreshStats();
}

function formatBanDuration(sec) {
  const n = Number(sec) || 0;
  if (n <= 0) return "-";
  if (n < 60) return `${n}s`;
  if (n < 3600) return `${Math.round(n / 60)}m`;
  return `${(n / 3600).toFixed(1).replace(/\.0$/, "")}h`;
}

function renderFail2BanUI({ data, jailPillsEl, topIpsEl, tbody, jailSelect, searchInput, reloadFn }) {
  const s = data.summary || {};
  const setVal = (id, v) => {
    const el = document.getElementById(id);
    if (el) el.textContent = String(v || 0);
  };

  setVal("f2b-active", s.active_bans);
  setVal("f2b-total-bans", s.total_bans);
  setVal("f2b-unique-ips", s.unique_ips);
  setVal("f2b-unbans", s.total_unbans);

  updateBanGlobeData(data);

  const selectedJail = jailSelect && jailSelect.value ? jailSelect.value.toLowerCase() : "all";

  if (jailPillsEl) {
    jailPillsEl.replaceChildren();
    const byJail = s.by_jail || {};
    const orderedJails = ["sshd", "postfix", "dovecot"];
    Object.keys(byJail).forEach((j) => {
      if (!orderedJails.includes(j)) orderedJails.push(j);
    });

    const allBtn = document.createElement("button");
    allBtn.type = "button";
    allBtn.className = `attachment-chip${selectedJail === "all" ? " is-active" : ""}`;
    allBtn.textContent = `All Jails: ${s.active_bans || 0} active / ${s.total_bans || 0} bans`;
    allBtn.addEventListener("click", () => {
      if (jailSelect) jailSelect.value = "all";
      reloadFn();
    });
    jailPillsEl.appendChild(allBtn);

    orderedJails.forEach((jailName) => {
      const stats = byJail[jailName] || { active: 0, bans: 0 };
      const pill = document.createElement("button");
      pill.type = "button";
      pill.className = `attachment-chip${selectedJail === jailName ? " is-active" : ""}`;
      pill.textContent = `${jailName}: ${stats.active || 0} active / ${stats.bans || 0} ban${stats.bans === 1 ? "" : "s"}`;
      pill.addEventListener("click", () => {
        if (jailSelect) {
          let found = false;
          for (const opt of jailSelect.options) {
            if (opt.value.toLowerCase() === jailName) {
              found = true;
              break;
            }
          }
          if (!found) {
            const opt = document.createElement("option");
            opt.value = jailName;
            opt.textContent = jailName;
            jailSelect.appendChild(opt);
          }
          jailSelect.value = jailName;
        }
        reloadFn();
      });
      jailPillsEl.appendChild(pill);
    });
  }

  if (topIpsEl) {
    topIpsEl.replaceChildren();
    if (Array.isArray(s.top_ips) && s.top_ips.length > 0) {
      topIpsEl.hidden = false;
      s.top_ips.forEach((item) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "attachment-chip";
        const locPart = item.location ? ` \u2014 ${item.location}` : "";
        btn.textContent = `${item.ip}${locPart} (${item.bans} ban${item.bans === 1 ? "" : "s"})`;
        btn.addEventListener("click", () => {
          if (searchInput) searchInput.value = item.ip;
          reloadFn();
        });
        topIpsEl.appendChild(btn);
      });
    } else {
      topIpsEl.hidden = true;
    }
  }

  if (tbody) {
    tbody.replaceChildren();
    if (!data.events || data.events.length === 0) {
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = 8;
      td.className = "mail-empty";
      const hasFilter =
        (selectedJail && selectedJail !== "all") ||
        (searchInput && searchInput.value.trim().length > 0);
      td.textContent = hasFilter
        ? `No fail2ban events recorded for the current filter${selectedJail !== "all" ? ` (${selectedJail})` : ""}.`
        : "No fail2ban events recorded yet.";
      tr.appendChild(td);
      tbody.appendChild(tr);
      return;
    }

    data.events.forEach((ev) => {
      const tr = document.createElement("tr");

      const tdTime = document.createElement("td");
      tdTime.textContent = ev.created_at;

      const tdJail = document.createElement("td");
      tdJail.textContent = ev.jail;

      const tdAct = document.createElement("td");
      const badge = document.createElement("span");
      badge.className = `badge ${ev.action === "unban" ? "badge-unban" : "badge-ban"}`;
      badge.textContent = ev.action.toUpperCase();
      tdAct.appendChild(badge);

      const tdIp = document.createElement("td");
      tdIp.textContent = ev.ip;

      const tdLoc = document.createElement("td");
      tdLoc.className = "f2b-location-cell";
      const locMain = document.createElement("div");
      locMain.textContent = ev.location || "-";
      tdLoc.appendChild(locMain);
      if (ev.isp) {
        tdLoc.title = ev.isp;
        const ispEl = document.createElement("div");
        ispEl.className = "f2b-isp";
        ispEl.textContent = ev.isp;
        tdLoc.appendChild(ispEl);
      }

      const tdFail = document.createElement("td");
      tdFail.textContent = ev.failures ? String(ev.failures) : "-";

      const tdBan = document.createElement("td");
      tdBan.textContent = formatBanDuration(ev.bantime);

      const tdDet = document.createElement("td");
      tdDet.textContent = ev.details || "-";

      tr.append(tdTime, tdJail, tdAct, tdIp, tdLoc, tdFail, tdBan, tdDet);
      tbody.appendChild(tr);
    });
  }
}

/* ---------- Global Fail2Ban 3D Canvas Globe ---------- */
const COUNTRY_COORDS = {
  AF: [33.9, 67.7, "Afghanistan"], AL: [41.2, 20.2, "Albania"], DZ: [28.0, 1.7, "Algeria"],
  AD: [42.5, 1.5, "Andorra"], AO: [-11.2, 17.9, "Angola"], AR: [-38.4, -63.6, "Argentina"],
  AM: [40.1, 45.0, "Armenia"], AU: [-25.3, 133.8, "Australia"], AT: [47.5, 14.6, "Austria"],
  AZ: [40.1, 47.6, "Azerbaijan"], BS: [25.0, -77.4, "Bahamas"], BH: [26.0, 50.6, "Bahrain"],
  BD: [23.7, 90.4, "Bangladesh"], BY: [53.7, 27.9, "Belarus"], BE: [50.5, 4.5, "Belgium"],
  BZ: [17.2, -88.5, "Belize"], BJ: [9.3, 2.3, "Benin"], BT: [27.5, 90.4, "Bhutan"],
  BO: [-16.3, -63.6, "Bolivia"], BA: [43.9, 17.7, "Bosnia and Herzegovina"], BW: [-22.3, 24.7, "Botswana"],
  BR: [-14.2, -51.9, "Brazil"], BN: [4.5, 114.7, "Brunei"], BG: [42.7, 25.5, "Bulgaria"],
  BF: [12.2, -1.6, "Burkina Faso"], BI: [-3.4, 29.9, "Burundi"], KH: [12.6, 105.0, "Cambodia"],
  CM: [7.4, 12.4, "Cameroon"], CA: [56.1, -106.3, "Canada"], CV: [16.5, -23.0, "Cabo Verde"],
  CF: [6.6, 20.9, "Central African Republic"], TD: [15.5, 18.7, "Chad"], CL: [-35.7, -71.5, "Chile"],
  CN: [35.9, 104.2, "China"], CO: [4.6, -74.3, "Colombia"], CG: [-0.2, 15.8, "Congo"],
  CD: [-4.0, 21.8, "DR Congo"], CR: [9.7, -83.8, "Costa Rica"], CI: [7.5, -5.5, "Cote d'Ivoire"],
  HR: [45.1, 15.2, "Croatia"], CU: [21.5, -77.8, "Cuba"], CY: [35.1, 33.4, "Cyprus"],
  CZ: [49.8, 15.5, "Czechia"], DK: [56.3, 9.5, "Denmark"], DJ: [11.8, 42.6, "Djibouti"],
  DO: [18.7, -70.2, "Dominican Republic"], EC: [-1.8, -78.2, "Ecuador"], EG: [26.8, 30.8, "Egypt"],
  SV: [13.8, -88.9, "El Salvador"], EE: [58.6, 25.0, "Estonia"], ET: [9.1, 40.5, "Ethiopia"],
  FJ: [-17.7, 178.1, "Fiji"], FI: [61.9, 25.7, "Finland"], FR: [46.2, 2.2, "France"],
  GA: [-0.8, 11.6, "Gabon"], GM: [13.4, -15.3, "Gambia"], GE: [42.3, 43.4, "Georgia"],
  DE: [51.2, 10.5, "Germany"], GH: [7.9, -1.0, "Ghana"], GR: [39.1, 21.8, "Greece"],
  GL: [71.7, -42.6, "Greenland"], GT: [15.8, -90.2, "Guatemala"], GN: [9.9, -9.7, "Guinea"],
  GY: [4.9, -58.9, "Guyana"], HT: [19.0, -72.3, "Haiti"], HN: [15.2, -86.2, "Honduras"],
  HK: [22.3, 114.2, "Hong Kong"], HU: [47.2, 19.5, "Hungary"], IS: [65.0, -19.0, "Iceland"],
  IN: [20.6, 78.9, "India"], ID: [-0.8, 113.9, "Indonesia"], IR: [32.4, 53.7, "Iran"],
  IQ: [33.2, 43.7, "Iraq"], IE: [53.1, -7.7, "Ireland"], IL: [31.0, 34.9, "Israel"],
  IT: [41.9, 12.6, "Italy"], JM: [18.1, -77.3, "Jamaica"], JP: [36.2, 138.3, "Japan"],
  JO: [30.6, 36.2, "Jordan"], KZ: [48.0, 66.9, "Kazakhstan"], KE: [-0.0, 37.9, "Kenya"],
  KR: [35.9, 127.8, "South Korea"], KP: [40.3, 127.5, "North Korea"], KW: [29.3, 47.5, "Kuwait"],
  KG: [41.2, 74.8, "Kyrgyzstan"], LA: [19.9, 102.5, "Laos"], LV: [56.9, 24.6, "Latvia"],
  LB: [33.9, 35.9, "Lebanon"], LS: [-29.6, 28.2, "Lesotho"], LR: [6.4, -9.4, "Liberia"],
  LY: [26.3, 17.2, "Libya"], LI: [47.2, 9.6, "Liechtenstein"], LT: [55.2, 23.9, "Lithuania"],
  LU: [49.8, 6.1, "Luxembourg"], MO: [22.2, 113.5, "Macau"], MK: [41.6, 21.7, "North Macedonia"],
  MG: [-18.8, 46.9, "Madagascar"], MW: [-13.3, 34.3, "Malawi"], MY: [4.2, 101.9, "Malaysia"],
  MV: [3.2, 73.2, "Maldives"], ML: [17.6, -4.0, "Mali"], MT: [35.9, 14.4, "Malta"],
  MR: [21.0, -10.9, "Mauritania"], MU: [-20.3, 57.6, "Mauritius"], MX: [23.6, -102.6, "Mexico"],
  MD: [47.4, 28.4, "Moldova"], MC: [43.7, 7.4, "Monaco"], MN: [46.9, 103.8, "Mongolia"],
  ME: [42.7, 19.4, "Montenegro"], MA: [31.8, -7.1, "Morocco"], MZ: [-18.7, 35.5, "Mozambique"],
  MM: [21.9, 96.0, "Myanmar"], NA: [-22.9, 18.5, "Namibia"], NP: [28.4, 84.1, "Nepal"],
  NL: [52.1, 5.3, "Netherlands"], NZ: [-40.9, 174.9, "New Zealand"], NI: [12.9, -85.2, "Nicaragua"],
  NE: [17.6, 8.1, "Niger"], NG: [9.1, 8.7, "Nigeria"], NO: [60.5, 8.5, "Norway"],
  OM: [21.5, 55.9, "Oman"], PK: [30.4, 69.3, "Pakistan"], PS: [31.9, 35.2, "Palestine"],
  PA: [8.5, -80.8, "Panama"], PG: [-6.3, 143.9, "Papua New Guinea"], PY: [-23.4, -58.4, "Paraguay"],
  PE: [-9.2, -75.0, "Peru"], PH: [12.9, 121.8, "Philippines"], PL: [51.9, 19.1, "Poland"],
  PT: [39.4, -8.2, "Portugal"], PR: [18.2, -66.6, "Puerto Rico"], QA: [25.4, 51.2, "Qatar"],
  RO: [45.9, 25.0, "Romania"], RU: [61.5, 105.3, "Russia"], RW: [-1.9, 29.9, "Rwanda"],
  SA: [23.9, 45.1, "Saudi Arabia"], SN: [14.5, -14.5, "Senegal"], RS: [44.0, 21.0, "Serbia"],
  SC: [-4.7, 55.5, "Seychelles"], SL: [8.5, -11.8, "Sierra Leone"], SG: [1.35, 103.8, "Singapore"],
  SK: [48.7, 19.7, "Slovakia"], SI: [46.2, 15.0, "Slovenia"], SO: [5.2, 46.2, "Somalia"],
  ZA: [-30.6, 22.9, "South Africa"], SS: [6.9, 31.3, "South Sudan"], ES: [40.5, -3.7, "Spain"],
  LK: [7.9, 80.8, "Sri Lanka"], SD: [12.9, 30.2, "Sudan"], SR: [3.9, -56.0, "Suriname"],
  SE: [60.1, 18.6, "Sweden"], CH: [46.8, 8.2, "Switzerland"], SY: [34.8, 39.0, "Syria"],
  TW: [23.7, 121.0, "Taiwan"], TJ: [38.9, 71.3, "Tajikistan"], TZ: [-6.4, 34.9, "Tanzania"],
  TH: [15.9, 100.9, "Thailand"], TG: [8.6, 0.8, "Togo"], TT: [10.7, -61.2, "Trinidad and Tobago"],
  TN: [33.9, 9.5, "Tunisia"], TR: [38.9, 35.2, "Turkey"], TM: [39.0, 59.6, "Turkmenistan"],
  UG: [1.4, 32.3, "Uganda"], UA: [48.4, 31.2, "Ukraine"], AE: [23.4, 53.8, "United Arab Emirates"],
  GB: [55.4, -3.4, "United Kingdom"], US: [39.8, -98.6, "United States"], UY: [-32.5, -55.8, "Uruguay"],
  UZ: [41.4, 64.6, "Uzbekistan"], VE: [6.4, -66.6, "Venezuela"], VN: [14.1, 108.3, "Vietnam"],
  YE: [15.6, 48.5, "Yemen"], ZM: [-13.1, 27.8, "Zambia"], ZW: [-19.0, 29.2, "Zimbabwe"],
};

// Simplified world continent & major island polygons ([lon, lat] degrees)
const WORLD_LAND_POLYGONS = [
  // North America
  [[-168,66],[-162,70],[-140,70],[-124,69],[-95,69],[-80,63],[-64,60],[-55,52],[-60,46],[-67,45],[-70,42],[-75,35],[-80,25],[-83,30],[-90,29],[-97,26],[-97,19],[-87,21],[-83,10],[-78,8],[-84,10],[-92,15],[-105,20],[-112,28],[-117,33],[-124,40],[-125,49],[-136,58],[-152,60],[-166,60]],
  // Greenland
  [[-52,60],[-42,60],[-34,68],[-20,76],[-22,82],[-42,83],[-60,81],[-70,76],[-55,68]],
  // Cuba
  [[-85,22],[-80,23],[-74,20],[-77,20],[-82,22]],
  // South America
  [[-78,9],[-72,12],[-62,10],[-50,2],[-35,-6],[-38,-15],[-41,-23],[-52,-34],[-65,-42],[-68,-55],[-74,-52],[-73,-40],[-71,-30],[-71,-18],[-81,-5],[-79,2]],
  // Iceland
  [[-24,64],[-14,65],[-15,66],[-23,66]],
  // Great Britain
  [[-5,50],[1,51],[1,53],[-2,56],[-5,58],[-6,55],[-5,52]],
  // Ireland
  [[-10,52],[-6,52],[-6,55],[-9,55]],
  // Europe (Western, Central, Southern, Eastern)
  [[-9,37],[-9,43],[-2,44],[-5,48],[2,51],[8,54],[14,54],[21,55],[28,60],[38,60],[44,50],[40,45],[30,46],[28,41],[24,38],[19,40],[16,45],[12,44],[16,38],[12,42],[7,44],[3,42],[-1,38],[-6,36]],
  // Scandinavia
  [[5,59],[10,59],[12,56],[18,60],[21,65],[28,70],[31,70],[25,65],[20,68],[14,68],[9,63]],
  // Africa
  [[-17,15],[-13,28],[-6,36],[10,37],[11,33],[25,32],[33,31],[38,22],[43,12],[51,12],[49,4],[41,-2],[40,-12],[35,-24],[28,-33],[18,-34],[14,-22],[12,-6],[9,4],[2,6],[-8,5],[-15,11]],
  // Madagascar
  [[44,-25],[47,-25],[50,-15],[49,-12],[44,-18]],
  // Asia (Middle East, South, East, Central, Siberia)
  [[27,41],[36,37],[35,31],[43,13],[54,17],[60,22],[56,26],[49,30],[58,25],[67,25],[73,19],[77,8],[80,14],[88,22],[94,18],[98,16],[101,6],[104,1],[104,10],[109,12],[108,21],[116,23],[122,31],[120,38],[126,38],[129,35],[130,42],[140,48],[142,58],[160,60],[170,66],[150,70],[120,73],[95,76],[72,72],[60,68],[46,66],[42,55],[44,46],[38,42]],
  // Japan
  [[130,32],[135,34],[140,36],[142,41],[145,44],[141,45],[139,39],[133,35]],
  // Taiwan
  [[120,22],[122,25],[121,25],[120,23]],
  // Philippines
  [[120,14],[122,18],[126,11],[125,7],[122,10]],
  // Borneo
  [[109,1],[115,6],[119,4],[116,-3],[111,-3]],
  // Sumatra & Java
  [[95,5],[100,2],[105,-5],[114,-8],[113,-9],[104,-6],[98,-1]],
  // Australia
  [[114,-22],[122,-18],[131,-12],[136,-12],[142,-11],[146,-19],[153,-28],[150,-37],[141,-38],[135,-34],[128,-32],[115,-34],[113,-26]],
  // New Zealand
  [[167,-46],[172,-43],[178,-38],[174,-35],[172,-41],[168,-44]],
];

const banGlobeState = {
  initialized: false,
  isOpen: false,
  isPopoutWindow: false,
  byCountry: [],
  totalBans: 0,
  rotLon: 12,
  rotLat: 20,
  targetLon: null,
  targetLat: null,
  zoom: 1,
  autoRotate: true,
  dragging: false,
  lastX: 0,
  lastY: 0,
  selectedCC: null,
  hoveredCC: null,
  hitTargets: [],
  rafId: null,
  lastFrameTime: 0,
  onSelectFilter: null,
};

function subdividePolygon(poly, maxStepDeg = 4) {
  const out = [];
  for (let i = 0; i < poly.length; i += 1) {
    const a = poly[i];
    const b = poly[(i + 1) % poly.length];
    const dLon = b[0] - a[0];
    const dLat = b[1] - a[1];
    const dist = Math.hypot(dLon, dLat);
    const steps = Math.max(1, Math.ceil(dist / maxStepDeg));
    for (let s = 0; s < steps; s += 1) {
      const t = s / steps;
      out.push([a[0] + dLon * t, a[1] + dLat * t]);
    }
  }
  return out;
}

const WORLD_LAND_DENSE = WORLD_LAND_POLYGONS.map((p) => subdividePolygon(p, 4));

function projectGlobePoint(latDeg, lonDeg, rotLat, rotLon, cx, cy, R) {
  const phi = (latDeg * Math.PI) / 180;
  const lam = ((lonDeg - rotLon) * Math.PI) / 180;
  const phi0 = (rotLat * Math.PI) / 180;
  const cosPhi = Math.cos(phi);
  const sinPhi = Math.sin(phi);
  const cosLam = Math.cos(lam);
  const sinLam = Math.sin(lam);
  const cosPhi0 = Math.cos(phi0);
  const sinPhi0 = Math.sin(phi0);
  const x = cosPhi * sinLam;
  const y = cosPhi0 * sinPhi - sinPhi0 * cosPhi * cosLam;
  const z = sinPhi0 * sinPhi + cosPhi0 * cosPhi * cosLam;
  return { x: cx + x * R, y: cy - y * R, z, nx: x, ny: -y };
}

function renderBanGlobeSidebar() {
  const listEl = document.getElementById("ban-globe-list");
  const countEl = document.getElementById("ban-globe-country-count");
  const subEl = document.getElementById("ban-globe-subtitle");
  if (!listEl) return;

  const countries = banGlobeState.byCountry || [];
  if (countEl) countEl.textContent = String(countries.length);
  if (subEl) {
    const total = banGlobeState.totalBans || 0;
    subEl.textContent =
      countries.length > 0
        ? `${total} total ban${total === 1 ? "" : "s"} across ${countries.length} countr${countries.length === 1 ? "y" : "ies"} \u2022 drag to spin, click a country to focus.`
        : "Drag to spin the globe \u2022 red dots appear on countries as Fail2Ban logs bans.";
  }

  listEl.replaceChildren();
  if (countries.length === 0) {
    const empty = document.createElement("p");
    empty.className = "mail-empty";
    empty.textContent = "No geolocated bans recorded yet.";
    listEl.appendChild(empty);
    return;
  }

  countries.forEach((c) => {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = `globe-country-item${banGlobeState.selectedCC === c.country_code ? " is-selected" : ""}`;
    btn.dataset.cc = c.country_code;

    const left = document.createElement("div");
    left.className = "globe-country-left";

    const dot = document.createElement("span");
    dot.className = "globe-country-dot";

    const textWrap = document.createElement("div");
    const nameEl = document.createElement("div");
    nameEl.className = "globe-country-name";
    const fallbackName = COUNTRY_COORDS[c.country_code] ? COUNTRY_COORDS[c.country_code][2] : c.country_code;
    nameEl.textContent = `${c.country || fallbackName} (${c.country_code})`;

    const sub = document.createElement("div");
    sub.className = "globe-country-sub";
    sub.textContent = `${c.unique_ips || 1} IP${c.unique_ips === 1 ? "" : "s"}`;

    textWrap.append(nameEl, sub);
    left.append(dot, textWrap);

    const bansEl = document.createElement("span");
    bansEl.className = "globe-country-bans";
    bansEl.textContent = `${c.bans} ban${c.bans === 1 ? "" : "s"}`;

    btn.append(left, bansEl);
    btn.addEventListener("click", () => {
      focusBanGlobeCountry(c.country_code);
    });
    listEl.appendChild(btn);
  });
}

function focusBanGlobeCountry(cc) {
  const coords = COUNTRY_COORDS[cc];
  banGlobeState.selectedCC = cc;
  if (coords) {
    banGlobeState.targetLat = Math.max(-65, Math.min(65, coords[0]));
    banGlobeState.targetLon = coords[1];
    banGlobeState.autoRotate = false;
    const rotBtn = document.getElementById("ban-globe-rotate-btn");
    if (rotBtn) {
      rotBtn.classList.remove("is-active");
      rotBtn.setAttribute("aria-pressed", "false");
    }
  }
  renderBanGlobeSidebar();
}

function drawBanGlobe(nowMs) {
  const canvas = document.getElementById("ban-globe-canvas");
  if (!canvas) return;
  const ctx = canvas.getContext("2d");
  if (!ctx) return;

  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const cssSize = Math.max(260, Math.round(canvas.getBoundingClientRect().width || 480));
  const targetPx = Math.round(cssSize * dpr);
  if (canvas.width !== targetPx || canvas.height !== targetPx) {
    canvas.width = targetPx;
    canvas.height = targetPx;
  }

  ctx.save();
  ctx.scale(dpr, dpr);

  const w = cssSize;
  const h = cssSize;
  const cx = w / 2;
  const cy = h / 2;
  const R = Math.min(w, h) * 0.43 * banGlobeState.zoom;

  ctx.clearRect(0, 0, w, h);

  // Subtle atmospheric halo
  const halo = ctx.createRadialGradient(cx, cy, R * 0.92, cx, cy, R * 1.15);
  halo.addColorStop(0, "rgba(56, 189, 248, 0.24)");
  halo.addColorStop(1, "rgba(56, 189, 248, 0)");
  ctx.fillStyle = halo;
  ctx.beginPath();
  ctx.arc(cx, cy, R * 1.15, 0, Math.PI * 2);
  ctx.fill();

  // Ocean sphere gradient
  const ocean = ctx.createRadialGradient(cx - R * 0.28, cy - R * 0.28, R * 0.12, cx, cy, R);
  ocean.addColorStop(0, "#1d3b66");
  ocean.addColorStop(0.55, "#102342");
  ocean.addColorStop(1, "#071124");
  ctx.fillStyle = ocean;
  ctx.beginPath();
  ctx.arc(cx, cy, R, 0, Math.PI * 2);
  ctx.fill();

  // Clip all interior layers to the globe circle
  ctx.save();
  ctx.beginPath();
  ctx.arc(cx, cy, R, 0, Math.PI * 2);
  ctx.clip();

  // Latitude & longitude graticule lines
  ctx.strokeStyle = "rgba(148, 163, 184, 0.14)";
  ctx.lineWidth = 0.8;
  for (let lat = -60; lat <= 60; lat += 30) {
    ctx.beginPath();
    let drawing = false;
    for (let lon = -180; lon <= 180; lon += 4) {
      const p = projectGlobePoint(lat, lon, banGlobeState.rotLat, banGlobeState.rotLon, cx, cy, R);
      if (p.z > 0) {
        if (!drawing) {
          ctx.moveTo(p.x, p.y);
          drawing = true;
        } else {
          ctx.lineTo(p.x, p.y);
        }
      } else {
        drawing = false;
      }
    }
    ctx.stroke();
  }
  for (let lon = -180; lon < 180; lon += 30) {
    ctx.beginPath();
    let drawing = false;
    for (let lat = -85; lat <= 85; lat += 4) {
      const p = projectGlobePoint(lat, lon, banGlobeState.rotLat, banGlobeState.rotLon, cx, cy, R);
      if (p.z > 0) {
        if (!drawing) {
          ctx.moveTo(p.x, p.y);
          drawing = true;
        } else {
          ctx.lineTo(p.x, p.y);
        }
      } else {
        drawing = false;
      }
    }
    ctx.stroke();
  }

  // Continents & islands
  ctx.fillStyle = "#264762";
  ctx.strokeStyle = "rgba(125, 211, 252, 0.35)";
  ctx.lineWidth = 1;
  for (let i = 0; i < WORLD_LAND_DENSE.length; i += 1) {
    const poly = WORLD_LAND_DENSE[i];
    let anyFront = false;
    const pts = new Array(poly.length);
    for (let j = 0; j < poly.length; j += 1) {
      const p = projectGlobePoint(poly[j][1], poly[j][0], banGlobeState.rotLat, banGlobeState.rotLon, cx, cy, R);
      if (p.z > 0) anyFront = true;
      pts[j] = p;
    }
    if (!anyFront) continue;

    ctx.beginPath();
    for (let j = 0; j < pts.length; j += 1) {
      const p = pts[j];
      let px = p.x;
      let py = p.y;
      if (p.z < 0) {
        const len = Math.hypot(p.nx, p.ny) || 1;
        px = cx + (p.nx / len) * (R + 2);
        py = cy + (p.ny / len) * (R + 2);
      }
      if (j === 0) ctx.moveTo(px, py);
      else ctx.lineTo(px, py);
    }
    ctx.closePath();
    ctx.fill();
    ctx.stroke();
  }

  // Red dots on banned countries
  const hitTargets = [];
  const pulsePhase = ((nowMs || 0) % 1800) / 1800;
  const countries = banGlobeState.byCountry || [];
  countries.forEach((c) => {
    const coords = COUNTRY_COORDS[c.country_code];
    if (!coords) return;
    const p = projectGlobePoint(coords[0], coords[1], banGlobeState.rotLat, banGlobeState.rotLon, cx, cy, R);
    if (p.z <= 0.02) return;

    const isFocused = banGlobeState.selectedCC === c.country_code || banGlobeState.hoveredCC === c.country_code;
    const dotR = Math.min(8.5, 4.2 + Math.log2((c.bans || 1) + 1) * 1.1) * (isFocused ? 1.25 : 1);

    // Expanding red pulse ring
    const ringR = dotR + pulsePhase * (isFocused ? 16 : 11);
    const ringAlpha = (1 - pulsePhase) * (isFocused ? 0.85 : 0.55);
    ctx.beginPath();
    ctx.arc(p.x, p.y, ringR, 0, Math.PI * 2);
    ctx.strokeStyle = `rgba(239, 68, 68, ${ringAlpha.toFixed(3)})`;
    ctx.lineWidth = isFocused ? 2 : 1.4;
    ctx.stroke();

    // Soft red glow
    const glow = ctx.createRadialGradient(p.x, p.y, 0, p.x, p.y, dotR * 2.4);
    glow.addColorStop(0, "rgba(239, 68, 68, 0.7)");
    glow.addColorStop(1, "rgba(239, 68, 68, 0)");
    ctx.fillStyle = glow;
    ctx.beginPath();
    ctx.arc(p.x, p.y, dotR * 2.4, 0, Math.PI * 2);
    ctx.fill();

    // Crisp red dot core
    ctx.beginPath();
    ctx.arc(p.x, p.y, dotR, 0, Math.PI * 2);
    ctx.fillStyle = "#ef4444";
    ctx.fill();
    ctx.lineWidth = 1.4;
    ctx.strokeStyle = isFocused ? "#ffffff" : "#7f1d1d";
    ctx.stroke();

    // Bright center highlight
    ctx.beginPath();
    ctx.arc(p.x - dotR * 0.25, p.y - dotR * 0.25, Math.max(1.2, dotR * 0.3), 0, Math.PI * 2);
    ctx.fillStyle = "#fecaca";
    ctx.fill();

    hitTargets.push({ x: p.x, y: p.y, r: Math.max(dotR + 6, 12), country: c });
  });
  banGlobeState.hitTargets = hitTargets;

  ctx.restore();

  // Outer sphere border rim
  ctx.beginPath();
  ctx.arc(cx, cy, R, 0, Math.PI * 2);
  ctx.strokeStyle = "rgba(125, 211, 252, 0.32)";
  ctx.lineWidth = 1.5;
  ctx.stroke();

  ctx.restore();
}

function tickBanGlobe(nowMs) {
  if (!banGlobeState.isOpen) {
    banGlobeState.rafId = null;
    return;
  }
  const dt = banGlobeState.lastFrameTime ? Math.min(0.05, (nowMs - banGlobeState.lastFrameTime) / 1000) : 0.016;
  banGlobeState.lastFrameTime = nowMs;

  if (banGlobeState.targetLon !== null && banGlobeState.targetLat !== null) {
    let diffLon = ((banGlobeState.targetLon - banGlobeState.rotLon + 540) % 360) - 180;
    const diffLat = banGlobeState.targetLat - banGlobeState.rotLat;
    const factor = Math.min(1, dt * 7);
    banGlobeState.rotLon = ((banGlobeState.rotLon + diffLon * factor + 540) % 360) - 180;
    banGlobeState.rotLat += diffLat * factor;
    if (Math.abs(diffLon) < 0.25 && Math.abs(diffLat) < 0.25) {
      banGlobeState.rotLon = banGlobeState.targetLon;
      banGlobeState.rotLat = banGlobeState.targetLat;
      banGlobeState.targetLon = null;
      banGlobeState.targetLat = null;
    }
  } else if (banGlobeState.autoRotate && !banGlobeState.dragging) {
    banGlobeState.rotLon = ((banGlobeState.rotLon + dt * 11 + 540) % 360) - 180;
  }

  drawBanGlobe(nowMs);
  banGlobeState.rafId = window.requestAnimationFrame(tickBanGlobe);
}

function updateBanGlobeData(data) {
  const s = (data && data.summary) || {};
  banGlobeState.byCountry = Array.isArray(s.by_country) ? s.by_country : [];
  banGlobeState.totalBans = Number(s.total_bans || 0);
  if (banGlobeState.isOpen) {
    renderBanGlobeSidebar();
  }
}

function openBanGlobeModal({ reloadFn } = {}) {
  const modal = document.getElementById("ban-globe-modal");
  if (!modal) return;
  banGlobeState.isOpen = true;
  modal.hidden = false;

  if (banGlobeState.byCountry.length > 0 && !banGlobeState.selectedCC) {
    const top = banGlobeState.byCountry[0];
    const coords = COUNTRY_COORDS[top.country_code];
    if (coords) {
      banGlobeState.targetLat = Math.max(-60, Math.min(60, coords[0]));
      banGlobeState.targetLon = coords[1];
    }
  }
  renderBanGlobeSidebar();

  if (typeof reloadFn === "function" && banGlobeState.byCountry.length === 0) {
    reloadFn();
  }
  if (!banGlobeState.rafId) {
    banGlobeState.lastFrameTime = 0;
    banGlobeState.rafId = window.requestAnimationFrame(tickBanGlobe);
  }
}

function closeBanGlobeModal() {
  if (banGlobeState.isPopoutWindow) return;
  const modal = document.getElementById("ban-globe-modal");
  if (modal) modal.hidden = true;
  const tooltip = document.getElementById("ban-globe-tooltip");
  if (tooltip) tooltip.hidden = true;
  banGlobeState.isOpen = false;
  if (banGlobeState.rafId) {
    window.cancelAnimationFrame(banGlobeState.rafId);
    banGlobeState.rafId = null;
  }
}

function initBanGlobe({ reloadFn, searchInput } = {}) {
  if (banGlobeState.initialized) return;
  const modal = document.getElementById("ban-globe-modal");
  const canvas = document.getElementById("ban-globe-canvas");
  if (!modal || !canvas) return;
  banGlobeState.initialized = true;
  banGlobeState.onSelectFilter = (cc) => {
    if (searchInput) {
      searchInput.value = `(${cc})`;
      if (typeof reloadFn === "function") reloadFn();
    }
  };

  document.querySelectorAll("[data-open-ban-globe]").forEach((btn) => {
    btn.addEventListener("click", () => openBanGlobeModal({ reloadFn }));
  });
  document.querySelectorAll("[data-close-ban-globe]").forEach((el) => {
    el.addEventListener("click", closeBanGlobeModal);
  });

  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && banGlobeState.isOpen && !banGlobeState.isPopoutWindow) {
      closeBanGlobeModal();
    }
  });

  const rotateBtn = document.getElementById("ban-globe-rotate-btn");
  if (rotateBtn) {
    rotateBtn.addEventListener("click", () => {
      banGlobeState.autoRotate = !banGlobeState.autoRotate;
      banGlobeState.targetLon = null;
      banGlobeState.targetLat = null;
      rotateBtn.classList.toggle("is-active", banGlobeState.autoRotate);
      rotateBtn.setAttribute("aria-pressed", String(banGlobeState.autoRotate));
    });
  }

  const resetBtn = document.getElementById("ban-globe-reset-btn");
  if (resetBtn) {
    resetBtn.addEventListener("click", () => {
      banGlobeState.zoom = 1;
      banGlobeState.selectedCC = null;
      banGlobeState.targetLon = 12;
      banGlobeState.targetLat = 20;
      banGlobeState.autoRotate = true;
      if (rotateBtn) {
        rotateBtn.classList.add("is-active");
        rotateBtn.setAttribute("aria-pressed", "true");
      }
      renderBanGlobeSidebar();
    });
  }

  const zoomInBtn = document.getElementById("ban-globe-zoom-in");
  const zoomOutBtn = document.getElementById("ban-globe-zoom-out");
  if (zoomInBtn) {
    zoomInBtn.addEventListener("click", () => {
      banGlobeState.zoom = Math.min(1.6, Number((banGlobeState.zoom + 0.15).toFixed(2)));
    });
  }
  if (zoomOutBtn) {
    zoomOutBtn.addEventListener("click", () => {
      banGlobeState.zoom = Math.max(0.75, Number((banGlobeState.zoom - 0.15).toFixed(2)));
    });
  }

  const popoutBtn = document.getElementById("ban-globe-popout-btn");
  if (popoutBtn) {
    popoutBtn.addEventListener("click", () => {
      const win = window.open(
        "/users/security.html?popout=globe",
        "zigvee_ban_globe",
        "width=1020,height=700,resizable=yes,scrollbars=yes"
      );
      if (win) win.focus();
    });
  }

  const tooltip = document.getElementById("ban-globe-tooltip");
  const findHit = (clientX, clientY) => {
    const rect = canvas.getBoundingClientRect();
    const x = clientX - rect.left;
    const y = clientY - rect.top;
    let best = null;
    let bestDist = Infinity;
    for (const t of banGlobeState.hitTargets) {
      const d = Math.hypot(x - t.x, y - t.y);
      if (d <= t.r && d < bestDist) {
        best = t;
        bestDist = d;
      }
    }
    return { hit: best, x, y };
  };

  let dragMoved = false;
  canvas.addEventListener("pointerdown", (e) => {
    banGlobeState.dragging = true;
    dragMoved = false;
    banGlobeState.targetLon = null;
    banGlobeState.targetLat = null;
    banGlobeState.lastX = e.clientX;
    banGlobeState.lastY = e.clientY;
    canvas.classList.add("is-dragging");
    if (canvas.setPointerCapture) canvas.setPointerCapture(e.pointerId);
  });

  canvas.addEventListener("pointermove", (e) => {
    if (banGlobeState.dragging) {
      const dx = e.clientX - banGlobeState.lastX;
      const dy = e.clientY - banGlobeState.lastY;
      if (Math.hypot(dx, dy) > 2) dragMoved = true;
      banGlobeState.lastX = e.clientX;
      banGlobeState.lastY = e.clientY;
      banGlobeState.rotLon = ((banGlobeState.rotLon - dx * 0.35 + 540) % 360) - 180;
      banGlobeState.rotLat = Math.max(-75, Math.min(75, banGlobeState.rotLat + dy * 0.35));
      if (tooltip) tooltip.hidden = true;
      return;
    }

    const { hit } = findHit(e.clientX, e.clientY);
    if (hit) {
      banGlobeState.hoveredCC = hit.country.country_code;
      canvas.style.cursor = "pointer";
      if (tooltip) {
        const c = hit.country;
        const fallbackName = COUNTRY_COORDS[c.country_code] ? COUNTRY_COORDS[c.country_code][2] : c.country_code;
        tooltip.replaceChildren();
        const titleEl = document.createElement("div");
        titleEl.className = "globe-tooltip-title";
        titleEl.textContent = `${c.country || fallbackName} (${c.country_code})`;
        const metaEl = document.createElement("div");
        metaEl.className = "globe-tooltip-meta";
        metaEl.textContent = `${c.bans} ban${c.bans === 1 ? "" : "s"} \u2022 ${c.unique_ips || 1} unique IP${c.unique_ips === 1 ? "" : "s"}`;
        tooltip.append(titleEl, metaEl);
        if (c.sample_location) {
          const locEl = document.createElement("div");
          locEl.className = "globe-tooltip-meta";
          locEl.textContent = c.sample_location;
          tooltip.appendChild(locEl);
        }
        const stageRect = canvas.parentElement.getBoundingClientRect();
        tooltip.style.left = `${Math.max(12, e.clientX - stageRect.left)}px`;
        tooltip.style.top = `${Math.max(24, e.clientY - stageRect.top)}px`;
        tooltip.hidden = false;
      }
    } else {
      banGlobeState.hoveredCC = null;
      canvas.style.cursor = "";
      if (tooltip) tooltip.hidden = true;
    }
  });

  const endDrag = (e) => {
    if (!banGlobeState.dragging) return;
    banGlobeState.dragging = false;
    canvas.classList.remove("is-dragging");
    if (!dragMoved && e) {
      const { hit } = findHit(e.clientX, e.clientY);
      if (hit) {
        focusBanGlobeCountry(hit.country.country_code);
        if (typeof banGlobeState.onSelectFilter === "function" && !banGlobeState.isPopoutWindow) {
          banGlobeState.onSelectFilter(hit.country.country_code);
        }
      }
    }
  };

  canvas.addEventListener("pointerup", endDrag);
  canvas.addEventListener("pointercancel", () => {
    banGlobeState.dragging = false;
    canvas.classList.remove("is-dragging");
  });
  canvas.addEventListener("pointerleave", () => {
    banGlobeState.hoveredCC = null;
    if (tooltip) tooltip.hidden = true;
  });
  canvas.addEventListener(
    "wheel",
    (e) => {
      e.preventDefault();
      const delta = e.deltaY > 0 ? -0.1 : 0.1;
      banGlobeState.zoom = Math.max(0.75, Math.min(1.6, Number((banGlobeState.zoom + delta).toFixed(2))));
    },
    { passive: false }
  );
}

async function initSysadminHome() {
  const navUserEl = document.getElementById("nav-username");
  const homeEmailEl = document.getElementById("home-email");
  const composePopoutBtn = document.getElementById("home-compose-popout");
  const usersBody = document.getElementById("admin-users-body");
  const usersRefreshBtn = document.getElementById("admin-users-refresh");
  const usersStatusEl = document.getElementById("admin-users-status");

  const createTeamForm = document.getElementById("create-team-form");
  const newTeamNameInput = document.getElementById("new-team-name");
  const newTeamDescInput = document.getElementById("new-team-desc");
  const teamsRefreshBtn = document.getElementById("admin-teams-refresh");
  const teamsStatusEl = document.getElementById("admin-teams-status");
  const teamsContainer = document.getElementById("admin-teams-container");

  const securitySection = document.getElementById("security-section");
  const securityToggleBtns = document.querySelectorAll("[data-toggle-security]");
  const f2bBody = document.getElementById("f2b-events-body");
  const f2bJailPills = document.getElementById("f2b-jail-pills");
  const f2bTopIps = document.getElementById("f2b-top-ips");
  const f2bFilterForm = document.getElementById("f2b-filter-form");
  const f2bJailSelect = document.getElementById("f2b-jail-filter");
  const f2bSearchInput = document.getElementById("f2b-search-input");
  const f2bRefreshBtn = document.getElementById("f2b-refresh");

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await res.json();
    if (!me.is_admin) {
      window.location.href = "/users/home.html";
      return;
    }
    const email = me.email || me.username;
    if (navUserEl) navUserEl.textContent = email;
    if (homeEmailEl) homeEmailEl.textContent = email;
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const setVal = (id, v) => {
    const el = document.getElementById(id);
    if (el) el.textContent = String(v || 0);
  };

  const setUserNotice = (msg, isSuccess = true) => {
    if (!usersStatusEl) return;
    usersStatusEl.textContent = msg;
    usersStatusEl.classList.toggle("is-success", isSuccess);
    usersStatusEl.hidden = !msg;
  };

  const formatDuration = (sec) => {
    const n = Number(sec) || 0;
    if (n <= 0) return "-";
    if (n < 60) return `${n}s`;
    if (n < 3600) return `${Math.round(n / 60)}m`;
    return `${(n / 3600).toFixed(1).replace(/\.0$/, "")}h`;
  };

  const loadMailUnread = async () => {
    try {
      const res = await fetch("/api/emails?folder=inbox", { credentials: "same-origin" });
      if (!res.ok) return;
      const data = await res.json();
      setVal("stat-unread", data.counts ? data.counts.inbox_unread : 0);
    } catch {
      // ignore
    }
  };

  const loadUsers = async () => {
    try {
      const res = await fetch("/api/admin/users", { credentials: "same-origin" });
      if (!res.ok) return;
      const data = await res.json();
      setVal("admin-stat-pending", data.counts ? data.counts.pending : 0);
      setVal("admin-stat-approved", data.counts ? data.counts.approved : 0);

      usersBody.replaceChildren();
      if (!data.users || data.users.length === 0) {
        const tr = document.createElement("tr");
        const td = document.createElement("td");
        td.colSpan = 5;
        td.className = "mail-empty";
        td.textContent = "No user accounts found.";
        tr.appendChild(td);
        usersBody.appendChild(tr);
        return;
      }

      data.users.forEach((u) => {
        const tr = document.createElement("tr");

        const tdUser = document.createElement("td");
        tdUser.textContent = u.username;

        const tdEmail = document.createElement("td");
        tdEmail.textContent = u.email;

        const tdStatus = document.createElement("td");
        const badge = document.createElement("span");
        const cls =
          u.status === "pending"
            ? "badge-pending"
            : u.status === "denied"
              ? "badge-ban"
              : "badge-unban";
        badge.className = `badge ${cls}`;
        badge.textContent = u.status.toUpperCase();
        tdStatus.appendChild(badge);

        const tdDate = document.createElement("td");
        tdDate.textContent = u.created_at || "-";

        const tdActions = document.createElement("td");
        if (u.is_sysadmin) {
          tdActions.textContent = "Administrator";
        } else {
          const wrap = document.createElement("div");
          wrap.className = "row-actions";

          if (u.status !== "approved") {
            const approveBtn = document.createElement("button");
            approveBtn.type = "button";
            approveBtn.className = "nav-btn nav-btn-success";
            approveBtn.textContent = "Approve";
            approveBtn.addEventListener("click", async () => {
              const r = await fetch(`/api/admin/users/${u.id}/approve`, {
                method: "POST",
                credentials: "same-origin",
              });
              if (r.ok) {
                setUserNotice(`Approved account "${u.username}".`, true);
                await loadUsers();
              } else {
                setUserNotice("Could not approve user.", false);
              }
            });
            wrap.appendChild(approveBtn);
          }

          if (u.status !== "denied") {
            const denyBtn = document.createElement("button");
            denyBtn.type = "button";
            denyBtn.className = "nav-btn nav-btn-danger";
            denyBtn.textContent = "Deny";
            denyBtn.addEventListener("click", async () => {
              const r = await fetch(`/api/admin/users/${u.id}/deny`, {
                method: "POST",
                credentials: "same-origin",
              });
              if (r.ok) {
                setUserNotice(`Denied account "${u.username}".`, true);
                await loadUsers();
              } else {
                setUserNotice("Could not deny user.", false);
              }
            });
            wrap.appendChild(denyBtn);
          }

          const delBtn = document.createElement("button");
          delBtn.type = "button";
          delBtn.className = "nav-btn nav-btn-danger";
          delBtn.textContent = "Delete";
          delBtn.addEventListener("click", async () => {
            const r = await fetch(`/api/admin/users/${u.id}`, {
              method: "DELETE",
              credentials: "same-origin",
            });
            if (r.ok) {
              setUserNotice(`Deleted account "${u.username}".`, true);
              await loadUsers();
            }
          });
          wrap.appendChild(delBtn);

          tdActions.appendChild(wrap);
        }

        tr.append(tdUser, tdEmail, tdStatus, tdDate, tdActions);
        usersBody.appendChild(tr);
      });
    } catch {
      // ignore
    }
  };

  const loadFail2Ban = async () => {
    const qs = new URLSearchParams();
    if (f2bJailSelect && f2bJailSelect.value) qs.set("jail", f2bJailSelect.value);
    if (f2bSearchInput && f2bSearchInput.value.trim()) qs.set("q", f2bSearchInput.value.trim());

    try {
      const res = await fetch(`/api/security/fail2ban?${qs.toString()}`, {
        credentials: "same-origin",
      });
      if (!res.ok) return;
      const data = await res.json();
      renderFail2BanUI({
        data,
        jailPillsEl: f2bJailPills,
        topIpsEl: f2bTopIps,
        tbody: f2bBody,
        jailSelect: f2bJailSelect,
        searchInput: f2bSearchInput,
        reloadFn: loadFail2Ban,
      });
    } catch {
      // ignore
    }
  };

  securityToggleBtns.forEach((btn) => {
    btn.addEventListener("click", async () => {
      if (!securitySection) return;
      const willShow = securitySection.hidden;
      securitySection.hidden = !willShow;
      const mainSecBtn = document.getElementById("security-toggle-btn");
      if (mainSecBtn) mainSecBtn.classList.toggle("is-active", willShow);
      if (willShow) {
        await loadFail2Ban();
        securitySection.scrollIntoView({ behavior: "smooth", block: "start" });
      }
    });
  });

  if (composePopoutBtn) {
    composePopoutBtn.addEventListener("click", () => {
      const win = window.open(
        "/users/mail.html?popout=compose",
        `zigvee_compose_${Date.now()}`,
        "width=780,height=680,resizable=yes,scrollbars=yes"
      );
      if (win) win.focus();
    });
  }

  const setTeamNotice = (msg, isSuccess = true) => {
    if (!teamsStatusEl) return;
    teamsStatusEl.textContent = msg;
    teamsStatusEl.classList.toggle("is-success", isSuccess);
    teamsStatusEl.hidden = !msg;
  };

  const loadTeams = async () => {
    if (!teamsContainer) return;
    try {
      const res = await fetch("/api/admin/teams", { credentials: "same-origin" });
      if (!res.ok) return;
      const data = await res.json();
      const teams = data.teams || [];
      const approvedUsers = data.approved_users || [];

      teamsContainer.replaceChildren();
      if (teams.length === 0) {
        const p = document.createElement("p");
        p.className = "mail-empty";
        p.textContent = "No teams created yet. Create a team above to start adding channels and members.";
        teamsContainer.appendChild(p);
        return;
      }

      teams.forEach((team) => {
        const card = document.createElement("div");
        card.className = "team-admin-card";

        const header = document.createElement("div");
        header.className = "team-admin-header";

        const titleWrap = document.createElement("div");
        const h3 = document.createElement("h3");
        h3.className = "team-admin-title";
        h3.textContent = team.name;
        titleWrap.appendChild(h3);
        if (team.description) {
          const desc = document.createElement("p");
          desc.className = "team-admin-desc";
          desc.textContent = team.description;
          titleWrap.appendChild(desc);
        }

        const delTeamBtn = document.createElement("button");
        delTeamBtn.type = "button";
        delTeamBtn.className = "nav-btn nav-btn-danger";
        delTeamBtn.textContent = "Delete Team";
        delTeamBtn.addEventListener("click", async () => {
          const r = await fetch(`/api/admin/teams/${team.id}`, {
            method: "DELETE",
            credentials: "same-origin",
          });
          if (r.ok) {
            setTeamNotice(`Deleted team "${team.name}".`, true);
            await loadTeams();
          }
        });
        header.append(titleWrap, delTeamBtn);
        card.appendChild(header);

        const addChanForm = document.createElement("form");
        addChanForm.className = "channel-create-row";
        const chanInput = document.createElement("input");
        chanInput.type = "text";
        chanInput.placeholder = "New channel (e.g. ops, alerts)";
        chanInput.maxLength = 32;
        chanInput.required = true;
        const chanBtn = document.createElement("button");
        chanBtn.type = "submit";
        chanBtn.className = "nav-btn";
        chanBtn.textContent = "+ Add Channel";
        addChanForm.append(chanInput, chanBtn);
        addChanForm.addEventListener("submit", async (e) => {
          e.preventDefault();
          const name = chanInput.value.trim();
          if (!name) return;
          const r = await fetch(`/api/admin/teams/${team.id}/channels`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ name }),
          });
          const d = await r.json().catch(() => ({}));
          if (!r.ok || !d.ok) {
            setTeamNotice(d.error || "Could not create channel.", false);
            return;
          }
          chanInput.value = "";
          setTeamNotice(`Added #${d.channel.name} to ${team.name}.`, true);
          await loadTeams();
        });
        card.appendChild(addChanForm);

        (team.channels || []).forEach((ch) => {
          const cBox = document.createElement("div");
          cBox.className = "channel-admin-box";

          const cTop = document.createElement("div");
          cTop.className = "channel-admin-top";
          const cName = document.createElement("strong");
          cName.textContent = `#${ch.name}`;

          const delChBtn = document.createElement("button");
          delChBtn.type = "button";
          delChBtn.className = "nav-btn nav-btn-danger";
          delChBtn.textContent = "Delete Channel";
          delChBtn.addEventListener("click", async () => {
            const r = await fetch(`/api/admin/channels/${ch.id}`, {
              method: "DELETE",
              credentials: "same-origin",
            });
            if (r.ok) {
              setTeamNotice(`Deleted #${ch.name}.`, true);
              await loadTeams();
            }
          });
          cTop.append(cName, delChBtn);
          cBox.appendChild(cTop);

          const memberIds = new Set((ch.members || []).map((m) => m.id));
          const chips = document.createElement("div");
          chips.className = "attachment-chips";
          (ch.members || []).forEach((m) => {
            const chip = document.createElement("span");
            chip.className = "attachment-chip";
            const dot = document.createElement("span");
            dot.className = `status-dot${m.online ? " is-online" : ""}`;
            const label = document.createElement("span");
            label.textContent = m.username;
            const rm = document.createElement("button");
            rm.type = "button";
            rm.className = "attachment-chip-remove";
            rm.textContent = "\u00d7";
            rm.title = `Remove ${m.username}`;
            rm.addEventListener("click", async () => {
              const r = await fetch(`/api/admin/channels/${ch.id}/members/${m.id}`, {
                method: "DELETE",
                credentials: "same-origin",
              });
              if (r.ok) {
                setTeamNotice(`Removed ${m.username} from #${ch.name}.`, true);
                await loadTeams();
              }
            });
            chip.append(dot, label, rm);
            chips.appendChild(chip);
          });
          cBox.appendChild(chips);

          const available = approvedUsers.filter((u) => !memberIds.has(u.id));
          if (available.length > 0) {
            const addRow = document.createElement("form");
            addRow.className = "member-add-row";
            const sel = document.createElement("select");
            sel.className = "fmt-select";
            available.forEach((u) => {
              const opt = document.createElement("option");
              opt.value = String(u.id);
              opt.textContent = `${u.username} (${u.online ? "online" : "offline"})`;
              sel.appendChild(opt);
            });
            const addBtn = document.createElement("button");
            addBtn.type = "submit";
            addBtn.className = "nav-btn nav-btn-success";
            addBtn.textContent = "+ Add User";
            addRow.append(sel, addBtn);
            addRow.addEventListener("submit", async (e) => {
              e.preventDefault();
              const r = await fetch(`/api/admin/channels/${ch.id}/members`, {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                credentials: "same-origin",
                body: JSON.stringify({ user_id: Number(sel.value) }),
              });
              const d = await r.json().catch(() => ({}));
              if (r.ok && d.ok) {
                setTeamNotice(`Added ${d.username} to #${ch.name}.`, true);
                await loadTeams();
              } else {
                setTeamNotice(d.error || "Could not add user.", false);
              }
            });
            cBox.appendChild(addRow);
          }

          card.appendChild(cBox);
        });

        teamsContainer.appendChild(card);
      });
    } catch {
      // ignore
    }
  };

  if (createTeamForm) {
    createTeamForm.addEventListener("submit", async (e) => {
      e.preventDefault();
      setTeamNotice("");
      const name = (newTeamNameInput.value || "").trim();
      const description = (newTeamDescInput.value || "").trim();
      if (name.length < 2) {
        setTeamNotice("Team name must be at least 2 characters.", false);
        return;
      }
      const res = await fetch("/api/admin/teams", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify({ name, description }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        setTeamNotice(data.error || "Could not create team.", false);
        return;
      }
      newTeamNameInput.value = "";
      newTeamDescInput.value = "";
      setTeamNotice(`Created team "${name}" with default #general channel.`, true);
      await loadTeams();
    });
  }
  if (teamsRefreshBtn) teamsRefreshBtn.addEventListener("click", loadTeams);

  if (usersRefreshBtn) usersRefreshBtn.addEventListener("click", loadUsers);
  if (f2bRefreshBtn) f2bRefreshBtn.addEventListener("click", loadFail2Ban);
  if (f2bJailSelect) f2bJailSelect.addEventListener("change", loadFail2Ban);
  initBanGlobe({ reloadFn: loadFail2Ban, searchInput: f2bSearchInput });
  if (f2bFilterForm) {
    f2bFilterForm.addEventListener("submit", (e) => {
      e.preventDefault();
      loadFail2Ban();
    });
  }

  if (typeof BroadcastChannel !== "undefined") {
    const ch = new BroadcastChannel("zigvee-mail");
    ch.addEventListener("message", (ev) => {
      if (ev.data && ev.data.type === "refresh") loadMailUnread();
    });
  }

  await Promise.all([loadUsers(), loadTeams(), loadMailUnread(), loadFail2Ban()]);
}

async function initChatPage() {
  const shellEl = document.getElementById("chat-shell");
  const navUserEl = document.getElementById("nav-username");
  const meNameEl = document.getElementById("chat-me-name");
  const teamsListEl = document.getElementById("chat-teams-list");
  const usersListEl = document.getElementById("chat-users-list");
  const roomTitleEl = document.getElementById("chat-room-title");
  const roomSubEl = document.getElementById("chat-room-subtitle");
  const livePillEl = document.getElementById("chat-live-pill");
  const messagesEl = document.getElementById("chat-messages");
  const chatForm = document.getElementById("chat-form");
  const chatInput = document.getElementById("chat-input");
  const chatSendBtn = document.getElementById("chat-send-btn");
  const membersListEl = document.getElementById("chat-members-list");
  const membersCountEl = document.getElementById("chat-members-count");
  const mobileBackBtn = document.getElementById("chat-mobile-back");

  let me = null;
  let teams = [];
  let users = [];
  let presenceMap = new Map();
  let activeRoom = null; // {id, kind, title, subtitle, peerId?}
  let renderedMsgIds = new Set();
  let lastMsgId = 0;
  let currentMembers = [];
  let eventSource = null;

  const updatePresenceUI = (presenceUsers) => {
    (presenceUsers || []).forEach((u) => {
      presenceMap.set(u.id, Boolean(u.online));
    });
    users = users.map((u) => ({
      ...u,
      online: presenceMap.has(u.id) ? presenceMap.get(u.id) : u.online,
    }));
    currentMembers = currentMembers.map((m) => ({
      ...m,
      online: presenceMap.has(m.id) ? presenceMap.get(m.id) : m.online,
    }));
    renderUsersSidebar();
    renderMembersPane();
    if (activeRoom && activeRoom.kind === "dm" && activeRoom.peerId) {
      const online = Boolean(presenceMap.get(activeRoom.peerId));
      roomSubEl.textContent = online ? "Online" : "Offline";
    }
  };

  const renderTeamsSidebar = () => {
    teamsListEl.replaceChildren();
    if (!teams || teams.length === 0) {
      const p = document.createElement("p");
      p.className = "mail-empty";
      p.textContent = "No team channels assigned yet.";
      teamsListEl.appendChild(p);
      return;
    }

    teams.forEach((t) => {
      const group = document.createElement("div");
      group.className = "chat-team-group";

      const label = document.createElement("div");
      label.className = "chat-team-label";
      label.textContent = t.name;
      group.appendChild(label);

      (t.channels || []).forEach((ch) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "chat-room-btn";
        if (activeRoom && activeRoom.id === ch.id) btn.classList.add("is-active");

        const left = document.createElement("span");
        left.className = "chat-room-btn-left";
        left.textContent = `# ${ch.name}`;

        const cnt = document.createElement("span");
        cnt.className = "badge badge-muted";
        cnt.textContent = String(ch.member_count || 0);

        btn.append(left, cnt);
        btn.addEventListener("click", () => {
          selectRoom({
            id: ch.id,
            kind: "channel",
            title: `#${ch.name}`,
            subtitle: `${t.name} team`,
          });
        });
        group.appendChild(btn);
      });

      teamsListEl.appendChild(group);
    });
  };

  const renderUsersSidebar = () => {
    usersListEl.replaceChildren();
    const others = users.filter((u) => !me || u.id !== me.id);
    if (others.length === 0) {
      const p = document.createElement("p");
      p.className = "mail-empty";
      p.textContent = "No other approved users yet.";
      usersListEl.appendChild(p);
      return;
    }

    others.forEach((u) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "chat-room-btn";
      if (activeRoom && activeRoom.kind === "dm" && activeRoom.peerId === u.id) {
        btn.classList.add("is-active");
      }

      const left = document.createElement("span");
      left.className = "chat-room-btn-left";
      const dot = document.createElement("span");
      dot.className = `status-dot${u.online ? " is-online" : ""}`;
      dot.title = u.online ? "Online" : "Offline";
      const name = document.createElement("span");
      name.textContent = u.username;
      left.append(dot, name);

      const statusTxt = document.createElement("span");
      statusTxt.className = "chat-member-status-text";
      statusTxt.textContent = u.online ? "online" : "offline";

      btn.append(left, statusTxt);
      btn.addEventListener("click", async () => {
        const res = await fetch("/api/chat/dm", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ user_id: u.id }),
        });
        const data = await res.json().catch(() => ({}));
        if (res.ok && data.ok) {
          selectRoom({
            id: data.channel.id,
            kind: "dm",
            peerId: u.id,
            title: u.username,
            subtitle: u.online ? "Online" : "Offline",
          });
        }
      });
      usersListEl.appendChild(btn);
    });
  };

  const renderMembersPane = () => {
    membersListEl.replaceChildren();
    membersCountEl.textContent = String(currentMembers.length);
    if (currentMembers.length === 0) {
      const p = document.createElement("p");
      p.className = "mail-empty";
      p.textContent = "No members to display.";
      membersListEl.appendChild(p);
      return;
    }

    currentMembers.forEach((m) => {
      const row = document.createElement("div");
      row.className = "chat-member-row";

      const left = document.createElement("span");
      left.className = "chat-room-btn-left";
      const dot = document.createElement("span");
      dot.className = `status-dot${m.online ? " is-online" : ""}`;
      const nm = document.createElement("span");
      nm.textContent = m.username;
      left.append(dot, nm);

      const st = document.createElement("span");
      st.className = "chat-member-status-text";
      st.textContent = m.online ? "online" : "offline";

      row.append(left, st);
      membersListEl.appendChild(row);
    });
  };

  const appendMessage = (m, autoScroll = true) => {
    if (renderedMsgIds.has(m.id)) return;
    if (renderedMsgIds.size === 0) {
      messagesEl.replaceChildren();
    }
    renderedMsgIds.add(m.id);
    if (m.id > lastMsgId) lastMsgId = m.id;

    const card = document.createElement("div");
    card.className = "chat-msg";
    if (me && m.user_id === me.id) card.classList.add("is-mine");

    const avatar = document.createElement("div");
    avatar.className = "chat-avatar";
    avatar.textContent = (m.username || "?").slice(0, 1);

    const bodyWrap = document.createElement("div");
    bodyWrap.className = "chat-msg-body";

    const meta = document.createElement("div");
    meta.className = "chat-msg-meta";
    const sender = document.createElement("strong");
    sender.textContent = m.username;
    const ts = document.createElement("span");
    ts.className = "chat-msg-time";
    ts.textContent = `${m.created_at} UTC`;
    meta.append(sender, ts);

    const text = document.createElement("p");
    text.className = "chat-msg-text";
    text.textContent = m.body;

    bodyWrap.append(meta, text);
    card.append(avatar, bodyWrap);
    messagesEl.appendChild(card);

    if (autoScroll) {
      messagesEl.scrollTop = messagesEl.scrollHeight;
    }
  };

  const connectStream = () => {
    if (eventSource) {
      eventSource.close();
      eventSource = null;
    }
    const qs = new URLSearchParams();
    if (activeRoom) {
      qs.set("channel_id", String(activeRoom.id));
      qs.set("after_id", String(lastMsgId));
    }
    eventSource = new EventSource(`/api/chat/stream?${qs.toString()}`);
    eventSource.onopen = () => {
      if (livePillEl) livePillEl.hidden = false;
    };
    eventSource.addEventListener("message", (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (activeRoom && msg.channel_id === activeRoom.id) {
          appendMessage(msg, true);
        }
      } catch {
        // ignore
      }
    });
    eventSource.addEventListener("presence", (ev) => {
      try {
        const payload = JSON.parse(ev.data);
        updatePresenceUI(payload.users || []);
      } catch {
        // ignore
      }
    });
    eventSource.onerror = () => {
      if (livePillEl) livePillEl.hidden = true;
    };
  };

  const selectRoom = async (room) => {
    activeRoom = room;
    renderedMsgIds = new Set();
    lastMsgId = 0;
    shellEl.classList.add("is-in-room");
    roomTitleEl.textContent = room.title;
    roomSubEl.textContent = room.subtitle || "";
    chatForm.hidden = false;
    renderTeamsSidebar();
    renderUsersSidebar();

    messagesEl.replaceChildren();
    const loading = document.createElement("p");
    loading.className = "mail-empty";
    loading.textContent = "Loading messages...";
    messagesEl.appendChild(loading);

    try {
      const res = await fetch(`/api/chat/messages?channel_id=${room.id}&after_id=0`, {
        credentials: "same-origin",
      });
      if (!res.ok) {
        messagesEl.replaceChildren();
        const err = document.createElement("p");
        err.className = "mail-empty";
        err.textContent = "You do not have access to this channel.";
        messagesEl.appendChild(err);
        chatForm.hidden = true;
        return;
      }
      const data = await res.json();
      currentMembers = data.members || [];
      renderMembersPane();

      messagesEl.replaceChildren();
      if (!data.messages || data.messages.length === 0) {
        const empty = document.createElement("p");
        empty.className = "mail-empty";
        empty.textContent = `No messages in ${room.title} yet. Say hello!`;
        messagesEl.appendChild(empty);
      } else {
        data.messages.forEach((m) => appendMessage(m, false));
        messagesEl.scrollTop = messagesEl.scrollHeight;
      }
      connectStream();
      chatInput.focus();
    } catch {
      messagesEl.replaceChildren();
    }
  };

  const sendCurrentMessage = async () => {
    if (!activeRoom) return;
    const body = (chatInput.value || "").trim();
    if (!body) return;

    chatSendBtn.disabled = true;
    try {
      const res = await fetch("/api/chat/messages", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify({ channel_id: activeRoom.id, body }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data.ok && data.message) {
        chatInput.value = "";
        appendMessage(data.message, true);
      }
    } finally {
      chatSendBtn.disabled = false;
      chatInput.focus();
    }
  };

  chatForm.addEventListener("submit", (e) => {
    e.preventDefault();
    sendCurrentMessage();
  });

  chatInput.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      sendCurrentMessage();
    }
  });

  if (mobileBackBtn) {
    mobileBackBtn.addEventListener("click", () => {
      shellEl.classList.remove("is-in-room");
    });
  }

  window.addEventListener("beforeunload", () => {
    if (eventSource) eventSource.close();
  });

  // Initial bootstrap
  try {
    const res = await fetch("/api/chat/bootstrap", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const data = await res.json();
    me = data.me;
    teams = data.teams || [];
    users = data.users || [];
    users.forEach((u) => presenceMap.set(u.id, Boolean(u.online)));

    if (navUserEl) navUserEl.textContent = me.username;
    if (meNameEl) meNameEl.textContent = me.username;
    renderTeamsSidebar();
    renderUsersSidebar();

    // Auto-open first assigned team channel if available
    const firstTeam = teams.find((t) => t.channels && t.channels.length > 0);
    if (firstTeam) {
      const ch = firstTeam.channels[0];
      await selectRoom({
        id: ch.id,
        kind: "channel",
        title: `#${ch.name}`,
        subtitle: `${firstTeam.name} team`,
      });
    } else {
      connectStream();
    }
  } catch {
    window.location.href = "/portal.html";
  }
}

async function initSecurityPage() {
  const navUserEl = document.getElementById("nav-username");
  const tbody = document.getElementById("f2b-events-body");
  const jailPillsEl = document.getElementById("f2b-jail-pills");
  const topIpsEl = document.getElementById("f2b-top-ips");
  const filterForm = document.getElementById("f2b-filter-form");
  const jailSelect = document.getElementById("f2b-jail-filter");
  const searchInput = document.getElementById("f2b-search-input");
  const refreshBtn = document.getElementById("f2b-refresh");

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await res.json();
    if (!me.is_admin) {
      window.location.href = "/users/home.html";
      return;
    }
    if (navUserEl) navUserEl.textContent = me.email || me.username;
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const loadLogs = async () => {
    const qs = new URLSearchParams();
    if (jailSelect && jailSelect.value) qs.set("jail", jailSelect.value);
    if (searchInput && searchInput.value.trim()) qs.set("q", searchInput.value.trim());

    try {
      const res = await fetch(`/api/security/fail2ban?${qs.toString()}`, {
        credentials: "same-origin",
      });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      if (!res.ok) return;
      const data = await res.json();
      renderFail2BanUI({
        data,
        jailPillsEl,
        topIpsEl,
        tbody,
        jailSelect,
        searchInput,
        reloadFn: loadLogs,
      });
    } catch {
      // ignore
    }
  };

  if (filterForm) {
    filterForm.addEventListener("submit", (e) => {
      e.preventDefault();
      loadLogs();
    });
  }
  if (jailSelect) jailSelect.addEventListener("change", loadLogs);
  if (refreshBtn) refreshBtn.addEventListener("click", loadLogs);
  initBanGlobe({ reloadFn: loadLogs, searchInput });

  const params = new URLSearchParams(window.location.search);
  const isGlobePopout = params.get("popout") === "globe";
  if (isGlobePopout) {
    banGlobeState.isPopoutWindow = true;
    document.body.classList.add("is-globe-popout");
  }

  await loadLogs();
  if (isGlobePopout) {
    openBanGlobeModal({ reloadFn: loadLogs });
  }
}

async function initWebmail() {
  const params = new URLSearchParams(window.location.search);
  const popoutMode = params.get("popout"); // "read" | "compose" | null
  const isPopout = popoutMode === "read" || popoutMode === "compose";

  if (isPopout) {
    document.body.classList.add("is-popout");
  }

  const channel =
    typeof BroadcastChannel !== "undefined" ? new BroadcastChannel("zigvee-mail") : null;
  const notifySync = () => {
    if (channel) channel.postMessage({ type: "refresh" });
  };

  const shellEl = document.getElementById("mail-shell");
  const navUserEl = document.getElementById("nav-username");
  const welcomeEl = document.getElementById("welcome-username");
  const listEl = document.getElementById("mail-list");
  const viewerEl = document.getElementById("mail-viewer");
  const folderTitleEl = document.getElementById("folder-title");
  const folderBtns = document.querySelectorAll(".folder-btn");
  const customFoldersListEl = document.getElementById("custom-folders-list");
  const newMailFolderBtn = document.getElementById("new-mail-folder-btn");
  const refreshBtn = document.getElementById("mail-refresh");
  const emptyTrashBtn = document.getElementById("empty-trash-btn");
  const searchForm = document.getElementById("mail-search-form");
  const searchInput = document.getElementById("mail-search-input");
  const searchClearBtn = document.getElementById("mail-search-clear");
  const mobileBackBtn = document.getElementById("mobile-back-btn");

  const composeOpenBtn = document.getElementById("compose-open");
  const composePopoutNewBtn = document.getElementById("compose-popout-new");
  const composePopoutBtn = document.getElementById("compose-popout-btn");
  const composeCancelBtn = document.getElementById("compose-cancel");
  const composeForm = document.getElementById("compose-form");
  const composeTitle = document.getElementById("compose-title");
  const composeEditor = document.getElementById("compose-editor");
  const composeToolbar = document.getElementById("compose-toolbar");
  const fmtBlock = document.getElementById("fmt-block");
  const fmtSize = document.getElementById("fmt-size");
  const fmtForecolor = document.getElementById("fmt-forecolor");
  const fmtHilitecolor = document.getElementById("fmt-hilitecolor");
  const composeFilesInput = document.getElementById("compose-files");
  const composeAttachBtn = document.getElementById("compose-attach-btn");
  const composeDropzone = document.getElementById("compose-dropzone");
  const composeAttachSummary = document.getElementById("compose-attach-summary");
  const composeAttachmentsEl = document.getElementById("compose-attachments-list");
  const composeStatus = document.getElementById("compose-status");
  const composeSubmit = document.getElementById("compose-submit");
  const composeSaveDraftBtn = document.getElementById("compose-save-draft");

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await res.json();
    const label = me.email || me.username;
    if (navUserEl) navUserEl.textContent = label;
    if (welcomeEl) welcomeEl.textContent = label;
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const FOLDER_LABELS = {
    inbox: "Inbox",
    starred: "Starred",
    sent: "Sent",
    drafts: "Drafts",
    archive: "Archive",
    junk: "Junk",
    trash: "Trash",
  };

  let currentFolder = "inbox";
  let currentQuery = "";
  let selectedId = null;
  let activeDraftId = null;
  let pendingFiles = [];
  let savedDraftAttachments = [];
  let customFolders = [];

  const getFolderLabel = (folderKey) => {
    if (FOLDER_LABELS[folderKey]) return FOLDER_LABELS[folderKey];
    const found = customFolders.find((f) => f.key === folderKey);
    return found ? found.name : folderKey;
  };

  const renderCustomFolders = (folders) => {
    if (Array.isArray(folders)) customFolders = folders;
    if (!customFoldersListEl || isPopout) return;
    customFoldersListEl.replaceChildren();
    customFolders.forEach((f) => {
      const row = document.createElement("div");
      row.className = "custom-folder-row";

      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "folder-btn";
      btn.dataset.folder = f.key;
      if (currentFolder === f.key) btn.classList.add("is-active");

      const nameSpan = document.createElement("span");
      nameSpan.className = "custom-folder-name";
      nameSpan.textContent = f.name;
      nameSpan.title = f.name;

      const badge = document.createElement("span");
      badge.className = f.unread > 0 ? "badge" : "badge badge-muted";
      badge.textContent = String(f.unread > 0 ? f.unread : f.total || 0);
      badge.hidden = (f.total || 0) <= 0;

      btn.append(nameSpan, badge);
      btn.addEventListener("click", () => {
        selectedId = null;
        shellEl.classList.remove("is-reading");
        showViewer();
        renderViewerEmpty("Select a message to read.");
        loadFolder(f.key);
      });

      const actWrap = document.createElement("div");
      actWrap.className = "custom-folder-actions";

      const renBtn = document.createElement("button");
      renBtn.type = "button";
      renBtn.className = "folder-icon-btn";
      renBtn.title = `Rename ${f.name}`;
      renBtn.setAttribute("aria-label", `Rename ${f.name}`);
      renBtn.textContent = "\u270e";
      renBtn.addEventListener("click", async (ev) => {
        ev.stopPropagation();
        const nextName = window.prompt("Rename folder:", f.name);
        if (!nextName || !nextName.trim() || nextName.trim() === f.name) return;
        const r = await fetch(`/api/emails/folders/${f.id}`, {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ name: nextName.trim() }),
        });
        if (r.ok) {
          const d = await r.json();
          const wasActive = currentFolder === f.key;
          renderCustomFolders(d.folders || []);
          notifySync();
          if (wasActive && d.folder && d.folder.key) {
            await loadFolder(d.folder.key);
          }
        } else {
          const err = await r.json().catch(() => ({}));
          window.alert(err.error || "Could not rename folder.");
        }
      });

      const delBtn = document.createElement("button");
      delBtn.type = "button";
      delBtn.className = "folder-icon-btn";
      delBtn.title = `Delete ${f.name}`;
      delBtn.setAttribute("aria-label", `Delete ${f.name}`);
      delBtn.textContent = "\u00d7";
      delBtn.addEventListener("click", async (ev) => {
        ev.stopPropagation();
        if (!window.confirm(`Delete folder "${f.name}"? Messages inside will be moved to Trash.`)) return;
        const r = await fetch(`/api/emails/folders/${f.id}`, {
          method: "DELETE",
          credentials: "same-origin",
        });
        if (r.ok) {
          const d = await r.json();
          renderCustomFolders(d.folders || []);
          updateBadges(d.counts);
          notifySync();
          if (currentFolder === f.key) {
            selectedId = null;
            renderViewerEmpty("Folder deleted.");
            await loadFolder("inbox");
          }
        }
      });

      actWrap.append(renBtn, delBtn);
      row.append(btn, actWrap);
      customFoldersListEl.appendChild(row);
    });
  };

  if (isPopout && composePopoutBtn) {
    composePopoutBtn.hidden = true;
  }

  const openPopoutRead = (id) => {
    const url = `/users/mail.html?popout=read&id=${encodeURIComponent(String(id))}`;
    const win = window.open(url, `zigvee_read_${id}`, "width=840,height=700,resizable=yes,scrollbars=yes");
    if (win) win.focus();
  };

  const openPopoutCompose = (prefill = {}) => {
    const qs = new URLSearchParams({ popout: "compose" });
    if (prefill.draftId) qs.set("draft_id", String(prefill.draftId));
    if (prefill.to) qs.set("to", prefill.to);
    if (prefill.cc) qs.set("cc", prefill.cc);
    if (prefill.subject) qs.set("subject", prefill.subject);
    if (prefill.body || prefill.bodyHtml) {
      const key = `zigvee_compose_${Date.now()}_${Math.random().toString(36).slice(2)}`;
      try {
        sessionStorage.setItem(key, JSON.stringify(prefill));
        qs.set("payload_key", key);
      } catch {
        // ignore storage errors
      }
    }
    const name = `zigvee_compose_${Date.now()}`;
    const win = window.open(
      `/users/mail.html?${qs.toString()}`,
      name,
      "width=780,height=680,resizable=yes,scrollbars=yes"
    );
    if (win) win.focus();
    return Boolean(win);
  };

  const updateBadges = (counts) => {
    if (!counts || isPopout) return;
    const map = {
      "badge-inbox": counts.inbox_unread || 0,
      "badge-starred": counts.starred || 0,
      "badge-sent": counts.sent || 0,
      "badge-drafts": counts.drafts || 0,
      "badge-trash": counts.trash || 0,
    };
    Object.entries(map).forEach(([id, val]) => {
      const el = document.getElementById(id);
      if (!el) return;
      el.textContent = String(val);
      el.hidden = val <= 0;
    });
  };

  const setComposeStatus = (msg, isSuccess = false) => {
    composeStatus.textContent = msg;
    composeStatus.classList.toggle("is-success", isSuccess);
    composeStatus.hidden = !msg;
  };

  const renderComposeAttachments = () => {
    composeAttachmentsEl.replaceChildren();
    const total = savedDraftAttachments.length + pendingFiles.length;
    composeAttachmentsEl.hidden = total === 0;

    if (composeAttachSummary) {
      if (total === 0) {
        composeAttachSummary.textContent = "Click Attach Files or drop files here (up to 25 MB)";
      } else {
        const totalBytes =
          savedDraftAttachments.reduce((acc, a) => acc + (Number(a.size_bytes) || 0), 0) +
          pendingFiles.reduce((acc, f) => acc + (Number(f.size) || 0), 0);
        composeAttachSummary.textContent = `${total} file${total === 1 ? "" : "s"} attached (${formatBytes(totalBytes)})`;
      }
    }

    savedDraftAttachments.forEach((att) => {
      const chip = document.createElement("span");
      chip.className = "attachment-chip";

      const link = document.createElement("a");
      link.href = att.url;
      link.textContent = att.filename;
      link.style.color = "inherit";
      link.style.textDecoration = "none";

      const sz = document.createElement("span");
      sz.className = "attachment-chip-size";
      sz.textContent = `(${formatBytes(att.size_bytes)})`;

      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "attachment-chip-remove";
      rm.textContent = "\u00d7";
      rm.setAttribute("aria-label", `Remove ${att.filename}`);
      rm.addEventListener("click", async () => {
        const res = await fetch(`/api/attachments/${att.id}`, {
          method: "DELETE",
          credentials: "same-origin",
        });
        if (res.ok) {
          savedDraftAttachments = savedDraftAttachments.filter((a) => a.id !== att.id);
          renderComposeAttachments();
        }
      });

      chip.append(link, sz, rm);
      composeAttachmentsEl.appendChild(chip);
    });

    pendingFiles.forEach((file, idx) => {
      const chip = document.createElement("span");
      chip.className = "attachment-chip";

      const name = document.createElement("span");
      name.textContent = file.name;

      const sz = document.createElement("span");
      sz.className = "attachment-chip-size";
      sz.textContent = `(${formatBytes(file.size)})`;

      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "attachment-chip-remove";
      rm.textContent = "\u00d7";
      rm.setAttribute("aria-label", `Remove ${file.name}`);
      rm.addEventListener("click", () => {
        pendingFiles.splice(idx, 1);
        renderComposeAttachments();
      });

      chip.append(name, sz, rm);
      composeAttachmentsEl.appendChild(chip);
    });
  };

  const addFiles = (fileList) => {
    if (!fileList || fileList.length === 0) return;
    pendingFiles.push(...Array.from(fileList));
    renderComposeAttachments();
  };

  if (composeAttachBtn && composeFilesInput) {
    composeAttachBtn.addEventListener("click", () => composeFilesInput.click());
  }

  if (composeFilesInput) {
    composeFilesInput.addEventListener("change", () => {
      addFiles(composeFilesInput.files);
      composeFilesInput.value = "";
    });
  }

  if (composeDropzone) {
    ["dragenter", "dragover"].forEach((evt) => {
      composeDropzone.addEventListener(evt, (e) => {
        e.preventDefault();
        e.stopPropagation();
        composeDropzone.classList.add("is-dragover");
      });
    });
    ["dragleave", "drop"].forEach((evt) => {
      composeDropzone.addEventListener(evt, (e) => {
        e.preventDefault();
        e.stopPropagation();
        composeDropzone.classList.remove("is-dragover");
      });
    });
    composeDropzone.addEventListener("drop", (e) => {
      if (e.dataTransfer && e.dataTransfer.files) {
        addFiles(e.dataTransfer.files);
      }
    });
  }

  const setEditorContent = (plainText, htmlContent) => {
    if (!composeEditor) {
      composeForm.body.value = plainText || "";
      return;
    }
    if (htmlContent) {
      composeEditor.innerHTML = htmlContent;
    } else if (plainText) {
      composeEditor.textContent = plainText;
    } else {
      composeEditor.innerHTML = "";
    }
    composeForm.body.value = composeEditor.innerText || "";
  };

  const getEditorPlain = () =>
    composeEditor ? (composeEditor.innerText || "").replace(/\r\n/g, "\n") : composeForm.body.value;

  const getEditorHtml = () => {
    if (!composeEditor) return "";
    const raw = composeEditor.innerHTML.trim();
    if (!raw || raw === "<br>" || raw === "<div><br></div>") return "";
    return raw;
  };

  const updateToolbarState = () => {
    if (!composeToolbar) return;
    composeToolbar.querySelectorAll(".fmt-btn[data-cmd]").forEach((btn) => {
      const cmd = btn.dataset.cmd;
      if (["bold", "italic", "underline", "strikeThrough", "insertUnorderedList", "insertOrderedList", "justifyLeft", "justifyCenter", "justifyRight"].includes(cmd)) {
        try {
          btn.classList.toggle("is-active", document.queryCommandState(cmd));
        } catch {
          // ignore
        }
      }
    });
  };

  if (composeToolbar && composeEditor) {
    composeToolbar.querySelectorAll(".fmt-btn[data-cmd]").forEach((btn) => {
      btn.addEventListener("mousedown", (ev) => ev.preventDefault());
      btn.addEventListener("click", () => {
        const cmd = btn.dataset.cmd;
        composeEditor.focus();
        if (cmd === "createLink") {
          const url = window.prompt("Enter link URL (https://... or mailto:...):", "https://");
          if (url && /^(https?:\/\/|mailto:)/i.test(url.trim())) {
            document.execCommand("createLink", false, url.trim());
          }
        } else {
          document.execCommand(cmd, false, null);
        }
        updateToolbarState();
      });
    });

    if (fmtBlock) {
      fmtBlock.addEventListener("change", () => {
        composeEditor.focus();
        document.execCommand("formatBlock", false, `<${fmtBlock.value}>`);
        updateToolbarState();
      });
    }
    if (fmtSize) {
      fmtSize.addEventListener("change", () => {
        if (!fmtSize.value) return;
        composeEditor.focus();
        document.execCommand("fontSize", false, fmtSize.value);
        fmtSize.value = "";
        updateToolbarState();
      });
    }
    if (fmtForecolor) {
      fmtForecolor.addEventListener("input", () => {
        composeEditor.focus();
        document.execCommand("foreColor", false, fmtForecolor.value);
      });
    }
    if (fmtHilitecolor) {
      fmtHilitecolor.addEventListener("input", () => {
        composeEditor.focus();
        if (!document.execCommand("hiliteColor", false, fmtHilitecolor.value)) {
          document.execCommand("backColor", false, fmtHilitecolor.value);
        }
      });
    }

    composeEditor.addEventListener("keyup", updateToolbarState);
    composeEditor.addEventListener("mouseup", updateToolbarState);
  }

  const showViewer = () => {
    composeForm.hidden = true;
    viewerEl.hidden = false;
  };

  const showCompose = (prefill = {}) => {
    viewerEl.hidden = true;
    composeForm.hidden = false;
    shellEl.classList.add("is-reading");
    activeDraftId = prefill.draftId || null;
    savedDraftAttachments = Array.isArray(prefill.attachments) ? [...prefill.attachments] : [];
    pendingFiles = [];
    if (composeFilesInput) composeFilesInput.value = "";
    renderComposeAttachments();

    composeTitle.textContent = activeDraftId ? "Edit Draft" : "New Message";
    if (isPopout) {
      document.title = `${composeTitle.textContent} — zigvee.com`;
    }
    composeForm.to.value = prefill.to || "";
    composeForm.cc.value = prefill.cc || "";
    composeForm.subject.value = prefill.subject || "";
    setEditorContent(prefill.body || "", prefill.bodyHtml || "");
    setComposeStatus("");
    if (composeForm.to.value) {
      (composeEditor || composeForm.subject).focus();
    } else {
      composeForm.to.focus();
    }
  };

  const renderViewerEmpty = (text) => {
    viewerEl.replaceChildren();
    const p = document.createElement("p");
    p.className = "mail-empty";
    p.textContent = text;
    viewerEl.appendChild(p);
  };

  const extractAddress = (raw) => {
    const match = (raw || "").match(/<([^>]+)>/);
    return match ? match[1].trim() : (raw || "").trim();
  };

  const toggleStar = async (id, nextStarred) => {
    const res = await fetch(`/api/emails/${id}`, {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      credentials: "same-origin",
      body: JSON.stringify({ is_starred: nextStarred }),
    });
    if (res.ok) {
      const data = await res.json();
      updateBadges(data.counts);
      notifySync();
      if (!isPopout) {
        await loadFolder(currentFolder, true);
      }
    }
  };

  const openMessage = async (id) => {
    selectedId = id;
    shellEl.classList.add("is-reading");
    showViewer();
    renderViewerEmpty("Loading message...");

    if (!isPopout) {
      listEl.querySelectorAll(".mail-item").forEach((el) => {
        const match = Number(el.dataset.id) === id;
        el.classList.toggle("is-selected", match);
        if (match) el.classList.remove("is-unread");
      });
    }

    try {
      const res = await fetch(`/api/emails/${id}`, { credentials: "same-origin" });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      if (!res.ok) {
        renderViewerEmpty("Could not load this message.");
        return;
      }
      const data = await res.json();
      const m = data.email;

      if (m.folder === "drafts") {
        showCompose({
          draftId: m.id,
          to: m.recipient,
          cc: m.cc,
          subject: m.subject === "(no subject)" ? "" : m.subject,
          body: m.body_text,
          bodyHtml: m.body_html || "",
          attachments: m.attachments || [],
        });
        return;
      }

      if (isPopout) {
        document.title = `${m.subject} — zigvee.com`;
      }

      viewerEl.replaceChildren();

      const header = document.createElement("div");
      header.className = "mail-detail-header";

      const subj = document.createElement("h2");
      subj.className = "mail-detail-subject";
      subj.textContent = m.subject;
      header.appendChild(subj);

      const meta = document.createElement("div");
      meta.className = "mail-detail-meta";

      const fromLine = document.createElement("div");
      fromLine.textContent = `From: ${m.sender}`;
      const toLine = document.createElement("div");
      toLine.textContent = `To: ${m.recipient}`;
      meta.append(fromLine, toLine);

      if (m.cc) {
        const ccLine = document.createElement("div");
        ccLine.textContent = `CC: ${m.cc}`;
        meta.appendChild(ccLine);
      }

      const dateLine = document.createElement("div");
      dateLine.textContent = `Date: ${m.created_at} UTC`;
      meta.appendChild(dateLine);
      header.appendChild(meta);

      const actions = document.createElement("div");
      actions.className = "mail-detail-actions";

      if (!isPopout) {
        const popBtn = document.createElement("button");
        popBtn.type = "button";
        popBtn.className = "nav-btn";
        popBtn.textContent = "Pop Out \u2197";
        popBtn.addEventListener("click", () => openPopoutRead(m.id));
        actions.appendChild(popBtn);
      }

      if (m.folder !== "trash") {
        const replyBtn = document.createElement("button");
        replyBtn.type = "button";
        replyBtn.className = "nav-btn";
        replyBtn.textContent = "Reply";
        replyBtn.addEventListener("click", () => {
          const replySubj = m.subject.toLowerCase().startsWith("re:")
            ? m.subject
            : `Re: ${m.subject}`;
          showCompose({
            to: extractAddress(m.sender),
            subject: replySubj,
            body: `\n\n--- On ${m.created_at} UTC, ${m.sender} wrote ---\n${m.body_text}`,
          });
        });
        actions.appendChild(replyBtn);

        const fwdBtn = document.createElement("button");
        fwdBtn.type = "button";
        fwdBtn.className = "nav-btn";
        fwdBtn.textContent = "Forward";
        fwdBtn.addEventListener("click", () => {
          const fwdSubj = m.subject.toLowerCase().startsWith("fwd:")
            ? m.subject
            : `Fwd: ${m.subject}`;
          showCompose({
            to: "",
            subject: fwdSubj,
            body: `\n\n--- Forwarded Message ---\nFrom: ${m.sender}\nTo: ${m.recipient}\nSubject: ${m.subject}\n\n${m.body_text}`,
          });
        });
        actions.appendChild(fwdBtn);

        const starAction = document.createElement("button");
        starAction.type = "button";
        starAction.className = "nav-btn";
        starAction.textContent = m.is_starred ? "Unstar" : "Star";
        starAction.addEventListener("click", async () => {
          await toggleStar(m.id, !m.is_starred);
          await openMessage(m.id);
        });
        actions.appendChild(starAction);

        if (m.folder === "inbox") {
          const unreadBtn = document.createElement("button");
          unreadBtn.type = "button";
          unreadBtn.className = "nav-btn";
          unreadBtn.textContent = "Mark Unread";
          unreadBtn.addEventListener("click", async () => {
            const r = await fetch(`/api/emails/${m.id}`, {
              method: "PATCH",
              headers: { "Content-Type": "application/json" },
              credentials: "same-origin",
              body: JSON.stringify({ is_read: false }),
            });
            if (r.ok) {
              const d = await r.json();
              updateBadges(d.counts);
              notifySync();
              if (!isPopout) await loadFolder(currentFolder, true);
            }
          });
          actions.appendChild(unreadBtn);
        }
      } else {
        const restoreBtn = document.createElement("button");
        restoreBtn.type = "button";
        restoreBtn.className = "nav-btn";
        restoreBtn.textContent = "Restore";
        restoreBtn.addEventListener("click", async () => {
          const r = await fetch(`/api/emails/${m.id}`, {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ action: "restore" }),
          });
          if (r.ok) {
            selectedId = null;
            notifySync();
            if (isPopout) {
              window.close();
            } else {
              shellEl.classList.remove("is-reading");
              renderViewerEmpty("Message restored.");
              await loadFolder(currentFolder);
            }
          }
        });
        actions.appendChild(restoreBtn);
      }

      const moveSelect = document.createElement("select");
      moveSelect.className = "mail-move-select";
      moveSelect.setAttribute("aria-label", "Move message to folder");
      const defaultOpt = document.createElement("option");
      defaultOpt.value = "";
      defaultOpt.textContent = "Move to\u2026";
      moveSelect.appendChild(defaultOpt);
      const moveTargets = [
        { key: "inbox", name: "Inbox" },
        { key: "sent", name: "Sent" },
        { key: "drafts", name: "Drafts" },
        { key: "archive", name: "Archive" },
        { key: "junk", name: "Junk" },
        { key: "trash", name: "Trash" },
        ...customFolders.map((f) => ({ key: f.key, name: f.name })),
      ];
      moveTargets.forEach((t) => {
        if (t.key === m.folder) return;
        const opt = document.createElement("option");
        opt.value = t.key;
        opt.textContent = t.name;
        moveSelect.appendChild(opt);
      });
      moveSelect.addEventListener("change", async () => {
        const dest = moveSelect.value;
        if (!dest) return;
        const r = await fetch(`/api/emails/${m.id}`, {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ folder: dest }),
        });
        if (r.ok) {
          selectedId = null;
          notifySync();
          if (isPopout) {
            window.close();
          } else {
            shellEl.classList.remove("is-reading");
            renderViewerEmpty(`Moved to ${getFolderLabel(dest)}.`);
            await loadFolder(currentFolder);
          }
        } else {
          moveSelect.value = "";
        }
      });
      actions.appendChild(moveSelect);

      const delBtn = document.createElement("button");
      delBtn.type = "button";
      delBtn.className = "nav-btn nav-btn-danger";
      delBtn.textContent = m.folder === "trash" ? "Delete Forever" : "Move to Trash";
      delBtn.addEventListener("click", async () => {
        const delRes = await fetch(`/api/emails/${m.id}`, {
          method: "DELETE",
          credentials: "same-origin",
        });
        if (delRes.ok) {
          selectedId = null;
          notifySync();
          if (isPopout) {
            window.close();
          } else {
            shellEl.classList.remove("is-reading");
            renderViewerEmpty(
              m.folder === "trash" ? "Message permanently deleted." : "Moved to Trash."
            );
            await loadFolder(currentFolder);
          }
        }
      });
      actions.appendChild(delBtn);

      let showingHtml = Boolean(m.body_html);
      const bodyContainer = document.createElement("div");

      const renderBody = () => {
        bodyContainer.replaceChildren();
        if (showingHtml && m.body_html) {
          const iframe = document.createElement("iframe");
          iframe.className = "mail-html-frame";
          iframe.setAttribute("sandbox", "allow-popups allow-popups-to-escape-sandbox");
          iframe.setAttribute("title", "HTML email content");
          const baseTag = '<base target="_blank">';
          const rawHtml = String(m.body_html);
          iframe.srcdoc = /<head[^>]*>/i.test(rawHtml)
            ? rawHtml.replace(/<head[^>]*>/i, (tag) => `${tag}${baseTag}`)
            : `${baseTag}${rawHtml}`;
          bodyContainer.appendChild(iframe);
        } else {
          const pre = document.createElement("pre");
          pre.className = "mail-detail-body";
          pre.textContent = m.body_text || "(empty message)";
          bodyContainer.appendChild(pre);
        }
      };

      if (m.body_html) {
        const toggleViewBtn = document.createElement("button");
        toggleViewBtn.type = "button";
        toggleViewBtn.className = "nav-btn";
        toggleViewBtn.textContent = showingHtml ? "View Plain Text" : "View HTML";
        toggleViewBtn.addEventListener("click", () => {
          showingHtml = !showingHtml;
          toggleViewBtn.textContent = showingHtml ? "View Plain Text" : "View HTML";
          renderBody();
        });
        actions.appendChild(toggleViewBtn);
      }

      if (isPopout) {
        const closeWinBtn = document.createElement("button");
        closeWinBtn.type = "button";
        closeWinBtn.className = "nav-btn";
        closeWinBtn.textContent = "Close Window";
        closeWinBtn.addEventListener("click", () => window.close());
        actions.appendChild(closeWinBtn);
      }

      header.appendChild(actions);
      renderBody();
      viewerEl.append(header, bodyContainer);

      if (Array.isArray(m.attachments) && m.attachments.length > 0) {
        const attBox = document.createElement("div");
        attBox.className = "mail-attachments";

        const title = document.createElement("h3");
        title.className = "mail-attachments-title";
        title.textContent = `Attachments (${m.attachments.length})`;
        attBox.appendChild(title);

        const chips = document.createElement("div");
        chips.className = "attachment-chips";

        m.attachments.forEach((att) => {
          const a = document.createElement("a");
          a.className = "attachment-chip";
          a.href = att.url;
          a.download = att.filename;

          const nameSpan = document.createElement("span");
          nameSpan.textContent = `\ud83d\udcce ${att.filename}`;
          const sizeSpan = document.createElement("span");
          sizeSpan.className = "attachment-chip-size";
          sizeSpan.textContent = `(${formatBytes(att.size_bytes)})`;

          a.append(nameSpan, sizeSpan);
          chips.appendChild(a);
          if (String(att.filename || "").toLowerCase().endsWith(".ics") || String(att.content_type || "").toLowerCase().includes("text/calendar")) {
            const calBtn = document.createElement("button");
            calBtn.type = "button";
            calBtn.className = "nav-btn";
            calBtn.textContent = "+ Add to Calendar";
            calBtn.addEventListener("click", async () => {
              calBtn.disabled = true;
              calBtn.textContent = "Adding...";
              try {
                const rawRes = await fetch(att.url, { credentials: "same-origin" });
                const icsText = await rawRes.text();
                const impRes = await fetch("/api/calendar/import-ics", {
                  method: "POST",
                  headers: { "Content-Type": "application/json" },
                  credentials: "same-origin",
                  body: JSON.stringify({ ics: icsText }),
                });
                calBtn.textContent = impRes.ok ? "Added to Calendar" : "Import failed";
              } catch {
                calBtn.textContent = "Import failed";
              }
            });
            chips.appendChild(calBtn);
          }
        });

        attBox.appendChild(chips);
        viewerEl.appendChild(attBox);
      }

      notifySync();
      if (!isPopout) {
        await loadFolder(currentFolder, true);
      }
    } catch {
      renderViewerEmpty("Network error loading message.");
    }
  };

  const loadFolder = async (folder, silent = false) => {
    if (isPopout) return;
    currentFolder = folder;
    folderTitleEl.textContent = getFolderLabel(folder);
    emptyTrashBtn.hidden = folder !== "trash";
    document.querySelectorAll(".folder-btn").forEach((b) => {
      b.classList.toggle("is-active", b.dataset.folder === folder);
    });

    if (!silent) {
      listEl.replaceChildren();
      const loading = document.createElement("p");
      loading.className = "mail-empty";
      loading.textContent = "Loading...";
      listEl.appendChild(loading);
    }

    try {
      const qs = new URLSearchParams({ folder });
      if (currentQuery) qs.set("q", currentQuery);
      const res = await fetch(`/api/emails?${qs.toString()}`, { credentials: "same-origin" });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      const data = await res.json();
      if (Array.isArray(data.folders)) renderCustomFolders(data.folders);
      folderTitleEl.textContent = getFolderLabel(folder);
      updateBadges(data.counts);

      listEl.replaceChildren();
      if (!data.emails || data.emails.length === 0) {
        const empty = document.createElement("p");
        empty.className = "mail-empty";
        empty.textContent = currentQuery
          ? `No messages matching "${currentQuery}".`
          : `No messages in ${getFolderLabel(folder)}.`;
        listEl.appendChild(empty);
        return;
      }

      data.emails.forEach((m) => {
        const item = document.createElement("div");
        item.className = "mail-item";
        item.dataset.id = String(m.id);
        item.tabIndex = 0;
        item.setAttribute("role", "button");
        if (!m.is_read && m.folder === "inbox") item.classList.add("is-unread");
        if (m.id === selectedId) item.classList.add("is-selected");

        const starBtn = document.createElement("button");
        starBtn.type = "button";
        starBtn.className = "star-btn";
        if (m.is_starred) starBtn.classList.add("is-starred");
        starBtn.textContent = m.is_starred ? "\u2605" : "\u2606";
        starBtn.setAttribute("aria-label", m.is_starred ? "Unstar message" : "Star message");
        starBtn.addEventListener("click", (ev) => {
          ev.stopPropagation();
          toggleStar(m.id, !m.is_starred);
        });

        const content = document.createElement("div");
        content.className = "mail-item-content";

        const top = document.createElement("div");
        top.className = "mail-item-top";
        const peer = document.createElement("span");
        peer.className = "mail-item-peer";
        peer.textContent =
          m.folder === "sent" || m.folder === "drafts"
            ? `To: ${m.recipient || "(no recipient)"}`
            : m.sender;

        const rightMeta = document.createElement("span");
        rightMeta.className = "mail-item-meta-right";
        if (m.attachment_count > 0) {
          const attSpan = document.createElement("span");
          attSpan.className = "att-indicator";
          attSpan.textContent = `\ud83d\udcce${m.attachment_count}`;
          attSpan.title = `${m.attachment_count} attachment(s)`;
          rightMeta.appendChild(attSpan);
        }
        const dt = document.createElement("span");
        dt.textContent = (m.created_at || "").slice(0, 16);
        rightMeta.appendChild(dt);

        top.append(peer, rightMeta);

        const subj = document.createElement("div");
        subj.className = "mail-item-subject";
        subj.textContent = m.subject;

        const snip = document.createElement("div");
        snip.className = "mail-item-snippet";
        snip.textContent = m.snippet || "(no preview)";

        content.append(top, subj, snip);

        const popBtn = document.createElement("button");
        popBtn.type = "button";
        popBtn.className = "item-popout-btn";
        popBtn.textContent = "\u2197";
        popBtn.title = "Open in new window";
        popBtn.setAttribute("aria-label", "Open in new window");
        popBtn.addEventListener("click", (ev) => {
          ev.stopPropagation();
          if (m.folder === "drafts") {
            openPopoutCompose({ draftId: m.id });
          } else {
            openPopoutRead(m.id);
          }
        });

        item.append(starBtn, content, popBtn);

        item.addEventListener("click", () => openMessage(m.id));
        item.addEventListener("keydown", (ev) => {
          if (ev.key === "Enter" || ev.key === " ") {
            ev.preventDefault();
            openMessage(m.id);
          }
        });
        listEl.appendChild(item);
      });
    } catch {
      if (!silent) {
        listEl.replaceChildren();
        const err = document.createElement("p");
        err.className = "mail-empty";
        err.textContent = "Failed to load messages.";
        listEl.appendChild(err);
      }
    }
  };

  folderBtns.forEach((btn) => {
    btn.addEventListener("click", () => {
      selectedId = null;
      shellEl.classList.remove("is-reading");
      showViewer();
      renderViewerEmpty("Select a message to read.");
      loadFolder(btn.dataset.folder);
    });
  });

  if (newMailFolderBtn) {
    newMailFolderBtn.addEventListener("click", async () => {
      const name = window.prompt("New folder name (e.g. Receipts or Work/2026):");
      if (!name || !name.trim()) return;
      const r = await fetch("/api/emails/folders", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify({ name: name.trim() }),
      });
      if (r.ok) {
        const d = await r.json();
        renderCustomFolders(d.folders || []);
        notifySync();
        if (d.folder && d.folder.key) {
          selectedId = null;
          shellEl.classList.remove("is-reading");
          showViewer();
          renderViewerEmpty("Select a message to read.");
          await loadFolder(d.folder.key);
        }
      } else {
        const err = await r.json().catch(() => ({}));
        window.alert(err.error || "Could not create folder.");
      }
    });
  }

  refreshBtn.addEventListener("click", () => loadFolder(currentFolder));

  const deliveryLogsBtn = document.getElementById("delivery-logs-btn");
  if (deliveryLogsBtn) {
    deliveryLogsBtn.addEventListener("click", async () => {
      showViewer();
      viewerEl.replaceChildren();
      const hdr = document.createElement("div");
      hdr.className = "pane-header";
      const h2 = document.createElement("h2");
      h2.className = "pane-title";
      h2.textContent = "Outbound Delivery Logs";
      hdr.appendChild(h2);
      viewerEl.appendChild(hdr);
      try {
        const res = await fetch("/api/emails/delivery-logs", { credentials: "same-origin" });
        const d = await res.json();
        const logs = d.logs || [];
        if (logs.length === 0) {
          const p = document.createElement("p");
          p.className = "mail-empty";
          p.textContent = "No outbound delivery logs recorded yet.";
          viewerEl.appendChild(p);
          return;
        }
        const wrap = document.createElement("div");
        wrap.className = "cal-list";
        logs.forEach((lg) => {
          const row = document.createElement("div");
          row.className = "cal-item";
          const info = document.createElement("div");
          const t = document.createElement("div");
          t.className = "cal-item-title";
          t.textContent = `[${String(lg.status || "").toUpperCase()}] ${lg.recipient} — ${lg.subject || "(no subject)"}`;
          const m = document.createElement("div");
          m.className = "cal-item-meta";
          m.textContent = `${lg.created_at || ""} · ${lg.detail || ""}`;
          info.append(t, m);
          row.appendChild(info);
          wrap.appendChild(row);
        });
        viewerEl.appendChild(wrap);
      } catch {
        renderViewerEmpty("Failed to load delivery logs.");
      }
    });
  }

  emptyTrashBtn.addEventListener("click", async () => {
    const res = await fetch("/api/emails/empty-trash", {
      method: "POST",
      credentials: "same-origin",
    });
    if (res.ok) {
      selectedId = null;
      renderViewerEmpty("Trash emptied.");
      notifySync();
      await loadFolder("trash");
    }
  });

  searchForm.addEventListener("submit", (ev) => {
    ev.preventDefault();
    currentQuery = searchInput.value.trim();
    searchClearBtn.hidden = !currentQuery;
    loadFolder(currentFolder);
  });

  searchClearBtn.addEventListener("click", () => {
    searchInput.value = "";
    currentQuery = "";
    searchClearBtn.hidden = true;
    loadFolder(currentFolder);
  });

  mobileBackBtn.addEventListener("click", () => {
    shellEl.classList.remove("is-reading");
    showViewer();
  });

  composeOpenBtn.addEventListener("click", () => showCompose());
  if (composePopoutNewBtn) {
    composePopoutNewBtn.addEventListener("click", () => openPopoutCompose());
  }
  if (composePopoutBtn) {
    composePopoutBtn.addEventListener("click", () => {
      const opened = openPopoutCompose({
        draftId: activeDraftId,
        to: composeForm.to.value.trim(),
        cc: composeForm.cc.value.trim(),
        subject: composeForm.subject.value.trim(),
        body: getEditorPlain(),
        bodyHtml: getEditorHtml(),
      });
      if (opened) {
        activeDraftId = null;
        pendingFiles = [];
        savedDraftAttachments = [];
        setEditorContent("", "");
        renderComposeAttachments();
        showViewer();
      }
    });
  }

  composeCancelBtn.addEventListener("click", () => {
    if (isPopout) {
      window.close();
      return;
    }
    activeDraftId = null;
    pendingFiles = [];
    savedDraftAttachments = [];
    setEditorContent("", "");
    renderComposeAttachments();
    shellEl.classList.remove("is-reading");
    showViewer();
  });

  const buildFormData = () => {
    const fd = new FormData();
    fd.append("to", composeForm.to.value.trim());
    fd.append("cc", composeForm.cc.value.trim());
    fd.append("subject", composeForm.subject.value.trim());
    fd.append("body", getEditorPlain());
    fd.append("body_html", getEditorHtml());
    if (activeDraftId) {
      fd.append("draft_id", String(activeDraftId));
    }
    pendingFiles.forEach((file) => {
      fd.append("attachments", file, file.name);
    });
    return fd;
  };

  composeSaveDraftBtn.addEventListener("click", async () => {
    setComposeStatus("");
    const url = activeDraftId ? `/api/emails/draft/${activeDraftId}` : "/api/emails/draft";
    const method = activeDraftId ? "PUT" : "POST";

    try {
      const res = await fetch(url, {
        method,
        credentials: "same-origin",
        body: buildFormData(),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        setComposeStatus(data.error || "Could not save draft.");
        return;
      }
      activeDraftId = data.id;
      pendingFiles = [];
      savedDraftAttachments = data.attachments || [];
      renderComposeAttachments();
      composeTitle.textContent = "Edit Draft";
      updateBadges(data.counts);
      setComposeStatus("Draft saved.", true);
      notifySync();
      if (!isPopout && currentFolder === "drafts") {
        await loadFolder("drafts", true);
      }
    } catch {
      setComposeStatus("Network error while saving draft.");
    }
  });

  composeForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    setComposeStatus("");

    const to = composeForm.to.value.trim();
    if (!to) {
      setComposeStatus("Please enter a recipient email address.");
      return;
    }

    composeSubmit.disabled = true;
    composeSubmit.textContent = "Sending...";

    try {
      const res = await fetch("/api/emails/send", {
        method: "POST",
        credentials: "same-origin",
        body: buildFormData(),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        setComposeStatus(data.error || "Could not send email.");
        return;
      }

      activeDraftId = null;
      pendingFiles = [];
      savedDraftAttachments = [];
      composeForm.reset();
      setEditorContent("", "");
      renderComposeAttachments();
      updateBadges(data.counts);
      setComposeStatus("Email sent!", true);
      notifySync();

      if (isPopout) {
        setTimeout(() => window.close(), 700);
      } else {
        await loadFolder("sent");
      }
    } catch {
      setComposeStatus("Network error while sending.");
    } finally {
      composeSubmit.disabled = false;
      composeSubmit.textContent = "Send Email";
    }
  });

  // Sync updates from popped-out windows
  if (channel && !isPopout) {
    channel.addEventListener("message", (ev) => {
      if (ev.data && ev.data.type === "refresh") {
        loadFolder(currentFolder, true);
      }
    });
  }

  // Entry mode
  if (popoutMode === "read") {
    const readId = Number(params.get("id"));
    if (readId > 0) {
      await openMessage(readId);
    } else {
      renderViewerEmpty("Invalid message ID.");
    }
    return;
  }

  if (popoutMode === "compose") {
    const draftId = Number(params.get("draft_id") || 0);
    if (draftId > 0) {
      await openMessage(draftId);
      return;
    }
    let prefill = {
      to: params.get("to") || "",
      cc: params.get("cc") || "",
      subject: params.get("subject") || "",
      body: "",
    };
    const key = params.get("payload_key");
    if (key) {
      try {
        const saved = sessionStorage.getItem(key);
        if (saved) {
          prefill = { ...prefill, ...JSON.parse(saved) };
          sessionStorage.removeItem(key);
        }
      } catch {
        // ignore
      }
    }
    showCompose(prefill);
    return;
  }

  const initialFolder = params.get("folder");
  await loadFolder(
    ["inbox", "starred", "sent", "drafts", "trash"].includes(initialFolder) ? initialFolder : "inbox"
  );

  setInterval(() => {
    if (!document.hidden && composeForm.hidden) {
      loadFolder(currentFolder, true);
    }
  }, 30000);
}

async function initTicketsPage() {
  const shellEl = document.getElementById("tickets-shell");
  const navUserEl = document.getElementById("nav-username");
  const subtitleEl = document.getElementById("tickets-subtitle");
  const listEl = document.getElementById("ticket-list");
  const detailEl = document.getElementById("ticket-detail");
  const totalBadgeEl = document.getElementById("ticket-total-badge");

  const newBtn = document.getElementById("ticket-new-btn");
  const refreshBtn = document.getElementById("ticket-refresh-btn");
  const mobileBackBtn = document.getElementById("ticket-mobile-back");
  const filterForm = document.getElementById("ticket-filter-form");
  const statusSelect = document.getElementById("ticket-status-filter");
  const prioritySelect = document.getElementById("ticket-priority-filter");
  const searchInput = document.getElementById("ticket-search-input");
  const statFilterBtns = document.querySelectorAll("[data-ticket-status-filter]");

  const ticketForm = document.getElementById("ticket-form");
  const ticketFormCancel = document.getElementById("ticket-form-cancel");
  const ticketFormStatus = document.getElementById("ticket-form-status");
  const ticketSubmitBtn = document.getElementById("ticket-submit-btn");
  const assigneeField = document.getElementById("ticket-assignee-field");
  const assigneeSelect = document.getElementById("ticket-assignee");

  const commentForm = document.getElementById("ticket-comment-form");
  const commentBodyInput = document.getElementById("ticket-comment-body");
  const commentInternalWrap = document.getElementById("ticket-internal-wrap");
  const commentInternalCheck = document.getElementById("ticket-comment-internal");
  const commentSubmitBtn = document.getElementById("ticket-comment-submit");
  const commentStatusEl = document.getElementById("ticket-comment-status");

  let me = null;
  let isAdmin = false;
  let assignableUsers = [];
  let selectedTicketId = null;

  const STATUS_LABELS = {
    open: "OPEN",
    in_progress: "IN PROGRESS",
    resolved: "RESOLVED",
    closed: "CLOSED",
  };

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    me = await res.json();
    isAdmin = Boolean(me.is_admin);
    if (navUserEl) navUserEl.textContent = me.email || me.username;
    if (isAdmin) {
      document.querySelectorAll("[data-admin-only]").forEach((el) => (el.hidden = false));
      if (subtitleEl) subtitleEl.textContent = "Sysadmin Helpdesk — manage, assign, and resolve all user tickets.";
      if (assigneeField) assigneeField.hidden = false;
      if (commentInternalWrap) commentInternalWrap.hidden = false;
    }
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const setVal = (id, v) => {
    const el = document.getElementById(id);
    if (el) el.textContent = String(v || 0);
  };

  const updateCounts = (counts) => {
    const c = counts || {};
    setVal("ticket-stat-open", c.open);
    setVal("ticket-stat-progress", c.in_progress);
    setVal("ticket-stat-resolved", c.resolved);
    setVal("ticket-stat-closed", c.closed);
    if (totalBadgeEl) totalBadgeEl.textContent = String(c.total || 0);
  };

  const populateAssigneeOptions = (selectEl, selectedId = "") => {
    if (!selectEl) return;
    selectEl.replaceChildren();
    const noneOpt = document.createElement("option");
    noneOpt.value = "";
    noneOpt.textContent = "Unassigned";
    selectEl.appendChild(noneOpt);
    assignableUsers.forEach((u) => {
      const opt = document.createElement("option");
      opt.value = String(u.id);
      opt.textContent = u.username;
      if (String(u.id) === String(selectedId || "")) opt.selected = true;
      selectEl.appendChild(opt);
    });
  };

  const setNotice = (el, msg, isSuccess = false) => {
    if (!el) return;
    el.textContent = msg;
    el.classList.toggle("is-success", isSuccess);
    el.hidden = !msg;
  };

  const renderDetailEmpty = (text) => {
    detailEl.replaceChildren();
    const p = document.createElement("p");
    p.className = "mail-empty";
    p.textContent = text;
    detailEl.appendChild(p);
    commentForm.hidden = true;
  };

  const showNewTicketForm = () => {
    selectedTicketId = null;
    shellEl.classList.add("is-reading");
    detailEl.hidden = true;
    commentForm.hidden = true;
    ticketForm.hidden = false;
    setNotice(ticketFormStatus, "");
    populateAssigneeOptions(assigneeSelect, "");
    ticketForm.reset();
    document.getElementById("ticket-title").focus();
  };

  const showDetailView = () => {
    ticketForm.hidden = true;
    detailEl.hidden = false;
  };

  const openTicket = async (ticketId) => {
    selectedTicketId = ticketId;
    shellEl.classList.add("is-reading");
    showDetailView();
    renderDetailEmpty("Loading ticket...");

    listEl.querySelectorAll(".mail-item").forEach((el) => {
      el.classList.toggle("is-selected", Number(el.dataset.id) === ticketId);
    });

    try {
      const res = await fetch(`/api/tickets/${ticketId}`, { credentials: "same-origin" });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      if (!res.ok) {
        renderDetailEmpty("Could not load ticket.");
        return;
      }
      const data = await res.json();
      const t = data.ticket;
      const comments = data.comments || [];

      detailEl.replaceChildren();

      const header = document.createElement("div");
      header.className = "mail-detail-header";

      const titleRow = document.createElement("h2");
      titleRow.className = "mail-detail-subject";
      titleRow.textContent = `#${t.id} — ${t.title}`;
      header.appendChild(titleRow);

      const badges = document.createElement("div");
      badges.className = "ticket-badges";

      const stBadge = document.createElement("span");
      stBadge.className = `badge badge-status-${t.status}`;
      stBadge.textContent = STATUS_LABELS[t.status] || t.status.toUpperCase();

      const prBadge = document.createElement("span");
      prBadge.className = `badge badge-priority-${t.priority}`;
      prBadge.textContent = t.priority.toUpperCase();

      const catBadge = document.createElement("span");
      catBadge.className = "badge badge-muted";
      catBadge.textContent = t.category;

      badges.append(stBadge, prBadge, catBadge);
      header.appendChild(badges);

      const meta = document.createElement("div");
      meta.className = "mail-detail-meta";
      const openedBy = document.createElement("div");
      openedBy.textContent = `Opened by: ${t.created_by_username} • Created: ${t.created_at} UTC`;
      const assignedLine = document.createElement("div");
      assignedLine.textContent = `Assigned to: ${t.assigned_to_username || "Unassigned"} • Updated: ${t.updated_at} UTC`;
      meta.append(openedBy, assignedLine);
      header.appendChild(meta);

      const controls = document.createElement("div");
      controls.className = "ticket-controls";

      if (isAdmin) {
        const stSel = document.createElement("select");
        stSel.className = "fmt-select";
        stSel.setAttribute("aria-label", "Change ticket status");
        ["open", "in_progress", "resolved", "closed"].forEach((s) => {
          const opt = document.createElement("option");
          opt.value = s;
          opt.textContent = `Status: ${STATUS_LABELS[s]}`;
          if (t.status === s) opt.selected = true;
          stSel.appendChild(opt);
        });
        stSel.addEventListener("change", async () => {
          const r = await fetch(`/api/tickets/${t.id}`, {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ status: stSel.value }),
          });
          if (r.ok) {
            await Promise.all([loadTickets(true), openTicket(t.id)]);
          }
        });

        const prSel = document.createElement("select");
        prSel.className = "fmt-select";
        prSel.setAttribute("aria-label", "Change ticket priority");
        ["low", "medium", "high", "urgent"].forEach((p) => {
          const opt = document.createElement("option");
          opt.value = p;
          opt.textContent = `Priority: ${p.toUpperCase()}`;
          if (t.priority === p) opt.selected = true;
          prSel.appendChild(opt);
        });
        prSel.addEventListener("change", async () => {
          const r = await fetch(`/api/tickets/${t.id}`, {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ priority: prSel.value }),
          });
          if (r.ok) {
            await Promise.all([loadTickets(true), openTicket(t.id)]);
          }
        });

        const asSel = document.createElement("select");
        asSel.className = "fmt-select";
        asSel.setAttribute("aria-label", "Assign ticket");
        populateAssigneeOptions(asSel, t.assigned_to || "");
        asSel.addEventListener("change", async () => {
          const r = await fetch(`/api/tickets/${t.id}`, {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ assigned_to: asSel.value ? Number(asSel.value) : null }),
          });
          if (r.ok) {
            await Promise.all([loadTickets(true), openTicket(t.id)]);
          }
        });

        const delBtn = document.createElement("button");
        delBtn.type = "button";
        delBtn.className = "nav-btn nav-btn-danger";
        delBtn.textContent = "Delete Ticket";
        delBtn.addEventListener("click", async () => {
          const r = await fetch(`/api/tickets/${t.id}`, {
            method: "DELETE",
            credentials: "same-origin",
          });
          if (r.ok) {
            selectedTicketId = null;
            shellEl.classList.remove("is-reading");
            renderDetailEmpty("Ticket deleted.");
            await loadTickets();
          }
        });

        controls.append(stSel, prSel, asSel, delBtn);
      } else {
        const toggleBtn = document.createElement("button");
        toggleBtn.type = "button";
        toggleBtn.className = "nav-btn";
        const nextSt = t.status === "closed" ? "open" : "closed";
        toggleBtn.textContent = nextSt === "closed" ? "Close Ticket" : "Reopen Ticket";
        toggleBtn.addEventListener("click", async () => {
          const r = await fetch(`/api/tickets/${t.id}`, {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ status: nextSt }),
          });
          if (r.ok) {
            await Promise.all([loadTickets(true), openTicket(t.id)]);
          }
        });
        controls.appendChild(toggleBtn);
      }

      header.appendChild(controls);

      const desc = document.createElement("pre");
      desc.className = "mail-detail-body";
      desc.textContent = t.description || "(no description provided)";

      const commentsWrap = document.createElement("div");
      commentsWrap.className = "ticket-comments";
      const cTitle = document.createElement("h3");
      cTitle.className = "mail-attachments-title";
      cTitle.textContent = `Replies & Activity (${comments.length})`;
      commentsWrap.appendChild(cTitle);

      if (comments.length === 0) {
        const emptyC = document.createElement("p");
        emptyC.className = "mail-empty";
        emptyC.textContent = "No replies yet.";
        commentsWrap.appendChild(emptyC);
      } else {
        comments.forEach((c) => {
          const card = document.createElement("div");
          card.className = `ticket-comment-card${c.is_internal ? " is-internal" : ""}`;

          const head = document.createElement("div");
          head.className = "ticket-comment-head";
          const authorWrap = document.createElement("span");
          const strong = document.createElement("strong");
          strong.textContent = c.username;
          authorWrap.appendChild(strong);
          if (c.is_internal) {
            const noteBadge = document.createElement("span");
            noteBadge.className = "badge badge-pending";
            noteBadge.textContent = "INTERNAL NOTE";
            authorWrap.append(" ", noteBadge);
          }

          const ts = document.createElement("span");
          ts.className = "chat-msg-time";
          ts.textContent = `${c.created_at} UTC`;

          head.append(authorWrap, ts);

          const body = document.createElement("p");
          body.className = "ticket-comment-body";
          body.textContent = c.body;

          card.append(head, body);
          commentsWrap.appendChild(card);
        });
      }

      detailEl.append(header, desc, commentsWrap);
      commentForm.hidden = false;
      setNotice(commentStatusEl, "");
    } catch {
      renderDetailEmpty("Network error loading ticket.");
    }
  };

  const loadTickets = async (silent = false) => {
    const qs = new URLSearchParams();
    if (statusSelect && statusSelect.value) qs.set("status", statusSelect.value);
    if (prioritySelect && prioritySelect.value) qs.set("priority", prioritySelect.value);
    if (searchInput && searchInput.value.trim()) qs.set("q", searchInput.value.trim());

    if (!silent) {
      listEl.replaceChildren();
      const loading = document.createElement("p");
      loading.className = "mail-empty";
      loading.textContent = "Loading tickets...";
      listEl.appendChild(loading);
    }

    try {
      const res = await fetch(`/api/tickets?${qs.toString()}`, { credentials: "same-origin" });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      if (!res.ok) return;
      const data = await res.json();
      assignableUsers = data.assignable_users || [];
      updateCounts(data.counts);

      listEl.replaceChildren();
      if (!data.tickets || data.tickets.length === 0) {
        const empty = document.createElement("p");
        empty.className = "mail-empty";
        empty.textContent = "No tickets match the current filter.";
        listEl.appendChild(empty);
        return;
      }

      data.tickets.forEach((t) => {
        const item = document.createElement("div");
        item.className = "mail-item";
        item.dataset.id = String(t.id);
        item.tabIndex = 0;
        item.setAttribute("role", "button");
        if (t.id === selectedTicketId) item.classList.add("is-selected");

        const content = document.createElement("div");
        content.className = "mail-item-content";

        const top = document.createElement("div");
        top.className = "mail-item-top";
        const idSpan = document.createElement("span");
        idSpan.textContent = `#${t.id} • ${t.created_by_username}`;
        const dateSpan = document.createElement("span");
        dateSpan.textContent = (t.updated_at || "").slice(0, 16);
        top.append(idSpan, dateSpan);

        const subj = document.createElement("div");
        subj.className = "mail-item-subject";
        subj.textContent = t.title;

        const badges = document.createElement("div");
        badges.className = "ticket-badges";
        const stBadge = document.createElement("span");
        stBadge.className = `badge badge-status-${t.status}`;
        stBadge.textContent = STATUS_LABELS[t.status] || t.status.toUpperCase();
        const prBadge = document.createElement("span");
        prBadge.className = `badge badge-priority-${t.priority}`;
        prBadge.textContent = t.priority.toUpperCase();
        const catBadge = document.createElement("span");
        catBadge.className = "badge badge-muted";
        catBadge.textContent = t.category;
        badges.append(stBadge, prBadge, catBadge);

        if (t.assigned_to_username) {
          const asBadge = document.createElement("span");
          asBadge.className = "badge badge-muted";
          asBadge.textContent = `@${t.assigned_to_username}`;
          badges.appendChild(asBadge);
        }
        if (t.comment_count > 0) {
          const cBadge = document.createElement("span");
          cBadge.className = "badge badge-muted";
          cBadge.textContent = `${t.comment_count} repl${t.comment_count === 1 ? "y" : "ies"}`;
          badges.appendChild(cBadge);
        }

        content.append(top, subj, badges);
        item.appendChild(content);

        item.addEventListener("click", () => openTicket(t.id));
        item.addEventListener("keydown", (ev) => {
          if (ev.key === "Enter" || ev.key === " ") {
            ev.preventDefault();
            openTicket(t.id);
          }
        });
        listEl.appendChild(item);
      });
    } catch {
      if (!silent) {
        listEl.replaceChildren();
        const err = document.createElement("p");
        err.className = "mail-empty";
        err.textContent = "Failed to load tickets.";
        listEl.appendChild(err);
      }
    }
  };

  if (newBtn) newBtn.addEventListener("click", showNewTicketForm);
  if (refreshBtn) refreshBtn.addEventListener("click", () => loadTickets());
  if (mobileBackBtn) {
    mobileBackBtn.addEventListener("click", () => {
      shellEl.classList.remove("is-reading");
    });
  }
  if (ticketFormCancel) {
    ticketFormCancel.addEventListener("click", () => {
      shellEl.classList.remove("is-reading");
      showDetailView();
    });
  }
  if (filterForm) {
    filterForm.addEventListener("submit", (e) => {
      e.preventDefault();
      loadTickets();
    });
  }
  if (statusSelect) statusSelect.addEventListener("change", () => loadTickets());
  if (prioritySelect) prioritySelect.addEventListener("change", () => loadTickets());
  statFilterBtns.forEach((btn) => {
    btn.addEventListener("click", () => {
      const targetStatus = btn.dataset.ticketStatusFilter || "all";
      if (statusSelect) {
        statusSelect.value = statusSelect.value === targetStatus ? "all" : targetStatus;
      }
      loadTickets();
    });
  });

  if (ticketForm) {
    ticketForm.addEventListener("submit", async (e) => {
      e.preventDefault();
      setNotice(ticketFormStatus, "");

      const title = (document.getElementById("ticket-title").value || "").trim();
      const description = (document.getElementById("ticket-description").value || "").trim();
      const category = document.getElementById("ticket-category").value;
      const priority = document.getElementById("ticket-priority").value;
      const assigned_to = isAdmin && assigneeSelect && assigneeSelect.value ? Number(assigneeSelect.value) : null;

      if (title.length < 3) {
        setNotice(ticketFormStatus, "Title must be at least 3 characters.");
        return;
      }

      ticketSubmitBtn.disabled = true;
      ticketSubmitBtn.textContent = "Submitting...";
      try {
        const res = await fetch("/api/tickets", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ title, description, category, priority, assigned_to }),
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok || !data.ok) {
          setNotice(ticketFormStatus, data.error || "Could not create ticket.");
          return;
        }
        ticketForm.reset();
        await loadTickets(true);
        await openTicket(data.ticket.id);
      } catch {
        setNotice(ticketFormStatus, "Network error creating ticket.");
      } finally {
        ticketSubmitBtn.disabled = false;
        ticketSubmitBtn.textContent = "Submit Ticket";
      }
    });
  }

  if (commentForm) {
    commentForm.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (!selectedTicketId) return;
      setNotice(commentStatusEl, "");

      const body = (commentBodyInput.value || "").trim();
      if (!body) {
        setNotice(commentStatusEl, "Please enter a reply before posting.");
        return;
      }

      commentSubmitBtn.disabled = true;
      commentSubmitBtn.textContent = "Posting...";
      try {
        const res = await fetch(`/api/tickets/${selectedTicketId}/comments`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({
            body,
            is_internal: Boolean(isAdmin && commentInternalCheck && commentInternalCheck.checked),
          }),
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok || !data.ok) {
          setNotice(commentStatusEl, data.error || "Could not post reply.");
          return;
        }
        commentBodyInput.value = "";
        if (commentInternalCheck) commentInternalCheck.checked = false;
        await Promise.all([loadTickets(true), openTicket(selectedTicketId)]);
      } catch {
        setNotice(commentStatusEl, "Network error posting reply.");
      } finally {
        commentSubmitBtn.disabled = false;
        commentSubmitBtn.textContent = "Post Reply";
      }
    });
  }

  await loadTickets();
}

async function initTimeClockPage() {
  const navUserEl = document.getElementById("nav-username");
  const statusDot = document.getElementById("tc-status-dot");
  const statusBadge = document.getElementById("tc-status-badge");
  const shiftMetaEl = document.getElementById("tc-shift-meta");
  const timerEl = document.getElementById("tc-timer");
  const noteInput = document.getElementById("tc-note-input");
  const clockInBtn = document.getElementById("tc-clock-in-btn");
  const clockOutBtn = document.getElementById("tc-clock-out-btn");
  const exportBtn = document.getElementById("tc-export-btn");
  const refreshBtn = document.getElementById("tc-refresh-btn");
  const feedbackEl = document.getElementById("tc-feedback");
  const statStatusEl = document.getElementById("tc-stat-status");
  const statTodayEl = document.getElementById("tc-stat-today");
  const statWeekEl = document.getElementById("tc-stat-week");
  const statShiftsEl = document.getElementById("tc-stat-shifts");
  const teamPanel = document.getElementById("tc-team-panel");
  const teamActiveBadge = document.getElementById("tc-team-active-badge");
  const teamBody = document.getElementById("tc-team-body");
  const adminFilters = document.getElementById("tc-admin-filters");
  const userFilter = document.getElementById("tc-user-filter");
  const colUser = document.getElementById("tc-col-user");
  const entriesBody = document.getElementById("tc-entries-body");

  let isAdmin = false;
  let currentData = null;
  let fetchedAtMs = Date.now();
  let serverNowSec = Math.floor(Date.now() / 1000);

  const setFeedback = (msg, isSuccess = true) => {
    if (!feedbackEl) return;
    feedbackEl.textContent = msg;
    feedbackEl.classList.toggle("is-success", isSuccess);
    feedbackEl.hidden = !msg;
  };

  const formatHMS = (totalSecs) => {
    const s = Math.max(0, Math.floor(Number(totalSecs) || 0));
    const hrs = Math.floor(s / 3600);
    const mins = Math.floor((s % 3600) / 60);
    const secs = s % 60;
    return `${String(hrs).padStart(2, "0")}:${String(mins).padStart(2, "0")}:${String(secs).padStart(2, "0")}`;
  };

  const formatHM = (totalSecs) => {
    const s = Math.max(0, Math.floor(Number(totalSecs) || 0));
    const hrs = Math.floor(s / 3600);
    const mins = Math.floor((s % 3600) / 60);
    return `${hrs}h ${String(mins).padStart(2, "0")}m`;
  };

  const formatLocalTs = (epochSec) => {
    if (!epochSec) return "-";
    const d = new Date(Number(epochSec) * 1000);
    return d.toLocaleString(undefined, {
      month: "short",
      day: "numeric",
      year: "numeric",
      hour: "numeric",
      minute: "2-digit",
      second: "2-digit",
    });
  };

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await res.json();
    isAdmin = Boolean(me.is_admin);
    if (navUserEl) navUserEl.textContent = me.email || me.username;
    if (isAdmin) {
      document.querySelectorAll("[data-admin-only]").forEach((el) => {
        el.hidden = false;
      });
    }
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const updateLiveTickers = () => {
    if (!currentData) return;
    const elapsedSinceFetch = Math.max(0, Math.floor((Date.now() - fetchedAtMs) / 1000));
    const estNow = serverNowSec + elapsedSinceFetch;
    const active = currentData.active_entry;
    const summary = currentData.summary || {};

    if (active) {
      const shiftSecs = Math.max(0, estNow - Number(active.clock_in_at));
      if (timerEl) timerEl.textContent = formatHMS(shiftSecs);
      if (statTodayEl) statTodayEl.textContent = formatHM((summary.today_seconds || 0) + elapsedSinceFetch);
      if (statWeekEl) statWeekEl.textContent = formatHM((summary.week_seconds || 0) + elapsedSinceFetch);
    } else {
      if (timerEl) timerEl.textContent = "00:00:00";
      if (statTodayEl) statTodayEl.textContent = formatHM(summary.today_seconds || 0);
      if (statWeekEl) statWeekEl.textContent = formatHM(summary.week_seconds || 0);
    }

    document.querySelectorAll("[data-live-since]").forEach((el) => {
      const since = Number(el.dataset.liveSince || 0);
      if (since > 0) {
        el.textContent = formatHMS(Math.max(0, estNow - since));
      }
    });
  };

  const renderState = (data) => {
    currentData = data;
    fetchedAtMs = Date.now();
    serverNowSec = Number(data.now || Math.floor(Date.now() / 1000));

    const active = data.active_entry;
    const summary = data.summary || {};
    const clockedIn = Boolean(active);

    if (statusDot) statusDot.classList.toggle("is-online", clockedIn);
    if (statusBadge) {
      statusBadge.textContent = clockedIn ? "CLOCKED IN" : "CLOCKED OUT";
      statusBadge.className = `badge ${clockedIn ? "badge-unban" : "badge-muted"}`;
    }
    if (shiftMetaEl) {
      shiftMetaEl.textContent = clockedIn
        ? `Clocked in since ${formatLocalTs(active.clock_in_at)}${active.note ? ` \u2014 ${active.note}` : ""}`
        : "Not currently clocked in. Click Clock In to begin a shift.";
    }
    if (timerEl) timerEl.classList.toggle("is-running", clockedIn);
    if (clockInBtn) clockInBtn.hidden = clockedIn;
    if (clockOutBtn) clockOutBtn.hidden = !clockedIn;

    if (statStatusEl) {
      statStatusEl.textContent = clockedIn ? "Clocked In" : "Off Clock";
      statStatusEl.classList.toggle("tc-status-active", clockedIn);
    }
    if (statShiftsEl) statShiftsEl.textContent = String(summary.total_shifts || 0);

    if (isAdmin && teamPanel && teamBody) {
      teamPanel.hidden = false;
      if (adminFilters) adminFilters.hidden = false;
      if (colUser) colUser.hidden = false;

      const team = Array.isArray(data.team_status) ? data.team_status : [];
      const activeCount = team.filter((u) => u.is_clocked_in).length;
      if (teamActiveBadge) {
        teamActiveBadge.textContent = `${activeCount} clocked in`;
      }

      if (userFilter) {
        const prevVal = userFilter.value || "all";
        userFilter.replaceChildren();
        const allOpt = document.createElement("option");
        allOpt.value = "all";
        allOpt.textContent = "All Users";
        userFilter.appendChild(allOpt);
        team.forEach((u) => {
          const opt = document.createElement("option");
          opt.value = String(u.user_id);
          opt.textContent = u.username;
          userFilter.appendChild(opt);
        });
        userFilter.value = Array.from(userFilter.options).some((o) => o.value === prevVal) ? prevVal : "all";
      }

      teamBody.replaceChildren();
      if (team.length === 0) {
        const tr = document.createElement("tr");
        const td = document.createElement("td");
        td.colSpan = 6;
        td.className = "mail-empty";
        td.textContent = "No approved users found.";
        tr.appendChild(td);
        teamBody.appendChild(tr);
      } else {
        team.forEach((u) => {
          const tr = document.createElement("tr");

          const tdUser = document.createElement("td");
          tdUser.textContent = u.username;

          const tdStatus = document.createElement("td");
          const badge = document.createElement("span");
          badge.className = `badge ${u.is_clocked_in ? "badge-unban" : "badge-muted"}`;
          badge.textContent = u.is_clocked_in ? "CLOCKED IN" : "OFF CLOCK";
          tdStatus.appendChild(badge);

          const tdSince = document.createElement("td");
          if (u.is_clocked_in && u.active_clock_in_at) {
            const line1 = document.createElement("div");
            line1.textContent = formatLocalTs(u.active_clock_in_at);
            const line2 = document.createElement("div");
            line2.className = "f2b-isp";
            line2.dataset.liveSince = String(u.active_clock_in_at);
            line2.textContent = formatHMS(Math.max(0, serverNowSec - u.active_clock_in_at));
            tdSince.append(line1, line2);
          } else {
            tdSince.textContent = "-";
          }

          const tdToday = document.createElement("td");
          tdToday.textContent = formatHM(u.today_seconds);

          const tdWeek = document.createElement("td");
          tdWeek.textContent = formatHM(u.week_seconds);

          const tdActions = document.createElement("td");
          const wrap = document.createElement("div");
          wrap.className = "row-actions";

          const viewBtn = document.createElement("button");
          viewBtn.type = "button";
          viewBtn.className = "nav-btn";
          viewBtn.textContent = "View Shifts";
          viewBtn.addEventListener("click", () => {
            if (userFilter) userFilter.value = String(u.user_id);
            loadTimeClock();
          });
          wrap.appendChild(viewBtn);

          if (u.is_clocked_in) {
            const forceBtn = document.createElement("button");
            forceBtn.type = "button";
            forceBtn.className = "nav-btn nav-btn-danger";
            forceBtn.textContent = "Force Clock Out";
            forceBtn.addEventListener("click", async () => {
              if (!window.confirm(`Force clock out ${u.username}?`)) return;
              try {
                const res = await fetch(`/api/timeclock/admin/force-clock-out/${u.user_id}`, {
                  method: "POST",
                  credentials: "same-origin",
                });
                const out = await res.json().catch(() => ({}));
                if (!res.ok || !out.ok) {
                  setFeedback(out.error || "Could not clock out user.", false);
                  return;
                }
                setFeedback(`Clocked out ${u.username}.`, true);
                await loadTimeClock();
              } catch {
                setFeedback("Network error while clocking out user.", false);
              }
            });
            wrap.appendChild(forceBtn);
          }

          tdActions.appendChild(wrap);
          tr.append(tdUser, tdStatus, tdSince, tdToday, tdWeek, tdActions);
          teamBody.appendChild(tr);
        });
      }
    }

    if (exportBtn) {
      const qs = new URLSearchParams();
      if (isAdmin && userFilter && userFilter.value && userFilter.value !== "all") {
        qs.set("user_id", userFilter.value);
      } else if (isAdmin) {
        qs.set("scope", "all");
      }
      exportBtn.href = `/api/timeclock/export.csv${qs.toString() ? `?${qs.toString()}` : ""}`;
    }

    if (entriesBody) {
      entriesBody.replaceChildren();
      const entries = Array.isArray(data.entries) ? data.entries : [];
      if (entries.length === 0) {
        const tr = document.createElement("tr");
        const td = document.createElement("td");
        td.colSpan = isAdmin ? 7 : 6;
        td.className = "mail-empty";
        td.textContent = "No time clock entries recorded yet.";
        tr.appendChild(td);
        entriesBody.appendChild(tr);
      } else {
        entries.forEach((entry) => {
          const tr = document.createElement("tr");

          if (isAdmin) {
            const tdUser = document.createElement("td");
            tdUser.textContent = entry.username;
            tr.appendChild(tdUser);
          }

          const tdIn = document.createElement("td");
          tdIn.textContent = formatLocalTs(entry.clock_in_at);

          const tdOut = document.createElement("td");
          tdOut.textContent = entry.is_open ? "In progress" : formatLocalTs(entry.clock_out_at);

          const tdDur = document.createElement("td");
          if (entry.is_open) {
            tdDur.dataset.liveSince = String(entry.clock_in_at);
          }
          tdDur.textContent = formatHMS(entry.duration_seconds);

          const tdStat = document.createElement("td");
          const badge = document.createElement("span");
          badge.className = `badge ${entry.is_open ? "badge-unban" : "badge-muted"}`;
          badge.textContent = entry.is_open ? "ACTIVE" : "COMPLETED";
          tdStat.appendChild(badge);

          const tdNote = document.createElement("td");
          tdNote.textContent = entry.note || "-";

          const tdAct = document.createElement("td");
          const wrap = document.createElement("div");
          wrap.className = "row-actions";

          const editBtn = document.createElement("button");
          editBtn.type = "button";
          editBtn.className = "nav-btn";
          editBtn.textContent = "Edit Note";
          editBtn.addEventListener("click", async () => {
            const updatedNote = window.prompt("Update shift note:", entry.note || "");
            if (updatedNote === null) return;
            try {
              const res = await fetch(`/api/timeclock/${entry.id}`, {
                method: "PATCH",
                headers: { "Content-Type": "application/json" },
                credentials: "same-origin",
                body: JSON.stringify({ note: updatedNote.trim() }),
              });
              const out = await res.json().catch(() => ({}));
              if (!res.ok || !out.ok) {
                setFeedback(out.error || "Could not update note.", false);
                return;
              }
              setFeedback("Shift note updated.", true);
              await loadTimeClock();
            } catch {
              setFeedback("Network error updating note.", false);
            }
          });
          wrap.appendChild(editBtn);

          if (isAdmin) {
            const delBtn = document.createElement("button");
            delBtn.type = "button";
            delBtn.className = "nav-btn nav-btn-danger";
            delBtn.textContent = "Delete";
            delBtn.addEventListener("click", async () => {
              if (!window.confirm(`Delete time entry #${entry.id} for ${entry.username}?`)) return;
              try {
                const res = await fetch(`/api/timeclock/${entry.id}`, {
                  method: "DELETE",
                  credentials: "same-origin",
                });
                const out = await res.json().catch(() => ({}));
                if (!res.ok || !out.ok) {
                  setFeedback(out.error || "Could not delete entry.", false);
                  return;
                }
                setFeedback(`Deleted entry #${entry.id}.`, true);
                await loadTimeClock();
              } catch {
                setFeedback("Network error deleting entry.", false);
              }
            });
            wrap.appendChild(delBtn);
          }

          tdAct.appendChild(wrap);
          tr.append(tdIn, tdOut, tdDur, tdStat, tdNote, tdAct);
          entriesBody.appendChild(tr);
        });
      }
    }

    updateLiveTickers();
  };

  const loadTimeClock = async () => {
    const qs = new URLSearchParams();
    if (isAdmin) {
      if (userFilter && userFilter.value && userFilter.value !== "all") {
        qs.set("user_id", userFilter.value);
      } else {
        qs.set("scope", "all");
      }
    }
    try {
      const res = await fetch(`/api/timeclock${qs.toString() ? `?${qs.toString()}` : ""}`, {
        credentials: "same-origin",
      });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      if (!res.ok) return;
      const data = await res.json();
      if (data.ok) renderState(data);
    } catch {
      setFeedback("Unable to load time clock data.", false);
    }
  };

  if (clockInBtn) {
    clockInBtn.addEventListener("click", async () => {
      clockInBtn.disabled = true;
      setFeedback("");
      try {
        const res = await fetch("/api/timeclock/clock-in", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ note: noteInput ? noteInput.value.trim() : "" }),
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok || !data.ok) {
          setFeedback(data.error || "Could not clock in.", false);
          return;
        }
        if (noteInput) noteInput.value = "";
        setFeedback("Clocked in! Your shift timer is running.", true);
        await loadTimeClock();
      } catch {
        setFeedback("Network error clocking in.", false);
      } finally {
        clockInBtn.disabled = false;
      }
    });
  }

  if (clockOutBtn) {
    clockOutBtn.addEventListener("click", async () => {
      clockOutBtn.disabled = true;
      setFeedback("");
      try {
        const res = await fetch("/api/timeclock/clock-out", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ note: noteInput ? noteInput.value.trim() : "" }),
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok || !data.ok) {
          setFeedback(data.error || "Could not clock out.", false);
          return;
        }
        if (noteInput) noteInput.value = "";
        const durText = data.entry ? formatHMS(data.entry.duration_seconds) : "";
        setFeedback(`Clocked out! Shift recorded${durText ? ` (${durText})` : ""}.`, true);
        await loadTimeClock();
      } catch {
        setFeedback("Network error clocking out.", false);
      } finally {
        clockOutBtn.disabled = false;
      }
    });
  }

  if (refreshBtn) refreshBtn.addEventListener("click", loadTimeClock);
  if (userFilter) userFilter.addEventListener("change", loadTimeClock);

  setInterval(updateLiveTickers, 1000);
  await loadTimeClock();
}

async function initFilesPage() {
  const navUserEl = document.getElementById("nav-username");
  const fileInput = document.getElementById("drive-file-input");
  const uploadBtn = document.getElementById("drive-upload-btn");
  const newFolderBtn = document.getElementById("drive-new-folder-btn");
  const refreshBtn = document.getElementById("drive-refresh-btn");
  const statStorageEl = document.getElementById("drive-stat-storage");
  const quotaBarEl = document.getElementById("drive-quota-bar");
  const statFilesEl = document.getElementById("drive-stat-files");
  const statFoldersEl = document.getElementById("drive-stat-folders");
  const statSharedEl = document.getElementById("drive-stat-shared");
  const tabBtns = document.querySelectorAll("[data-drive-view]");
  const searchForm = document.getElementById("drive-search-form");
  const searchInput = document.getElementById("drive-search-input");
  const searchClearBtn = document.getElementById("drive-search-clear");
  const breadcrumbsEl = document.getElementById("drive-breadcrumbs");
  const dropzoneEl = document.getElementById("drive-dropzone");
  const feedbackEl = document.getElementById("drive-feedback");
  const colOwner = document.getElementById("drive-col-owner");
  const listBody = document.getElementById("drive-list-body");
  const previewModal = document.getElementById("drive-preview-modal");
  const previewTitle = document.getElementById("drive-preview-title");
  const previewMeta = document.getElementById("drive-preview-meta");
  const previewOpenTab = document.getElementById("drive-preview-open-tab");
  const previewDownload = document.getElementById("drive-preview-download");
  const previewBody = document.getElementById("drive-preview-body");

  let myUserId = null;
  let isAdmin = false;
  let currentView = "my";
  let currentFolderId = null;
  let currentQuery = "";
  let allFolders = [];

  const setFeedback = (msg, isSuccess = true) => {
    if (!feedbackEl) return;
    feedbackEl.textContent = msg;
    feedbackEl.classList.toggle("is-success", isSuccess);
    feedbackEl.hidden = !msg;
  };

  const closeFilePreview = () => {
    if (!previewModal) return;
    previewModal.hidden = true;
    if (previewBody) previewBody.replaceChildren();
  };

  const openFilePreview = async (file) => {
    if (!previewModal || !previewBody || !file || !file.preview_url) return;
    if (previewTitle) previewTitle.textContent = file.filename;
    if (previewMeta) {
      previewMeta.textContent = `${formatBytes(file.size_bytes)} \u2022 ${file.content_type || "file"}`;
    }
    if (previewOpenTab) previewOpenTab.href = file.preview_url;
    if (previewDownload) previewDownload.href = file.download_url;

    previewBody.replaceChildren();
    previewModal.hidden = false;

    if (file.preview_kind === "image") {
      const img = document.createElement("img");
      img.className = "drive-preview-img";
      img.src = file.preview_url;
      img.alt = file.filename;
      previewBody.appendChild(img);
    } else if (file.preview_kind === "pdf") {
      const frame = document.createElement("iframe");
      frame.className = "drive-preview-pdf";
      frame.src = file.preview_url;
      frame.title = file.filename;
      previewBody.appendChild(frame);
    } else if (file.preview_kind === "text") {
      const loading = document.createElement("p");
      loading.className = "mail-empty";
      loading.textContent = "Loading text file...";
      previewBody.appendChild(loading);
      try {
        const res = await fetch(file.preview_url, { credentials: "same-origin" });
        if (!res.ok) {
          loading.textContent = "Could not load text preview.";
          return;
        }
        const text = await res.text();
        const pre = document.createElement("pre");
        pre.className = "drive-preview-text";
        pre.textContent = text;
        previewBody.replaceChildren(pre);
      } catch {
        loading.textContent = "Network error loading text preview.";
      }
    }
  };

  document.querySelectorAll("[data-close-drive-preview]").forEach((el) => {
    el.addEventListener("click", closeFilePreview);
  });
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && previewModal && !previewModal.hidden) {
      closeFilePreview();
    }
  });

  const formatBytes = (bytes) => {
    const n = Math.max(0, Number(bytes) || 0);
    if (n < 1024) return `${n} B`;
    if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
    if (n < 1024 * 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(1)} MB`;
    return `${(n / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  };

  const fileTypeTag = (filename, ctype) => {
    const ext = (filename || "").split(".").pop().toLowerCase();
    const ct = (ctype || "").toLowerCase();
    if (ct.startsWith("image/") || ["png", "jpg", "jpeg", "gif", "webp", "svg"].includes(ext)) return "IMG";
    if (ct === "application/pdf" || ext === "pdf") return "PDF";
    if (["zip", "tar", "gz", "7z", "rar"].includes(ext)) return "ZIP";
    if (["doc", "docx", "odt", "rtf", "xls", "xlsx", "csv", "ppt", "pptx"].includes(ext)) return "DOC";
    if (ct.startsWith("text/") || ["txt", "md", "json", "py", "js", "css", "html", "sql", "log"].includes(ext)) return "TXT";
    if (ct.startsWith("audio/") || ct.startsWith("video/")) return "MEDIA";
    return "FILE";
  };

  try {
    const res = await fetch("/api/me", { credentials: "same-origin" });
    if (!res.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await res.json();
    myUserId = me.id;
    isAdmin = Boolean(me.is_admin);
    if (navUserEl) navUserEl.textContent = me.email || me.username;
    if (isAdmin) {
      document.querySelectorAll("[data-admin-only]").forEach((el) => {
        el.hidden = false;
      });
    }
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const updateUsage = (usage) => {
    if (!usage) return;
    const used = Number(usage.used_bytes || 0);
    const quota = Math.max(1, Number(usage.quota_bytes || 500 * 1024 * 1024));
    const pct = Math.min(100, Math.round((used / quota) * 100));
    if (statStorageEl) statStorageEl.textContent = `${formatBytes(used)} / ${formatBytes(quota)}`;
    if (quotaBarEl) {
      quotaBarEl.style.width = `${pct}%`;
      quotaBarEl.classList.toggle("is-warn", pct >= 85);
    }
    if (statFilesEl) statFilesEl.textContent = String(usage.file_count || 0);
    if (statFoldersEl) statFoldersEl.textContent = String(usage.folder_count || 0);
    if (statSharedEl) statSharedEl.textContent = String(usage.shared_count || 0);
  };

  const renderBreadcrumbs = (crumbs) => {
    if (!breadcrumbsEl) return;
    breadcrumbsEl.replaceChildren();
    if (currentView === "shared") {
      const span = document.createElement("span");
      span.className = "drive-crumb is-current";
      span.textContent = "Shared with Team";
      breadcrumbsEl.appendChild(span);
      return;
    }

    const rootBtn = document.createElement("button");
    rootBtn.type = "button";
    rootBtn.className = `drive-crumb${currentFolderId === null && !currentQuery ? " is-current" : ""}`;
    rootBtn.textContent = "My Files";
    rootBtn.addEventListener("click", () => {
      currentFolderId = null;
      currentQuery = "";
      if (searchInput) searchInput.value = "";
      if (searchClearBtn) searchClearBtn.hidden = true;
      loadDrive();
    });
    breadcrumbsEl.appendChild(rootBtn);

    if (currentQuery) {
      const sep = document.createElement("span");
      sep.className = "drive-crumb-sep";
      sep.textContent = "/";
      const searchTag = document.createElement("span");
      searchTag.className = "drive-crumb is-current";
      searchTag.textContent = `Search: "${currentQuery}"`;
      breadcrumbsEl.append(sep, searchTag);
      return;
    }

    (crumbs || []).forEach((c, idx) => {
      const sep = document.createElement("span");
      sep.className = "drive-crumb-sep";
      sep.textContent = "/";
      const btn = document.createElement("button");
      btn.type = "button";
      const isLast = idx === crumbs.length - 1;
      btn.className = `drive-crumb${isLast ? " is-current" : ""}`;
      btn.textContent = c.name;
      btn.addEventListener("click", () => {
        currentFolderId = c.id;
        loadDrive();
      });
      breadcrumbsEl.append(sep, btn);
    });
  };

  const uploadFileList = async (files) => {
    if (!files || files.length === 0) return;
    const fd = new FormData();
    if (currentView === "my" && currentFolderId !== null) {
      fd.append("folder_id", String(currentFolderId));
    }
    Array.from(files).forEach((f) => fd.append("files", f));

    if (uploadBtn) {
      uploadBtn.disabled = true;
      uploadBtn.textContent = "Uploading...";
    }
    setFeedback("");
    try {
      const res = await fetch("/api/drive/upload", {
        method: "POST",
        credentials: "same-origin",
        body: fd,
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        setFeedback(data.error || "Upload failed.", false);
        return;
      }
      const n = (data.files || []).length;
      setFeedback(`Uploaded ${n} file${n === 1 ? "" : "s"}.`, true);
      if (currentView === "shared") {
        currentView = "my";
        syncTabUI();
      }
      await loadDrive();
    } catch {
      setFeedback("Network error uploading files.", false);
    } finally {
      if (uploadBtn) {
        uploadBtn.disabled = false;
        uploadBtn.textContent = "+ Upload Files";
      }
      if (fileInput) fileInput.value = "";
    }
  };

  const syncTabUI = () => {
    tabBtns.forEach((btn) => {
      const active = btn.dataset.driveView === currentView;
      btn.classList.toggle("is-active", active);
      btn.setAttribute("aria-selected", String(active));
    });
    const isMy = currentView === "my";
    if (newFolderBtn) newFolderBtn.hidden = !isMy;
    if (dropzoneEl) dropzoneEl.hidden = !isMy;
    if (colOwner) colOwner.hidden = isMy;
  };

  const renderRows = (data) => {
    updateUsage(data.usage);
    renderBreadcrumbs(data.breadcrumbs);
    allFolders = Array.isArray(data.all_folders) ? data.all_folders : [];

    if (!listBody) return;
    listBody.replaceChildren();

    const folders = Array.isArray(data.folders) ? data.folders : [];
    const files = Array.isArray(data.files) ? data.files : [];
    const colSpan = currentView === "shared" ? 6 : 5;

    if (folders.length === 0 && files.length === 0) {
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = colSpan;
      td.className = "mail-empty";
      td.textContent =
        currentView === "shared"
          ? "No files have been shared with the team yet."
          : currentQuery
            ? "No matching files or folders found."
            : "This folder is empty. Click + Upload Files or drop files above.";
      tr.appendChild(td);
      listBody.appendChild(tr);
      return;
    }

    folders.forEach((folder) => {
      const tr = document.createElement("tr");

      const tdName = document.createElement("td");
      const openBtn = document.createElement("button");
      openBtn.type = "button";
      openBtn.className = "drive-item-btn";
      const badge = document.createElement("span");
      badge.className = "drive-type-pill drive-type-folder";
      badge.textContent = "DIR";
      const nameSpan = document.createElement("span");
      nameSpan.textContent = folder.name;
      openBtn.append(badge, nameSpan);
      openBtn.addEventListener("click", () => {
        currentQuery = "";
        if (searchInput) searchInput.value = "";
        if (searchClearBtn) searchClearBtn.hidden = true;
        currentFolderId = folder.id;
        loadDrive();
      });
      tdName.appendChild(openBtn);

      const tdSize = document.createElement("td");
      tdSize.textContent = "Folder";

      const tdShare = document.createElement("td");
      tdShare.textContent = "-";

      const tdDate = document.createElement("td");
      tdDate.textContent = folder.created_at || "-";

      const tdAct = document.createElement("td");
      const wrap = document.createElement("div");
      wrap.className = "row-actions";

      const renBtn = document.createElement("button");
      renBtn.type = "button";
      renBtn.className = "nav-btn";
      renBtn.textContent = "Rename";
      renBtn.addEventListener("click", async () => {
        const next = window.prompt("Rename folder:", folder.name);
        if (next === null || !next.trim()) return;
        try {
          const res = await fetch(`/api/drive/folders/${folder.id}`, {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            credentials: "same-origin",
            body: JSON.stringify({ name: next.trim() }),
          });
          const out = await res.json().catch(() => ({}));
          if (!res.ok || !out.ok) {
            setFeedback(out.error || "Could not rename folder.", false);
            return;
          }
          setFeedback(`Renamed folder to "${out.folder.name}".`, true);
          await loadDrive();
        } catch {
          setFeedback("Network error renaming folder.", false);
        }
      });

      const delBtn = document.createElement("button");
      delBtn.type = "button";
      delBtn.className = "nav-btn nav-btn-danger";
      delBtn.textContent = "Delete";
      delBtn.addEventListener("click", async () => {
        if (!window.confirm(`Delete folder "${folder.name}" and all files inside it?`)) return;
        try {
          const res = await fetch(`/api/drive/folders/${folder.id}`, {
            method: "DELETE",
            credentials: "same-origin",
          });
          const out = await res.json().catch(() => ({}));
          if (!res.ok || !out.ok) {
            setFeedback(out.error || "Could not delete folder.", false);
            return;
          }
          setFeedback(`Deleted folder "${folder.name}".`, true);
          await loadDrive();
        } catch {
          setFeedback("Network error deleting folder.", false);
        }
      });

      wrap.append(renBtn, delBtn);
      tdAct.appendChild(wrap);
      tr.append(tdName, tdSize, tdShare, tdDate, tdAct);
      listBody.appendChild(tr);
    });

    files.forEach((file) => {
      const tr = document.createElement("tr");
      const isOwner = file.owner_id === myUserId;

      const tdName = document.createElement("td");
      const canPreview = Boolean(file.preview_kind && file.preview_url);
      if (canPreview) {
        const viewTitleBtn = document.createElement("button");
        viewTitleBtn.type = "button";
        viewTitleBtn.className = "drive-item-btn";
        const pill = document.createElement("span");
        pill.className = "drive-type-pill";
        pill.textContent = fileTypeTag(file.filename, file.content_type);
        const nameSpan = document.createElement("span");
        nameSpan.textContent = file.filename;
        viewTitleBtn.append(pill, nameSpan);
        viewTitleBtn.addEventListener("click", () => openFilePreview(file));
        tdName.appendChild(viewTitleBtn);
      } else {
        const link = document.createElement("a");
        link.className = "drive-item-btn";
        link.href = file.download_url;
        const pill = document.createElement("span");
        pill.className = "drive-type-pill";
        pill.textContent = fileTypeTag(file.filename, file.content_type);
        const nameSpan = document.createElement("span");
        nameSpan.textContent = file.filename;
        link.append(pill, nameSpan);
        tdName.appendChild(link);
      }
      tr.appendChild(tdName);

      if (currentView === "shared") {
        const tdOwner = document.createElement("td");
        tdOwner.textContent = file.owner_username || "-";
        tr.appendChild(tdOwner);
      }

      const tdSize = document.createElement("td");
      tdSize.textContent = formatBytes(file.size_bytes);

      const tdShare = document.createElement("td");
      const shareBadge = document.createElement("span");
      shareBadge.className = `badge ${file.is_shared ? "badge-unban" : "badge-muted"}`;
      shareBadge.textContent = file.is_shared ? "SHARED" : "PRIVATE";
      tdShare.appendChild(shareBadge);

      const tdDate = document.createElement("td");
      tdDate.textContent = file.updated_at || file.created_at || "-";

      const tdAct = document.createElement("td");
      const wrap = document.createElement("div");
      wrap.className = "row-actions";

      if (canPreview) {
        const viewBtn = document.createElement("button");
        viewBtn.type = "button";
        viewBtn.className = "nav-btn nav-btn-accent";
        viewBtn.textContent = "View";
        viewBtn.addEventListener("click", () => openFilePreview(file));
        wrap.appendChild(viewBtn);
      }

      const dlLink = document.createElement("a");
      dlLink.className = "nav-btn btn-link";
      dlLink.href = file.download_url;
      dlLink.textContent = "Download";
      wrap.appendChild(dlLink);

      if (isOwner) {
        const shareBtn = document.createElement("button");
        shareBtn.type = "button";
        shareBtn.className = `nav-btn${file.is_shared ? " nav-btn-accent" : ""}`;
        shareBtn.textContent = file.is_shared ? "Unshare" : "Share";
        shareBtn.addEventListener("click", async () => {
          try {
            const res = await fetch(`/api/drive/files/${file.id}/share`, {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              credentials: "same-origin",
              body: JSON.stringify({ shared: !file.is_shared }),
            });
            const out = await res.json().catch(() => ({}));
            if (!res.ok || !out.ok) {
              setFeedback(out.error || "Could not update sharing.", false);
              return;
            }
            setFeedback(
              out.file.is_shared
                ? `Shared "${out.file.filename}" with team and created share link.`
                : `Unshared "${out.file.filename}" (link revoked).`,
              true
            );
            await loadDrive();
          } catch {
            setFeedback("Network error updating sharing.", false);
          }
        });
        wrap.appendChild(shareBtn);

        if (file.is_shared && file.share_url) {
          const copyBtn = document.createElement("button");
          copyBtn.type = "button";
          copyBtn.className = "nav-btn";
          copyBtn.textContent = "Copy Link";
          copyBtn.addEventListener("click", async () => {
            const fullUrl = `${window.location.origin}${file.share_url}`;
            try {
              if (navigator.clipboard && navigator.clipboard.writeText) {
                await navigator.clipboard.writeText(fullUrl);
                setFeedback(`Copied share link: ${fullUrl}`, true);
              } else {
                window.prompt("Copy share link:", fullUrl);
              }
            } catch {
              window.prompt("Copy share link:", fullUrl);
            }
          });
          wrap.appendChild(copyBtn);
        }

        if (currentView === "my" && (allFolders.length > 0 || file.folder_id !== null)) {
          const moveSelect = document.createElement("select");
          moveSelect.className = "fmt-select drive-move-select";
          moveSelect.setAttribute("aria-label", `Move ${file.filename} to folder`);

          const ph = document.createElement("option");
          ph.value = "__placeholder__";
          ph.textContent = "Move to...";
          ph.selected = true;
          moveSelect.appendChild(ph);

          const rootOpt = document.createElement("option");
          rootOpt.value = "";
          rootOpt.textContent = "My Files (Root)";
          moveSelect.appendChild(rootOpt);

          allFolders.forEach((f) => {
            const opt = document.createElement("option");
            opt.value = String(f.id);
            opt.textContent = f.name;
            moveSelect.appendChild(opt);
          });

          moveSelect.addEventListener("change", async () => {
            if (moveSelect.value === "__placeholder__") return;
            const targetFolder = moveSelect.value === "" ? null : Number(moveSelect.value);
            try {
              const res = await fetch(`/api/drive/files/${file.id}`, {
                method: "PATCH",
                headers: { "Content-Type": "application/json" },
                credentials: "same-origin",
                body: JSON.stringify({ folder_id: targetFolder }),
              });
              const out = await res.json().catch(() => ({}));
              if (!res.ok || !out.ok) {
                setFeedback(out.error || "Could not move file.", false);
                moveSelect.value = "__placeholder__";
                return;
              }
              setFeedback(`Moved "${file.filename}".`, true);
              await loadDrive();
            } catch {
              setFeedback("Network error moving file.", false);
              moveSelect.value = "__placeholder__";
            }
          });
          wrap.appendChild(moveSelect);
        }

        const renBtn = document.createElement("button");
        renBtn.type = "button";
        renBtn.className = "nav-btn";
        renBtn.textContent = "Rename";
        renBtn.addEventListener("click", async () => {
          const next = window.prompt("Rename file:", file.filename);
          if (next === null || !next.trim()) return;
          try {
            const res = await fetch(`/api/drive/files/${file.id}`, {
              method: "PATCH",
              headers: { "Content-Type": "application/json" },
              credentials: "same-origin",
              body: JSON.stringify({ filename: next.trim() }),
            });
            const out = await res.json().catch(() => ({}));
            if (!res.ok || !out.ok) {
              setFeedback(out.error || "Could not rename file.", false);
              return;
            }
            setFeedback(`Renamed file to "${out.file.filename}".`, true);
            await loadDrive();
          } catch {
            setFeedback("Network error renaming file.", false);
          }
        });
        wrap.appendChild(renBtn);
      }

      if (isOwner || (isAdmin && file.is_shared)) {
        const delBtn = document.createElement("button");
        delBtn.type = "button";
        delBtn.className = "nav-btn nav-btn-danger";
        delBtn.textContent = "Delete";
        delBtn.addEventListener("click", async () => {
          if (!window.confirm(`Delete "${file.filename}" permanently?`)) return;
          try {
            const res = await fetch(`/api/drive/files/${file.id}`, {
              method: "DELETE",
              credentials: "same-origin",
            });
            const out = await res.json().catch(() => ({}));
            if (!res.ok || !out.ok) {
              setFeedback(out.error || "Could not delete file.", false);
              return;
            }
            setFeedback(`Deleted "${file.filename}".`, true);
            await loadDrive();
          } catch {
            setFeedback("Network error deleting file.", false);
          }
        });
        wrap.appendChild(delBtn);
      }

      tdAct.appendChild(wrap);
      tr.append(tdSize, tdShare, tdDate, tdAct);
      listBody.appendChild(tr);
    });
  };

  const loadDrive = async () => {
    const qs = new URLSearchParams({ view: currentView });
    if (currentView === "my" && currentFolderId !== null) {
      qs.set("folder_id", String(currentFolderId));
    }
    if (currentQuery) {
      qs.set("q", currentQuery);
    }
    try {
      const res = await fetch(`/api/drive?${qs.toString()}`, { credentials: "same-origin" });
      if (res.status === 401) {
        window.location.href = "/portal.html";
        return;
      }
      if (!res.ok) {
        if (res.status === 404 && currentFolderId !== null) {
          currentFolderId = null;
          await loadDrive();
        }
        return;
      }
      const data = await res.json();
      if (data.ok) renderRows(data);
    } catch {
      setFeedback("Unable to load files.", false);
    }
  };

  if (uploadBtn && fileInput) {
    uploadBtn.addEventListener("click", () => fileInput.click());
    fileInput.addEventListener("change", () => uploadFileList(fileInput.files));
  }

  if (dropzoneEl) {
    ["dragenter", "dragover"].forEach((ev) => {
      dropzoneEl.addEventListener(ev, (e) => {
        e.preventDefault();
        dropzoneEl.classList.add("is-dragover");
      });
    });
    ["dragleave", "drop"].forEach((ev) => {
      dropzoneEl.addEventListener(ev, (e) => {
        e.preventDefault();
        dropzoneEl.classList.remove("is-dragover");
      });
    });
    dropzoneEl.addEventListener("drop", (e) => {
      if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length > 0) {
        uploadFileList(e.dataTransfer.files);
      }
    });
  }

  if (newFolderBtn) {
    newFolderBtn.addEventListener("click", async () => {
      const name = window.prompt("New folder name:");
      if (name === null || !name.trim()) return;
      try {
        const res = await fetch("/api/drive/folders", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          credentials: "same-origin",
          body: JSON.stringify({ name: name.trim(), parent_id: currentFolderId }),
        });
        const out = await res.json().catch(() => ({}));
        if (!res.ok || !out.ok) {
          setFeedback(out.error || "Could not create folder.", false);
          return;
        }
        setFeedback(`Created folder "${out.folder.name}".`, true);
        await loadDrive();
      } catch {
        setFeedback("Network error creating folder.", false);
      }
    });
  }

  tabBtns.forEach((btn) => {
    btn.addEventListener("click", () => {
      currentView = btn.dataset.driveView || "my";
      if (currentView === "shared") currentFolderId = null;
      syncTabUI();
      loadDrive();
    });
  });

  if (searchForm) {
    searchForm.addEventListener("submit", (e) => {
      e.preventDefault();
      currentQuery = (searchInput ? searchInput.value : "").trim();
      if (searchClearBtn) searchClearBtn.hidden = !currentQuery;
      loadDrive();
    });
  }

  if (searchClearBtn) {
    searchClearBtn.addEventListener("click", () => {
      currentQuery = "";
      if (searchInput) searchInput.value = "";
      searchClearBtn.hidden = true;
      loadDrive();
    });
  }

  if (refreshBtn) refreshBtn.addEventListener("click", loadDrive);

  syncTabUI();
  await loadDrive();
}

async function initCalendarPage() {
  const navUserEl = document.getElementById("nav-username");
  const feedbackEl = document.getElementById("cal-feedback");
  const eventsListEl = document.getElementById("cal-events-list");
  const contactsListEl = document.getElementById("cal-contacts-list");
  const calSelectEl = document.getElementById("cal-calendar");
  const eventForm = document.getElementById("cal-event-form");
  const contactForm = document.getElementById("cal-contact-form");
  const newCalBtn = document.getElementById("cal-new-calendar-btn");
  const refreshBtn = document.getElementById("cal-refresh-btn");
  const principalUrlEl = document.getElementById("dav-principal-url");
  const caldavUrlEl = document.getElementById("dav-caldav-url");
  const carddavUrlEl = document.getElementById("dav-carddav-url");
  const icsUrlEl = document.getElementById("dav-ics-url");

  const setFeedback = (msg) => {
    if (!feedbackEl) return;
    feedbackEl.textContent = msg;
    feedbackEl.hidden = !msg;
  };

  try {
    const meRes = await fetch("/api/me", { credentials: "same-origin" });
    if (!meRes.ok) {
      window.location.href = "/portal.html";
      return;
    }
    const me = await meRes.json();
    if (navUserEl) navUserEl.textContent = me.email || me.username;
    if (me.is_admin) {
      document.querySelectorAll("[data-admin-only]").forEach((el) => { el.hidden = false; });
    }
  } catch {
    window.location.href = "/portal.html";
    return;
  }

  const panels = {
    events: document.getElementById("cal-panel-events"),
    contacts: document.getElementById("cal-panel-contacts"),
    setup: document.getElementById("cal-panel-setup"),
  };
  document.querySelectorAll("[data-cal-tab]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const target = btn.dataset.calTab;
      document.querySelectorAll("[data-cal-tab]").forEach((b) => b.classList.toggle("is-active", b === btn));
      Object.entries(panels).forEach(([k, p]) => { if (p) p.hidden = k !== target; });
    });
  });

  const loadCalendar = async () => {
    const res = await fetch("/api/calendar/events", { credentials: "same-origin" });
    if (!res.ok) return;
    const data = await res.json();
    if (principalUrlEl && data.principal_url) principalUrlEl.textContent = data.principal_url;
    if (caldavUrlEl && data.caldav_url) caldavUrlEl.textContent = data.caldav_url;
    if (carddavUrlEl && data.carddav_url) carddavUrlEl.textContent = data.carddav_url;
    if (icsUrlEl && data.ics_url) icsUrlEl.textContent = data.ics_url;

    if (calSelectEl && Array.isArray(data.calendars)) {
      const prev = calSelectEl.value;
      calSelectEl.replaceChildren();
      data.calendars.forEach((c) => {
        const opt = document.createElement("option");
        opt.value = String(c.id);
        opt.textContent = c.name;
        calSelectEl.appendChild(opt);
      });
      if (prev) calSelectEl.value = prev;
    }

    if (eventsListEl) {
      eventsListEl.replaceChildren();
      const events = data.events || [];
      if (events.length === 0) {
        const p = document.createElement("p");
        p.className = "mail-empty";
        p.textContent = "No events or reminders yet. Add one here or from Apple Calendar / Reminders.";
        eventsListEl.appendChild(p);
      } else {
        events.forEach((ev) => {
          const row = document.createElement("div");
          row.className = "cal-item";
          if (ev.calendar_color) row.style.borderLeftColor = ev.calendar_color;

          const info = document.createElement("div");
          const title = document.createElement("div");
          title.className = "cal-item-title";
          const prefix = ev.component_type === "VTODO" ? "[Reminder] " : "";
          title.textContent = `${prefix}${ev.summary || "(Untitled)"}`;

          const meta = document.createElement("div");
          meta.className = "cal-item-meta";
          const pieces = [ev.calendar_name, ev.dtstart, ev.location].filter(Boolean);
          meta.textContent = pieces.join(" · ");

          info.append(title, meta);
          if (ev.description) {
            const desc = document.createElement("div");
            desc.className = "cal-item-meta";
            desc.textContent = ev.description;
            info.appendChild(desc);
          }

          const del = document.createElement("button");
          del.type = "button";
          del.className = "nav-btn nav-btn-danger";
          del.textContent = "Delete";
          del.addEventListener("click", async () => {
            await fetch(`/api/calendar/events/${ev.id}`, { method: "DELETE", credentials: "same-origin" });
            setFeedback("Deleted calendar item.");
            await loadCalendar();
          });

          row.append(info, del);
          eventsListEl.appendChild(row);
        });
      }
    }
  };

  const loadContacts = async () => {
    const res = await fetch("/api/contacts", { credentials: "same-origin" });
    if (!res.ok) return;
    const data = await res.json();
    if (!contactsListEl) return;
    contactsListEl.replaceChildren();
    const list = data.contacts || [];
    if (list.length === 0) {
      const p = document.createElement("p");
      p.className = "mail-empty";
      p.textContent = "No contacts yet. Add one here or sync from Apple Contacts.";
      contactsListEl.appendChild(p);
      return;
    }
    list.forEach((ct) => {
      const row = document.createElement("div");
      row.className = "cal-item";
      const info = document.createElement("div");
      const name = document.createElement("div");
      name.className = "cal-item-title";
      name.textContent = ct.full_name || ct.email || "(Unnamed)";
      const meta = document.createElement("div");
      meta.className = "cal-item-meta";
      meta.textContent = [ct.email, ct.phone, ct.org].filter(Boolean).join(" · ");
      info.append(name, meta);

      const del = document.createElement("button");
      del.type = "button";
      del.className = "nav-btn nav-btn-danger";
      del.textContent = "Delete";
      del.addEventListener("click", async () => {
        await fetch(`/api/contacts/${ct.id}`, { method: "DELETE", credentials: "same-origin" });
        setFeedback("Deleted contact.");
        await loadContacts();
      });

      row.append(info, del);
      contactsListEl.appendChild(row);
    });
  };

  if (eventForm) {
    eventForm.addEventListener("submit", async (e) => {
      e.preventDefault();
      const payload = {
        component_type: document.getElementById("cal-type").value,
        calendar_id: Number(calSelectEl.value || 0) || undefined,
        summary: document.getElementById("cal-summary").value.trim(),
        dtstart: document.getElementById("cal-start").value,
        dtend: document.getElementById("cal-end").value,
        location: document.getElementById("cal-location").value.trim(),
        description: document.getElementById("cal-desc").value.trim(),
      };
      const res = await fetch("/api/calendar/events", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify(payload),
      });
      if (res.ok) {
        eventForm.reset();
        setFeedback("Saved! It will sync automatically to Apple Calendar / Reminders.");
        await loadCalendar();
      } else {
        const err = await res.json().catch(() => ({}));
        setFeedback(err.error || "Could not save event.");
      }
    });
  }

  if (contactForm) {
    contactForm.addEventListener("submit", async (e) => {
      e.preventDefault();
      const payload = {
        full_name: document.getElementById("ct-name").value.trim(),
        email: document.getElementById("ct-email").value.trim(),
        phone: document.getElementById("ct-phone").value.trim(),
        org: document.getElementById("ct-org").value.trim(),
      };
      const res = await fetch("/api/contacts", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify(payload),
      });
      if (res.ok) {
        contactForm.reset();
        setFeedback("Contact saved! It will sync automatically to Apple Contacts.");
        await loadContacts();
      } else {
        const err = await res.json().catch(() => ({}));
        setFeedback(err.error || "Could not save contact.");
      }
    });
  }

  if (newCalBtn) {
    newCalBtn.addEventListener("click", async () => {
      const name = window.prompt("New calendar name (e.g. Work, Family):");
      if (!name || !name.trim()) return;
      const res = await fetch("/api/calendar/calendars", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "same-origin",
        body: JSON.stringify({ name: name.trim() }),
      });
      if (res.ok) {
        setFeedback(`Created calendar "${name.trim()}".`);
        await loadCalendar();
      }
    });
  }

  if (refreshBtn) {
    refreshBtn.addEventListener("click", () => {
      loadCalendar();
      loadContacts();
    });
  }

  await Promise.all([loadCalendar(), loadContacts()]);
}
