# Graticule

Native macOS SwiftUI and Python/GMT 6 viewer and publication-grade cartographic plotter for NetCDF, HDF, GMT grid, and NumPy `.npz` datasets, built around a single HTTP server core.

## Highlights

- **Single Server Core**: One Python HTTP/JSON server (`graticule --serve`) powers both the native macOS app (local and remote) and the built-in zero-dependency Web UI.
- **Native macOS App (`macos/`)**: SwiftUI interface with Liquid Glass styling (including layered `Graticule.icon` app icon) on macOS 26/27, live Inspector controls, interactive pan/zoom canvas, coordinate hover readout, and Path Bar subregion history.
- **Per-Window Isolated Workspaces**: Open local files in one window and one or more remote SSH servers in separate windows simultaneously, each with its own independent **Files** tree and tab group (`⌘T` tabs share the same backend; `⌘N` opens a new independent local window; `⇧⌘K` connects to a remote server in a new window).
- **Unified Launcher CLI**: `graticule [TARGET]` handles local files/folders, `ssh host:/path`, `ssh://host/path`, or an already running server URL—opening the native macOS GUI by default on macOS (`--web` for browser, `--serve` for foreground server only) and staying attached in the foreground (`Ctrl+C` stops the session).
- **Format Support**: NetCDF (`.nc`, `.nc4`, `.cdf`), GMT grids (`.grd`), HDF5 (`.h5`, `.hdf`), and NumPy archives (`.npz` with automatic cached NetCDF conversion).
- **Along-track NetCDF**: Plot numeric 1D observations as colored points when longitude and latitude share their dimension (e.g., `lon(time)`, `lat(time)`, `value(time)`), grouped cleanly in the sidebar.
- **Large-Grid Performance**: Fast previews sample large NetCDF grids to fit the canvas; **Export Image** renders separately at 300 DPI or higher.
- **Interactive Subregion & Polar Presets**: Box-select geographic subregions with natural outward snapping (`⌥`-drag for exact unsnapped bounds; `⌘`-drag on macOS to open in a new tab/window), drill down with the Path Bar, and jump to Arctic/Antarctic stereographic presets.
- **Full WebUI Parity**: Offline 3-pane Web UI with editable GMT Script editor (`Apply & Render` / `Run in Bash`), central meridian controls, 3-state Color Range (`Auto` / `Symmetric` / `Manual`), nested HDF5 groups, Quick Export PNG/JPEG/TIFF, keyboard shortcuts, and a live Server Environment dialog.
- **SSH Incremental Sync & Slurm Offloading**: Built-in SSH connector syncs backend updates via SHA-256 manifest caching, supports `--gmt` and `--remote-init` for custom server modules, automatically offloads large grids (`>1 GiB` by default) to Slurm compute nodes when available, and cancels active subprocess groups on shutdown.
- **Reproducible GMT 6 Modern Mode Workflow**: Inspect, edit, synchronize, or export standalone `gmt` bash scripts for headless batch reproduction at any time.
- **Optional GMT-China CN-Border Support**: Disabled by default; enable in **Settings (`⌘,`) → General → Show GMT-China border options**.

## Requirements

- **GMT 6** and **Ghostscript** (`gmt`, `gs`) on `PATH` or inside your Python/conda/micromamba environment.
- **Python 3.9+** with `numpy`, `xarray`, `netCDF4` (and `pdftocairo` from Poppler for optional SVG export).
- **macOS 13.0+ (Ventura and newer)** for the native macOS app (`Graticule.app`). Linux/HPC hosts need only the Python/GMT server and a browser (or a macOS client connecting over SSH).

## Quick Start

### 1. Install the Python Backend & Launcher

```bash
python -m pip install -e .
```

Common invocations:

```bash
# Open the current directory (macOS GUI by default; server-only on headless hosts)
graticule

# Open a local dataset or folder in a new GUI window (Ctrl+C stops the server)
graticule dataset.nc
graticule ./data --web

# Connect to a remote SSH server in the foreground (incremental SHA-256 sync)
graticule ssh user@host:/path/to/data
graticule user@host:/path/to/grid.nc
graticule ssh://user@host/path/to/data --web --remote-init "module load gmt"

# Customize remote GMT or Slurm compute-node offloading
graticule ssh user@host:/path/to/data --gmt /path/to/gmt --slurm-threshold-gb 1.0

# Attach GUI or browser to an already running server (e.g., forwarded from HPC)
graticule "http://127.0.0.1:8765/?token=..."

# Start a foreground HTTP server only (auto-selects a free port if 8765 is busy)
graticule --serve --root /path/to/data --port 8765
```

Inside HPC jobs (e.g., Slurm/PBS/LSF), `graticule --serve` automatically binds `0.0.0.0` with a mandatory random token and prints the SSH port-forwarding command.

### 2. Build & Install Native macOS App (`Graticule.app`)

```bash
bash macos/scripts/build_app.sh --universal --install
```

Optional `--set-default` registers `/Applications/Graticule.app` as the default handler for `.nc`, `.nc4`, `.cdf`, `.grd`, `.h5`, `.hdf`, and `.npz` files.

Environment overrides (optional, configurable in **Settings → Environment**):

- `GRATICULE_PYTHON`: path to Python interpreter with `numpy`, `xarray`, `netCDF4`
- `GMT_BIN`: path to `gmt` executable
- `GRATICULE_ROOT`: path to this repository root

## Running Tests

```bash
# Python backend, CLI, metadata, and HTTP server tests
python -m pytest -q tests

# Swift package & HTTP client integration tests
cd macos && swift test
```
