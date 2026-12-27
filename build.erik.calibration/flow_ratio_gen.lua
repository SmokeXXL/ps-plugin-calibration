-- ABOUTME: Builds the flow-ratio calibration plate as per-layer G-code blobs: a
-- ABOUTME: grid of pads (optionally labeled), each extruded at its own flow multiplier. Pure.

info = nil

-- Lazy proxy: `require` is unavailable while the plugin scan loads this file,
-- so the module is resolved on first use (at execute time).
local draw = setmetatable({}, {__index = function(_, k) return require("draw")[k] end})

local M = {}

M.PAD_W = 30.0
M.PAD_H = 20.0
M.TAB_W = 20.0
M.TAB_H = 7.0
M.TAB_LAYERS = 2
M.GAP = 6.0
M.COLS = 4
M.LAYERS = 10              -- default 2.0 mm pad height at 0.2 mm layer height (3 bottom + 2 sparse + 5 top)
M.PERIMETERS = 2           -- rigid 2-wall shell around sparse infill cushion
M.SPARSE_INFILL_DENSITY = 0.20
M.BOTTOM_MIN_MM = 0.60
M.SPARSE_MIN_MM = 0.40
M.TOP_MIN_MM = 1.00
M.SOLID_MIN_MM = 1.00
M.MARGIN = 10.0
M.HANDLE_XY = 8.0
M.HANDLE_BRIM_W = 3.0      -- 1st-layer brim around handle cube(s) [mm]
M.CLEARANCE = 3.0          -- gap between handle brim and grid/pad brim [mm]
M.BRIM_W = 3.0             -- optional 1st-layer connected brim width per pad [mm] (meets neighbor at GAP/2)
M.FIRST_LAYER_SPEED = 30
M.GLYPH_SPEED = 20
M.WALL_SPEED_FRACTION = 0.6
M.TOP_SPEED_FRACTION = 0.5
M.INSERT_Z_FRACTION = 0.5

function M.resolve_speed(requested, perimeter_speed, vol_cap, line_width, layer_height)
    local speed = (requested and requested > 0) and requested
                  or math.max(100, perimeter_speed or 0)
    if vol_cap and vol_cap > 0 then
        speed = math.min(speed, vol_cap / draw.bead_area(line_width, layer_height))
    end
    return math.floor(speed)
end

--- Build a layer plan scaled to layer_height.
--- With use_sparse = true (default): >= 0.6 mm bottom solid (min 3 layers),
--- >= 0.4 mm sparse 20% infill cushion (min 2 layers) so over-extrusion from
--- bottom layers does not accumulate upward, and >= 1.0 mm top solid shell
--- (min 4 layers, 5 at 0.20 mm) so the top evaluation surface bridges cleanly.
--- With use_sparse = false: fast solid stack (>= 1.0 mm, min 5 layers).
function M.build_layer_plan(layer_height, use_sparse)
    local h = (layer_height and layer_height > 0) and layer_height or 0.2
    local plan = {}
    local function add_layer(role, width, density)
        local idx = #plan + 1
        local angle = (idx % 2 == 1) and 45 or 135
        table.insert(plan, {
            role = role,
            width = width,
            angle = angle,
            density = density,
        })
    end

    if use_sparse ~= false then
        local n_bottom = math.max(3, math.ceil(M.BOTTOM_MIN_MM / h - 1e-9))
        local n_sparse = math.max(2, math.ceil(M.SPARSE_MIN_MM / h - 1e-9))
        local n_top = math.max(4, math.ceil(M.TOP_MIN_MM / h - 1e-9))

        for k = 1, n_bottom do
            add_layer("bottom", (k == 1) and "first" or "solid")
        end
        for _ = 1, n_sparse do
            add_layer("sparse", "solid", M.SPARSE_INFILL_DENSITY)
        end
        for k = 1, n_top do
            add_layer((k == n_top) and "top" or "solid", "solid")
        end
    else
        local total = math.max(5, math.ceil(M.SOLID_MIN_MM / h - 1e-9))
        for k = 1, total do
            if k == 1 then
                add_layer("bottom", "first")
            elseif k == total then
                add_layer("top", "solid")
            else
                add_layer("solid", "solid")
            end
        end
    end
    -- Align alternating angles so the final top layer always prints at 45 deg
    -- (finishes at bottom-right, exiting across the gap instead of over the pad).
    local total_n = #plan
    for idx = 1, total_n do
        plan[idx].angle = ((total_n - idx) % 2 == 0) and 45 or 135
    end
    return plan
end

-- Default 10-layer plan for 0.20 mm layer height (3 bottom + 2 sparse 20% + 5 top).
M.LAYER_PLAN = M.build_layer_plan(0.2, true)

function M.layout(S)
    local L = {}
    L.h = S.layer_height or (S.nozzle / 2)
    L.draw_labels = (S.draw_labels ~= false)
    L.brim = (S.brim == true)
    local brim_w = L.brim and M.BRIM_W or 0.0
    local clearance = M.CLEARANCE + M.HANDLE_BRIM_W + brim_w
    L.width = {wall = 1.125 * S.nozzle, first = 1.40 * S.nozzle,
               solid = 1.20 * S.nozzle}

    local start_val = S.start_flow or 0.95
    local step_val = S.step or 0.01
    local count = math.max(1, S.count or 11)

    L.values = {}
    for p = 1, count do
        table.insert(L.values, start_val + (p - 1) * step_val)
    end

    local n = #L.values
    L.v_min = L.values[1]
    L.v_max = L.values[n]

    local cell_w = M.PAD_W
    local cell_h = M.PAD_H + (L.draw_labels and M.TAB_H or 0)
    local cx, cy = S.bed_w / 2, S.bed_d / 2
    local usable_w = S.bed_w - 2 * (M.MARGIN + brim_w)
    local max_cols = math.max(1, math.floor((usable_w + M.GAP) / (cell_w + M.GAP)))

    -- The handle cube is placed at the bed center (bed_w/2, bed_d/2) by PrusaSlicer.
    -- Try column counts from M.COLS up to max_cols so the entire grid stays cleanly
    -- OUTSIDE the handle cube (preferring above with the fewest rows, then below,
    -- then right, then left). On a 250x220 bed, up to 18 labeled pads fit above the cube.
    local placed = false
    local best = nil
    local min_try_cols = math.min(M.COLS, n)
    local max_try_cols = math.min(max_cols, n)

    local function try_place(cols)
        local rows = (n + cols - 1) // cols
        local sx = cols * cell_w + (cols - 1) * M.GAP
        local sy = rows * cell_h + (rows - 1) * M.GAP
        local above_y = cy + M.HANDLE_XY / 2 + clearance
        local below_y = cy - M.HANDLE_XY / 2 - clearance - sy
        local right_x = cx + M.HANDLE_XY / 2 + clearance
        local left_x = cx - M.HANDLE_XY / 2 - clearance - sx
        local fx = (cx - sx / 2 - brim_w >= M.MARGIN) and (cx + sx / 2 + brim_w <= S.bed_w - M.MARGIN)
        local fy = (cy - sy / 2 - brim_w >= M.MARGIN) and (cy + sy / 2 + brim_w <= S.bed_d - M.MARGIN)
        if fx and (above_y + sy + brim_w <= S.bed_d - M.MARGIN) then
            return {prio = 1, rows = rows, cols = cols, sx = sx, sy = sy, xbase = cx - sx / 2, ybase = above_y}
        elseif fx and (below_y - brim_w >= M.MARGIN) then
            return {prio = 2, rows = rows, cols = cols, sx = sx, sy = sy, xbase = cx - sx / 2, ybase = below_y}
        elseif fy and (right_x + sx + brim_w <= S.bed_w - M.MARGIN) then
            return {prio = 3, rows = rows, cols = cols, sx = sx, sy = sy, xbase = right_x, ybase = cy - sy / 2}
        elseif fy and (left_x - brim_w >= M.MARGIN) then
            return {prio = 4, rows = rows, cols = cols, sx = sx, sy = sy, xbase = left_x, ybase = cy - sy / 2}
        end
        return nil
    end

    for c = min_try_cols, max_try_cols do
        local cand = try_place(c)
        if cand then
            if not best
               or cand.prio < best.prio
               or (cand.prio == best.prio and cand.rows < best.rows) then
                best = cand
            end
        end
    end

    L.pitch_x = cell_w + M.GAP
    L.pitch_y = cell_h + M.GAP
    local row_y = {}

    if best then
        L.cols = best.cols
        L.rows = best.rows
        L.span_x = best.sx
        L.span_y = best.sy
        L.xbase = best.xbase
        L.ybase = best.ybase
        for r = 0, L.rows - 1 do
            row_y[r] = L.ybase + r * L.pitch_y
        end
        placed = true
        L.handle_dual = false
        L.handle_dx = 0
        L.handle_dy = 0
        L.park_x = cx
        L.park_y = cy
    else
        -- Grid too large for any single side: center the entire unsplit grid on the bed
        -- and place two compact 4x4 mm handle cubes symmetrically 3 mm outside the grid
        -- (above/below or left/right, picking the axis with larger edge margin).
        L.cols = max_try_cols
        L.rows = (n + L.cols - 1) // L.cols
        L.span_x = L.cols * cell_w + (L.cols - 1) * M.GAP
        L.span_y = L.rows * cell_h + (L.rows - 1) * M.GAP
        L.xbase = cx - L.span_x / 2
        L.ybase = cy - L.span_y / 2
        for r = 0, L.rows - 1 do
            row_y[r] = L.ybase + r * L.pitch_y
        end
        L.handle_dual = true
        local ab_edge = L.ybase - clearance - M.HANDLE_XY - M.HANDLE_BRIM_W
        local lr_edge = L.xbase - clearance - M.HANDLE_XY - M.HANDLE_BRIM_W
        if ab_edge >= lr_edge then
            L.handle_dx = 0
            L.handle_dy = L.span_y + 2 * clearance + M.HANDLE_XY
            L.park_x = cx
            L.park_y = cy - L.handle_dy / 2
        else
            L.handle_dx = L.span_x + 2 * clearance + M.HANDLE_XY
            L.handle_dy = 0
            L.park_x = cx - L.handle_dx / 2
            L.park_y = cy
        end
    end

    L.extents = {min_x = L.xbase - brim_w, min_y = L.ybase - brim_w,
                 max_x = L.xbase + L.span_x + brim_w, max_y = L.ybase + L.span_y + brim_w}
    local h_half = M.HANDLE_XY / 2 + M.HANDLE_BRIM_W
    local h_min_x = L.handle_dual and (cx - L.handle_dx / 2 - h_half) or (cx - h_half)
    local h_max_x = L.handle_dual and (cx + L.handle_dx / 2 + h_half) or (cx + h_half)
    local h_min_y = L.handle_dual and (cy - L.handle_dy / 2 - h_half) or (cy - h_half)
    local h_max_y = L.handle_dual and (cy + L.handle_dy / 2 + h_half) or (cy + h_half)
    L.fits = L.extents.min_x >= M.MARGIN and L.extents.min_y >= M.MARGIN
             and L.extents.max_x <= S.bed_w - M.MARGIN
             and L.extents.max_y <= S.bed_d - M.MARGIN
             and h_min_x >= 5.0 and h_min_y >= 5.0
             and h_max_x <= S.bed_w - 5.0 and h_max_y <= S.bed_d - 5.0

    L.pads = {}
    for p = 1, n do
        local col = (p - 1) % L.cols
        local row = (p - 1) // L.cols
        local x0 = L.xbase + col * L.pitch_x
        local y0 = row_y[row]
        local v = L.values[p]
        table.insert(L.pads, {
            x0 = x0, y0 = y0, v = v, label = draw.fmt_value(v),
            tab_x0 = x0 + (M.PAD_W - M.TAB_W) / 2,
            tab_y0 = y0 + M.PAD_H,
        })
    end
    return L
end

function M.draw_pad(w, pad, i, S, L, speed, plan)
    plan = plan or M.LAYER_PLAN[i]
    local z = i * L.h
    local width = L.width[plan.width]
    local wall_w = (i == 1) and L.width.first or L.width.wall
    local epm = draw.e_per_mm(width, L.h, S.filament_d, pad.v)
    local epm_wall = draw.e_per_mm(wall_w, L.h, S.filament_d, pad.v)
    local wall_speed = (i == 1) and M.FIRST_LAYER_SPEED
                       or math.floor(speed * M.WALL_SPEED_FRACTION)
    local fill_speed = speed
    if i == 1 then
        fill_speed = M.FIRST_LAYER_SPEED
    elseif plan.role == "top" then
        fill_speed = math.floor(speed * M.TOP_SPEED_FRACTION)
    end
    local perimeters = M.PERIMETERS
    local wall_spacing = wall_w - L.h * (1 - math.pi / 4)
    local unified_tab = L.draw_labels and (i <= M.TAB_LAYERS)

    -- Optional 3 mm single-layer connected brim printed outside-in on layer 1
    -- so adjacent pads (GAP = 6 mm) weld cleanly along the midpoint with zero overlap.
    if i == 1 and L.brim then
        local max_off = M.BRIM_W - wall_spacing / 2
        local n_brim = math.max(1, math.ceil(max_off / wall_spacing))
        local step = max_off / n_brim
        for b = n_brim, 1, -1 do
            local o = b * step
            local px0, py0 = pad.x0 - o, pad.y0 - o
            local px1, py1 = pad.x0 + M.PAD_W + o, pad.y0 + M.PAD_H + o
            draw.travel_to(w, px0, py0, z)
            draw.line_to(w, px1, py0, epm_wall, wall_speed)
            draw.line_to(w, px1, py1, epm_wall, wall_speed)
            if unified_tab then
                local tx0 = pad.tab_x0 - o
                local tx1 = pad.tab_x0 + M.TAB_W + o
                local ty1 = pad.y0 + M.PAD_H + M.TAB_H + o
                draw.line_to(w, tx1, py1, epm_wall, wall_speed)
                draw.line_to(w, tx1, ty1, epm_wall, wall_speed)
                draw.line_to(w, tx0, ty1, epm_wall, wall_speed)
                draw.line_to(w, tx0, py1, epm_wall, wall_speed)
            end
            draw.line_to(w, px0, py1, epm_wall, wall_speed)
            draw.line_to(w, px0, py0, epm_wall, wall_speed)
        end
    end

    if unified_tab then
        -- Print pad + label tab as ONE unified T-shaped contour (zero overlap)
        draw.draw_t_box(w, pad.x0, pad.y0, M.PAD_W, M.PAD_H,
                        pad.tab_x0, M.TAB_W, M.TAB_H,
                        {perimeters = perimeters, line_width = wall_w, layer_height = L.h,
                         epm = epm_wall, speed = wall_speed, layer_z = z})
    else
        draw.draw_box(w, pad.x0, pad.y0, M.PAD_W, M.PAD_H,
                      {perimeters = perimeters, line_width = wall_w, layer_height = L.h,
                       epm = epm_wall, speed = wall_speed, layer_z = z,
                       fill = false})
    end
    local inset = perimeters * wall_spacing
    local fx, fy = pad.x0 + inset, pad.y0 + inset
    local fsz_x = M.PAD_W - 2 * inset
    local fsz_y = M.PAD_H - 2 * inset
    local opts = {line_width = width, layer_height = L.h, epm = epm,
                  speed = fill_speed, layer_z = z, angle = plan.angle}
    if plan.role == "sparse" then
        local solid_spacing = width - L.h * (1 - math.pi / 4)
        opts.spacing = solid_spacing / (plan.density or M.SPARSE_INFILL_DENSITY)
        draw.fill_zigzag(w, fx, fy, fsz_x, fsz_y, opts)
    elseif plan.role == "top" and S.pattern == "archimedean" then
        draw.fill_archimedean_chords(w, fx, fy, fsz_x, fsz_y, opts)
    else
        draw.fill_zigzag(w, fx, fy, fsz_x, fsz_y, opts)
    end
    -- Seamless non-overlapping tab fill inside the unified T-perimeter on layers 1..TAB_LAYERS,
    -- followed by 7-segment numbers on layer TAB_LAYERS + 1.
    if L.draw_labels then
        if unified_tab then
            draw.fill_zigzag(w, pad.tab_x0 + inset, pad.y0 + M.PAD_H - inset,
                             M.TAB_W - 2 * inset, M.TAB_H, opts)
        elseif i == M.TAB_LAYERS + 1 then
            draw.emit(w, string.format("; LABEL %s", pad.label))
            local glyph_w = L.width.wall
            local epm_glyph = draw.e_per_mm(glyph_w, L.h, S.filament_d, pad.v)
            local raw_w = math.max(2.0, draw.text_width(pad.label))
            local max_w = M.TAB_W - 2.0
            local scale = math.min(1.0, max_w / raw_w)
            local ox = pad.tab_x0 + (M.TAB_W - raw_w * scale) / 2
            local oy = pad.tab_y0 + (M.TAB_H - 4.0 * scale) / 2
            draw.draw_number(w, ox, oy, pad.label, {
                epm = epm_glyph,
                speed = M.GLYPH_SPEED,
                layer_z = z,
                horizontal = true,
                scale = scale,
                line_width = glyph_w,
                layer_height = L.h,
                perimeters = 2,
            })
        end
    end
end

function M.build(S)
    local L = M.layout(S)
    local layer_plan = M.build_layer_plan(L.h, S.sparse_infill ~= false)
    local total_layers = #layer_plan
    local vol_cap = (S.vol_cap and S.vol_cap > 0) and S.vol_cap / L.v_max or 0
    local speed = M.resolve_speed(S.speed, S.perimeter_speed, vol_cap,
                                  L.width.solid, L.h)
    local layers = {}
    local entry = draw.writer_opts(S)
    for i = 1, total_layers do
        local plan = layer_plan[i]
        local layer_retracted = (i > 1) and entry.retracted
        local w = draw.new(entry)
        w.retracted = layer_retracted
        draw.emit(w, string.format("; FLOW_RATIO layer %d/%d (%s)", i, total_layers, plan.role))
        draw.emit(w, "G90")
        draw.emit(w, "M83")
        for _, pad in ipairs(L.pads) do
            M.draw_pad(w, pad, i, S, L, speed, plan)
        end
        if i == 1 then
            local brim_opts = {
                line_width = L.width.first,
                layer_height = L.h,
                epm = draw.e_per_mm(L.width.first, L.h, S.filament_d, S.flow_mult or 1.0),
                speed = M.FIRST_LAYER_SPEED,
                layer_z = i * L.h,
            }
            draw.emit(w, "; handle 1st-layer brim")
            local cx, cy = S.bed_w / 2, S.bed_d / 2
            if L.handle_dual then
                draw.draw_handle_brim(w, cx + L.handle_dx / 2, cy + L.handle_dy / 2, M.HANDLE_XY, M.HANDLE_BRIM_W, brim_opts)
                draw.draw_handle_brim(w, cx - L.handle_dx / 2, cy - L.handle_dy / 2, M.HANDLE_XY, M.HANDLE_BRIM_W, brim_opts)
            else
                draw.draw_handle_brim(w, cx, cy, M.HANDLE_XY, M.HANDLE_BRIM_W, brim_opts)
            end
        end
        draw.emit(w, "; park beside Volume 1 handle (outside cube footprint)")
        local park_off = M.HANDLE_XY / 2 + 1.0
        local px = (not L.handle_dual or L.handle_dx == 0) and (L.park_x - park_off) or L.park_x
        local py = (not L.handle_dual or L.handle_dx ~= 0) and (L.park_y - park_off) or L.park_y
        draw.park_at(w, px, py, i * L.h)
        if not layer_retracted then draw.unretract(w) end
        table.insert(layers, {z = i * L.h,
                              insert_z = (i - M.INSERT_Z_FRACTION) * L.h,
                              gcode = draw.gcode(w)})
    end
    return {
        handle = {size_xy = M.HANDLE_XY, height = total_layers * L.h, dual = L.handle_dual, dx = L.handle_dx, dy = L.handle_dy},
        pads = L.pads,
        layers = layers,
        speed = speed,
        fits = L.fits,
        extents = L.extents,
        v_min = L.v_min,
        v_max = L.v_max,
    }
end

return M
