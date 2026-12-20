(() => {
  "use strict";
  const G = window.GraticuleApp;
  const {
    state,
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
    supportsCentralMeridian,
    extractCentralMeridian,
    applyingCentralMeridian,
    shiftedGlobalRegion,
    varGroupPath,
    varShortName,
    buildGridSpec,
  } = G;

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
        else G.openDataset(entry.path);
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
      G.enablePlotControls(false);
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
        v.is_2d_plotable ? () => G.plotVariable(meta.file_path, v.name) : null,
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
    backBtn.onclick = () => G.jumpHistory(state.historyIndex - 1);
    bar.appendChild(backBtn);

    const fwdBtn = document.createElement("button");
    fwdBtn.className = "btn-xs";
    fwdBtn.textContent = "Forward";
    fwdBtn.disabled = state.historyIndex >= state.history.length - 1;
    fwdBtn.onclick = () => G.jumpHistory(state.historyIndex + 1);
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
      b.onclick = () => G.jumpHistory(idx);
      bar.appendChild(b);
    });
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
        G.scheduleRender(160);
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
    $("infoPlotBtn")?.addEventListener("click", () => G.plotVariable(meta.file_path, v.name));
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
      G.scheduleRender(120);
    };
    $("autoProjChk")?.addEventListener("change", async (e) => {
      cfg.projection_mode = e.target.checked ? "auto" : "manual";
      if (e.target.checked) await refreshRecommendations();
      await G.renderActivePlot(false);
    });
    $("projSelect").onchange = (e) => { cfg.projection = e.target.value; cfg.projection_mode = "manual"; renderMapPanel(); G.scheduleRender(120); };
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
      G.scheduleRender(120);
    };
    $("applyRegionBtn").onclick = () => {
      const next = [Number($("regW").value), Number($("regE").value), Number($("regS").value), Number($("regN").value)];
      if (next.every(Number.isFinite) && next[1] > next[0] && next[3] > next[2]) G.applySubregion(next);
    };
    $("resetRegionBtn").onclick = () => {
      if (state.history.length) G.jumpHistory(0);
    };
    $("maskSelect")?.addEventListener("change", (e) => { cfg.mask_mode = e.target.value; renderMapPanel(); G.scheduleRender(120); });
    $("maskColorInput")?.addEventListener("change", (e) => { cfg.mask_color = e.target.value.trim() || "gray90"; G.scheduleRender(150); });
    $("coastChk")?.addEventListener("change", (e) => { cfg.show_coast = e.target.checked; G.scheduleRender(120); });
    $("borderSelect")?.addEventListener("change", (e) => {
      const val = e.target.value;
      cfg.border_mode = val;
      cfg.show_borders = val === "gmt_global" || val === "global_cn_l1" || val === "global_cn_la";
      renderMapPanel();
      G.scheduleRender(120);
    });
    $("borderPenInput")?.addEventListener("change", (e) => { cfg.border_pen = e.target.value.trim() || "0.5p,gray25"; G.scheduleRender(150); });
    $("installCNBorderBtn")?.addEventListener("click", async () => {
      state.cnDownloading = true;
      renderMapPanel();
      setStatus("Downloading CN-border dataset…");
      try {
        await apiPost("/api/install_cn_border", {});
        state.cnBorderStatus = await apiPost("/api/cn_border_status", {});
        setStatus("CN-border dataset installed");
        await G.renderActivePlot(false);
      } catch (err) {
        showError(err.message);
        setStatus("CN-border install failed");
      } finally {
        state.cnDownloading = false;
        renderMapPanel();
      }
    });
    $("frameChk").onchange = (e) => { cfg.show_frame = e.target.checked; G.scheduleRender(120); };
    $("gridChk").onchange = (e) => { cfg.show_grid = e.target.checked; G.scheduleRender(120); };
    $("colorbarChk").onchange = (e) => { cfg.show_colorbar = e.target.checked; G.scheduleRender(120); };
    $("coastResSelect")?.addEventListener("change", (e) => { cfg.coast_resolution = e.target.value; G.scheduleRender(120); });
  }

  function renderStylePanel() {
    const panel = $("tabStyle");
    if (!state.plotted) { panel.innerHTML = ""; return; }
    const cfg = state.plotted.config;
    const meta = state.datasets.get(state.plotted.path);
    const activeVar = meta?.variables.find((item) => item.name === state.plotted.varName);
    const isTrack = Boolean(activeVar?.is_track);
    const cpts = state.bootstrap?.cpts || Object.keys(G.paletteStops);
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
      G.scheduleRender(120);
    };
    $("cptCustomInput").onchange = (e) => {
      const next = e.target.value.trim();
      if (!next) return;
      cfg.cpt = next;
      renderStylePanel();
      G.scheduleRender(120);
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
      G.scheduleRender(120);
    };
    $("cptLevels")?.addEventListener("change", (e) => { cfg.cpt_levels = Math.max(2, Math.min(256, Number(e.target.value) || 16)); G.scheduleRender(120); });
    $("cptRevChk").onchange = (e) => { cfg.cpt_reverse = e.target.checked; updatePreviewBar(); G.scheduleRender(120); };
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
        G.scheduleRender(120);
      };
    });
    const commitManualRange = () => {
      if (!cfg.cpt_range) return;
      const min = Number($("rangeMin").value);
      const max = Number($("rangeMax").value);
      if (Number.isFinite(min) && Number.isFinite(max)) {
        cfg.cpt_range = [min, max];
        if (max > min) G.scheduleRender(150);
        else renderStylePanel();
      }
    };
    $("rangeMin")?.addEventListener("change", commitManualRange);
    $("rangeMax")?.addEventListener("change", commitManualRange);
    $("titleInput").onchange = (e) => { cfg.title = e.target.value; G.scheduleRender(200); };
    $("cbLabelInput").onchange = (e) => { cfg.colorbar_title = e.target.value; G.scheduleRender(200); };
    $("nanColorInput")?.addEventListener("change", (e) => { cfg.nan_color = e.target.value.trim() || "gray90"; G.scheduleRender(200); });

    $("advDetails").addEventListener("toggle", (e) => { state.advancedOpen = e.target.open; });
    $("advTitleSize").onchange = (e) => { cfg.title_size = Math.max(6, Math.min(48, Number(e.target.value) || 14)); G.scheduleRender(180); };
    $("advAnnSize").onchange = (e) => { cfg.annotation_size = Math.max(6, Math.min(36, Number(e.target.value) || 10)); G.scheduleRender(180); };
    $("advLabelSize").onchange = (e) => { cfg.label_size = Math.max(6, Math.min(36, Number(e.target.value) || 11)); G.scheduleRender(180); };
    $("dpiInput").onchange = (e) => { cfg.dpi = Math.max(72, Math.min(600, Number(e.target.value) || 150)); G.scheduleRender(200); };
    $("advXInt").onchange = (e) => { cfg.x_interval = Math.max(0, Number(e.target.value) || 0); G.scheduleRender(180); };
    $("advYInt").onchange = (e) => { cfg.y_interval = Math.max(0, Number(e.target.value) || 0); G.scheduleRender(180); };
    $("advFrameSides").onchange = (e) => { cfg.frame_sides = e.target.value.trim() || "WSen"; G.scheduleRender(180); };
    $("advCoastPen").onchange = (e) => { cfg.coast_pen = e.target.value.trim() || "0.4p,gray25"; G.scheduleRender(180); };
    $("advInterp")?.addEventListener("change", (e) => { cfg.interpolation = e.target.value; G.scheduleRender(160); });
    $("advPreviewChk")?.addEventListener("change", (e) => { cfg.preview = e.target.checked; G.scheduleRender(160); });
    $("advExtraArgs").onchange = (e) => { cfg.extra_args = e.target.value.trim(); G.scheduleRender(200); };
    $("advMakecptArgs").onchange = (e) => { cfg.makecpt_args = e.target.value.trim(); G.scheduleRender(200); };
    $("advCoastArgs").onchange = (e) => { cfg.coast_args = e.target.value.trim(); G.scheduleRender(200); };
    $("advColorbarArgs").onchange = (e) => { cfg.colorbar_args = e.target.value.trim(); G.scheduleRender(200); };
    $("advGmtConf").onchange = (e) => { cfg.gmt_conf = e.target.value.trim(); G.scheduleRender(200); };
    $("presetPlainBtn").onclick = () => {
      cfg.gmt_conf = appendGmtConf(cfg.gmt_conf, "MAP_FRAME_TYPE=plain");
      $("advGmtConf").value = cfg.gmt_conf;
      G.scheduleRender(150);
    };
    $("presetDmsBtn").onclick = () => {
      cfg.gmt_conf = appendGmtConf(cfg.gmt_conf, "FORMAT_GEO_MAP=ddd:mm:ssF");
      $("advGmtConf").value = cfg.gmt_conf;
      G.scheduleRender(150);
    };
    $("advClearBtn").onclick = () => {
      cfg.extra_args = "";
      cfg.makecpt_args = "";
      cfg.coast_args = "";
      cfg.colorbar_args = "";
      cfg.gmt_conf = "";
      ["advExtraArgs", "advMakecptArgs", "advCoastArgs", "advColorbarArgs", "advGmtConf"].forEach((id) => { $(id).value = ""; });
      G.scheduleRender(150);
    };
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


  function renderReleaseText(text) {
    return escapeHtml(text)
      .replace(/`([^`]+)`/g, "<code>$1</code>")
      .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  }

  function switchWhatsNewTab(tab = "whatsNew") {
    const isGuide = tab === "guide";
    const notes = state.bootstrap?.release_notes || {};
    const entry = notes.current || (notes.releases && notes.releases[0]) || null;
    const ver = entry?.version || state.bootstrap?.version || "";
    $("whatsNewTabBtn")?.classList.toggle("active", !isGuide);
    $("whatsNewTabBtn")?.setAttribute("aria-selected", String(!isGuide));
    $("quickGuideTabBtn")?.classList.toggle("active", isGuide);
    $("quickGuideTabBtn")?.setAttribute("aria-selected", String(isGuide));
    $("whatsNewPane")?.classList.toggle("hidden", isGuide);
    $("quickGuidePane")?.classList.toggle("hidden", !isGuide);
    if (isGuide) {
      $("whatsNewTitle").textContent = "Graticule Quick Guide";
      $("whatsNewMeta").textContent = ver ? `Getting started with v${ver}` : "Getting started";
    } else if (entry) {
      $("whatsNewTitle").textContent = `What's New in Graticule ${entry.version || ""}`.trim();
      $("whatsNewMeta").textContent = entry.date ? `Released ${entry.date}` : "";
    }
  }

  function openWhatsNewModal(releaseNotes = null, initialTab = "whatsNew") {
    const notes = releaseNotes || state.bootstrap?.release_notes || {};
    const entry = notes.current || (notes.releases && notes.releases[0]) || null;
    const guide = Array.isArray(notes.guide) ? notes.guide : [];
    if (!entry && !guide.length) return;
    if (entry) {
      $("whatsNewSubtitle").textContent = entry.title || "";
      const list = $("whatsNewList");
      list.innerHTML = "";
      for (const item of (entry.highlights || [])) {
        const li = document.createElement("li");
        li.innerHTML = renderReleaseText(item);
        list.appendChild(li);
      }
    }
    const guideHost = $("quickGuideContent");
    if (guideHost) {
      guideHost.innerHTML = "";
      for (const sec of guide) {
        const section = document.createElement("section");
        section.className = "guide-section";
        const heading = document.createElement("h4");
        heading.className = "guide-heading";
        heading.textContent = sec.heading || "";
        section.appendChild(heading);
        const ul = document.createElement("ul");
        ul.className = "guide-list";
        for (const item of (sec.items || [])) {
          const li = document.createElement("li");
          li.innerHTML = renderReleaseText(item);
          ul.appendChild(li);
        }
        section.appendChild(ul);
        guideHost.appendChild(section);
      }
    }
    switchWhatsNewTab(initialTab === "guide" || !entry ? "guide" : "whatsNew");
    $("whatsNewModal").classList.remove("hidden");
  }

  function closeWhatsNewModal() {
    $("whatsNewModal").classList.add("hidden");
    const ver = state.bootstrap?.version;
    if (ver) {
      try { localStorage.setItem("graticule.lastSeenVersion", ver); } catch (_) {}
    }
  }

  function maybeShowWhatsNew(boot) {
    const ver = boot?.version;
    const entry = boot?.release_notes?.current;
    if (!ver || !entry) return;
    let seen = "";
    try { seen = localStorage.getItem("graticule.lastSeenVersion") || ""; } catch (_) {}
    if (seen !== ver) openWhatsNewModal(boot.release_notes, "whatsNew");
  }

  Object.assign(G, {
    renderDirBreadcrumbs,
    renderFileList,
    browseDir,
    updateDatasetCounts,
    closeDataset,
    renderSidebarTree,
    renderBreadcrumbs,
    renderSliceControls,
    switchTab,
    openCDLModal,
    renderInfoPanel,
    refreshCNBorderStatus,
    refreshRecommendations,
    renderMapPanel,
    renderStylePanel,
    updateEnvBadge,
    populateEnvModal,
    openEnvModal,
    applyEnvSettings,
    switchWhatsNewTab,
    openWhatsNewModal,
    closeWhatsNewModal,
    maybeShowWhatsNew,
  });
})();
