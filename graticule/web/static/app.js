(() => {
  "use strict";

  const state = {
    bootstrap: null,
    currentDir: null,
    dirParent: null,
    datasets: new Map(), // path -> meta
    expandedDatasets: new Set(),
    collapsedPlotGroups: new Set(),
    expandedOtherGroups: new Set(),
    inspected: null, // {kind: 'dataset'|'group'|'variable', path, isPlotable?, varName?}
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
  };

  const PALETTE_STOPS = {
    panoply: ["rgb(8,36,166)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    turbo: ["rgb(48,18,59)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    rainbow: ["#8e24aa", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    seis: ["rgb(166,0,33)", "#ff9500", "#ffd60a", "#ffffff", "#00c8ff", "#007aff"],
    polar: ["rgb(13,64,191)", "#00c8ff", "#ffffff", "#ff9500", "rgb(191,26,26)"],
    jet: ["rgb(0,0,128)", "#007aff", "#00c8ff", "#ffd60a", "#ff3b30", "rgb(128,0,0)"],
    vik: ["rgb(0,18,97)", "rgb(69,148,204)", "#ffffff", "rgb(199,89,46)", "rgb(89,0,8)"],
    roma: ["rgb(125,23,10)", "#ff9500", "rgb(217,235,166)", "#30b0c7", "rgb(20,51,122)"],
    batlow: ["rgb(3,26,89)", "rgb(28,89,97)", "rgb(125,130,51)", "rgb(230,156,122)", "rgb(252,207,204)"],
    viridis: ["rgb(69,0,84)", "rgb(48,105,143)", "rgb(54,184,120)", "rgb(252,232,38)"],
    plasma: ["rgb(13,8,135)", "rgb(125,3,168)", "rgb(204,71,120)", "rgb(247,148,64)", "rgb(240,250,33)"],
    relief: ["rgb(13,56,140)", "rgb(64,158,217)", "rgb(51,158,77)", "rgb(217,191,115)", "#ffffff"],
    topo: ["rgb(13,56,140)", "rgb(64,158,217)", "rgb(51,158,77)", "rgb(217,191,115)", "#ffffff"],
    haxby: ["rgb(10,0,121)", "rgb(0,23,211)", "rgb(22,164,253)", "rgb(103,231,231)", "rgb(189,250,165)", "rgb(250,205,98)", "rgb(242,83,81)", "rgb(246,181,177)", "rgb(255,254,253)"],
    ocean: ["rgb(5,15,56)", "rgb(10,64,133)", "rgb(33,140,191)", "rgb(148,224,235)"],
    magma: ["#000000", "rgb(82,18,125)", "rgb(184,54,120)", "rgb(252,138,97)", "rgb(252,252,191)"],
    inferno: ["#000000", "rgb(87,15,110)", "rgb(186,54,84)", "rgb(250,140,10)", "rgb(252,255,163)"],
    gray: ["#000000", "#8e8e93", "#ffffff"],
    categorical: ["rgb(31,120,181)", "rgb(255,128,13)", "rgb(43,161,43)", "rgb(214,38,41)", "rgb(148,102,189)", "rgb(23,191,207)"],
  };

  function paletteGradient(name, reverse = false) {
    const key = String(name || "").trim().toLowerCase();
    const raw = PALETTE_STOPS[key] || ["#5856d6", "#007aff", "#30b0c7", "#ff9500", "#ff3b30"];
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

  function formatRegion(r, isGeo) {
    if (!r || r.length !== 4) return "";
    if (!isGeo) return `X ${r[0].toFixed(2)}..${r[1].toFixed(2)}, Y ${r[2].toFixed(2)}..${r[3].toFixed(2)}`;
    return `${r[0].toFixed(2)}°..${r[1].toFixed(2)}°, ${r[2].toFixed(2)}°..${r[3].toFixed(2)}°`;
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
      el.innerHTML = `<span>${entry.is_dir ? "▸ " : ""}${escapeHtml(entry.name)}</span><span class="meta">${entry.is_dir ? "dir" : formatSize(entry.size)}</span>`;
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
      $("dirPath").textContent = res.dir;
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
      $("fileCount").textContent = `${state.datasets.size} file${state.datasets.size === 1 ? "" : "s"}`;
      $("datasetCount").textContent = state.datasets.size ? String(state.datasets.size) : "";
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

  function renderSidebarTree() {
    const q = $("varFilter").value.trim().toLowerCase();
    const tree = $("datasetTree");
    tree.innerHTML = "";
    let alt = 0;

    const addRow = (cls, label, detail, isSelected, isPlotted, chevron, onClick, onDblClick, onToggleExpand = null) => {
      const row = document.createElement("div");
      row.className = `tree-row ${cls}${alt % 2 ? " alt" : ""}${isSelected ? " selected" : ""}`;
      alt += 1;
      const chevHtml = chevron
        ? `<button type="button" class="tree-chevron" aria-label="Toggle expand">${chevron}</button>`
        : '<span class="tree-chevron-spacer"></span>';
      row.innerHTML = `
        ${chevHtml}
        <span class="tree-name">${escapeHtml(label)}</span>
        ${isPlotted ? '<span class="tree-plotted-dot"></span>' : ""}
        ${detail ? `<span class="tree-detail">${escapeHtml(detail)}</span>` : ""}
      `;
      if (chevron && onToggleExpand) {
        row.querySelector(".tree-chevron").addEventListener("click", (e) => {
          e.stopPropagation();
          onToggleExpand();
        });
      }
      row.addEventListener("click", onClick);
      if (onDblClick) row.addEventListener("dblclick", onDblClick);
      tree.appendChild(row);
    };

    for (const meta of state.datasets.values()) {
      const matches = (v) => !q || v.name.toLowerCase().includes(q) || (v.display_title || "").toLowerCase().includes(q);
      const plottables = meta.variables.filter((v) => v.is_2d_plotable && matches(v));
      const others = meta.variables.filter((v) => !v.is_2d_plotable && matches(v));
      if (q && !plottables.length && !others.length && !meta.file_name.toLowerCase().includes(q)) continue;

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
        `${meta.variables.length} vars`,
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
        toggleDataset
      );

      if (!dsExpanded) continue;

      if (plottables.length) {
        const gExp = Boolean(q) || !state.collapsedPlotGroups.has(meta.file_path);
        const gSel = state.inspected?.kind === "group" && state.inspected.path === meta.file_path && state.inspected.isPlotable === true;
        const togglePlotGroup = () => {
          if (state.collapsedPlotGroups.has(meta.file_path)) state.collapsedPlotGroups.delete(meta.file_path);
          else state.collapsedPlotGroups.add(meta.file_path);
          renderSidebarTree();
        };
        addRow(
          "group",
          `  Plottable Grids (${plottables.length})`,
          "",
          gSel,
          false,
          gExp ? "▾" : "▸",
          () => {
            state.inspected = { kind: "group", path: meta.file_path, isPlotable: true };
            switchTab("info");
            renderSidebarTree();
            renderInfoPanel();
          },
          togglePlotGroup,
          togglePlotGroup
        );
        if (gExp) {
          for (const v of plottables) {
            const vSel = state.inspected?.kind === "variable" && state.inspected.path === meta.file_path && state.inspected.varName === v.name;
            const vPlot = state.plotted?.path === meta.file_path && state.plotted?.varName === v.name;
            const shape = v.shape.length ? v.shape.join("×") : (v.dtype || "scalar");
            const unit = (v.attrs.find(([k]) => k === "units") || [])[1] || "";
            const detail = v.is_categorical && v.flag_values?.length
              ? `${shape} · ${v.flag_values.length} flags`
              : (unit && !(v.is_categorical && unit === "1") ? `${shape} · ${unit}` : shape);
            addRow(
              "var",
              `    ${v.name}`,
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
              () => plotVariable(meta.file_path, v.name)
            );
          }
        }
      }

      if (others.length) {
        const gExp = Boolean(q) || state.expandedOtherGroups.has(meta.file_path);
        const gSel = state.inspected?.kind === "group" && state.inspected.path === meta.file_path && state.inspected.isPlotable === false;
        const toggleOtherGroup = () => {
          if (state.expandedOtherGroups.has(meta.file_path)) state.expandedOtherGroups.delete(meta.file_path);
          else state.expandedOtherGroups.add(meta.file_path);
          renderSidebarTree();
        };
        addRow(
          "group",
          `  Coordinates & Other (${others.length})`,
          "",
          gSel,
          false,
          gExp ? "▾" : "▸",
          () => {
            state.inspected = { kind: "group", path: meta.file_path, isPlotable: false };
            switchTab("info");
            renderSidebarTree();
            renderInfoPanel();
          },
          toggleOtherGroup,
          toggleOtherGroup
        );
        if (gExp) {
          for (const v of others) {
            const vSel = state.inspected?.kind === "variable" && state.inspected.path === meta.file_path && state.inspected.varName === v.name;
            const detail = v.shape.length ? v.shape.join("×") : (v.dtype || "scalar");
            addRow(
              "var",
              `    ${v.name}`,
              detail,
              vSel,
              false,
              "",
              () => {
                state.inspected = { kind: "variable", path: meta.file_path, varName: v.name };
                switchTab("info");
                renderSidebarTree();
                renderInfoPanel();
              }
            );
          }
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
      setStatus(`Rendered in ${result.elapsed_sec.toFixed(2)}s`);
      clearError();
      renderMapPanel();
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
    const header = v ? v.name : (target.kind === "group" ? (target.isPlotable ? "Plottable Grids" : "Coordinates & Other") : meta.file_name);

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
        ${v.x_range ? `<div class="kv"><span>${v.is_geographic ? "Lon" : "X"} Range</span><span class="mono">${v.x_range[0].toFixed(4)} … ${v.x_range[1].toFixed(4)}</span></div>` : ""}
        ${v.y_range ? `<div class="kv"><span>${v.is_geographic ? "Lat" : "Y"} Range</span><span class="mono">${v.y_range[0].toFixed(4)} … ${v.y_range[1].toFixed(4)}</span></div>` : ""}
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
          html += `<div class="attr-row"><span class="attr-key">${escapeHtml(k)}</span><span class="attr-val">${escapeHtml(val)}</span></div>`;
        }
        html += `</div>`;
      }
    } else {
      const list = target.kind === "group"
        ? meta.variables.filter((item) => item.is_2d_plotable === target.isPlotable)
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
        html += `<div class="attr-row"><span class="attr-key">${escapeHtml(k)}</span><span class="attr-val">${escapeHtml(val)}</span></div>`;
      }
      html += `</div>`;
    }

    panel.innerHTML = html;
    $("infoCdlBtn")?.addEventListener("click", () => openCDLModal(meta.file_path));
    $("infoPlotBtn")?.addEventListener("click", () => plotVariable(meta.file_path, v.name));
  }

  function renderMapPanel() {
    const panel = $("tabMap");
    if (!state.plotted) { panel.innerHTML = ""; return; }
    const cfg = state.plotted.config;
    const r = cfg.region || [0, 360, -90, 90];
    const recOpts = state.recommendations.map((p) => `<option value="${escapeHtml(p.code)}" ${cfg.projection === p.code ? "selected" : ""}>${escapeHtml(p.label)}</option>`).join("");
    panel.innerHTML = `
      <div class="card-title">Projection (-J)</div>
      <div class="card">
        <label class="field">Recommended<select id="projSelect">${recOpts}<option value="${escapeHtml(cfg.projection)}" ${state.recommendations.some((p) => p.code === cfg.projection) ? "" : "selected"}>Custom: ${escapeHtml(cfg.projection)}</option></select></label>
        <label class="field">Custom GMT code<input id="projCustom" type="text" value="${escapeHtml(cfg.projection)}"></label>
      </div>
      <div class="card-title">Region (-R)</div>
      <div class="card">
        <div class="field-grid-2">
          <label class="field">${cfg.is_geographic ? "West" : "X Min"}<input id="regW" type="number" step="any" value="${r[0]}"></label>
          <label class="field">${cfg.is_geographic ? "East" : "X Max"}<input id="regE" type="number" step="any" value="${r[1]}"></label>
          <label class="field">${cfg.is_geographic ? "South" : "Y Min"}<input id="regS" type="number" step="any" value="${r[2]}"></label>
          <label class="field">${cfg.is_geographic ? "North" : "Y Max"}<input id="regN" type="number" step="any" value="${r[3]}"></label>
        </div>
        <div class="btn-row">
          <button id="applyRegionBtn" class="btn btn-primary" type="button">Apply Region</button>
          <button id="resetRegionBtn" class="btn" type="button">Full Grid</button>
        </div>
      </div>
      <div class="card-title">Map Layers</div>
      <div class="card">
        <label class="checkbox-inline"><input id="coastChk" type="checkbox" ${cfg.show_coast ? "checked" : ""}> Coastlines</label>
        <label class="field">Mask<select id="maskSelect">
          <option value="none" ${cfg.mask_mode === "none" ? "selected" : ""}>None</option>
          <option value="land" ${cfg.mask_mode === "land" ? "selected" : ""}>Mask Land</option>
          <option value="ocean" ${cfg.mask_mode === "ocean" ? "selected" : ""}>Mask Ocean</option>
        </select></label>
        <label class="field">Borders<select id="borderSelect">
          <option value="none" ${cfg.border_mode === "none" ? "selected" : ""}>None</option>
          <option value="gmt_global" ${cfg.border_mode === "gmt_global" ? "selected" : ""}>Global Borders</option>
          <option value="cn_l1" ${cfg.border_mode === "cn_l1" ? "selected" : ""}>CN Border (L1)</option>
          <option value="cn_la" ${cfg.border_mode === "cn_la" ? "selected" : ""}>CN Border (La)</option>
          <option value="global_cn_la" ${cfg.border_mode === "global_cn_la" ? "selected" : ""}>Global + CN (La)</option>
        </select></label>
        <label class="checkbox-inline"><input id="gridChk" type="checkbox" ${cfg.show_grid ? "checked" : ""}> Gridlines</label>
      </div>`;
    $("projSelect").onchange = (e) => { cfg.projection = e.target.value; cfg.projection_mode = "manual"; $("projCustom").value = cfg.projection; scheduleRender(120); };
    $("projCustom").onchange = (e) => { cfg.projection = e.target.value.trim(); cfg.projection_mode = "manual"; scheduleRender(120); };
    $("applyRegionBtn").onclick = () => {
      const next = [Number($("regW").value), Number($("regE").value), Number($("regS").value), Number($("regN").value)];
      if (next.every(Number.isFinite) && next[1] > next[0] && next[3] > next[2]) applySubregion(next);
    };
    $("resetRegionBtn").onclick = () => {
      if (state.history.length) jumpHistory(0);
    };
    $("coastChk").onchange = (e) => { cfg.show_coast = e.target.checked; scheduleRender(120); };
    $("maskSelect").onchange = (e) => { cfg.mask_mode = e.target.value; scheduleRender(120); };
    $("borderSelect").onchange = (e) => { cfg.border_mode = e.target.value; cfg.show_borders = e.target.value.includes("global"); scheduleRender(120); };
    $("gridChk").onchange = (e) => { cfg.show_grid = e.target.checked; scheduleRender(120); };
  }

  function renderStylePanel() {
    const panel = $("tabStyle");
    if (!state.plotted) { panel.innerHTML = ""; return; }
    const cfg = state.plotted.config;
    const cpts = state.bootstrap?.cpts || Object.keys(PALETTE_STOPS);
    const isBuiltIn = cpts.includes(cfg.cpt);
    const mode = cfg.cpt_categorical ? "categorical" : (cfg.cpt_continuous ? "continuous" : "discrete");
    const lo = cfg.cpt_range ? cfg.cpt_range[0] : "";
    const hi = cfg.cpt_range ? cfg.cpt_range[1] : "";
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
      <div class="card-title">Color Range (-T)</div>
      <div class="card">
        <div class="field-grid-2">
          <label class="field">Min<input id="rangeMin" type="number" step="any" placeholder="Auto" value="${lo}"></label>
          <label class="field">Max<input id="rangeMax" type="number" step="any" placeholder="Auto" value="${hi}"></label>
        </div>
        <div class="btn-row">
          <button id="applyRangeBtn" class="btn btn-primary" type="button">Apply</button>
          <button id="scanAutoBtn" class="btn" type="button">Auto</button>
          <button id="scanSymBtn" class="btn" type="button">±A</button>
        </div>
      </div>
      <div class="card-title">Labels</div>
      <div class="card">
        <label class="field">Title<input id="titleInput" type="text" value="${escapeHtml(cfg.title)}"></label>
        <label class="field">Colorbar Label<input id="cbLabelInput" type="text" value="${escapeHtml(cfg.colorbar_title)}"></label>
        <label class="field">NaN Color<input id="nanColorInput" type="text" value="${escapeHtml(cfg.nan_color || "gray90")}"></label>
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
            <label class="field">Coast Resolution<select id="advCoastRes">
              <option value="c" ${cfg.coast_resolution === "c" ? "selected" : ""}>Crude (c)</option>
              <option value="l" ${cfg.coast_resolution === "l" ? "selected" : ""}>Low (l)</option>
              <option value="i" ${cfg.coast_resolution === "i" ? "selected" : ""}>Intermediate (i)</option>
              <option value="h" ${cfg.coast_resolution === "h" ? "selected" : ""}>High (h)</option>
              <option value="f" ${cfg.coast_resolution === "f" ? "selected" : ""}>Full (f)</option>
            </select></label>
          </div>
          <label class="field">Coast Pen<input id="advCoastPen" type="text" value="${escapeHtml(cfg.coast_pen || "0.4p,gray25")}"></label>
          <label class="field">Grid Resampling<select id="advInterp">
            <option value="c" ${cfg.interpolation === "c" ? "selected" : ""}>Bicubic (c)</option>
            <option value="l" ${cfg.interpolation === "l" ? "selected" : ""}>Bilinear (l)</option>
            <option value="n" ${cfg.interpolation === "n" ? "selected" : ""}>Nearest neighbor (n)</option>
            <option value="b" ${cfg.interpolation === "b" ? "selected" : ""}>B-spline (b)</option>
          </select></label>
          <label class="checkbox-inline"><input id="advPreviewChk" type="checkbox" ${cfg.preview ? "checked" : ""}> Fast preview for large grids</label>
          <label class="field">grdimage / plot args<input id="advExtraArgs" class="mono" type="text" value="${escapeHtml(cfg.extra_args || "")}"></label>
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
      if (m === "categorical") cfg.interpolation = "n";
      renderStylePanel();
      scheduleRender(120);
    };
    $("cptLevels")?.addEventListener("change", (e) => { cfg.cpt_levels = Math.max(2, Math.min(256, Number(e.target.value) || 16)); scheduleRender(120); });
    $("cptRevChk").onchange = (e) => { cfg.cpt_reverse = e.target.checked; updatePreviewBar(); scheduleRender(120); };
    $("applyRangeBtn").onclick = () => {
      const a = $("rangeMin").value.trim(), b = $("rangeMax").value.trim();
      if (!a || !b) { cfg.cpt_range = null; }
      else {
        const min = Number(a), max = Number(b);
        if (Number.isFinite(min) && Number.isFinite(max) && max > min) cfg.cpt_range = [min, max];
      }
      scheduleRender(80);
    };
    const doScan = async (sym) => {
      try {
        setStatus("Scanning range…");
        const res = await apiPost("/api/scan_range", {
          grid_spec: cfg.grid_spec,
          source_path: cfg.source_path,
          variable_name: cfg.variable_name,
          slice_indices: cfg.slice_indices,
          region: cfg.region,
          mask_mode: cfg.mask_mode,
          symmetric: sym,
        });
        cfg.cpt_range = [res.z_min, res.z_max];
        cfg.symmetric_cpt = sym;
        renderStylePanel();
        await renderActivePlot(false);
      } catch (err) { showError(err.message); }
    };
    $("scanAutoBtn").onclick = () => doScan(false);
    $("scanSymBtn").onclick = () => doScan(true);
    $("titleInput").onchange = (e) => { cfg.title = e.target.value; scheduleRender(200); };
    $("cbLabelInput").onchange = (e) => { cfg.colorbar_title = e.target.value; scheduleRender(200); };
    $("nanColorInput").onchange = (e) => { cfg.nan_color = e.target.value.trim() || "gray90"; scheduleRender(200); };

    $("advDetails").addEventListener("toggle", (e) => { state.advancedOpen = e.target.open; });
    $("advTitleSize").onchange = (e) => { cfg.title_size = Math.max(6, Math.min(48, Number(e.target.value) || 14)); scheduleRender(180); };
    $("advAnnSize").onchange = (e) => { cfg.annotation_size = Math.max(6, Math.min(36, Number(e.target.value) || 10)); scheduleRender(180); };
    $("advLabelSize").onchange = (e) => { cfg.label_size = Math.max(6, Math.min(36, Number(e.target.value) || 11)); scheduleRender(180); };
    $("dpiInput").onchange = (e) => { cfg.dpi = Math.max(72, Math.min(600, Number(e.target.value) || 150)); scheduleRender(200); };
    $("advXInt").onchange = (e) => { cfg.x_interval = Math.max(0, Number(e.target.value) || 0); scheduleRender(180); };
    $("advYInt").onchange = (e) => { cfg.y_interval = Math.max(0, Number(e.target.value) || 0); scheduleRender(180); };
    $("advFrameSides").onchange = (e) => { cfg.frame_sides = e.target.value.trim() || "WSen"; scheduleRender(180); };
    $("advCoastRes").onchange = (e) => { cfg.coast_resolution = e.target.value; scheduleRender(160); };
    $("advCoastPen").onchange = (e) => { cfg.coast_pen = e.target.value.trim() || "0.4p,gray25"; scheduleRender(180); };
    $("advInterp").onchange = (e) => { cfg.interpolation = e.target.value; scheduleRender(160); };
    $("advPreviewChk").onchange = (e) => { cfg.preview = e.target.checked; scheduleRender(160); };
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
    $("quickExportBtn").onclick = () => {
      if (state.plotted?.render?.download_url) window.location.href = state.plotted.render.download_url;
    };
    document.querySelectorAll("#exportMenu [data-export]").forEach((btn) => {
      btn.onclick = () => downloadPublication(btn.dataset.export);
    });

    $("scriptBtn").onclick = async () => {
      if (!state.plotted) return;
      try {
        const res = await apiPost("/api/generate_script", {
          config: state.plotted.config,
          output_filename: `${state.plotted.varName}.png`,
        });
        state.lastScript = res.script;
        $("scriptText").textContent = res.script;
        $("scriptModal").classList.remove("hidden");
      } catch (err) { showError(err.message); }
    };
    $("scriptCopyBtn").onclick = () => navigator.clipboard?.writeText(state.lastScript || "");
    $("scriptDownloadBtn").onclick = () => {
      const blob = new Blob([state.lastScript || ""], { type: "text/x-shellscript" });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = `${state.plotted?.varName || "plot"}.sh`;
      a.click();
      URL.revokeObjectURL(url);
    };
    $("scriptCloseBtn").onclick = () => $("scriptModal").classList.add("hidden");
    $("cdlCloseBtn").onclick = () => $("cdlModal").classList.add("hidden");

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
        const box = $("selectionBox");
        box.style.left = `${x}px`; box.style.top = `${y}px`; box.style.width = "0px"; box.style.height = "0px";
        box.classList.remove("hidden");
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
        const box = $("selectionBox");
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
        state.selectStart = null;
        $("selectionBox").classList.add("hidden");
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

  async function init() {
    setupResizers();
    setupEvents();
    try {
      const boot = await apiGet("/api/bootstrap");
      state.bootstrap = boot;
      $("gmtBadge").textContent = `GMT ${boot.gmt_version}`;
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
