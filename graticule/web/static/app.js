(() => {
  "use strict";
  const G = window.GraticuleApp;
  const {
    state,
    $,
    apiGet,
    apiPost,
    showError,
    clearError,
    setStatus,
    formatRegion,
    decodeHover,
    sampleHoverCoord,
    defaultConfigFor,
    renderFileList,
    browseDir,
    updateDatasetCounts,
    renderSidebarTree,
    renderBreadcrumbs,
    renderSliceControls,
    switchTab,
    renderInfoPanel,
    refreshRecommendations,
    renderMapPanel,
    renderStylePanel,
    updateEnvBadge,
    openEnvModal,
    applyEnvSettings,
    switchWhatsNewTab,
    openWhatsNewModal,
    closeWhatsNewModal,
    maybeShowWhatsNew,
  } = G;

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
    $("brandTitle")?.addEventListener("click", () => openWhatsNewModal(null, "whatsNew"));
    $("envWhatsNewBtn")?.addEventListener("click", () => { $("envModal").classList.add("hidden"); openWhatsNewModal(null, "guide"); });
    $("whatsNewTabBtn")?.addEventListener("click", () => switchWhatsNewTab("whatsNew"));
    $("quickGuideTabBtn")?.addEventListener("click", () => switchWhatsNewTab("guide"));
    $("whatsNewCloseBtn")?.addEventListener("click", () => closeWhatsNewModal());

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
        if (!$("whatsNewModal").classList.contains("hidden")) closeWhatsNewModal();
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

  async function init() {
    setupResizers();
    setupEvents();
    try {
      const boot = await apiGet("/api/bootstrap");
      state.bootstrap = boot;
      if (boot.palette_stops && typeof boot.palette_stops === "object") {
        G.paletteStops = boot.palette_stops;
      }
      updateEnvBadge(boot);
      if (boot.gmt_available === false) {
        showError(`GMT is not available on this server. Click "GMT missing" in the bottom-left footer to configure its path.`);
      }
      await browseDir(boot.root_dir);
      for (const f of boot.initial_files || []) {
        await openDataset(f, true);
      }
      maybeShowWhatsNew(boot);
    } catch (err) {
      showError(err.message);
    }
  }

  Object.assign(G, {
    openDataset,
    plotVariable,
    enablePlotControls,
    scheduleRender,
    renderActivePlot,
    jumpHistory,
    applySubregion,
  });

  init();
})();
