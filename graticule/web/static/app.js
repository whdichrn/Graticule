(() => {
  "use strict";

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

  let paletteStops = {
    panoply: ["rgb(8,36,166)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    turbo: ["rgb(48,18,59)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    categorical: ["rgb(31,120,181)", "rgb(255,128,13)", "rgb(43,161,43)", "rgb(214,38,41)", "rgb(148,102,189)", "rgb(23,191,207)"],
  };

  function paletteGradient(name, reverse = false) {
    const key = String(name || "").trim().toLowerCase();
    const raw = paletteStops[key] || ["#5856d6", "#007aff", "#30b0c7", "#ff9500", "#ff3b30"];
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

  function renderDirBreadcrumbs(rootDir, currentDir) {
    const box = $("dirBreadcrumbs");
    if (!box) return;
    box.innerHTML = "";
    const normRoot = (rootDir || "").replace(/\/+$/, "") || "/";
    const normCur = (currentDir || normRoot).replace(/\/+$/, "") || "/";
    const rootName = normRoot === "/" ? "/" : normRoot.split("/").pop();
    const segs = [{ label: rootName, path: normRoot }];
    if (normCur !== normRoot && normCur.startsWith(normRoot === "/" ? "/" : `${normRoot}/`)) {
      const rel = normCur.slice(normRoot === "/" ? 1 : normRoot.length + 1);
      let cursor = normRoot;
      for (const part of rel.split("/").filter(Boolean)) {
        cursor = cursor === "/" ? `/${part}` : `${cursor}/${part}`;
        segs.push({ label: part, path: cursor });
      }
    }
    segs.forEach((seg, idx) => {
      if (idx > 0) {
        const sep = document.createElement("span");
        sep.className = "crumb-sep";
        sep.textContent = "›";
        box.appendChild(sep);
      }
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "crumb-btn";
      btn.textContent = seg.label;
      btn.disabled = idx === segs.length - 1;
      btn.onclick = () => browseDir(seg.path);
      box.appendChild(btn);
    });
    box.scrollLeft = box.scrollWidth;
  }

  function renderFileList() {
    const q = ($("fileFilter")?.value || "").trim().toLowerCase();
    const list = $("fileList");
    list.innerHTML = "";
    const filtered = state.lastDirEntries.filter((entry) => !q || entry.name.toLowerCase().includes(q));
    if (!filtered.length) {
      list.innerHTML = `<div class="file-item muted">${state.lastDirEntries.length ? "No matching files." : "No supported datasets in this folder."}</div>`;
      return;
    }
    for (const entry of filtered) {
      const el = document.createElement("div");
      el.className = "file-item";
      const loaded = !entry.is_dir && state.datasets.has(entry.path);
      const icon = entry.is_dir ? "📁" : (loaded ? "✓" : "📄");
      const metaText = entry.is_dir ? "" : formatSize(entry.size);
      el.innerHTML = `<span class="file-icon${entry.is_dir ? " dir" : ""}">${icon}</span><span class="file-name">${escapeHtml(entry.name)}</span>${metaText ? `<span class="meta">${metaText}</span>` : ""}`;
      el.addEventListener("click", () => {
        if (entry.is_dir) browseDir(entry.path);
        else openDataset(entry.path);
      });
      list.appendChild(el);
    }
  }

  async function browseDir(dir) {
    try {
      const res = await apiGet(`/api/files?dir=${encodeURIComponent(dir || "")}`);
      state.currentDir = res.dir;
      state.dirParent = res.parent;
      state.lastDirEntries = res.entries || [];
      renderDirBreadcrumbs(res.root_dir || state.bootstrap?.root_dir || "", res.dir);
      $("dirUpBtn").disabled = !res.parent;
      renderFileList();
    } catch (err) {
      showError(err.message);
    }
  }

  async function openDataset(path, autoPlotIfSingle = true) {
    try {
      clearError();
      setStatus("Opening dataset…");
      const meta = state.datasets.get(path) || await apiPost("/api/open_dataset", { path });
      state.datasets.set(meta.file_path, meta);
      state.expandedDatasets.add(meta.file_path);
      updateDatasetCounts();
      renderFileList();
      const plottables = meta.variables.filter((v) => v.is_2d_plotable);
      if (autoPlotIfSingle && plottables.length === 1) {
        state.inspected = { kind: "variable", path: meta.file_path, varName: plottables[0].name };
        renderSidebarTree();
        await plotVariable(meta.file_path, plottables[0].name);
      } else {
        state.inspected = { kind: "dataset", path: meta.file_path };
        renderSidebarTree();
        switchTab("info");
        renderInfoPanel();
        setStatus(`${meta.file_name} loaded`);
      }
    } catch (err) {
      showError(err.message);
      setStatus("Open failed");
    }
  }

  function updateDatasetCounts() {
    const count = state.datasets.size;
    $("fileCount").textContent = `${count} file${count === 1 ? "" : "s"}`;
    $("datasetCount").textContent = count ? String(count) : "";
  }

  function closeDataset(path) {
    if (!state.datasets.has(path)) return;
    state.datasets.delete(path);
    state.expandedDatasets.delete(path);
    for (const k of [...state.expandedGroups]) {
      if (k.includes(`:${path}::`)) state.expandedGroups.delete(k);
    }
    for (const k of [...state.collapsedGroups]) {
      if (k.includes(`:${path}::`)) state.collapsedGroups.delete(k);
    }
    if (state.inspected?.path === path) {
      state.inspected = null;
      renderInfoPanel();
    }
    if (state.plotted?.path === path) {
      state.plotted = null;
      state.history = [];
      state.historyIndex = -1;
      state.imgW = 0;
      state.imgH = 0;
      $("mapImage").classList.add("hidden");
      $("mapImage").removeAttribute("src");
      $("emptyState").classList.remove("hidden");
      $("regionReadout").textContent = "";
      $("coordReadout").textContent = "Lon --  Lat --";
      $("valueReadout").textContent = "";
      enablePlotControls(false);
      renderBreadcrumbs();
      renderSliceControls();
      switchTab("info");
      renderMapPanel();
      renderStylePanel();
    }
    updateDatasetCounts();
    renderFileList();
    renderSidebarTree();
    setStatus("Closed dataset");
  }

  function renderSidebarTree() {
    const q = $("varFilter").value.trim().toLowerCase();
    const tree = $("datasetTree");
    tree.innerHTML = "";

    const addRow = (cls, label, detail, isSelected, isPlotted, chevron, onClick, onDblClick, onToggleExpand = null, indentPx = 0, onClose = null) => {
      const row = document.createElement("div");
      row.className = `tree-row ${cls}${isSelected ? " selected" : ""}`;
      if (indentPx > 0) row.style.paddingLeft = `${indentPx}px`;
      const chevHtml = chevron
        ? `<button type="button" class="tree-chevron" aria-label="Toggle expand">${chevron}</button>`
        : '<span class="tree-chevron-spacer"></span>';
      const closeHtml = onClose
        ? '<button type="button" class="tree-close-btn" title="Close dataset" aria-label="Close dataset">×</button>'
        : "";
      row.innerHTML = `
        ${chevHtml}
        <span class="tree-name">${escapeHtml(label)}</span>
        ${isPlotted ? '<span class="tree-plotted-dot"></span>' : ""}
        ${detail ? `<span class="tree-detail">${escapeHtml(detail)}</span>` : ""}
        ${closeHtml}
      `;
      if (chevron && onToggleExpand) {
        row.querySelector(".tree-chevron").addEventListener("click", (e) => {
          e.stopPropagation();
          onToggleExpand();
        });
      }
      if (onClose) {
        row.querySelector(".tree-close-btn").addEventListener("click", (e) => {
          e.stopPropagation();
          onClose();
        });
      }
      row.addEventListener("click", onClick);
      if (onDblClick) row.addEventListener("dblclick", onDblClick);
      tree.appendChild(row);
    };

    const addVarRow = (meta, v, indentPx) => {
      const vSel = state.inspected?.kind === "variable" && state.inspected.path === meta.file_path && state.inspected.varName === v.name;
      const vPlot = v.is_2d_plotable && state.plotted?.path === meta.file_path && state.plotted?.varName === v.name;
      const shape = v.shape.length ? v.shape.join("×") : (v.dtype || "scalar");
      const unit = (v.attrs.find(([k]) => k === "units") || [])[1] || "";
      const detail = v.is_2d_plotable && v.is_categorical && v.flag_values?.length
        ? `${shape} · ${v.flag_values.length} flags`
        : (v.is_2d_plotable && unit && !(v.is_categorical && unit === "1") ? `${shape} · ${unit}` : shape);
      addRow(
        "var",
        varShortName(v.name),
        detail,
        vSel,
        vPlot,
        "",
        () => {
          state.inspected = { kind: "variable", path: meta.file_path, varName: v.name };
          switchTab("info");
          renderSidebarTree();
          renderInfoPanel();
        },
        v.is_2d_plotable ? () => plotVariable(meta.file_path, v.name) : null,
        null,
        indentPx
      );
    };

    for (const meta of state.datasets.values()) {
      const matches = (v) => !q || v.name.toLowerCase().includes(q) || (v.display_title || "").toLowerCase().includes(q);
      const allPlottables = meta.variables.filter((v) => v.is_2d_plotable || v.is_track);
      const plottables = allPlottables.filter(matches);
      const showOthers = Boolean(q) || allPlottables.length === 0;
      const others = showOthers ? meta.variables.filter((v) => !(v.is_2d_plotable || v.is_track) && matches(v)) : [];
      if (q && !plottables.length && !others.length && !meta.file_name.toLowerCase().includes(q)) continue;

      const shownCount = allPlottables.length > 0 ? allPlottables.length : meta.variables.length;
      const dsExpanded = Boolean(q) || state.expandedDatasets.has(meta.file_path);
      const dsSelected = state.inspected?.kind === "dataset" && state.inspected.path === meta.file_path;
      const toggleDataset = () => {
        if (state.expandedDatasets.has(meta.file_path)) state.expandedDatasets.delete(meta.file_path);
        else state.expandedDatasets.add(meta.file_path);
        renderSidebarTree();
      };
      addRow(
        "dataset",
        meta.file_name,
        `${shownCount} var${shownCount === 1 ? "" : "s"}`,
        dsSelected,
        false,
        dsExpanded ? "▾" : "▸",
        () => {
          state.inspected = { kind: "dataset", path: meta.file_path };
          switchTab("info");
          renderSidebarTree();
          renderInfoPanel();
        },
        toggleDataset,
        toggleDataset,
        2,
        () => closeDataset(meta.file_path)
      );

      if (!dsExpanded) continue;

      // Mirror macOS DatasetSidebarView: flatten root plottables; group named HDF5 paths & non-plottables.
      const buckets = [];
      for (const [isPlottable, vars] of [[true, plottables], [false, others]]) {
        const byGroup = new Map();
        for (const v of vars) {
          const gp = varGroupPath(v.name);
          if (!byGroup.has(gp)) byGroup.set(gp, []);
          byGroup.get(gp).push(v);
        }
        const sortedPaths = [...byGroup.keys()].sort();
        for (const gp of sortedPaths) {
          buckets.push({ isPlottable, groupPath: gp, members: byGroup.get(gp) });
        }
      }

      const namedGroupCount = buckets.filter((b) => !(b.isPlottable && !b.groupPath)).length;
      for (const bucket of buckets) {
        const { isPlottable, groupPath, members } = bucket;
        if (isPlottable && !groupPath) {
          for (const v of members) addVarRow(meta, v, 14);
          continue;
        }
        const gKey = `grp:${isPlottable}:${meta.file_path}::${groupPath}`;
        const openByDefault = isPlottable && (!groupPath || namedGroupCount === 1);
        const gExp = Boolean(q) || state.expandedGroups.has(gKey) || (openByDefault && !state.collapsedGroups.has(gKey));
        const gSel = state.inspected?.kind === "group"
          && state.inspected.path === meta.file_path
          && Boolean(state.inspected.isPlotable) === isPlottable
          && (state.inspected.groupPath || "") === groupPath;
        const toggleGroup = () => {
          if (gExp) {
            state.expandedGroups.delete(gKey);
            state.collapsedGroups.add(gKey);
          } else {
            state.collapsedGroups.delete(gKey);
            state.expandedGroups.add(gKey);
          }
          renderSidebarTree();
        };
        const baseTitle = !groupPath ? (isPlottable ? "Plottable Variables" : "Coordinates & Other") : (groupPath + (isPlottable ? "" : " · Other"));
        addRow(
          "group",
          `${baseTitle} (${members.length})`,
          "",
          gSel,
          false,
          gExp ? "▾" : "▸",
          () => {
            state.inspected = { kind: "group", path: meta.file_path, isPlotable: isPlottable, groupPath };
            switchTab("info");
            renderSidebarTree();
            renderInfoPanel();
          },
          toggleGroup,
          toggleGroup,
          14
        );
        if (gExp) {
          for (const v of members) addVarRow(meta, v, 28);
        }
      }
    }
  }

  async function plotVariable(path, varName) {
    const meta = state.datasets.get(path);
    const v = meta?.variables.find((item) => item.name === varName);
    if (!meta || !v || !v.is_2d_plotable) return;
    clearError();
    const cfg = defaultConfigFor(meta, v);
    if (v.is_geographic) {
      try {
        const rec = await apiPost("/api/recommend_projections", {
          region: cfg.region,
          var_name: v.name,
          var_attrs: Object.fromEntries((v.attrs || []).map(([k, val]) => [k, val])),
          is_geographic: true,
          is_track: Boolean(v.is_track),
        });
        state.recommendations = rec.projections || [];
        if (state.recommendations.length) cfg.projection = state.recommendations[0].code;
      } catch (_) {}
    } else {
      state.recommendations = [{ label: "Cartesian linear", code: "X16c/10c", category: "Linear" }];
    }

    state.plotted = { path, varName, config: cfg, render: null, hover: null };
    state.inspected = { kind: "variable", path, varName };
    state.history = [{ label: "Full Grid", region: cfg.region, projection: cfg.projection, projection_mode: cfg.projection_mode, title: cfg.title }];
    state.historyIndex = 0;
    enablePlotControls(true);
    renderSidebarTree();
    renderBreadcrumbs();
    renderSliceControls();
    renderMapPanel();
    renderStylePanel();
    renderInfoPanel();
    await renderActivePlot(true);
  }

  function enablePlotControls(enabled) {
    ["polarMenuBtn", "fitBtn", "actualBtn", "refreshBtn", "scriptBtn", "exportMenuBtn", "tabMapBtn", "tabStyleBtn"].forEach((id) => {
      $(id).disabled = !enabled;
    });
    if (enabled && state.plotted) {
      const meta = state.datasets.get(state.plotted.path);
      $("headerTitle").textContent = `${state.plotted.varName} — ${meta?.file_name || ""}`;
    } else {
      $("headerTitle").textContent = "";
    }
  }

  function scheduleRender(delayMs = 280) {
    clearTimeout(state.renderTimer);
    state.renderTimer = setTimeout(() => renderActivePlot(false), delayMs);
  }

  async function renderActivePlot(fitAfter = false) {
    if (!state.plotted) return;
    clearTimeout(state.renderTimer);
    const myGen = ++state.renderGen;
    $("loadingOverlay").classList.remove("hidden");
    setStatus("Rendering…");
    try {
      const vp = $("canvasViewport");
      const dpr = Math.min(2, window.devicePixelRatio || 1);
      const canvasPixels = [
        Math.max(400, Math.round(vp.clientWidth * dpr)),
        Math.max(300, Math.round(vp.clientHeight * dpr)),
      ];
      const result = await apiPost("/api/render", {
        config: state.plotted.config,
        include_hover: true,
        canvas_pixels: canvasPixels,
      });
      if (myGen !== state.renderGen) return;
      state.plotted.render = result;
      state.plotted.config.region = result.resolved_config.region;
      state.plotted.config.projection = result.resolved_config.projection;
      state.plotted.hover = decodeHover(result.hover_b64, result.hover_grid_size);

      const img = $("mapImage");
      await new Promise((resolve, reject) => {
        img.onload = resolve;
        img.onerror = () => reject(new Error("Failed to load rendered preview."));
        img.src = result.image_url;
      });
      if (myGen !== state.renderGen) return;
      state.imgW = img.naturalWidth;
      state.imgH = img.naturalHeight;
      $("emptyState").classList.add("hidden");
      img.classList.remove("hidden");
      if (fitAfter || state.scale === 1 && state.offsetX === 0 && state.offsetY === 0) {
        fitImage();
      } else {
        applyTransform();
      }
      $("regionReadout").textContent = formatRegion(result.resolved_config.region, state.plotted.config.is_geographic);
      const execSuffix = result.executed_on === "slurm" ? " (Slurm)" : "";
      setStatus(`Rendered in ${result.elapsed_sec.toFixed(2)}s${execSuffix}`);
      clearError();
      renderMapPanel();
      if (!document.activeElement || !$("tabStyle").contains(document.activeElement)) {
        renderStylePanel();
      }
    } catch (err) {
      if (myGen !== state.renderGen) return;
      showError(err.message);
      setStatus("Render failed");
    } finally {
      if (myGen === state.renderGen) $("loadingOverlay").classList.add("hidden");
    }
  }

  function fitImage() {
    if (!state.imgW || !state.imgH) return;
    const vp = $("canvasViewport");
    const pad = 24;
    const sx = (vp.clientWidth - pad * 2) / state.imgW;
    const sy = (vp.clientHeight - pad * 2) / state.imgH;
    state.scale = Math.max(0.05, Math.min(20, Math.min(sx, sy)));
    state.offsetX = (vp.clientWidth - state.imgW * state.scale) / 2;
    state.offsetY = (vp.clientHeight - state.imgH * state.scale) / 2;
    applyTransform();
  }

  function actualSize() {
    if (!state.imgW || !state.imgH) return;
    const vp = $("canvasViewport");
    state.scale = 1;
    state.offsetX = (vp.clientWidth - state.imgW) / 2;
    state.offsetY = (vp.clientHeight - state.imgH) / 2;
    applyTransform();
  }

  function applyTransform() {
    const img = $("mapImage");
    img.style.transform = `translate(${state.offsetX}px, ${state.offsetY}px) scale(${state.scale})`;
    $("zoomReadout").textContent = `${Math.round(state.scale * 100)}%`;
  }

  function renderBreadcrumbs() {
    const bar = $("breadcrumbBar");
    if (state.history.length <= 1) {
      bar.classList.add("hidden");
      return;
    }
    bar.classList.remove("hidden");
    bar.innerHTML = "";
    const backBtn = document.createElement("button");
    backBtn.className = "btn-xs";
    backBtn.textContent = "Back";
    backBtn.disabled = state.historyIndex <= 0;
    backBtn.onclick = () => jumpHistory(state.historyIndex - 1);
    bar.appendChild(backBtn);

    const fwdBtn = document.createElement("button");
    fwdBtn.className = "btn-xs";
    fwdBtn.textContent = "Forward";
    fwdBtn.disabled = state.historyIndex >= state.history.length - 1;
    fwdBtn.onclick = () => jumpHistory(state.historyIndex + 1);
    bar.appendChild(fwdBtn);

    state.history.forEach((entry, idx) => {
      if (idx > 0) {
        const sep = document.createElement("span");
        sep.textContent = "›";
        sep.className = "muted";
        bar.appendChild(sep);
      }
      const b = document.createElement("button");
      b.className = idx === state.historyIndex ? "btn-xs active" : "btn-xs";
      b.textContent = entry.label;
      b.onclick = () => jumpHistory(idx);
      bar.appendChild(b);
    });
  }

  async function jumpHistory(idx) {
    if (!state.plotted || idx < 0 || idx >= state.history.length) return;
    state.historyIndex = idx;
    const entry = state.history[idx];
    state.plotted.config.region = entry.region;
    state.plotted.config.projection = entry.projection;
    state.plotted.config.projection_mode = entry.projection_mode;
    state.plotted.config.title = entry.title;
    renderBreadcrumbs();
    await renderActivePlot(true);
  }

  async function applySubregion(region, label, explicitProj = null) {
    if (!state.plotted) return;
    const cfg = state.plotted.config;
    cfg.region = region;
    if (explicitProj) {
      cfg.projection = explicitProj;
      cfg.projection_mode = "manual";
    } else if (cfg.is_geographic && cfg.projection_mode === "auto") {
      try {
        const rec = await apiPost("/api/recommend_projections", {
          region,
          var_name: cfg.variable_name,
          var_attrs: { description: cfg.variable_description },
          is_geographic: true,
        });
        state.recommendations = rec.projections || [];
        if (state.recommendations.length) cfg.projection = state.recommendations[0].code;
      } catch (_) {}
    }
    const lbl = label || formatRegion(region, cfg.is_geographic);
    cfg.title = `${state.plotted.varName} [${lbl}]`;
    state.history = state.history.slice(0, state.historyIndex + 1);
    state.history.push({ label: lbl, region, projection: cfg.projection, projection_mode: cfg.projection_mode, title: cfg.title });
    state.historyIndex = state.history.length - 1;
    renderBreadcrumbs();
    await renderActivePlot(true);
  }

  function renderSliceControls() {
    const bar = $("sliceBar");
    const box = $("sliceControls");
    box.innerHTML = "";
    if (!state.plotted) {
      bar.classList.add("hidden");
      return;
    }
    const meta = state.datasets.get(state.plotted.path);
    const v = meta?.variables.find((item) => item.name === state.plotted.varName);
    if (!meta || !v || !v.slice_dims?.length) {
      bar.classList.add("hidden");
      return;
    }
    bar.classList.remove("hidden");
    for (const dim of v.slice_dims) {
      const size = Math.max(1, meta.dimensions[dim] || 1);
      const cur = state.plotted.config.slice_indices[dim] || 0;
      const coords = meta.dimension_coords?.[dim] || [];
      const row = document.createElement("div");
      row.className = "slice-row";
      row.innerHTML = `<span class="muted">${escapeHtml(dim)}:</span><input type="range" min="0" max="${size - 1}" value="${cur}"><span class="mono">${escapeHtml(coords[cur] ?? String(cur))} (${cur + 1}/${size})</span>`;
      const input = row.querySelector("input");
      const label = row.querySelector(".mono");
      input.addEventListener("input", () => {
        const idx = Number(input.value);
        state.plotted.config.slice_indices[dim] = idx;
        state.plotted.config.grid_spec = buildGridSpec(meta, v, state.plotted.config.slice_indices);
        label.textContent = `${coords[idx] ?? String(idx)} (${idx + 1}/${size})`;
        scheduleRender(160);
      });
      box.appendChild(row);
    }
  }

  function switchTab(tab) {
    state.activeTab = tab;
    document.querySelectorAll(".inspector-tabs .seg-btn").forEach((b) => {
      b.classList.toggle("active", b.dataset.tab === tab);
    });
    $("tabInfo").classList.toggle("hidden", tab !== "info");
    $("tabMap").classList.toggle("hidden", tab !== "map");
    $("tabStyle").classList.toggle("hidden", tab !== "style");
  }

  function openCDLModal(path) {
    const meta = state.datasets.get(path);
    if (!meta) return;
    $("cdlTitle").textContent = `${meta.file_name} — CDL (ncdump -h)`;
    $("cdlPath").textContent = meta.file_path;
    $("cdlFilter").value = "";
    const updateText = () => {
      const raw = meta.cdl || "";
      const q = $("cdlFilter").value.trim().toLowerCase();
      $("cdlText").textContent = q
        ? raw.split("\n").filter((ln) => ln.toLowerCase().includes(q)).join("\n") || `// No lines matching "${q}"`
        : raw;
    };
    $("cdlFilter").oninput = updateText;
    $("cdlWrapChk").onchange = () => $("cdlText").classList.toggle("wrap", $("cdlWrapChk").checked);
    $("cdlText").classList.toggle("wrap", $("cdlWrapChk").checked);
    $("cdlCopyBtn").onclick = () => navigator.clipboard?.writeText(meta.cdl || "");
    updateText();
    $("cdlModal").classList.remove("hidden");
  }

  function renderInfoPanel() {
    const panel = $("tabInfo");
    const target = state.inspected;
    if (!target) {
      panel.innerHTML = '<div class="card muted">Select a file, group, or variable in the sidebar to inspect metadata.</div>';
      return;
    }
    const meta = state.datasets.get(target.path);
    if (!meta) return;
    const v = target.kind === "variable" ? meta.variables.find((item) => item.name === target.varName) : null;
    const header = v
      ? v.name
      : (target.kind === "group"
        ? (target.groupPath ? `${target.groupPath}${target.isPlotable ? "" : " · Other"}` : (target.isPlotable ? "Plottable Variables" : "Coordinates & Other"))
        : meta.file_name);

    let html = `<div class="card">
      <div><strong>${escapeHtml(header)}</strong></div>
      ${v && v.display_title && v.display_title !== v.name ? `<div class="muted small">${escapeHtml(v.display_title)}</div>` : ""}
      <div class="btn-row">
        ${v && v.is_2d_plotable ? '<button class="btn btn-primary" id="infoPlotBtn" type="button">Plot</button>' : ""}
        <button class="btn" id="infoCdlBtn" type="button">CDL (ncdump -h)</button>
      </div>
    </div>`;

    if (v) {
      html += `<div class="card-title">Variable Summary</div><div class="card">
        <div class="kv"><span>Dimensions</span><span>${escapeHtml(v.dimensions.length ? v.dimensions.join(", ") : "scalar")}</span></div>
        <div class="kv"><span>Shape</span><span class="mono">${escapeHtml(v.shape.length ? v.shape.join(" × ") : "scalar")}</span></div>
        <div class="kv"><span>Type</span><span class="mono">${escapeHtml(v.dtype)}</span></div>
        ${v.x_range ? `<div class="kv"><span>${v.is_geographic ? "Lon" : "X"} Range</span><span class="mono">${formatNum(v.x_range[0], 4)} – ${formatNum(v.x_range[1], 4)}</span></div>` : ""}
        ${v.y_range ? `<div class="kv"><span>${v.is_geographic ? "Lat" : "Y"} Range</span><span class="mono">${formatNum(v.y_range[0], 4)} – ${formatNum(v.y_range[1], 4)}</span></div>` : ""}
        ${v.unsupported_reason ? `<div class="small" style="color:#d97706">${escapeHtml(v.unsupported_reason)}</div>` : ""}
      </div>`;

      if (v.flag_values?.length) {
        html += `<div class="card-title">Flag Definitions (${v.flag_values.length})</div><div class="card">`;
        v.flag_values.forEach((fv, idx) => {
          const meaning = (v.flag_meanings?.[idx] || "").replace(/_/g, " ");
          html += `<div class="kv"><span class="mono">${escapeHtml(fv)}</span><span>${escapeHtml(meaning || "Class " + fv)}</span></div>`;
        });
        html += `</div>`;
      }

      if (v.attrs?.length) {
        html += `<div class="card-title">Variable Attributes</div><div class="card">`;
        for (const [k, val] of v.attrs) {
          html += `<div class="attr-row"><span class="attr-key">${escapeHtml(k)}</span><span class="attr-val">${escapeHtml(formatAttrText(val))}</span></div>`;
        }
        html += `</div>`;
      }
    } else {
      const list = target.kind === "group"
        ? meta.variables.filter((item) => item.is_2d_plotable === Boolean(target.isPlotable) && varGroupPath(item.name) === (target.groupPath || ""))
        : meta.variables;
      html += `<div class="card-title">Variables (${list.length})</div><div class="card">`;
      for (const item of list) {
        html += `<div class="kv"><span>${escapeHtml(item.name)}</span><span class="mono muted">${escapeHtml(item.shape.length ? item.shape.join("×") : item.dtype)}</span></div>`;
      }
      html += `</div>`;
    }

    html += `<div class="card-title">Dataset</div><div class="card">
      <div class="kv"><span>File</span><span>${escapeHtml(meta.file_name)}</span></div>
      <div class="attr-row"><span class="attr-key">Path</span><span class="attr-val mono">${escapeHtml(meta.file_path)}</span></div>
    </div>`;

    if (meta.global_attrs?.length) {
      html += `<div class="card-title">Global Attributes</div><div class="card">`;
      for (const [k, val] of meta.global_attrs) {
        html += `<div class="attr-row"><span class="attr-key">${escapeHtml(k)}</span><span class="attr-val">${escapeHtml(formatAttrText(val))}</span></div>`;
      }
      html += `</div>`;
    }

    panel.innerHTML = html;
    $("infoCdlBtn")?.addEventListener("click", () => openCDLModal(meta.file_path));
    $("infoPlotBtn")?.addEventListener("click", () => plotVariable(meta.file_path, v.name));
  }

  async function refreshCNBorderStatus() {
    try {
      state.cnBorderStatus = await apiPost("/api/cn_border_status", {});
      if (state.activeTab === "map") renderMapPanel();
    } catch (_) {}
  }

  async function refreshRecommendations() {
    if (!state.plotted) return;
    const cfg = state.plotted.config;
    if (!cfg.is_geographic) {
      state.recommendations = [{ label: "Cartesian linear", code: "X16c/10c", category: "Linear" }];
      return;
    }
    try {
      const meta = state.datasets.get(state.plotted.path);
      const v = meta?.variables.find((item) => item.name === state.plotted.varName);
      const rec = await apiPost("/api/recommend_projections", {
        region: cfg.region,
        var_name: cfg.variable_name,
        var_attrs: v ? Object.fromEntries((v.attrs || []).map(([k, val]) => [k, val])) : { description: cfg.variable_description },
        is_geographic: true,
        is_track: Boolean(v?.is_track),
      });
      state.recommendations = rec.projections || [];
      if (cfg.projection_mode === "auto" && state.recommendations.length) {
        cfg.projection = state.recommendations[0].code;
      }
    } catch (_) {}
  }

  function renderMapPanel() {
    const panel = $("tabMap");
    if (!state.plotted) { panel.innerHTML = ""; return; }
    const cfg = state.plotted.config;
    const isGeo = Boolean(cfg.is_geographic);
    const r = cfg.region || [0, 360, -90, 90];
    const recOpts = state.recommendations.map((p) => `<option value="${escapeHtml(p.code)}" ${cfg.projection === p.code ? "selected" : ""}>${escapeHtml(p.label)}</option>`).join("");
    const showCenter = isGeo && supportsCentralMeridian(cfg.projection);
    const curLon0 = showCenter ? extractCentralMeridian(cfg.projection) : null;
    const isZeroLon = curLon0 !== null && Math.abs(curLon0) < 1e-6;
    const is180Lon = curLon0 !== null && Math.abs(Math.abs(curLon0) - 180) < 1e-6;
    const activeBorder = cfg.border_mode || "none";
    const needsCN = activeBorder.includes("cn_");
    if (needsCN && state.cnBorderStatus === null) refreshCNBorderStatus();
    const cnMissing = needsCN && state.cnBorderStatus && !state.cnBorderStatus.installed;
    panel.innerHTML = `
      <div class="card-title">Projection (-J)</div>
      <div class="card">
        ${isGeo ? `<label class="checkbox-inline"><input id="autoProjChk" type="checkbox" ${cfg.projection_mode === "auto" ? "checked" : ""}> Auto-select projection</label>` : ""}
        <label class="field">Preset<select id="projSelect">${recOpts}<option value="${escapeHtml(cfg.projection)}" ${state.recommendations.some((p) => p.code === cfg.projection) ? "" : "selected"}>Custom: ${escapeHtml(cfg.projection)}</option></select></label>
        ${showCenter ? `<div class="center-row">
          <span class="center-label" title="Central meridian (longitude)">Center</span>
          <button id="center0Btn" class="btn-xs${isZeroLon ? " active" : ""}" type="button">0°</button>
          <button id="center180Btn" class="btn-xs${is180Lon ? " active" : ""}" type="button">180°</button>
          <input id="centerLonInput" type="text" placeholder="lon0" value="${curLon0 !== null ? formatNum(curLon0, 4) : ""}">
        </div>` : ""}
        <label class="field">GMT -J<input id="projCustom" class="mono" type="text" placeholder="${isGeo ? "e.g. M16c" : "e.g. X16c/10c"}" value="${escapeHtml(cfg.projection)}"></label>
      </div>
      <div class="card-title">${isGeo ? "Region (-R)" : "Data Bounds (-R)"}</div>
      <div class="card">
        <div class="field-grid-2">
          <label class="field">${isGeo ? "W" : "X min"}<input id="regW" type="number" step="any" value="${formatNum(r[0], 6)}"></label>
          <label class="field">${isGeo ? "E" : "X max"}<input id="regE" type="number" step="any" value="${formatNum(r[1], 6)}"></label>
          <label class="field">${isGeo ? "S" : "Y min"}<input id="regS" type="number" step="any" value="${formatNum(r[2], 6)}"></label>
          <label class="field">${isGeo ? "N" : "Y max"}<input id="regN" type="number" step="any" value="${formatNum(r[3], 6)}"></label>
        </div>
        <div class="btn-row">
          <button id="applyRegionBtn" class="btn btn-primary" type="button">Apply Bounds</button>
          <button id="resetRegionBtn" class="btn" type="button">Full Extent</button>
        </div>
      </div>
      <div class="card-title">${isGeo ? "Overlays & Masking" : "Frame & Colorbar"}</div>
      <div class="card">
        ${isGeo ? `
        <label class="field">Mask area<select id="maskSelect">
          <option value="none" ${cfg.mask_mode === "none" ? "selected" : ""}>None</option>
          <option value="land" ${cfg.mask_mode === "land" ? "selected" : ""}>Hide land (ocean only)</option>
          <option value="ocean" ${cfg.mask_mode === "ocean" ? "selected" : ""}>Hide ocean (land only)</option>
        </select></label>
        ${cfg.mask_mode !== "none" ? `<label class="field">Mask fill<input id="maskColorInput" class="mono" type="text" value="${escapeHtml(cfg.mask_color || "gray90")}"></label>` : ""}
        <label class="checkbox-inline"><input id="coastChk" type="checkbox" ${cfg.show_coast ? "checked" : ""}> Coastlines</label>
        <label class="field">Borders<select id="borderSelect">
          <option value="none" ${activeBorder === "none" ? "selected" : ""}>None</option>
          <option value="gmt_global" ${activeBorder === "gmt_global" ? "selected" : ""}>GMT Built-in (-N1)</option>
          <option value="cn_l1" ${activeBorder === "cn_l1" ? "selected" : ""}>CN-border L1 (National + 10-dash)</option>
          <option value="cn_la" ${activeBorder === "cn_la" ? "selected" : ""}>CN-border La (+ Provinces)</option>
          <option value="global_cn_l1" ${activeBorder === "global_cn_l1" ? "selected" : ""}>Global + CN-border L1</option>
          <option value="global_cn_la" ${activeBorder === "global_cn_la" ? "selected" : ""}>Global + CN-border La</option>
        </select></label>
        ${needsCN ? `<label class="field">Border pen<input id="borderPenInput" class="mono" type="text" value="${escapeHtml(cfg.border_pen || "0.5p,gray25")}"></label>` : ""}
        ${cnMissing ? `<div class="cn-alert">
          <span>GMT-China CN-border dataset not found on server.</span>
          <button id="installCNBorderBtn" class="btn-xs btn-primary" type="button" ${state.cnDownloading ? "disabled" : ""}>${state.cnDownloading ? "Downloading…" : "Download CN-border"}</button>
        </div>` : ""}
        ` : ""}
        <label class="checkbox-inline"><input id="frameChk" type="checkbox" ${cfg.show_frame !== false ? "checked" : ""}> Frame &amp; tick labels</label>
        <label class="checkbox-inline"><input id="gridChk" type="checkbox" ${cfg.show_grid ? "checked" : ""}> Gridlines</label>
        <label class="checkbox-inline"><input id="colorbarChk" type="checkbox" ${cfg.show_colorbar !== false ? "checked" : ""}> Colorbar</label>
        ${isGeo ? `<label class="field">Coast detail<select id="coastResSelect">
          <option value="c" ${cfg.coast_resolution === "c" ? "selected" : ""}>Crude</option>
          <option value="l" ${cfg.coast_resolution === "l" ? "selected" : ""}>Low</option>
          <option value="i" ${cfg.coast_resolution === "i" ? "selected" : ""}>Intermediate</option>
          <option value="h" ${cfg.coast_resolution === "h" ? "selected" : ""}>High</option>
          <option value="f" ${cfg.coast_resolution === "f" ? "selected" : ""}>Full</option>
          <option value="a" ${cfg.coast_resolution === "a" ? "selected" : ""}>Auto</option>
        </select></label>` : ""}
      </div>`;

    const applyCenterLon = (lon0) => {
      cfg.projection = applyingCentralMeridian(lon0, cfg.projection);
      cfg.projection_mode = "manual";
      cfg.region = shiftedGlobalRegion(cfg.region, lon0);
      renderMapPanel();
      scheduleRender(120);
    };
    $("autoProjChk")?.addEventListener("change", async (e) => {
      cfg.projection_mode = e.target.checked ? "auto" : "manual";
      if (e.target.checked) await refreshRecommendations();
      await renderActivePlot(false);
    });
    $("projSelect").onchange = (e) => { cfg.projection = e.target.value; cfg.projection_mode = "manual"; renderMapPanel(); scheduleRender(120); };
    $("center0Btn")?.addEventListener("click", () => applyCenterLon(0));
    $("center180Btn")?.addEventListener("click", () => applyCenterLon(180));
    $("centerLonInput")?.addEventListener("change", (e) => {
      const cleaned = e.target.value.trim().replace(/°/g, "");
      const val = Number(cleaned);
      if (cleaned !== "" && Number.isFinite(val) && val >= -360 && val <= 360) applyCenterLon(val);
    });
    $("projCustom").onchange = (e) => {
      const code = e.target.value.trim().replace(/^-J/, "");
      if (!code) return;
      cfg.projection = code;
      cfg.projection_mode = "manual";
      renderMapPanel();
      scheduleRender(120);
    };
    $("applyRegionBtn").onclick = () => {
      const next = [Number($("regW").value), Number($("regE").value), Number($("regS").value), Number($("regN").value)];
      if (next.every(Number.isFinite) && next[1] > next[0] && next[3] > next[2]) applySubregion(next);
    };
    $("resetRegionBtn").onclick = () => {
      if (state.history.length) jumpHistory(0);
    };
    $("maskSelect")?.addEventListener("change", (e) => { cfg.mask_mode = e.target.value; renderMapPanel(); scheduleRender(120); });
    $("maskColorInput")?.addEventListener("change", (e) => { cfg.mask_color = e.target.value.trim() || "gray90"; scheduleRender(150); });
    $("coastChk")?.addEventListener("change", (e) => { cfg.show_coast = e.target.checked; scheduleRender(120); });
    $("borderSelect")?.addEventListener("change", (e) => {
      const val = e.target.value;
      cfg.border_mode = val;
      cfg.show_borders = val === "gmt_global" || val === "global_cn_l1" || val === "global_cn_la";
      renderMapPanel();
      scheduleRender(120);
    });
    $("borderPenInput")?.addEventListener("change", (e) => { cfg.border_pen = e.target.value.trim() || "0.5p,gray25"; scheduleRender(150); });
    $("installCNBorderBtn")?.addEventListener("click", async () => {
      state.cnDownloading = true;
      renderMapPanel();
      setStatus("Downloading CN-border dataset…");
      try {
        await apiPost("/api/install_cn_border", {});
        state.cnBorderStatus = await apiPost("/api/cn_border_status", {});
        setStatus("CN-border dataset installed");
        await renderActivePlot(false);
      } catch (err) {
        showError(err.message);
        setStatus("CN-border install failed");
      } finally {
        state.cnDownloading = false;
        renderMapPanel();
      }
    });
    $("frameChk").onchange = (e) => { cfg.show_frame = e.target.checked; scheduleRender(120); };
    $("gridChk").onchange = (e) => { cfg.show_grid = e.target.checked; scheduleRender(120); };
    $("colorbarChk").onchange = (e) => { cfg.show_colorbar = e.target.checked; scheduleRender(120); };
    $("coastResSelect")?.addEventListener("change", (e) => { cfg.coast_resolution = e.target.value; scheduleRender(120); });
  }

  function renderStylePanel() {
    const panel = $("tabStyle");
    if (!state.plotted) { panel.innerHTML = ""; return; }
    const cfg = state.plotted.config;
    const meta = state.datasets.get(state.plotted.path);
    const activeVar = meta?.variables.find((item) => item.name === state.plotted.varName);
    const isTrack = Boolean(activeVar?.is_track);
    const cpts = state.bootstrap?.cpts || Object.keys(paletteStops);
    const isBuiltIn = cpts.includes(cfg.cpt);
    const mode = cfg.cpt_categorical ? "categorical" : (cfg.cpt_continuous ? "continuous" : "discrete");
    const rangeMode = cfg.cpt_range ? "manual" : (cfg.symmetric_cpt ? "symmetric" : "auto");
    const limits = cfg.cpt_range || state.plotted.render?.resolved_config?.cpt_range || null;
    const lo = limits?.length === 2 ? formatNum(limits[0], 6) : "";
    const hi = limits?.length === 2 ? formatNum(limits[1], 6) : "";
    const flagCount = (cfg.flag_values || []).length;
    const invalidRange = rangeMode === "manual" && limits?.length === 2 && limits[0] >= limits[1];
    panel.innerHTML = `
      <div class="card-title">Palette (-C)</div>
      <div class="card">
        <label class="field">Palette<select id="cptSelect">${cpts.map((c) => `<option value="${escapeHtml(c)}" ${cfg.cpt === c ? "selected" : ""}>${escapeHtml(c)}</option>`).join("")}${isBuiltIn ? "" : `<option value="${escapeHtml(cfg.cpt)}" selected>Custom: ${escapeHtml(cfg.cpt)}</option>`}</select></label>
        <div id="palettePreviewBar" class="palette-bar" style="background: ${paletteGradient(cfg.cpt, cfg.cpt_reverse)};"></div>
        <label class="field">Custom CPT name / path<input id="cptCustomInput" type="text" placeholder="e.g. SCM/roma or /path/to.cpt" value="${escapeHtml(cfg.cpt)}"></label>
        <label class="field">Mode<select id="cptModeSelect">
          <option value="continuous" ${mode === "continuous" ? "selected" : ""}>Continuous</option>
          <option value="discrete" ${mode === "discrete" ? "selected" : ""}>Discrete</option>
          <option value="categorical" ${mode === "categorical" ? "selected" : ""}>Categorical</option>
        </select></label>
        ${mode === "discrete" ? `<label class="field">Levels<input id="cptLevels" type="number" min="2" max="256" value="${cfg.cpt_levels}"></label>` : ""}
        <label class="checkbox-inline"><input id="cptRevChk" type="checkbox" ${cfg.cpt_reverse ? "checked" : ""}> Reverse Palette (-Ic)</label>
      </div>
      ${mode === "categorical" ? `
      <div class="card-title">Categorical Flags</div>
      <div class="card"><span class="small muted">${flagCount > 0 ? `Auto-assigning discrete colors for ${flagCount} CF flag values.` : "Assigning distinct qualitative colors per unique value."}</span></div>
      ` : `
      <div class="card-title">Color Range (-T)</div>
      <div class="card">
        <div class="segmented seg-3" role="group" aria-label="Color range mode">
          <button type="button" class="seg-btn${rangeMode === "auto" ? " active" : ""}" data-range-mode="auto">Auto</button>
          <button type="button" class="seg-btn${rangeMode === "symmetric" ? " active" : ""}" data-range-mode="symmetric">Symmetric</button>
          <button type="button" class="seg-btn${rangeMode === "manual" ? " active" : ""}" data-range-mode="manual">Manual</button>
        </div>
        <div class="field-grid-2">
          <label class="field">Min<input id="rangeMin" type="number" step="any" placeholder="Auto" value="${lo}" ${rangeMode !== "manual" ? "disabled" : ""}></label>
          <label class="field">Max<input id="rangeMax" type="number" step="any" placeholder="Auto" value="${hi}" ${rangeMode !== "manual" ? "disabled" : ""}></label>
        </div>
        ${invalidRange ? '<div class="small" style="color:#dc2626">Min must be less than Max.</div>' : ""}
      </div>
      `}
      <div class="card-title">Labels</div>
      <div class="card">
        <label class="field">Title<input id="titleInput" type="text" value="${escapeHtml(cfg.title)}"></label>
        <label class="field">Colorbar Label<input id="cbLabelInput" type="text" value="${escapeHtml(cfg.colorbar_title)}"></label>
        ${isTrack ? "" : `<label class="field">NaN Color<input id="nanColorInput" type="text" value="${escapeHtml(cfg.nan_color || "gray90")}"></label>`}
      </div>
      <details id="advDetails" class="card advanced-card" ${state.advancedOpen ? "open" : ""}>
        <summary>Advanced GMT Options</summary>
        <div class="advanced-body">
          <div class="field-grid-2">
            <label class="field">Title Size (pt)<input id="advTitleSize" type="number" min="6" max="48" step="1" value="${cfg.title_size ?? 14}"></label>
            <label class="field">Tick Size (pt)<input id="advAnnSize" type="number" min="6" max="36" step="1" value="${cfg.annotation_size ?? 10}"></label>
            <label class="field">Label Size (pt)<input id="advLabelSize" type="number" min="6" max="36" step="1" value="${cfg.label_size ?? 11}"></label>
            <label class="field">Preview DPI<input id="dpiInput" type="number" min="72" max="600" step="25" value="${cfg.dpi}"></label>
          </div>
          <div class="field-grid-2">
            <label class="field">X Ticks (0=Auto)<input id="advXInt" type="number" min="0" step="any" value="${cfg.x_interval ?? 0}"></label>
            <label class="field">Y Ticks (0=Auto)<input id="advYInt" type="number" min="0" step="any" value="${cfg.y_interval ?? 0}"></label>
          </div>
          <div class="field-grid-2">
            <label class="field">Frame Sides<input id="advFrameSides" type="text" value="${escapeHtml(cfg.frame_sides || "WSen")}"></label>
            <label class="field">Coast Pen<input id="advCoastPen" type="text" value="${escapeHtml(cfg.coast_pen || "0.4p,gray25")}"></label>
          </div>
          ${isTrack ? "" : `
          <label class="field">Grid Resampling<select id="advInterp">
            <option value="c" ${cfg.interpolation === "c" ? "selected" : ""}>Bicubic (c)</option>
            <option value="l" ${cfg.interpolation === "l" ? "selected" : ""}>Bilinear (l)</option>
            <option value="n" ${cfg.interpolation === "n" ? "selected" : ""}>Nearest neighbor (n)</option>
            <option value="b" ${cfg.interpolation === "b" ? "selected" : ""}>B-spline (b)</option>
          </select></label>
          <label class="checkbox-inline"><input id="advPreviewChk" type="checkbox" ${cfg.preview ? "checked" : ""}> Fast preview for large grids</label>
          `}
          <label class="field">${isTrack ? "plot args" : "grdimage args"}<input id="advExtraArgs" class="mono" type="text" value="${escapeHtml(cfg.extra_args || "")}"></label>
          <label class="field">makecpt args<input id="advMakecptArgs" class="mono" type="text" value="${escapeHtml(cfg.makecpt_args || "")}"></label>
          <label class="field">coast args<input id="advCoastArgs" class="mono" type="text" value="${escapeHtml(cfg.coast_args || "")}"></label>
          <label class="field">colorbar args<input id="advColorbarArgs" class="mono" type="text" value="${escapeHtml(cfg.colorbar_args || "")}"></label>
          <label class="field">gmt.conf<input id="advGmtConf" class="mono" type="text" placeholder="KEY=val, KEY=val" value="${escapeHtml(cfg.gmt_conf || "")}"></label>
          <div class="btn-row">
            <button id="presetPlainBtn" class="btn-xs" type="button">Plain Frame</button>
            <button id="presetDmsBtn" class="btn-xs" type="button">D:M:S</button>
            <button id="advClearBtn" class="btn-xs" type="button" style="margin-left:auto">Clear</button>
          </div>
        </div>
      </details>`;
    const updatePreviewBar = () => {
      $("palettePreviewBar").style.background = paletteGradient(cfg.cpt, cfg.cpt_reverse);
    };
    $("cptSelect").onchange = (e) => {
      cfg.cpt = e.target.value;
      $("cptCustomInput").value = cfg.cpt;
      updatePreviewBar();
      scheduleRender(120);
    };
    $("cptCustomInput").onchange = (e) => {
      const next = e.target.value.trim();
      if (!next) return;
      cfg.cpt = next;
      renderStylePanel();
      scheduleRender(120);
    };
    $("cptModeSelect").onchange = (e) => {
      const m = e.target.value;
      cfg.cpt_categorical = m === "categorical";
      cfg.cpt_continuous = m === "continuous";
      if (m === "categorical") {
        cfg.interpolation = "n";
        if (["turbo", "rainbow", "panoply"].includes(cfg.cpt)) cfg.cpt = "categorical";
      }
      renderStylePanel();
      scheduleRender(120);
    };
    $("cptLevels")?.addEventListener("change", (e) => { cfg.cpt_levels = Math.max(2, Math.min(256, Number(e.target.value) || 16)); scheduleRender(120); });
    $("cptRevChk").onchange = (e) => { cfg.cpt_reverse = e.target.checked; updatePreviewBar(); scheduleRender(120); };
    panel.querySelectorAll("[data-range-mode]").forEach((btn) => {
      btn.onclick = () => {
        const nextMode = btn.dataset.rangeMode;
        if (nextMode === "auto") {
          cfg.symmetric_cpt = false;
          cfg.cpt_range = null;
        } else if (nextMode === "symmetric") {
          cfg.symmetric_cpt = true;
          cfg.cpt_range = null;
        } else {
          cfg.symmetric_cpt = false;
          cfg.cpt_range = limits?.length === 2 ? [limits[0], limits[1]] : [-1, 1];
        }
        renderStylePanel();
        scheduleRender(120);
      };
    });
    const commitManualRange = () => {
      if (!cfg.cpt_range) return;
      const min = Number($("rangeMin").value);
      const max = Number($("rangeMax").value);
      if (Number.isFinite(min) && Number.isFinite(max)) {
        cfg.cpt_range = [min, max];
        if (max > min) scheduleRender(150);
        else renderStylePanel();
      }
    };
    $("rangeMin")?.addEventListener("change", commitManualRange);
    $("rangeMax")?.addEventListener("change", commitManualRange);
    $("titleInput").onchange = (e) => { cfg.title = e.target.value; scheduleRender(200); };
    $("cbLabelInput").onchange = (e) => { cfg.colorbar_title = e.target.value; scheduleRender(200); };
    $("nanColorInput")?.addEventListener("change", (e) => { cfg.nan_color = e.target.value.trim() || "gray90"; scheduleRender(200); });

    $("advDetails").addEventListener("toggle", (e) => { state.advancedOpen = e.target.open; });
    $("advTitleSize").onchange = (e) => { cfg.title_size = Math.max(6, Math.min(48, Number(e.target.value) || 14)); scheduleRender(180); };
    $("advAnnSize").onchange = (e) => { cfg.annotation_size = Math.max(6, Math.min(36, Number(e.target.value) || 10)); scheduleRender(180); };
    $("advLabelSize").onchange = (e) => { cfg.label_size = Math.max(6, Math.min(36, Number(e.target.value) || 11)); scheduleRender(180); };
    $("dpiInput").onchange = (e) => { cfg.dpi = Math.max(72, Math.min(600, Number(e.target.value) || 150)); scheduleRender(200); };
    $("advXInt").onchange = (e) => { cfg.x_interval = Math.max(0, Number(e.target.value) || 0); scheduleRender(180); };
    $("advYInt").onchange = (e) => { cfg.y_interval = Math.max(0, Number(e.target.value) || 0); scheduleRender(180); };
    $("advFrameSides").onchange = (e) => { cfg.frame_sides = e.target.value.trim() || "WSen"; scheduleRender(180); };
    $("advCoastPen").onchange = (e) => { cfg.coast_pen = e.target.value.trim() || "0.4p,gray25"; scheduleRender(180); };
    $("advInterp")?.addEventListener("change", (e) => { cfg.interpolation = e.target.value; scheduleRender(160); });
    $("advPreviewChk")?.addEventListener("change", (e) => { cfg.preview = e.target.checked; scheduleRender(160); });
    $("advExtraArgs").onchange = (e) => { cfg.extra_args = e.target.value.trim(); scheduleRender(200); };
    $("advMakecptArgs").onchange = (e) => { cfg.makecpt_args = e.target.value.trim(); scheduleRender(200); };
    $("advCoastArgs").onchange = (e) => { cfg.coast_args = e.target.value.trim(); scheduleRender(200); };
    $("advColorbarArgs").onchange = (e) => { cfg.colorbar_args = e.target.value.trim(); scheduleRender(200); };
    $("advGmtConf").onchange = (e) => { cfg.gmt_conf = e.target.value.trim(); scheduleRender(200); };
    $("presetPlainBtn").onclick = () => {
      cfg.gmt_conf = appendGmtConf(cfg.gmt_conf, "MAP_FRAME_TYPE=plain");
      $("advGmtConf").value = cfg.gmt_conf;
      scheduleRender(150);
    };
    $("presetDmsBtn").onclick = () => {
      cfg.gmt_conf = appendGmtConf(cfg.gmt_conf, "FORMAT_GEO_MAP=ddd:mm:ssF");
      $("advGmtConf").value = cfg.gmt_conf;
      scheduleRender(150);
    };
    $("advClearBtn").onclick = () => {
      cfg.extra_args = "";
      cfg.makecpt_args = "";
      cfg.coast_args = "";
      cfg.colorbar_args = "";
      cfg.gmt_conf = "";
      ["advExtraArgs", "advMakecptArgs", "advCoastArgs", "advColorbarArgs", "advGmtConf"].forEach((id) => { $(id).value = ""; });
      scheduleRender(150);
    };
  }

  async function downloadPublication(format) {
    if (!state.plotted) return;
    try {
      setStatus(`Exporting ${format.toUpperCase()}…`);
      const cfg = state.plotted.config;
      const res = await fetch("/api/export", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ config: cfg, format, filename: `${cfg.variable_name}.${format}` }),
      });
      if (!res.ok) {
        const err = await res.json().catch(() => ({ error: `HTTP ${res.status}` }));
        throw new Error(err.error || "Export failed");
      }
      const blob = await res.blob();
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = `${cfg.variable_name}.${format}`;
      a.click();
      URL.revokeObjectURL(url);
      setStatus(`Exported ${cfg.variable_name}.${format}`);
    } catch (err) {
      showError(err.message);
      setStatus("Export failed");
    }
  }

  function setupEvents() {
    document.querySelectorAll(".inspector-tabs .seg-btn").forEach((b) => {
      b.onclick = () => switchTab(b.dataset.tab);
    });
    const syncSidebarSections = () => {
      $("fileBrowser").classList.toggle("hidden", !state.filesExpanded);
      $("browserResizer").classList.toggle("hidden", !state.filesExpanded || !state.datasetsExpanded);
      $("filesChevron").textContent = state.filesExpanded ? "▾" : "▸";
      $("toggleFilesBtn").setAttribute("aria-expanded", String(state.filesExpanded));
      $("filesSection").classList.toggle("fill-height", state.filesExpanded && !state.datasetsExpanded);

      $("datasetTree").classList.toggle("hidden", !state.datasetsExpanded);
      $("datasetsChevron").textContent = state.datasetsExpanded ? "▾" : "▸";
      $("toggleDatasetsBtn").setAttribute("aria-expanded", String(state.datasetsExpanded));
      $("datasetsSection").classList.toggle("collapsed", !state.datasetsExpanded);
      if (!state.datasetsExpanded) $("varFilterWrap").classList.add("hidden");
    };
    $("toggleFilesBtn").onclick = () => { state.filesExpanded = !state.filesExpanded; syncSidebarSections(); };
    $("toggleDatasetsBtn").onclick = () => { state.datasetsExpanded = !state.datasetsExpanded; syncSidebarSections(); };
    $("toggleFileFilterBtn").onclick = () => {
      if (!state.filesExpanded) { state.filesExpanded = true; syncSidebarSections(); }
      const hidden = $("fileFilterWrap").classList.toggle("hidden");
      $("toggleFileFilterBtn").classList.toggle("active", !hidden);
      if (!hidden) $("fileFilter").focus();
      else { $("fileFilter").value = ""; renderFileList(); }
    };
    $("toggleVarFilterBtn").onclick = () => {
      if (!state.datasetsExpanded) { state.datasetsExpanded = true; syncSidebarSections(); }
      const hidden = $("varFilterWrap").classList.toggle("hidden");
      $("toggleVarFilterBtn").classList.toggle("active", !hidden);
      if (!hidden) $("varFilter").focus();
      else { $("varFilter").value = ""; renderSidebarTree(); }
    };
    $("filesRefreshBtn").onclick = () => state.currentDir && browseDir(state.currentDir);
    $("dirUpBtn").onclick = () => state.dirParent && browseDir(state.dirParent);
    $("fileFilter").oninput = renderFileList;
    $("varFilter").oninput = renderSidebarTree;
    syncSidebarSections();
    $("errorDismissBtn").onclick = clearError;
    $("inspectorToggleBtn").onclick = () => {
      const hidden = $("workspace").classList.toggle("inspector-hidden");
      $("inspectorToggleBtn").classList.toggle("active", !hidden);
    };
    $("modePanBtn").onclick = () => {
      state.mode = "pan";
      $("modePanBtn").classList.add("active");
      $("modeSelectBtn").classList.remove("active");
      $("canvasViewport").classList.remove("select-mode");
    };
    $("modeSelectBtn").onclick = () => {
      state.mode = "select";
      $("modeSelectBtn").classList.add("active");
      $("modePanBtn").classList.remove("active");
      $("canvasViewport").classList.add("select-mode");
    };
    $("fitBtn").onclick = fitImage;
    $("actualBtn").onclick = actualSize;
    $("refreshBtn").onclick = () => renderActivePlot(false);

    const toggleMenu = (id) => {
      document.querySelectorAll(".menu").forEach((m) => { if (m.id !== id) m.classList.add("hidden"); });
      $(id).classList.toggle("hidden");
    };
    $("polarMenuBtn").onclick = (e) => { e.stopPropagation(); toggleMenu("polarMenu"); };
    $("exportMenuBtn").onclick = (e) => { e.stopPropagation(); toggleMenu("exportMenu"); };
    document.addEventListener("click", () => document.querySelectorAll(".menu").forEach((m) => m.classList.add("hidden")));

    document.querySelectorAll("#polarMenu [data-polar]").forEach((btn) => {
      btn.onclick = () => {
        const [w, e, s, n, proj, label] = btn.dataset.polar.split(",");
        applySubregion([Number(w), Number(e), Number(s), Number(n)], label, proj);
      };
    });
    const copyCurrentImage = async () => {
      if (!state.plotted?.render?.image_url) return;
      try {
        if (!navigator.clipboard || typeof ClipboardItem === "undefined") {
          throw new Error("Clipboard image copy requires a secure (localhost/HTTPS) browser context.");
        }
        const resp = await fetch(state.plotted.render.image_url);
        const blob = await resp.blob();
        await navigator.clipboard.write([new ClipboardItem({ "image/png": blob })]);
        setStatus("Copied image to clipboard");
      } catch (err) {
        showError(err.message || "Failed to copy image.");
      }
    };
    $("copyImageBtn").onclick = copyCurrentImage;
    document.querySelectorAll("#exportMenu [data-quick-export]").forEach((btn) => {
      btn.onclick = () => {
        const fmt = btn.dataset.quickExport;
        const pid = state.plotted?.render?.preview_id;
        if (!pid) return;
        const vname = String(state.plotted.varName || "map").replace(/[^\w.-]+/g, "_");
        window.location.href = `/api/preview/${encodeURIComponent(pid)}?download=1&format=${encodeURIComponent(fmt)}&name=${encodeURIComponent(`${vname}.${fmt}`)}`;
      };
    });
    document.querySelectorAll("#exportMenu [data-export]").forEach((btn) => {
      btn.onclick = () => downloadPublication(btn.dataset.export);
    });

    const setScriptError = (msg) => {
      const box = $("scriptError");
      if (!msg) { box.textContent = ""; box.classList.add("hidden"); }
      else { box.textContent = msg; box.classList.remove("hidden"); }
    };
    const setScriptBusy = (busy) => {
      $("scriptApplyBtn").disabled = busy;
      $("scriptRunBtn").disabled = busy;
    };
    $("scriptBtn").onclick = async () => {
      if (!state.plotted) return;
      setScriptError("");
      try {
        const res = await apiPost("/api/generate_script", {
          config: state.plotted.config,
          output_filename: `${state.plotted.varName}.png`,
        });
        state.lastScript = res.script;
        $("scriptText").value = res.script;
        $("scriptModal").classList.remove("hidden");
      } catch (err) { showError(err.message); }
    };
    $("scriptCopyBtn").onclick = () => navigator.clipboard?.writeText($("scriptText").value || "");
    $("scriptDownloadBtn").onclick = () => {
      const text = $("scriptText").value || "";
      const blob = new Blob([text], { type: "text/x-shellscript" });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = `${String(state.plotted?.varName || "plot").replace(/[^\w.-]+/g, "_")}.sh`;
      a.click();
      URL.revokeObjectURL(url);
    };
    $("scriptApplyBtn").onclick = async () => {
      if (!state.plotted) return;
      setScriptError("");
      setScriptBusy(true);
      try {
        const parsed = await apiPost("/api/parse_script", {
          script: $("scriptText").value,
          fallback_config: state.plotted.config,
        });
        if (parsed.config) state.plotted.config = parsed.config;
        await refreshRecommendations();
        $("scriptModal").classList.add("hidden");
        renderMapPanel();
        renderStylePanel();
        await renderActivePlot(true);
      } catch (err) {
        setScriptError(err.message);
      } finally {
        setScriptBusy(false);
      }
    };
    $("scriptRunBtn").onclick = async () => {
      if (!state.plotted) return;
      setScriptError("");
      setScriptBusy(true);
      setStatus("Running custom script…");
      try {
        const res = await apiPost("/api/run_script", {
          script: $("scriptText").value,
          fallback_config: state.plotted.config,
        });
        if (res.parsed_config) state.plotted.config = res.parsed_config;
        if (!res.image_url) {
          setScriptError("Script completed without producing a raster PNG/JPG/TIFF preview.");
          return;
        }
        state.plotted.render = {
          ...(state.plotted.render || {}),
          preview_id: res.preview_id,
          image_url: res.image_url,
          download_url: res.download_url,
          map_bbox: null,
          dims_cm: null,
          resolved_config: state.plotted.config,
        };
        state.plotted.hover = null;
        const img = $("mapImage");
        await new Promise((resolve, reject) => {
          img.onload = resolve;
          img.onerror = () => reject(new Error("Failed to load script output image."));
          img.src = res.image_url;
        });
        state.imgW = img.naturalWidth;
        state.imgH = img.naturalHeight;
        $("emptyState").classList.add("hidden");
        img.classList.remove("hidden");
        fitImage();
        $("scriptModal").classList.add("hidden");
        renderMapPanel();
        renderStylePanel();
        setStatus("Executed custom GMT script");
      } catch (err) {
        setScriptError(err.message);
        setStatus("Script failed");
      } finally {
        setScriptBusy(false);
      }
    };
    $("scriptCloseBtn").onclick = () => $("scriptModal").classList.add("hidden");
    $("cdlCloseBtn").onclick = () => $("cdlModal").classList.add("hidden");
    $("gmtBadge").onclick = () => openEnvModal();
    $("envCloseBtn").onclick = () => $("envModal").classList.add("hidden");
    $("envApplyBtn").onclick = () => applyEnvSettings(false);
    $("envResetBtn").onclick = () => applyEnvSettings(true);

    $("stopServerBtn").onclick = async () => {
      if (!window.confirm("Stop the Graticule backend server? Any running renders will be canceled.")) return;
      $("stopServerBtn").disabled = true;
      setStatus("Stopping backend server…");
      try {
        await apiPost("/api/shutdown", {});
      } catch (_) {}
      state.serverStopped = true;
      enablePlotControls(false);
      setStatus("Backend server stopped. You can close this tab.");
      showError("Backend server has been stopped.");
    };

    window.addEventListener("keydown", (e) => {
      const tag = (document.activeElement?.tagName || "").toUpperCase();
      const editing = tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || document.activeElement?.isContentEditable;
      if (e.key === "Escape") {
        $("scriptModal").classList.add("hidden");
        $("cdlModal").classList.add("hidden");
        $("envModal").classList.add("hidden");
        document.querySelectorAll(".menu").forEach((m) => m.classList.add("hidden"));
        return;
      }
      if (editing) return;
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c") {
        const sel = window.getSelection?.()?.toString() || "";
        if (!sel && state.plotted?.render?.image_url) {
          e.preventDefault();
          copyCurrentImage();
        }
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.key === "0") {
        e.preventDefault();
        fitImage();
        return;
      }
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      const k = e.key.toLowerCase();
      if (k === "p") $("modePanBtn").click();
      else if (k === "s") $("modeSelectBtn").click();
      else if (k === "0") fitImage();
      else if (k === "1") actualSize();
      else if (k === "r" && state.plotted) renderActivePlot(false);
      else if (k === "[" && state.historyIndex > 0) jumpHistory(state.historyIndex - 1);
      else if (k === "]" && state.historyIndex < state.history.length - 1) jumpHistory(state.historyIndex + 1);
    });

    const vp = $("canvasViewport");
    vp.addEventListener("wheel", (e) => {
      if (!state.imgW) return;
      e.preventDefault();
      const rect = vp.getBoundingClientRect();
      const mx = e.clientX - rect.left;
      const my = e.clientY - rect.top;
      const factor = Math.pow(2, -e.deltaY / 240);
      const next = Math.max(0.05, Math.min(20, state.scale * factor));
      const ratio = next / state.scale;
      state.offsetX = mx - (mx - state.offsetX) * ratio;
      state.offsetY = my - (my - state.offsetY) * ratio;
      state.scale = next;
      applyTransform();
    }, { passive: false });

    vp.addEventListener("mousedown", (e) => {
      if (!state.imgW || e.button !== 0) return;
      const rect = vp.getBoundingClientRect();
      const x = e.clientX - rect.left;
      const y = e.clientY - rect.top;
      if (state.mode === "select" || e.shiftKey) {
        state.selectStart = { x, y };
        state.selectExact = Boolean(e.altKey);
        const box = $("selectionBox");
        box.style.left = `${x}px`; box.style.top = `${y}px`; box.style.width = "0px"; box.style.height = "0px";
        box.classList.toggle("exact", state.selectExact);
        box.classList.remove("hidden");
        if (state.selectExact) setStatus("Exact selection (Alt/Option)");
      } else {
        state.drag = { x: e.clientX, y: e.clientY, ox: state.offsetX, oy: state.offsetY };
        vp.classList.add("dragging");
      }
    });

    window.addEventListener("mousemove", (e) => {
      const rect = vp.getBoundingClientRect();
      const x = e.clientX - rect.left;
      const y = e.clientY - rect.top;
      if (state.drag) {
        state.offsetX = state.drag.ox + (e.clientX - state.drag.x);
        state.offsetY = state.drag.oy + (e.clientY - state.drag.y);
        applyTransform();
        return;
      }
      if (state.selectStart) {
        state.selectExact = Boolean(e.altKey);
        const box = $("selectionBox");
        box.classList.toggle("exact", state.selectExact);
        box.style.left = `${Math.min(x, state.selectStart.x)}px`;
        box.style.top = `${Math.min(y, state.selectStart.y)}px`;
        box.style.width = `${Math.abs(x - state.selectStart.x)}px`;
        box.style.height = `${Math.abs(y - state.selectStart.y)}px`;
        return;
      }
      if (!state.plotted?.render?.map_bbox || !state.plotted.hover) return;
      const [left, top, right, bottom] = state.plotted.render.map_bbox;
      const px = (x - state.offsetX) / state.scale;
      const py = (y - state.offsetY) / state.scale;
      if (px < left || px > right || py < top || py > bottom) {
        $("coordReadout").textContent = state.plotted.config.is_geographic ? "Lon --  Lat --" : "X --  Y --";
        $("valueReadout").textContent = "";
        return;
      }
      const u = (px - left) / Math.max(1, right - left);
      const v = 1 - (py - top) / Math.max(1, bottom - top);
      const pt = sampleHoverCoord(state.plotted.hover, u, v);
      if (!pt) return;
      $("coordReadout").textContent = state.plotted.config.is_geographic
        ? `Lon ${pt.lon.toFixed(3)}°  Lat ${pt.lat.toFixed(3)}°`
        : `X ${pt.lon.toPrecision(4)}  Y ${pt.lat.toPrecision(4)}`;
      clearTimeout(state.hoverTimer);
      state.hoverTimer = setTimeout(async () => {
        try {
          const r = await apiPost("/api/sample_value", {
            grid_spec: state.plotted.config.grid_spec,
            x: pt.lon,
            y: pt.lat,
            is_geographic: state.plotted.config.is_geographic,
          });
          $("valueReadout").textContent = r.value == null ? "" : `Val ${Number(r.value).toPrecision(5)}`;
        } catch (_) {}
      }, 140);
    });

    window.addEventListener("mouseup", async (e) => {
      if (state.drag) {
        state.drag = null;
        vp.classList.remove("dragging");
      }
      if (state.selectStart && state.plotted?.render?.map_bbox && state.plotted.render.dims_cm) {
        const start = state.selectStart;
        const exact = Boolean(e.altKey || state.selectExact);
        state.selectStart = null;
        state.selectExact = false;
        $("selectionBox").classList.add("hidden");
        $("selectionBox").classList.remove("exact");
        const rect = vp.getBoundingClientRect();
        const end = { x: e.clientX - rect.left, y: e.clientY - rect.top };
        if (Math.abs(end.x - start.x) < 10 || Math.abs(end.y - start.y) < 10) return;
        const [left, top, right, bottom] = state.plotted.render.map_bbox;
        const px1 = Math.max(left, Math.min(right, (Math.min(start.x, end.x) - state.offsetX) / state.scale));
        const py1 = Math.max(top, Math.min(bottom, (Math.min(start.y, end.y) - state.offsetY) / state.scale));
        const px2 = Math.max(left, Math.min(right, (Math.max(start.x, end.x) - state.offsetX) / state.scale));
        const py2 = Math.max(top, Math.min(bottom, (Math.max(start.y, end.y) - state.offsetY) / state.scale));
        const u0 = (px1 - left) / Math.max(1, right - left);
        const u1 = (px2 - left) / Math.max(1, right - left);
        const v1 = 1 - (py1 - top) / Math.max(1, bottom - top);
        const v0 = 1 - (py2 - top) / Math.max(1, bottom - top);
        if (u1 > u0 && v1 > v0) {
          try {
            const res = await apiPost("/api/selection_region", {
              u0, v0, u1, v1,
              region: state.plotted.render.resolved_config.region,
              projection: state.plotted.render.resolved_config.projection,
              dims_cm: state.plotted.render.dims_cm,
              gmt_conf: state.plotted.render.resolved_config.gmt_conf,
              exact,
            });
            if (res.region) await applySubregion(res.region);
          } catch (err) { showError(err.message); }
        }
      }
    });
  }

  function setupResizers() {
    const root = document.documentElement;
    const clamp = (val, lo, hi) => Math.max(lo, Math.min(hi, Math.round(val)));
    const readNum = (key, fallback, lo, hi) => {
      try {
        const raw = localStorage.getItem(key);
        const n = raw == null ? NaN : Number(raw);
        return Number.isFinite(n) ? clamp(n, lo, hi) : fallback;
      } catch (_) {
        return fallback;
      }
    };
    const saveNum = (key, val) => {
      try { localStorage.setItem(key, String(Math.round(val))); } catch (_) {}
    };

    let sidebarW = readNum("graticule.sidebarW", 270, 180, 520);
    let inspectorW = readNum("graticule.inspectorW", 295, 230, 520);
    let browserH = readNum("graticule.browserH", 190, 80, 460);
    root.style.setProperty("--sidebar-w", `${sidebarW}px`);
    root.style.setProperty("--inspector-w", `${inspectorW}px`);
    root.style.setProperty("--browser-h", `${browserH}px`);

    const bindDrag = (el, cursorClass, onStart, onMove, onEnd) => {
      if (!el) return;
      el.addEventListener("pointerdown", (e) => {
        if (e.button !== 0) return;
        e.preventDefault();
        el.classList.add("dragging");
        document.body.classList.add(cursorClass);
        const origin = onStart(e);
        const move = (ev) => onMove(ev, origin);
        const up = () => {
          el.classList.remove("dragging");
          document.body.classList.remove(cursorClass);
          window.removeEventListener("pointermove", move);
          window.removeEventListener("pointerup", up);
          onEnd?.();
        };
        window.addEventListener("pointermove", move);
        window.addEventListener("pointerup", up);
      });
    };

    bindDrag(
      $("leftResizer"),
      "resizing-col",
      (e) => ({ x: e.clientX, startW: sidebarW }),
      (e, o) => {
        sidebarW = clamp(o.startW + (e.clientX - o.x), 180, 520);
        root.style.setProperty("--sidebar-w", `${sidebarW}px`);
      },
      () => saveNum("graticule.sidebarW", sidebarW)
    );
    bindDrag(
      $("rightResizer"),
      "resizing-col",
      (e) => ({ x: e.clientX, startW: inspectorW }),
      (e, o) => {
        inspectorW = clamp(o.startW - (e.clientX - o.x), 230, 520);
        root.style.setProperty("--inspector-w", `${inspectorW}px`);
      },
      () => saveNum("graticule.inspectorW", inspectorW)
    );
    bindDrag(
      $("browserResizer"),
      "resizing-row",
      (e) => ({ y: e.clientY, startH: browserH }),
      (e, o) => {
        browserH = clamp(o.startH + (e.clientY - o.y), 80, 460);
        root.style.setProperty("--browser-h", `${browserH}px`);
      },
      () => saveNum("graticule.browserH", browserH)
    );
  }

  function updateEnvBadge(env) {
    const badge = $("gmtBadge");
    if (!badge || !env) return;
    if (env.gmt_available === false) {
      badge.textContent = "GMT missing";
      badge.classList.add("warn");
      badge.title = env.gmt_error || "GMT not found — click to configure";
      return;
    }
    badge.classList.remove("warn");
    const slurmTag = env.slurm_enabled && env.slurm_available ? " · Slurm" : "";
    badge.textContent = `GMT ${env.gmt_version || "?"}${slurmTag}`;
    badge.title = `GMT: ${env.gmt_bin || "auto"} — click to configure server environment`;
  }

  function populateEnvModal(env) {
    $("envDiagPy").textContent = env.python || "--";
    if (env.gmt_available === false) {
      $("envDiagGmt").textContent = `Not found${env.gmt_error ? " — " + env.gmt_error : ""}`;
      $("envDiagGmt").style.color = "#d97706";
    } else {
      $("envDiagGmt").textContent = `${env.gmt_version || "?"} (${env.gmt_bin || ""})`;
      $("envDiagGmt").style.color = "";
    }
    $("envDiagGs").textContent = env.gs_available ? (env.gs_bin || "Available") : "Not found";
    $("envDiagSlurm").textContent = env.slurm_available
      ? `Available${env.slurm_partition ? ` (partition: ${env.slurm_partition})` : ""}`
      : (env.slurm_enabled === false ? "Disabled" : "Not detected");
    $("envGmtInput").value = env.gmt_available ? (env.gmt_bin || "") : (env.gmt_bin || "");
    $("envSlurmChk").checked = env.slurm_enabled !== false;
    $("envSlurmPartInput").value = env.slurm_partition || "";
    $("envSlurmThreshInput").value = env.slurm_threshold_gb ?? 1;
  }

  async function openEnvModal() {
    $("envError").textContent = "";
    $("envError").classList.add("hidden");
    try {
      const env = await apiGet("/api/environment");
      state.bootstrap = { ...(state.bootstrap || {}), ...env };
      updateEnvBadge(env);
      populateEnvModal(env);
      $("envModal").classList.remove("hidden");
    } catch (err) {
      showError(err.message);
    }
  }

  async function applyEnvSettings(reset) {
    $("envError").textContent = "";
    $("envError").classList.add("hidden");
    $("envApplyBtn").disabled = true;
    $("envResetBtn").disabled = true;
    const body = reset
      ? { gmt_bin: "", slurm_enabled: true, slurm_partition: "", slurm_threshold_gb: 1.0 }
      : {
          gmt_bin: $("envGmtInput").value.trim(),
          slurm_enabled: $("envSlurmChk").checked,
          slurm_partition: $("envSlurmPartInput").value.trim(),
          slurm_threshold_gb: Math.max(0, Number($("envSlurmThreshInput").value) || 0),
        };
    try {
      const env = await apiPost("/api/environment", body);
      state.bootstrap = { ...(state.bootstrap || {}), ...env };
      updateEnvBadge(env);
      populateEnvModal(env);
      if (env.gmt_available) {
        clearError();
        setStatus("Server environment updated");
        $("envModal").classList.add("hidden");
      } else {
        $("envError").textContent = env.gmt_error || "GMT is still not available.";
        $("envError").classList.remove("hidden");
      }
    } catch (err) {
      $("envError").textContent = err.message;
      $("envError").classList.remove("hidden");
    } finally {
      $("envApplyBtn").disabled = false;
      $("envResetBtn").disabled = false;
    }
  }

  async function init() {
    setupResizers();
    setupEvents();
    try {
      const boot = await apiGet("/api/bootstrap");
      state.bootstrap = boot;
      if (boot.palette_stops && typeof boot.palette_stops === "object") {
        paletteStops = boot.palette_stops;
      }
      updateEnvBadge(boot);
      if (boot.gmt_available === false) {
        showError(`GMT is not available on this server. Click "GMT missing" in the bottom-left footer to configure its path.`);
      }
      await browseDir(boot.root_dir);
      for (const f of boot.initial_files || []) {
        await openDataset(f, true);
      }
    } catch (err) {
      showError(err.message);
    }
  }

  init();
})();
