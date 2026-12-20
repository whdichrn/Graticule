"""Tests for modular backend imports and transport-agnostic GraticuleService."""

from graticule.backend import cn_borders, cpt, gmt_script, plot_config, projections
from graticule.backend.gmt_engine import GMTEngine, PlotConfig
from graticule.backend.service import GraticuleService, SERVER_VERSION


def test_backend_module_exports_are_compatible():
    assert GMTEngine.CPT_OPTIONS is plot_config.CPT_OPTIONS
    assert GMTEngine.SECTORS is projections.INTERRUPTED_OCEAN_SECTORS
    assert GMTEngine.CATEGORICAL_RGB is cpt.CATEGORICAL_RGB
    assert GMTEngine.DEFAULT_CN_BORDER_DIR == cn_borders.DEFAULT_CN_BORDER_DIR
    assert callable(gmt_script.build_commands)
    assert PlotConfig is plot_config.PlotConfig


def test_graticule_service_direct_dispatch(grids):
    _, regional_nc = grids
    service = GraticuleService()
    try:
        ping = service.dispatch("ping", {})
        assert ping["version"] == SERVER_VERSION
        assert ping["gmt_version"]

        ds = service.dispatch("open_dataset", {"path": str(regional_nc)})
        assert ds["file_name"] == "regional.nc"
        assert any(v["name"] == "temp" for v in ds["variables"])

        cpts = service.dispatch("get_cpt_options", {})
        assert "panoply" in cpts["cpts"]
    finally:
        service.close()
