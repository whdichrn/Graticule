(() => {
  "use strict";
  const G = (window.GraticuleApp = window.GraticuleApp || {});

  const state = {
    bootstrap: null,
    currentDir: null,
    dirParent: null,
    datasets: new Map(), // path -> meta
    expandedDatasets: new Set(),
    expandedGroups: new Set(),
    collapsedGroups: new Set(),
    inspected: null, // {kind: 'dataset'|'group'|'variable', path, isPlotable?, groupPath?, varName?}
    plotted: null,   // {path, varName, config, render, hover}
    history: [],     // [{label, region, projection, projection_mode, title}]
    historyIndex: -1,
    mode: "pan",
    scale: 1,
    offsetX: 0,
    offsetY: 0,
    imgW: 0,
    imgH: 0,
    drag: null,
    selectStart: null,
    selectExact: false,
    hoverTimer: null,
    renderTimer: null,
    renderGen: 0,
    lastScript: "",
    activeTab: "info",
    recommendations: [],
    advancedOpen: false,
    filesExpanded: true,
    datasetsExpanded: true,
    lastDirEntries: [],
    cnBorderStatus: null,
    cnDownloading: false,
    serverStopped: false,
  };

  const paletteStops = {
    panoply: ["rgb(8,36,166)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    turbo: ["rgb(48,18,59)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    categorical: ["rgb(31,120,181)", "rgb(255,128,13)", "rgb(43,161,43)", "rgb(214,38,41)", "rgb(148,102,189)", "rgb(23,191,207)"],
  };

  function paletteGradient(name, reverse = false) {
    const key = String(name || "").trim().toLowerCase();
    const raw = G.paletteStops[key] || ["#5856d6", "#007aff", "#30b0c7", "#ff9500", "#ff3b30"];
    const stops = reverse ? [...raw].reverse() : raw;
    return `linear-gradient(90deg, ${stops.join(", ")})`;
  }

  function appendGmtConf(existing, pair) {
    const key = pair.split("=")[0].trim();
    const entries = String(existing || "")
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s && !s.startsWith(`${key}=`));
    entries.push(pair);
    return entries.join(", ");
  }

  const $ = (id) => document.getElementById(id);

  async function apiPost(path, body) {
    const res = await fetch(path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body || {}),
    });
    const payload = await res.json().catch(() => ({ ok: false, error: `HTTP ${res.status}` }));
    if (!res.ok || !payload.ok) {
      throw new Error(payload.error || `Request failed (${res.status})`);
    }
    return payload.result;
  }

  async function apiGet(path) {
    const res = await fetch(path);
    const payload = await res.json().catch(() => ({ ok: false, error: `HTTP ${res.status}` }));
    if (!res.ok || !payload.ok) {
      throw new Error(payload.error || `Request failed (${res.status})`);
    }
    return payload.result;
  }

  function showError(msg) {
    $("errorText").textContent = msg;
    $("errorBanner").classList.remove("hidden");
  }
  function clearError() {
    $("errorBanner").classList.add("hidden");
  }
  function setStatus(msg) {
    $("statusReadout").textContent = msg;
  }

  function formatAttrText(raw) {
    return String(raw ?? "")
      .replace(/\\r\\n/g, "\n")
      .replace(/\\n/g, "\n")
      .replace(/\\t/g, "\t");
  }

  function escapeHtml(s) {
    return String(s ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function formatSize(bytes) {
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)} KB`;
    if (bytes < 1024 ** 3) return `${(bytes / 1024 ** 2).toFixed(1)} MB`;
    return `${(bytes / 1024 ** 3).toFixed(2)} GB`;
  }

  function formatNum(value, maxDec = 4) {
    const n = Number(value);
    if (!Number.isFinite(n)) return String(value ?? "");
    const factor = 10 ** maxDec;
    const rounded = Math.round(n * factor) / factor;
    const cleaned = Math.abs(rounded) < 1e-12 ? 0 : rounded;
    if (Math.abs(cleaned - Math.round(cleaned)) < 1e-9) return String(Math.round(cleaned));
    return cleaned.toFixed(maxDec).replace(/\.?0+$/, "") || "0";
  }

  function formatRegion(r, isGeo) {
    if (!r || r.length !== 4) return "";
    if (!isGeo) return `X ${formatNum(r[0], 4)} – ${formatNum(r[1], 4)}, Y ${formatNum(r[2], 4)} – ${formatNum(r[3], 4)}`;
    return `${formatNum(r[0], 3)}° – ${formatNum(r[1], 3)}°, ${formatNum(r[2], 3)}° – ${formatNum(r[3], 3)}°`;
  }

  const PROJ_SINGLE_PREFIXES = new Set(["W", "R", "H", "N", "I", "Q", "M", "G", "A", "S", "T", "E", "F", "C", "L", "B"]);
  function splitProjPrefix(code) {
    const trimmed = String(code || "").trim();
    if (!trimmed || trimmed === "IntMollOcean") return null;
    const upper = trimmed.toUpperCase();
    if (upper.startsWith("KF") || upper.startsWith("KS")) {
      return { prefix: trimmed.slice(0, 2), body: trimmed.slice(2) };
    }
    if (upper[0] !== "X" && PROJ_SINGLE_PREFIXES.has(upper[0])) {
      return { prefix: trimmed.slice(0, 1), body: trimmed.slice(1) };
    }
    return null;
  }
  function supportsCentralMeridian(code) {
    return splitProjPrefix(code) !== null;
  }
  function extractCentralMeridian(code) {
    const sp = splitProjPrefix(code);
    if (!sp) return null;
    const parts = sp.body.split("/");
    if (parts.length < 2) return null;
    const num = Number(parts[0]);
    return Number.isFinite(num) ? num : null;
  }
  function applyingCentralMeridian(lon0, code) {
    const sp = splitProjPrefix(code);
    if (!sp) return code;
    const lonStr = formatNum(lon0, 6);
    const parts = sp.body.split("/");
    if (!parts.length) return code;
    if (parts.length === 1) return `${sp.prefix}${lonStr}/${parts[0]}`;
    parts[0] = lonStr;
    return sp.prefix + parts.join("/");
  }
  function shiftedGlobalRegion(region, lon0) {
    if (!region || region.length !== 4 || (region[1] - region[0]) < 359.0) return region;
    const s = region[2], n = region[3];
    if (Math.abs(lon0) < 1e-6) return [-180, 180, s, n];
    if (Math.abs(Math.abs(lon0) - 180) < 1e-6) return [0, 360, s, n];
    return [lon0 - 180, lon0 + 180, s, n];
  }

  function varGroupPath(name) {
    const idx = String(name || "").lastIndexOf("/");
    return idx > 0 ? name.slice(0, idx) : "";
  }
  function varShortName(name) {
    const idx = String(name || "").lastIndexOf("/");
    return idx >= 0 ? name.slice(idx + 1) : String(name || "");
  }

  function buildGridSpec(meta, v, slices) {
    const dims = v.slice_dims || [];
    const suffix = dims.length ? "[" + dims.map((d) => slices[d] || 0).join(",") + "]" : "";
    if (v.is_track) {
      const xVar = v.x_dim || "lon";
      const yVar = v.y_dim || "lat";
      return `${meta.file_path}?${xVar},${yVar},${v.name}`;
    }
    return `${meta.file_path}?${v.name}${suffix}`;
  }

  function decodeHover(b64, size) {
    if (!b64 || !size) return null;
    const bin = atob(b64);
    const buf = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) buf[i] = bin.charCodeAt(i);
    return { size, data: new Float32Array(buf.buffer) };
  }

  function sampleHoverCoord(hover, u, v) {
    if (!hover || u < 0 || u > 1 || v < 0 || v > 1) return null;
    const n = hover.size;
    const fx = u * (n - 1);
    const fy = v * (n - 1);
    const x0 = Math.min(n - 2, Math.floor(fx));
    const y0 = Math.min(n - 2, Math.floor(fy));
    const tx = fx - x0;
    const ty = fy - y0;
    const idx = (x, y) => (y * n + x) * 2;
    const p00 = idx(x0, y0), p10 = idx(x0 + 1, y0), p01 = idx(x0, y0 + 1), p11 = idx(x0 + 1, y0 + 1);
    const d = hover.data;
    const vals = [d[p00], d[p00 + 1], d[p10], d[p10 + 1], d[p01], d[p01 + 1], d[p11], d[p11 + 1]];
    if (!vals.every(Number.isFinite)) return null;
    if (Math.abs(vals[0] - vals[2]) > 180 || Math.abs(vals[4] - vals[6]) > 180) return null;
    const lon = (1 - tx) * (1 - ty) * vals[0] + tx * (1 - ty) * vals[2] + (1 - tx) * ty * vals[4] + tx * ty * vals[6];
    const lat = (1 - tx) * (1 - ty) * vals[1] + tx * (1 - ty) * vals[3] + (1 - tx) * ty * vals[5] + tx * ty * vals[7];
    return { lon, lat };
  }

  function defaultConfigFor(meta, v) {
    const region = (v.x_range && v.y_range) ? [v.x_range[0], v.x_range[1], v.y_range[0], v.y_range[1]] : null;
    const slices = {};
    for (const d of (v.slice_dims || [])) slices[d] = 0;
    const attrs = Object.fromEntries((v.attrs || []).map(([k, val]) => [k, val]));
    const unitRaw = String(attrs.units || "");
    const unitLow = unitRaw.trim().toLowerCase();
    const dimensionless = ["1", "none", "unitless", "-"].includes(unitLow);
    return {
      grid_spec: buildGridSpec(meta, v, slices),
      region,
      projection: v.is_geographic ? "Q16c" : "X16c/10c",
      cpt: v.default_cpt || "turbo",
      cpt_range: null,
      cpt_reverse: false,
      cpt_continuous: !v.is_categorical,
      cpt_categorical: Boolean(v.is_categorical),
      flag_values: v.flag_values || [],
      flag_meanings: v.flag_meanings || [],
      cpt_levels: 16,
      mask_mode: "none",
      mask_color: "gray90",
      show_coast: Boolean(v.is_geographic),
      show_borders: false,
      border_mode: "none",
      border_pen: "0.5p,gray25",
      show_grid: true,
      show_colorbar: true,
      colorbar_title: (v.is_categorical || dimensionless) ? "" : unitRaw,
      dpi: 150,
      title: v.display_title || v.name,
      projection_mode: v.is_geographic ? "auto" : "manual",
      is_geographic: Boolean(v.is_geographic),
      source_path: meta.file_path,
      variable_name: v.name,
      variable_description: ["standard_name", "long_name", "units", "comment", "description"].map((k) => attrs[k] || "").join(" ").trim(),
      slice_indices: slices,
      show_frame: true,
      frame_sides: "WSen",
      x_interval: 0,
      y_interval: 0,
      title_size: 14,
      annotation_size: 10,
      label_size: 11,
      symmetric_cpt: Boolean(v.default_symmetric),
      coast_resolution: "l",
      coast_pen: "0.4p,gray25",
      interpolation: v.is_categorical ? "n" : "c",
      nan_color: "gray90",
      preview: true,
      extra_args: "",
      gmt_conf: "",
      makecpt_args: "",
      coast_args: "",
      colorbar_args: "",
    };
  }


  Object.assign(G, {
    state,
    paletteStops,
    paletteGradient,
    appendGmtConf,
    $,
    apiPost,
    apiGet,
    showError,
    clearError,
    setStatus,
    formatAttrText,
    escapeHtml,
    formatSize,
    formatNum,
    formatRegion,
    supportsCentralMeridian,
    extractCentralMeridian,
    applyingCentralMeridian,
    shiftedGlobalRegion,
    varGroupPath,
    varShortName,
    buildGridSpec,
    decodeHover,
    sampleHoverCoord,
    defaultConfigFor,
  });
})();
