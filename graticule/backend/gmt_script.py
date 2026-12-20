"""GMT Modern Mode command generation, script export, and script parsing."""

from dataclasses import asdict, replace
import json
import os
import re
import shlex

from .cn_borders import find_cn_border_file
from .plot_config import PlotConfig, _is_track_spec, parse_gmt_conf
from .projections import INTERRUPTED_OCEAN_SECTORS, clean_float


def region_flag(region):
    span_x = abs(float(region[1]) - float(region[0]))
    span_y = abs(float(region[3]) - float(region[2]))
    w = clean_float(float(region[0]), span_x)
    e = clean_float(float(region[1]), span_x)
    s = clean_float(float(region[2]), span_y)
    n = clean_float(float(region[3]), span_y)
    return f"-R{w:.12g}/{e:.12g}/{s:.12g}/{n:.12g}"


def ps_escape(text):
    # GMT uses ISOLatin1+ encoding by default; convert common UTF-8 symbols to octal escapes.
    return (
        str(text)
        .replace("\n", " ")
        .replace("\u00b0", "\\260")
        .replace("\u00b1", "\\261")
        .replace("\u00d7", "\\327")
        .replace("\u2013", "-")
        .replace("\u2014", "-")
        .replace("\u2212", "-")
        .replace("+", "\\+")
    )


def label_text(text):
    return ps_escape(text)


def ps_unescape(text):
    return (
        str(text)
        .replace("\\+", "+")
        .replace("\\260", "\u00b0")
        .replace("\\261", "\u00b1")
        .replace("\\327", "\u00d7")
    )


def merge_options(base, extra):
    tokens = shlex.split(extra)
    keys = {a.split("=", 1)[0] if a.startswith("--") else a[:2] for a in tokens if a.startswith("-")}
    kept = [
        a for a in base
        if not a.startswith("-") or (a.split("=", 1)[0] if a.startswith("--") else a[:2]) not in keys
    ]
    return kept + tokens


def frame_args(config, title=True):
    args = []
    if config.show_frame:
        for axis, interval in (("x", config.x_interval), ("y", config.y_interval)):
            stride = f"{interval:.12g}" if interval else ""
            args.append(f"-B{axis}a{stride}f" + (f"g{stride}" if config.show_grid else ""))
        args.append(f"-B{config.frame_sides}" + (f"+t{label_text(config.title)}" if title and config.title else ""))
    return args


def coast_command(config):
    args = ["coast", f"-D{config.coast_resolution}"]
    if config.mask_mode == "land":
        args.append(f"-G{config.mask_color}")
    elif config.mask_mode == "ocean":
        args.append(f"-S{config.mask_color}")
    if config.show_coast:
        args.append(f"-W{config.coast_pen}")
    if config.border_mode in ("gmt_global", "global_cn_l1", "global_cn_la") or (
        config.show_borders and config.border_mode == "none"
    ):
        args.append("-N1/0.4p,gray40")
    args = merge_options(args, config.coast_args)
    return args if len(args) > 2 else None


def gmt_settings(config):
    proj_head = (config.projection or "")[:1]
    is_polar_or_azimuthal = proj_head in "SsAaGgEeFf"
    has_north_annot = "N" in (config.frame_sides or "")
    if is_polar_or_azimuthal or has_north_annot:
        title_offset = f"{max(24.0, float(config.annotation_size) + 16.0):g}p"
    else:
        title_offset = "12p"
    conf = {
        "GMT_THEME": "classic",
        "PROJ_LENGTH_UNIT": "cm",
        "MAP_FRAME_TYPE": "plain",
        "FONT_TITLE": f"{config.title_size:g}p,Helvetica",
        "FONT_ANNOT_PRIMARY": f"{config.annotation_size:g}p,Helvetica",
        "FONT_LABEL": f"{config.label_size:g}p,Helvetica",
        "MAP_TITLE_OFFSET": title_offset,
        "MAP_ANNOT_OFFSET_PRIMARY": "4p",
        "MAP_LABEL_OFFSET": "6p",
        "MAP_FRAME_PEN": "0.6p,gray30",
        "MAP_GRID_PEN_PRIMARY": "0.25p,gray65,-",
        "MAP_TICK_LENGTH_PRIMARY": "3p/1.5p",
        "COLOR_NAN": config.nan_color,
        "FORMAT_GEO_MAP": "dddF",
        "PS_MEDIA": "5102x5102",
    }
    conf.update(parse_gmt_conf(config.gmt_conf))
    return conf


def build_commands(engine, config, target, fmt, grid=None, cat_cpt_path=None):
    """One command builder serves GUI rendering, CLI and exported scripts."""
    conf = gmt_settings(config)
    if fmt != "ps":
        conf["PS_MEDIA"] = "auto"
    cmds = [["begin", target, fmt, f"E{config.dpi}"], ["set", *[x for kv in conf.items() for x in kv]]]
    use_cat = bool(config.cpt_categorical and cat_cpt_path)
    cpt_flag = f"-C{cat_cpt_path}" if use_cat else "-C"
    if not use_cat:
        lo, hi = config.cpt_range
        # Explicit sampling makes continuous (-Z) and discrete modes visibly different.
        count = 257 if config.cpt_continuous else config.cpt_levels + 1
        cpt = ["makecpt", f"-C{config.cpt}", "-D", f"-T{lo:.15g}/{hi:.15g}/{count}+n"]
        if config.cpt_continuous:
            cpt.append("-Z")
        if config.cpt_reverse:
            cpt.append("-Ic")
        if _is_track_spec(config.grid_spec):
            # A transparent NaN entry skips missing point symbols entirely.
            cpt += ["-M", "--COLOR_NAN=-"]
        cpt = merge_options(cpt, config.makecpt_args)
        cmds.append(cpt)
    grid = grid or config.grid_spec
    interrupted = config.projection == "IntMollOcean"
    sectors = INTERRUPTED_OCEAN_SECTORS if interrupted else [(None, None, config.region, 0, 0)]
    custom_frame = False
    for clon, width, region, ox, oy in sectors:
        proj = f"W{clon}/{width}c" if interrupted else config.projection
        if _is_track_spec(grid):
            args = ["plot", grid, "-Sc0.09c", "-fg"]
        else:
            args = ["grdimage", grid, f"-n{config.interpolation}+c", f"-E{config.dpi}"]
        args += [region_flag(region), f"-J{proj}", cpt_flag, f"-Xa{5+ox}c", f"-Ya{5+oy}c"]
        extra = shlex.split(config.extra_args)
        custom_frame = any(a.startswith("-B") for a in extra)
        frame_config = config
        if interrupted and config.frame_sides == "WSen":
            frame_config = replace(config, frame_sides=("W" if ox == 0 else "w") + ("en" if oy else "es"))
        if not custom_frame:
            args += frame_args(frame_config, title=not interrupted)
        elif config.title and not interrupted and not any("+t" in a for a in extra):
            frame_idx = next(
                (i for i, a in enumerate(extra) if a.startswith("-B") and (len(a) == 2 or a[2] in "WESNwesn+")),
                None,
            )
            if frame_idx is None:
                extra.append(f"-B+t{label_text(config.title)}")
            else:
                extra[frame_idx] += f"+t{label_text(config.title)}"
        args = merge_options(args, shlex.join(extra))
        cmds.append(args)
        coast = coast_command(config)
        if coast and not config.projection.startswith(("X", "x")):
            cmds.append(coast + [region_flag(region), f"-J{proj}", f"-Xa{5+ox}c", f"-Ya{5+oy}c"])
        if not config.projection.startswith(("X", "x")) and config.border_mode in (
            "cn_l1", "cn_la", "global_cn_l1", "global_cn_la"
        ):
            variant = "la" if config.border_mode.endswith("_la") else "l1"
            border_file = find_cn_border_file(variant, config.cn_border_dir)
            if not border_file:
                raise RuntimeError(
                    "GMT-China CN-border dataset (CN-border-L1.gmt / CN-border-La.gmt) was not found. "
                    "Download it in Inspector or Settings (⌘,) -> Environment."
                )
            pen = config.border_pen.strip() or "0.5p,gray25"
            cmds.append(["plot", border_file, region_flag(region), f"-J{proj}", f"-W{pen}", f"-Xa{5+ox}c", f"-Ya{5+oy}c"])
    if interrupted or (not config.show_frame and config.title and not custom_frame):
        dims = engine.get_map_dimensions_cm(config.region, config.projection, config.gmt_conf)
        local_r = f"-R0/{dims[0]}/0/{dims[1]}"
        local_j = f"-JX{dims[0]}c/{dims[1]}c"
        cmds.append(["basemap", local_r, local_j, "-Xa5c", "-Ya5c", "-B+n"])
        if config.title:
            font = gmt_settings(config)["FONT_TITLE"]
            text = ps_escape(config.title)
            cmds.append(["text", local_r, local_j, "-Xa5c", "-Ya5c", "-N", "-D0c/0.35c", f"-F+cTC+f{font}+jBC+t{text}"])
    if config.show_colorbar:
        if use_cat:
            cb_args = ["colorbar", cpt_flag, "-Xa5c", "-Ya5c", "-DJBC+w75%/0.3c+h+o0c/1.1c", "-L"]
            if config.colorbar_title:
                cb_args.append(f"-By+l{label_text(config.colorbar_title)}")
            cb_args.extend([f"--FONT_ANNOT_PRIMARY={config.annotation_size:g}p", f"--FONT_LABEL={config.label_size:g}p"])
            cmds.append(merge_options(cb_args, config.colorbar_args))
        else:
            cmds.append(
                merge_options(
                    [
                        "colorbar", "-C", "-Xa5c", "-Ya5c", "-DJBC+w70%/0.3c+h+o0c/1.1c",
                        "-Baf" + (f"+l{label_text(config.colorbar_title)}" if config.colorbar_title else ""),
                        f"--FONT_ANNOT_PRIMARY={config.annotation_size:g}p",
                        f"--FONT_LABEL={config.label_size:g}p",
                    ],
                    config.colorbar_args,
                )
            )
    cmds.append(["end"])
    return cmds


def generate_script(engine, config, output_filename="output.png"):
    config = engine.resolve_config(config)
    _, fmt = engine._output_spec(output_filename)
    if fmt == "svg":
        raise ValueError("Standalone GMT scripts support PNG/PDF/EPS/TIFF/JPG/PS. Use --output map.svg for SVG conversion.")
    cat_cpt_text = engine._categorical_cpt_text(config, config.grid_spec) if config.cpt_categorical else None
    commands = build_commands(
        engine,
        config,
        "__GRATICULE_TARGET__",
        fmt,
        cat_cpt_path=("__CAT_CPT__" if cat_cpt_text else None),
    )
    lines = [
        "#!/usr/bin/env bash",
        "# Generated by Graticule",
        "# graticule-config: " + json.dumps(asdict(config)),
        "set -euo pipefail",
        'export GMT_SESSION_NAME="graticule_$$"',
        "work_dir=$(mktemp -d)",
        'trap \'rm -rf "$work_dir"\' EXIT',
        'export GMT_TMPDIR="$work_dir"',
        'export GMT_USERDIR="$work_dir"',
        "",
    ]
    if cat_cpt_text:
        lines.append("cat <<'GRATICULE_CPT_EOF' > \"$work_dir/categorical.cpt\"")
        lines.extend(cat_cpt_text.rstrip("\n").splitlines())
        lines.append("GRATICULE_CPT_EOF")
        lines.append("")
    lines.extend(
        ("gmt " + shlex.join(args))
        .replace("__GRATICULE_TARGET__", '"$work_dir/map"')
        .replace("__CAT_CPT__", '"$work_dir/categorical.cpt"')
        for args in commands
    )
    parent = os.path.dirname(output_filename) or "."
    lines += [
        "mkdir -p -- " + shlex.quote(parent),
        'cp -- "$work_dir/map.' + fmt + '" ' + shlex.quote(output_filename),
    ]
    return "\n".join(lines) + "\n"


def parse_script_to_config(script_text, fallback_config):
    """Read supported GMT plot parameters without evaluating any shell code."""
    config = replace(fallback_config, slice_indices=dict(fallback_config.slice_indices))
    commands = []
    for line in script_text.replace("\\\n", " ").splitlines():
        if line.startswith("# graticule-config: "):
            try:
                config = PlotConfig(**json.loads(line.split(": ", 1)[1]))
            except (TypeError, ValueError) as exc:
                raise ValueError(f"Invalid plot metadata: {exc}") from exc
        try:
            parts = shlex.split(line, comments=True)
        except ValueError as exc:
            raise ValueError(f"Cannot parse script: {exc}") from exc
        if len(parts) > 1 and os.path.basename(parts[0]) == "gmt":
            commands.append(parts[1:])
    baseline_settings = gmt_settings(config)
    if any(a[0] == "begin" and len(a) > 2 and a[2] != "ps" for a in commands):
        baseline_settings["PS_MEDIA"] = "auto"
    custom_settings = parse_gmt_conf(config.gmt_conf)
    grids = [
        a for a in commands
        if a[0] == "grdimage" or (a[0] == "plot" and len(a) > 1 and _is_track_spec(a[1]))
    ]
    if not grids:
        raise ValueError("No GMT grid or track command was found to synchronize.")
    interrupted = len(grids) == 6 and any("-JW60/9c" in a for a in grids)
    settings = {}
    config.show_colorbar = any(a[0] == "colorbar" for a in commands)
    config.show_coast = config.show_borders = False
    config.border_mode = "none"
    config.mask_mode = "none"
    has_global_n = False
    cn_variant = None
    for args in commands:
        module = args[0]
        if module == "set":
            settings.update(zip(args[1::2], args[2::2]))
        elif module == "begin":
            for a in args[2:]:
                if a.startswith("E") and a[1:].isdigit():
                    config.dpi = int(a[1:])
        elif module == "makecpt":
            config.cpt_continuous = "-Z" in args
            config.cpt_reverse = any(a in ("-I", "-Ic") for a in args)
            extra = []
            for a in args[1:]:
                if a.startswith("-C"):
                    config.cpt = a[2:]
                elif a.startswith("-T"):
                    vals = a[2:].split("/")
                    config.cpt_range = tuple(map(float, vals[:2]))
                    if not config.cpt_continuous and len(vals) == 3:
                        config.cpt_levels = (
                            int(float(vals[2][:-2])) - 1
                            if vals[2].endswith("+n")
                            else round((config.cpt_range[1] - config.cpt_range[0]) / float(vals[2]))
                        )
                elif _is_track_spec(config.grid_spec) and a in ("-M", "--COLOR_NAN=-"):
                    continue
                elif a not in ("-D", "-Z", "-I", "-Ic"):
                    extra.append(a)
            config.makecpt_args = shlex.join(extra)
        elif args is grids[0]:
            old_proj = config.projection
            old_region = config.region
            config.show_frame = False
            config.show_grid = False
            config.title = ""
            extra = []
            for a in args[2:]:
                if module == "plot" and a in ("-Sc0.09c", "-fg"):
                    continue
                if a.startswith("-J"):
                    config.projection = a[2:]
                elif a.startswith("-R"):
                    config.region = tuple(map(float, a[2:].split("/")))
                elif a.startswith("-n"):
                    config.interpolation = a[2]
                elif a.startswith(("-X", "-Y", "-E", "-C")):
                    continue
                elif a.startswith("-B"):
                    if "+t" in a:
                        config.title = ps_unescape(a.split("+t", 1)[1])
                    frame = a[2:].split("+", 1)[0]
                    axis = re.fullmatch(r"([xy])a([\d.eE+-]*)f(?:g([\d.eE+-]*))?", frame)
                    if axis:
                        setattr(config, "x_interval" if axis[1] == "x" else "y_interval", float(axis[2]) if axis[2] else 0)
                        config.show_grid = config.show_grid or "g" in frame
                        config.show_frame = True
                    elif re.fullmatch(r"[WESNwesn]+", frame):
                        config.frame_sides = frame
                        config.show_frame = True
                    elif frame in ("af", "afg"):
                        config.show_frame = True
                        config.show_grid = "g" in frame
                    elif a.startswith("-B+n"):
                        config.show_frame = False
                    elif a.startswith("-B+t"):
                        pass
                    else:
                        extra.append(a)
                        config.show_frame = True
                else:
                    extra.append(a)
            config.extra_args = shlex.join(extra)
            if old_proj != config.projection:
                config.projection_mode = "manual"
            if interrupted:
                config.projection = "IntMollOcean"
                config.region = old_region
        elif module == "coast":
            extra = []
            for a in args[1:]:
                if a.startswith("-W"):
                    config.show_coast = True
                    config.coast_pen = a[2:]
                elif a.startswith("-N"):
                    has_global_n = True
                elif a.startswith("-G"):
                    config.mask_mode = "land"
                    config.mask_color = a[2:]
                elif a.startswith("-S"):
                    config.mask_mode = "ocean"
                    config.mask_color = a[2:]
                elif a.startswith("-D"):
                    config.coast_resolution = a[2:]
                elif not a.startswith(("-R", "-J", "-X", "-Y")):
                    extra.append(a)
            config.coast_args = shlex.join(extra)
        elif module == "plot":
            for a in args[1:]:
                if a.startswith("-W") and len(a) > 2:
                    config.border_pen = a[2:]
                elif not a.startswith("-"):
                    base = os.path.basename(a)
                    if base == "CN-border-L1.gmt":
                        cn_variant = "l1"
                    elif base == "CN-border-La.gmt":
                        cn_variant = "la"
        elif module == "colorbar":
            extra = []
            for a in args[1:]:
                if a.startswith("-Baf"):
                    config.colorbar_title = ps_unescape(a.split("+l", 1)[1]) if "+l" in a else ""
                elif a.startswith("-By+l") or a.startswith("-Bx+l"):
                    config.colorbar_title = ps_unescape(a.split("+l", 1)[1])
                elif a in (
                    "-C", "-L", "-Xa5c", "-Ya5c",
                    "-DJBC+w70%/0.3c+h+o0c/1.1c",
                    "-DJBC+w75%/0.3c+h+o0c/1.1c",
                    f"--FONT_ANNOT_PRIMARY={config.annotation_size:g}p",
                    f"--FONT_LABEL={config.label_size:g}p",
                ):
                    continue
                elif a.startswith("-C") and a.endswith(".cpt"):
                    continue
                else:
                    extra.append(a)
            config.colorbar_args = shlex.join(extra)
        elif module in ("basemap", "text") and (interrupted or not config.show_frame):
            for a in args:
                if "+t" in a:
                    config.title = ps_unescape(a.split("+t", 1)[1])
    if interrupted:
        config.projection = "IntMollOcean"
        config.frame_sides = fallback_config.frame_sides
        config.projection_mode = fallback_config.projection_mode
    if has_global_n and cn_variant == "la":
        config.border_mode = "global_cn_la"
    elif has_global_n and cn_variant == "l1":
        config.border_mode = "global_cn_l1"
    elif cn_variant == "la":
        config.border_mode = "cn_la"
    elif cn_variant == "l1":
        config.border_mode = "cn_l1"
    elif has_global_n:
        config.border_mode = "gmt_global"
    else:
        config.border_mode = "none"
    config.show_borders = has_global_n
    for key, value in settings.items():
        if value == baseline_settings.get(key):
            continue
        if key in ("FONT_TITLE", "FONT_ANNOT_PRIMARY", "FONT_LABEL"):
            field_name = {
                "FONT_TITLE": "title_size",
                "FONT_ANNOT_PRIMARY": "annotation_size",
                "FONT_LABEL": "label_size",
            }[key]
            match = re.match(r"([\d.]+)p(?:,Helvetica)?$", value)
            if match:
                setattr(config, field_name, float(match.group(1)))
                custom_settings.pop(key, None)
            else:
                custom_settings[key] = value
        elif key == "COLOR_NAN":
            config.nan_color = value
        else:
            custom_settings[key] = value
    config.gmt_conf = ", ".join(f"{k}={v}" for k, v in custom_settings.items())
    config.validate()
    return config
