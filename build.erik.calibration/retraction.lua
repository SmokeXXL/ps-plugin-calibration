-- ABOUTME: Retraction calibration plugin: prints Orca's twin-post tower whose
-- ABOUTME: inter-post travel retracts more per 1 mm height band.

info = {
    id = "retraction",
    type = "project.plugin",
    title = "Retraction",
    menu = "Calibration (SmokeXXL)/Retraction",
    params = {
        {name = "tool", label = "Extruder / Tool (1 = T0, 2 = T1...)", type = "int",
         default = 1},
        {name = "nozzle", label = "Nozzle [mm] (0 = auto)", type = "string", default = "0"},
        {name = "layer_height", label = "Layer Height [mm] (0 = auto)", type = "string", default = "0"},
        {name = "ret_start", label = "Start Length [mm]", type = "string",
         default = "0"},
        {name = "ret_end", label = "End Length [mm]", type = "string",
         default = "2"},
        {name = "ret_step", label = "Step [mm per 1mm band]", type = "string",
         default = "0.1"},
        {name = "bed_width", label = "Bed Width [mm] (0 = auto)", type = "int", default = 0},
        {name = "bed_depth", label = "Bed Depth [mm] (0 = auto)", type = "int", default = 0},
    },
}

function execute(opts)
    local util = require("plugin_util")
    local gen = require("retraction_gen")

    local bed = api.project:current_bed()

    local rel_e = util.guarded(true, function()
        return bed:printer_presets():value("use_relative_e_distances")
    end)
    if rel_e ~= true then
        util.show_error("Retraction", "RET: NEEDS RELATIVE E")
        return
    end

    local tool_idx = util.clamp_tool(bed, opts.tool)
    local slot_idx = tool_idx - 1
    
    local ui_nozzle = util.parse_number(opts.nozzle, 0)
    local ui_lh = util.parse_number(opts.layer_height, 0)

    local bed_w, bed_d, bed_src = util.resolve_bed_size(bed, opts.bed_width, opts.bed_depth)

    local S = {
        tool_idx = tool_idx,
        slot_idx = slot_idx,
        ret_start = util.parse_number(opts.ret_start, 0),
        ret_end = util.parse_number(opts.ret_end, 2),
        ret_step = util.parse_number(opts.ret_step, 0.1),
        bed_w = bed_w,
        bed_d = bed_d,
        layer_height = (ui_lh > 0) and ui_lh or util.guarded(0.2, function()
            return bed:print_presets():value("layer_height")
        end),
        nozzle = (ui_nozzle > 0) and ui_nozzle or util.guarded(0.4, function()
            local tools = bed:printer_config().tools
            if tools and tools[tool_idx] then
                return tools[tool_idx]:nozzle_diameter()
            end
            return tools[1]:nozzle_diameter()
        end),
        perimeter_speed = util.tool_value(bed, slot_idx, "perimeter_speed", 0),
        travel_speed = util.tool_value(bed, slot_idx, "travel_speed", 150, true),
        vol_cap = util.guarded(0, function()
            return bed:material_presets(slot_idx):value("filament_max_volumetric_speed")
        end),
        filament_d = util.guarded(1.75, function()
            return bed:material_presets(slot_idx):value("filament_diameter")
        end),
        flow_mult = util.guarded(1.0, function()
            return bed:material_presets(slot_idx):value("extrusion_multiplier")
        end),
        retract = util.tool_value(bed, slot_idx, "retract_length", 0.8, "overrides"),
        retract_speed = util.tool_value(bed, slot_idx, "retract_speed", 35, true),
        deretract_speed = util.tool_value(bed, slot_idx, "deretract_speed", 0),
        zhop = util.tool_value(bed, slot_idx, "retract_lift", 0.5, "overrides"),
        retract_layer_change = util.tool_value(bed, slot_idx, "retract_layer_change", true),
    }
    local _, retract_src = util.tool_value(bed, slot_idx, "retract_length", 0.8, "overrides")
    local _, lift_src = util.tool_value(bed, slot_idx, "retract_lift", 0.5, "overrides")
    print(string.format(
        "Retraction: Tool T%d retract %.2f mm @ %g mm/s (from %s), lift %.2f (from %s); max flow %g mm3/s; bed %gx%g (%s)",
        slot_idx, S.retract, S.retract_speed, retract_src, S.zhop, lift_src, S.vol_cap, bed_w, bed_d, bed_src))

    local r = gen.build(S)
    if not r.valid then
        util.show_error("Retraction", "RET: BAD RANGE")
        return
    end
    if not r.fits then
        util.show_error("Retraction", "RET: BED TOO SMALL")
        return
    end

    bed:print_presets():set("layer_height", S.layer_height)
    bed:print_presets():set("first_layer_height", S.layer_height)
    pcall(function() bed:print_presets():set("brim_type", "no_brim") end)
    bed:print_presets():set("skirts", 0)

    -- Force slicer to use selected tool for global settings and wiping
    bed:print_presets():set("perimeter_extruder", tool_idx)
    bed:print_presets():set("infill_extruder", tool_idx)
    bed:print_presets():set("solid_infill_extruder", tool_idx)
    bed:print_presets():set("support_material_extruder", tool_idx)
    bed:print_presets():set("support_material_interface_extruder", tool_idx)

    api.project:clear_layer_custom_steps(bed)
    for _, layer in ipairs(r.layers) do
        api.project:insert_layer_custom_gcode(bed, layer.insert_z, layer.gcode)
    end
    
    api.project:add_object{
        mesh = api.make_cylinder(r.handle.diameter / 2, r.handle.height),
        type = VolumeType.Solid,
        extruder = S.tool_idx,
    }

    local top_len = S.ret_start + (r.bands - 1) * S.ret_step
    print(string.format(
        "Retraction: Tool T%d, %.2f..%.2f step %.2f (%d bands to %.1f mm), speed %d mm/s",
        S.slot_idx, S.ret_start, top_len, S.ret_step, r.bands, r.tower_top, r.speed))
end