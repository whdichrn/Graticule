# Graticule

Native macOS SwiftUI and Python/GMT 6 viewer and publication-grade cartographic plotter for NetCDF, HDF, GMT grid, and NumPy `.npz` datasets.

## Highlights

- **Native macOS App (`macos/`)**: SwiftUI interface with Liquid Glass styling (including layered `Graticule.icon` app icon) on macOS 26/27, live Inspector controls, interactive pan/zoom canvas, coordinate hover readout, Path Bar subregion history, and Quick Look-style dataset overview cards.
- **Workspaces** open in separate windows on macOS 13 Ventura. On macOS 14 and later, use ⌘T for a new tab. On all supported systems, use ⌘N for an independent window.
- **Format Support**: NetCDF (`.nc`, `.nc4`, `.cdf`), GMT grids (`.grd`), HDF5 (`.h5`, `.hdf`), and NumPy archives (`.npz` with automatic cached NetCDF conversion).
- **Along-track NetCDF**: Plot numeric 1D observations as colored points when longitude and latitude share their dimension, for example `lon(time)`, `lat(time)`, and `value(time)`. Missing samples leave gaps. The sidebar separates NetCDF groups by path. Each track uses the coordinates from its own group and observation dimension. Choose `haxby` in the palette menu or pass `-C haxby` on the CLI.
- **Drag and Drop**: Drop files onto an existing plot to add them to the sidebar. Double-click a variable to replace the plot or Command-double-click to open it in a new workspace.
- **Sidebar selection** supports Command-click for individual rows and Shift-click for a range. With the sidebar focused, press `⌘⌫` to close the selected datasets. Selecting multiple rows from one file closes that file once. Files remain on disk.
- **Canvas readout** shows coordinates as you move. Pause briefly to read the nearest source cell or a nearby track observation. Coordinates are interpolated from the projection grid. Values come from the original slice before map masking, so they can differ from a resampled preview.
- **Plot comparison** keeps the map in place when changing style or time slice. Choose Auto, Symmetric or Manual for the color range. Switching files in one workspace carries the style across compatible variables with matching names and explicit units.
- **Large-Grid Performance**: Fast previews sample large NetCDF grids and fit the canvas at its display scale. **Export Image** renders separately at 300 DPI or higher. Above 25 million cells in the selected region, the backend samples the source to an output-sized grid (up to 6000 × 3000) to bound memory. Automatic color limits can differ between preview and export. Use a manual range for identical limits.
- **Interactive Subregion & Polar Presets**: Box-select geographic subregions (drill down with the Path Bar or open a separate workspace with `⌥`-drag) and jump to Arctic/Antarctic stereographic presets.
- **Reproducible GMT 6 Modern Mode Workflow**: Inspect, edit, synchronize, or export standalone `gmt` bash scripts at any time.
- **Optional GMT-China CN-Border Support**: Disabled by default; can be enabled in **Settings (`⌘,`) → General → Show GMT-China border options** with native `URLSession` download or offline ZIP import.
- **Headless CLI**: Batch render maps, inspect variables, and generate standalone GMT scripts directly from the terminal.

## Requirements

- **GMT 6** and **Ghostscript** (`gmt`, `gs`) on `PATH` or inside your Python/conda/micromamba environment.
- **Python 3.9+** with `numpy`, `xarray`, `netCDF4` (and `pdftocairo` from Poppler for optional SVG export).
- **macOS 13.0+ (Ventura and newer)** to run the native macOS app (`Graticule.app`), or Xcode / Swift 6 toolchain to build from source. Prebuilt releases bundle the Python backend inside `Graticule.app/Contents/Resources/backend`.

## Quick Start

[Download the latest macOS release](https://github.com/whdichrn/Graticule/releases/latest) for Apple silicon or Intel. Unzip the archive and move Graticule.app to Applications. The app includes the Graticule backend. Install the runtime dependencies listed above, then use **Settings → Environment → Restart & Test** to verify your setup.

### 1. Install the Python Backend & CLI

```bash
python -m pip install -e .
```

Use the CLI:

```bash
# Print dataset metadata and variable list
graticule dataset.nc -i

# Print ncdump -h style CDL header summary
graticule dataset.nc --cdl

# Render a publication PNG
graticule dataset.nc -v elevation -o map.png -J IntMollOcean -C turbo --mask land --dpi 300

# Render a categorical flag grid with automatic CF flag detection
graticule GEBCO_2026_TID.nc -v tid --categorical -o tid.png

# Plot a geolocated track using the Haxby palette
graticule example.nc -v value -C haxby -o track.png

# Render a regional plot with explicit -R and -T range
graticule dataset.nc -v temperature -o regional.pdf -R 110/125/18/30 -T -50/50

# Export a reproducible GMT Modern Mode script
graticule dataset.nc -v elevation -s > run_plot.sh

# Launch the local Web UI (zero extra Python dependencies)
graticule serve --root /path/to/data --open

# Or on a remote Linux/HPC server via SSH port forwarding
graticule serve --root /data --port 8765
# Then on your local machine:
ssh -L 8765:127.0.0.1:8765 user@server
```

### 2. Build & Install Native macOS App (`Graticule.app`)

```bash
bash macos/scripts/build_app.sh --install
```

Optional `--set-default` registers `/Applications/Graticule.app` as the default handler for `.nc`, `.nc4`, `.cdf`, `.grd`, `.h5`, `.hdf`, and `.npz` files.

Environment overrides (optional, configurable in **Settings → Environment**):

- `GRATICULE_PYTHON`: path to Python interpreter with `numpy`, `xarray`, `netCDF4`
- `GMT_BIN`: path to `gmt` executable
- `GRATICULE_ROOT`: path to this repository root

## Running Tests

```bash
# Python backend, CLI, metadata, and RPC server tests
python -m pytest -q tests

# Swift package & live RPC integration tests
swift test --package-path macos
```

## License & Acknowledgments

Released under the **MIT License** — see [LICENSE](LICENSE).

**Acknowledgments & Disclaimer**: Graticule is inspired by **NASA GISS Panoply** and powered by **Generic Mapping Tools (GMT 6)**. Graticule is an independent open-source project and is not affiliated with, sponsored by, or endorsed by NASA or the GMT development team.
