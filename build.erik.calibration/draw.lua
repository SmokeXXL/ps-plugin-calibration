-- ABOUTME: G-code drawing library for calibration plugins that hand-generate toolpaths.
-- ABOUTME: Tracks position and emits relative-E extrusions, travels, boxes, and digits.

local M = {}

local function fmm(v) return string.format("%.3f", v) end

M.RETRACT_ZERO_THRESHOLD = 0.05 -- values <= this [mm] disable retraction completely
M.ZHOP_ZERO_THRESHOLD = 0.02    -- values <= this [mm] disable Z-hop completely

function M.new(opts)
    local retract_speed = opts.retract_speed or 35
    local retract = (opts.retract ~= nil) and opts.retract or 0.8
    if retract <= M.RETRACT_ZERO_THRESHOLD then retract = 0 end
    local zhop = (opts.zhop ~= nil) and opts.zhop or 0.5
    if zhop <= M.ZHOP_ZERO_THRESHOLD then zhop = 0 end
    return {
        x = 0, y = 0, z = nil,
        travel_speed = opts.travel_speed or 150,
        retract = retract,
        retract_speed = retract_speed,
        deretract_speed = opts.deretract_speed or retract_speed,
        zhop = zhop,
        retracted = (retract > 0) and (opts.retracted or false) or false, -- extruder state on entry
        -- filament feed ceiling [mm of filament / s] from the filament's max
        -- volumetric speed; nil = uncapped. Every extrusion goes through
        -- line_to, which slows any move that would exceed it.
        max_e_rate = opts.max_e_rate,
        out = {},
    }
end

--- Filament feed ceiling for a max volumetric speed [mm3/s], or nil when the
--- profile sets none (0). Dividing by the filament's cross-section turns the
--- volumetric limit into the E-axis rate that line_to compares against.
function M.max_e_rate(vol_cap, filament_d)
    if not vol_cap or vol_cap <= 0 then return nil end
    local d = filament_d or 1.75
    return vol_cap / (math.pi * (d / 2) ^ 2)
end

--- Writer options from a settings table: the profile's retraction values, and
--- the extruder state the slicer hands over (retracted at the layer change
--- unless retract_layer_change is off). A deretract speed of 0 means the
--- retract speed.
function M.writer_opts(S)
    local deretract = S.deretract_speed
    if deretract == 0 then deretract = nil end
    local retract = (S.retract ~= nil) and S.retract or 0.8
    if retract <= M.RETRACT_ZERO_THRESHOLD then retract = 0 end
    local zhop = (S.zhop ~= nil and S.zhop >= 0) and S.zhop or 0.4
    if zhop <= M.ZHOP_ZERO_THRESHOLD then zhop = 0 end
    local entry_ret = S.entry_retracted
    if entry_ret == nil then
        entry_ret = (S.retract_layer_change ~= false)
    end
    local retracted = entry_ret and (retract > 0)
    return {
        travel_speed = S.travel_speed,
        retract = retract, retract_speed = S.retract_speed,
        deretract_speed = deretract,
        zhop = zhop,
        retracted = retracted,
        max_e_rate = M.max_e_rate(S.vol_cap, S.filament_d),
    }
end

function M.emit(w, line)
    table.insert(w.out, line)
end

function M.gcode(w)
    return table.concat(w.out, "\n") .. "\n"
end

--- Cross-section area of one extruded bead: rectangle with semicircular ends.
function M.bead_area(line_width, layer_height)
    local bw, h = line_width, layer_height
    return h * bw - h * h + math.pi * h * h / 4
end

--- Relative E per millimeter of XY travel.
function M.e_per_mm(line_width, layer_height, filament_d, flow_mult)
    return M.bead_area(line_width, layer_height) * flow_mult
           / (math.pi * (filament_d / 2) ^ 2)
end

--- Pull the retract length back; no-op when already retracted or disabled.
function M.retract(w)
    if w.retracted or w.retract <= 0 then return end
    M.emit(w, string.format("G1 E-%.3f F%d", w.retract, math.floor(w.retract_speed * 60)))
    w.retracted = true
end

--- Feed the retract length back in; no-op when already primed or disabled.
function M.unretract(w)
    if not w.retracted or w.retract <= 0 then return end
    M.emit(w, string.format("G1 E%.3f F%d", w.retract, math.floor(w.deretract_speed * 60)))
    w.retracted = false
end

--- Retract, z-hop, travel to (x, y), drop to layer_z; leaves the extruder retracted.
function M.park_at(w, x, y, layer_z)
    local f_travel = math.floor(w.travel_speed * 60)
    M.retract(w)
    if w.zhop > 0 then
        M.emit(w, string.format("G1 Z%s F%d", fmm(layer_z + w.zhop), f_travel))
    elseif w.z ~= layer_z then
        M.emit(w, string.format("G1 Z%s F%d", fmm(layer_z), f_travel))
        w.z = layer_z
    end
    M.emit(w, string.format("G1 X%s Y%s F%d", fmm(x), fmm(y), f_travel))
    if w.zhop > 0 then
        M.emit(w, string.format("G1 Z%s F%d", fmm(layer_z), f_travel))
        w.z = layer_z
    end
    w.x, w.y = x, y
end

--- Travel with retract and z-hop; ends at (x, y, layer_z), unretracted.
function M.travel_to(w, x, y, layer_z)
    -- Gaps below HOP_LIMIT while primed and already at layer_z (concentric
    -- walls, glyph strokes) stay plain moves: no retract / z-hop for a fraction of a mm.
    if not w.retracted and w.z == layer_z
       and math.sqrt((x - w.x) ^ 2 + (y - w.y) ^ 2) < M.HOP_LIMIT then
        M.hop_to(w, x, y)
        return
    end
    M.park_at(w, x, y, layer_z)
    M.unretract(w)
end

--- Plain primed XY move for gaps below the retract threshold, connecting
--- fill fragments the way slicers connect sub-minimum travels. The caller
--- must be unretracted (mid-fill).
function M.hop_to(w, x, y)
    M.emit(w, string.format("G1 X%s Y%s F%d", fmm(x), fmm(y),
                            math.floor(w.travel_speed * 60)))
    w.x, w.y = x, y
end

--- Extruding move from the current position; epm from M.e_per_mm, speed in mm/s.
--- The speed is lowered, never raised, so the move stays within the
--- filament's max volumetric speed: generators hard-code some speeds (first
--- layer, digits) that a soft or slow filament cannot feed.
function M.line_to(w, x, y, epm, speed)
    if w.max_e_rate and epm > 0 then
        speed = math.min(speed, w.max_e_rate / epm)
    end
    local d = math.sqrt((x - w.x) ^ 2 + (y - w.y) ^ 2)
    M.emit(w, string.format("G1 X%s Y%s E%.5f F%d",
                            fmm(x), fmm(y), d * epm, math.floor(speed * 60)))
    w.x, w.y = x, y
end

--- Concentric rectangular perimeters, optionally 45-degree zigzag filled.
-- opts: perimeters, line_width, layer_height, epm, speed, layer_z, fill.
function M.draw_box(w, min_x, min_y, size_x, size_y, opts)
    local spacing = opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local n = opts.perimeters
    local max_n = math.max(1, math.floor(math.min(size_x, size_y) / 2 / spacing))
    if n > max_n then n = max_n end
    for k = 0, n - 1 do
        local o = k * spacing
        local x0, y0 = min_x + o, min_y + o
        local x1, y1 = min_x + size_x - o, min_y + size_y - o
        M.travel_to(w, x0, y0, opts.layer_z)
        M.line_to(w, x1, y0, opts.epm, opts.speed)
        M.line_to(w, x1, y1, opts.epm, opts.speed)
        M.line_to(w, x0, y1, opts.epm, opts.speed)
        M.line_to(w, x0, y0, opts.epm, opts.speed)
    end
    if opts.fill then
        local o = n * spacing
        M.fill_zigzag(w, min_x + o, min_y + o, size_x - 2 * o, size_y - 2 * o, opts)
    end
end

--- Single-layer rectangular brim printed outside-in around a handle cube
--- centered at (cx, cy) with footprint size_xy x size_xy.
function M.draw_handle_brim(w, cx, cy, size_xy, brim_w, opts)
    if not brim_w or brim_w <= 0 then return end
    local spacing = opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local gap = opts.brim_gap or 0.1
    local half = size_xy / 2
    local inner_off = gap + opts.line_width / 2
    local span = math.max(0, brim_w - gap - opts.line_width)
    local n_loops = math.max(1, math.floor(span / spacing + 1e-6) + 1)
    for b = n_loops - 1, 0, -1 do
        local o = half + inner_off + b * spacing
        local x0, y0 = cx - o, cy - o
        local x1, y1 = cx + o, cy + o
        M.travel_to(w, x0, y0, opts.layer_z)
        M.line_to(w, x1, y0, opts.epm, opts.speed)
        M.line_to(w, x1, y1, opts.epm, opts.speed)
        M.line_to(w, x0, y1, opts.epm, opts.speed)
        M.line_to(w, x0, y0, opts.epm, opts.speed)
    end
end

--- Single-layer circular brim printed outside-in around a cylindrical handle
--- centered at (cx, cy) with outer diameter `diameter`.
function M.draw_round_handle_brim(w, cx, cy, diameter, brim_w, opts)
    if not brim_w or brim_w <= 0 then return end
    local spacing = opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local gap = opts.brim_gap or 0.1
    local r_base = diameter / 2
    local inner_off = gap + opts.line_width / 2
    local span = math.max(0, brim_w - gap - opts.line_width)
    local n_loops = math.max(1, math.floor(span / spacing + 1e-6) + 1)
    local seg_len = opts.seg_len or 0.6
    for b = n_loops - 1, 0, -1 do
        local r = r_base + inner_off + b * spacing
        local steps = math.max(16, math.ceil(2 * math.pi * r / seg_len))
        M.travel_to(w, cx + r, cy, opts.layer_z)
        for s = 1, steps do
            local a = s * 2 * math.pi / steps
            M.line_to(w, cx + r * math.cos(a), cy + r * math.sin(a), opts.epm, opts.speed)
        end
    end
end


--- Serpentine fill: parallel diagonals connected along the border.
-- opts.angle: 45 (default) or 135. opts.spacing overrides the width-derived
-- line spacing (sparse fill passes a widened value).

--- Unified T-shaped perimeter: a main pad [pad_x .. pad_x+pad_w, pad_y .. pad_y+pad_h]
--- with a narrower label tab [tab_x .. tab_x+tab_w, pad_y+pad_h .. pad_y+pad_h+tab_h]
--- welded cleanly into a single continuous closed loop per perimeter (zero overlap).
function M.draw_t_box(w, pad_x, pad_y, pad_w, pad_h, tab_x, tab_w, tab_h, opts)
    local spacing = opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local n = opts.perimeters or 1
    local pad_x1 = pad_x + pad_w
    local pad_y1 = pad_y + pad_h
    local tab_x1 = tab_x + tab_w
    local tab_y1 = pad_y1 + tab_h
    local shoulder_l = tab_x - pad_x
    local shoulder_r = pad_x1 - tab_x1
    local max_n = math.max(1, math.floor(math.min(pad_w, pad_h, tab_w, tab_h) / 2 / spacing))
    if n > max_n then n = max_n end
    for k = 0, n - 1 do
        local o = k * spacing
        -- Keep inner perimeters valid even on narrow shoulders
        local tx0 = math.max(pad_x + o, tab_x + o)
        local tx1 = math.min(pad_x1 - o, tab_x1 - o)
        local py1 = pad_y1 - o
        M.travel_to(w, pad_x + o, pad_y + o, opts.layer_z)
        M.line_to(w, pad_x1 - o, pad_y + o, opts.epm, opts.speed)
        M.line_to(w, pad_x1 - o, py1, opts.epm, opts.speed)
        if tx1 < pad_x1 - o - 1e-6 then
            M.line_to(w, tx1, py1, opts.epm, opts.speed)
        end
        M.line_to(w, tx1, tab_y1 - o, opts.epm, opts.speed)
        M.line_to(w, tx0, tab_y1 - o, opts.epm, opts.speed)
        M.line_to(w, tx0, py1, opts.epm, opts.speed)
        if tx0 > pad_x + o + 1e-6 then
            M.line_to(w, pad_x + o, py1, opts.epm, opts.speed)
        end
        M.line_to(w, pad_x + o, pad_y + o, opts.epm, opts.speed)
    end
end

function M.fill_zigzag(w, min_x, min_y, size_x, size_y, opts)
    if size_x <= 0 or size_y <= 0 then return end
    local spacing = opts.spacing
                    or opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local step = spacing * math.sqrt(2)
    local x1, y1 = min_x + size_x, min_y + size_y
    -- diagonals are x = y + c; sweep c across the rectangle
    local segs = {}
    local c = min_x - y1 + step
    while c < x1 - min_y do
        local ax, ay                       -- lower end of the diagonal
        if min_y + c >= min_x then ax, ay = min_y + c, min_y
        else ax, ay = min_x, min_x - c end
        local bx, by                       -- upper end
        if y1 + c <= x1 then bx, by = y1 + c, y1
        else bx, by = x1, x1 - c end
        table.insert(segs, {ax, ay, bx, by})
        c = c + step
    end
    if opts.angle == 135 then
        -- mirror across the vertical centerline: 45-degree diagonals become
        -- 135-degree ones, sweep order preserved
        local mx = min_x + x1
        for _, s in ipairs(segs) do
            s[1], s[3] = mx - s[1], mx - s[3]
        end
    end
    local lead_rem = opts.lead_in_mm or 0
    local f_move = math.floor(opts.speed * 60)
    local function dry_move(x, y)
        M.emit(w, string.format("G1 X%s Y%s F%d", fmm(x), fmm(y), f_move))
        w.x, w.y = x, y
    end
    for i, s in ipairs(segs) do
        local sx, sy, ex, ey = s[1], s[2], s[3], s[4]
        if i % 2 == 0 then sx, sy, ex, ey = ex, ey, sx, sy end
        if i == 1 then
            M.travel_to(w, sx, sy, opts.layer_z)
        elseif opts.no_border_extrude then
            M.hop_to(w, sx, sy)                          -- non-extruding step along border
        else
            M.line_to(w, sx, sy, opts.epm, opts.speed)   -- connect along the border
        end
        if lead_rem > 0 then
            local dx, dy = ex - w.x, ey - w.y
            local d = math.sqrt(dx * dx + dy * dy)
            if d <= lead_rem then
                dry_move(ex, ey)
                lead_rem = lead_rem - d
            else
                local t = lead_rem / d
                dry_move(w.x + dx * t, w.y + dy * t)
                lead_rem = 0
                M.line_to(w, ex, ey, opts.epm, opts.speed)
            end
        else
            M.line_to(w, ex, ey, opts.epm, opts.speed)
        end
    end
end

M.HOP_LIMIT = 1.5   -- travels shorter than this stay unretracted [mm]

local function reverse_polyline(pl)
    for i = 1, #pl // 2 do
        pl[i], pl[#pl - i + 1] = pl[#pl - i + 1], pl[i]
    end
end

--- Archimedean-spiral fill clipped to a rectangle, in Orca's flow-calibration
--- order: corner chord fragments first (nearest-neighbor chained), the center
--- spiral last and inside-out, so the opposing meeting directions raise the
--- tactile lip the flow test reads. Returns an ordered list of polylines.
function M.archimedean_polylines(min_x, min_y, size_x, size_y, pitch, seg_len)
    local cx, cy = min_x + size_x / 2, min_y + size_y / 2
    local max_x, max_y = min_x + size_x, min_y + size_y
    local b = pitch / (2 * math.pi)
    local rmax = math.sqrt(size_x ^ 2 + size_y ^ 2) / 2 + pitch
    -- unwind the spiral into a polyline of ~seg_len segments
    local pts = {{cx, cy}}
    local theta = 0
    while b * theta <= rmax do
        theta = theta + seg_len / math.max(b * theta, seg_len)
        local r = b * theta
        table.insert(pts, {cx + r * math.cos(theta), cy + r * math.sin(theta)})
    end
    -- Liang-Barsky clip of each segment, gluing contiguous runs into polylines
    local polys, cur = {}, nil
    local function flush()
        if cur and #cur >= 2 then table.insert(polys, cur) end
        cur = nil
    end
    for i = 2, #pts do
        local p, q = pts[i - 1], pts[i]
        local dx, dy = q[1] - p[1], q[2] - p[2]
        local t0, t1, ok = 0.0, 1.0, true
        local pk = {-dx, dx, -dy, dy}
        local qk = {p[1] - min_x, max_x - p[1], p[2] - min_y, max_y - p[2]}
        for k = 1, 4 do
            if pk[k] == 0 then
                if qk[k] < 0 then ok = false end
            else
                local r = qk[k] / pk[k]
                if pk[k] < 0 then t0 = math.max(t0, r)
                else t1 = math.min(t1, r) end
            end
        end
        if ok and t0 <= t1 then
            if t0 > 0 or cur == nil then
                flush()
                cur = {{p[1] + t0 * dx, p[2] + t0 * dy}}
            end
            table.insert(cur, {p[1] + t1 * dx, p[2] + t1 * dy})
            if t1 < 1 then flush() end
        else
            flush()
        end
    end
    flush()
    if #polys <= 1 then return polys end
    -- the longest polyline is the center spiral; everything else is a chord
    local function length(pl)
        local d = 0
        for i = 2, #pl do
            d = d + math.sqrt((pl[i][1] - pl[i-1][1])^2
                              + (pl[i][2] - pl[i-1][2])^2)
        end
        return d
    end
    local li = 1
    for i = 2, #polys do
        if length(polys[i]) > length(polys[li]) then li = i end
    end
    local spiral = table.remove(polys, li)
    local function d2c(pt) return (pt[1] - cx)^2 + (pt[2] - cy)^2 end
    if d2c(spiral[1]) > d2c(spiral[#spiral]) then reverse_polyline(spiral) end
    -- chain chords nearest-endpoint-first, starting from the center
    local chained = {}
    local curx, cury = cx, cy
    while #polys > 0 do
        local best, bestd, bestrev = 1, math.huge, false
        for i, pl in ipairs(polys) do
            local dh = (pl[1][1] - curx)^2 + (pl[1][2] - cury)^2
            local dt = (pl[#pl][1] - curx)^2 + (pl[#pl][2] - cury)^2
            if dh < bestd then best, bestd, bestrev = i, dh, false end
            if dt < bestd then best, bestd, bestrev = i, dt, true end
        end
        local pl = table.remove(polys, best)
        if bestrev then reverse_polyline(pl) end
        table.insert(chained, pl)
        curx, cury = pl[#pl][1], pl[#pl][2]
    end
    table.insert(chained, spiral)
    return chained
end

--- Draw the archimedean top fill. opts as fill_zigzag, plus optional seg_len.
function M.fill_archimedean_chords(w, min_x, min_y, size_x, size_y, opts)
    local spacing = opts.spacing
                    or opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local polys = M.archimedean_polylines(min_x, min_y, size_x, size_y,
                                          spacing, opts.seg_len or 0.8)
    for i, pl in ipairs(polys) do
        local d = math.sqrt((pl[1][1] - w.x)^2 + (pl[1][2] - w.y)^2)
        if i == 1 or d > M.HOP_LIMIT then
            M.travel_to(w, pl[1][1], pl[1][2], opts.layer_z)
        else
            M.hop_to(w, pl[1][1], pl[1][2])
        end
        for k = 2, #pl do
            M.line_to(w, pl[k][1], pl[k][2], opts.epm, opts.speed)
        end
    end
end

--- Concentric circular perimeters, innermost first (walls print inner-to-
--- outer). r is the outermost wall centerline radius; each loop starts and
--- closes at seam_deg. The first loop drawn enters with a full travel, later
--- loops hop the sub-threshold gap. Loops that would collapse through the
--- center are skipped.
function M.draw_circle(w, cx, cy, r, opts)
    local spacing = opts.line_width - opts.layer_height * (1 - math.pi / 4)
    local seg_len = opts.seg_len or 0.5
    local n = opts.perimeters
    local entered = false
    for k = n - 1, 0, -1 do
        local rk = r - k * spacing
        if rk > spacing / 2 then
            local steps = math.max(12, math.ceil(2 * math.pi * rk / seg_len))
            local a0 = math.rad(opts.seam_deg or 0)
            local sx = cx + rk * math.cos(a0)
            local sy = cy + rk * math.sin(a0)
            if entered then
                M.hop_to(w, sx, sy)
            else
                M.travel_to(w, sx, sy, opts.layer_z)
                entered = true
            end
            for s = 1, steps do
                local a = a0 + s * 2 * math.pi / steps
                M.line_to(w, cx + rk * math.cos(a), cy + rk * math.sin(a),
                          opts.epm, opts.speed)
            end
        end
    end
end

-- Single-stroke continuous glyphs on a 2 x 4 mm cell (0 internal retractions).
local GLYPHS = {
    ["0"] = {{0.4, 0}, {1.6, 0}, {2, 0.5}, {2, 3.5}, {1.6, 4}, {0.4, 4}, {0, 3.5}, {0, 0.5}, {0.4, 0}},
    ["1"] = {{0.3, 3.2}, {1.1, 4}, {1.1, 0}},
    ["2"] = {{0, 3.4}, {0.5, 4}, {1.5, 4}, {2, 3.4}, {2, 2.7}, {0, 0}, {2, 0}},
    ["3"] = {{0, 3.5}, {0.5, 4}, {1.5, 4}, {2, 3.4}, {2, 2.6}, {0.7, 2.05}, {2, 1.5}, {2, 0.6}, {1.5, 0}, {0.5, 0}, {0, 0.5}},
    ["4"] = {{1.5, 0}, {1.5, 4}, {0, 1.4}, {2, 1.4}},
    ["5"] = {{2, 4}, {0.1, 4}, {0.1, 2.2}, {1.5, 2.2}, {2, 1.7}, {2, 0.5}, {1.5, 0}, {0.5, 0}, {0, 0.5}},
    ["6"] = {{1.7, 4}, {0.6, 4}, {0, 3.2}, {0, 0.5}, {0.5, 0}, {1.5, 0}, {2, 0.5}, {2, 1.6}, {1.5, 2.1}, {0.1, 2.1}},
    ["7"] = {{0, 4}, {2, 4}, {0.6, 0}},
    ["8"] = {{1, 2.1}, {0.1, 2.6}, {0.1, 3.5}, {0.5, 4}, {1.5, 4}, {1.9, 3.5}, {1.9, 2.6}, {1, 2.1},
             {0, 1.5}, {0, 0.5}, {0.5, 0}, {1.5, 0}, {2, 0.5}, {2, 1.5}, {1, 2.1}},
    ["9"] = {{1.9, 2.0}, {0.5, 2.0}, {0, 2.5}, {0, 3.5}, {0.5, 4}, {1.5, 4}, {2, 3.5}, {2, 0.8}, {1.4, 0}, {0.3, 0}},
    ["-"] = {{0.2, 2.0}, {1.8, 2.0}},
    ["."] = {{0.35, 0}, {0.35, 0.55}},
    [","] = {{0.35, 0}, {0.35, 0.55}},
}
local GLYPH_PITCH = 3.0

--- Format a number to at most 5 glyphs.
function M.fmt_value(v)
    local s = string.format("%.4g", v)
    if #s > 5 then s = string.format("%.3g", v) end
    if #s > 5 then s = string.format("%.2g", v) end
    if s:find("[eEn]") then
        -- exponent notation has no glyphs; fall back to plain decimals
        s = string.format("%.3f", v)
        s = s:gsub("0+$", "")
        s = s:gsub("%.$", "")
        if s == "" or s == "-0" then s = "0" end
    end
    return s
end

--- Width of `str` in glyph units (scale 1), counting the narrower decimal
--- point, from the string origin to the right edge of the last glyph.
function M.text_width(str)
    local adv = 0
    for i = 1, #str do
        local ch = str:sub(i, i)
        local dot = (ch == "." or ch == ",")
        if i == #str then return adv + (dot and 0.7 or 2.0) end
        adv = adv + (dot and GLYPH_PITCH * 0.65 or GLYPH_PITCH)
    end
    return 2.0
end

--- Offset a 2D polyline by signed distance `d` with miter clamping so acute
--- corners stay crisp and inside the glyph cell.
local function offset_polyline(pts, d, miter_limit)
    local n = #pts
    local norms = {}
    for i = 1, n - 1 do
        local dx = pts[i + 1][1] - pts[i][1]
        local dy = pts[i + 1][2] - pts[i][2]
        local len = math.sqrt(dx * dx + dy * dy)
        if len < 1e-9 then
            norms[i] = {0, 0}
        else
            norms[i] = {-dy / len, dx / len}
        end
    end
    local cdx = pts[n][1] - pts[1][1]
    local cdy = pts[n][2] - pts[1][2]
    local closed = (math.sqrt(cdx * cdx + cdy * cdy) < 1e-4)
    local lim = miter_limit or 1.6
    local out = {}
    for i = 1, n do
        local n1, n2
        if i == 1 or i == n then
            if closed then
                n1, n2 = norms[n - 1], norms[1]
            else
                n1 = (i == 1) and norms[1] or norms[n - 1]
                n2 = n1
            end
        else
            n1, n2 = norms[i - 1], norms[i]
        end
        local bx, by = n1[1] + n2[1], n1[2] + n2[2]
        local blen = math.sqrt(bx * bx + by * by)
        local ux, uy, scale_f
        if blen < 1e-6 then
            ux, uy, scale_f = n1[1], n1[2], 1.0
        else
            ux, uy = bx / blen, by / blen
            local denom = ux * n1[1] + uy * n1[2]
            scale_f = math.min(lim, 1.0 / math.max(0.2, denom))
        end
        out[i] = {pts[i][1] + ux * d * scale_f, pts[i][2] + uy * d * scale_f}
    end
    return out, closed
end

--- Draw `str` as continuous single-stroke glyphs (at most one travel per glyph,
--- zero internal retractions). When opts.perimeters >= 2 and scale >= 0.85,
--- traces two parallel connected perimeters (out at +spacing/2, cap, back at
--- -spacing/2) at standard 1.0x extrusion; smaller scales fall back to 1 pass
--- so inner loops of 0/6/8/9 stay legible.
--- Default orientation is rotated 90 degrees CCW — string advances +Y, glyph tops
--- point -X, (ox, oy) the outer edge of the first glyph's baseline.
--- opts.horizontal advances +X with upright glyphs, (ox, oy) the lower-left corner.
--- opts.scale scales glyph size.
function M.draw_number(w, ox, oy, str, opts)
    local scale = opts.scale or 1.0
    local pitch = GLYPH_PITCH * scale
    local epm = opts.epm or 0
    local spacing = opts.spacing
    if not spacing then
        if opts.line_width and opts.layer_height then
            spacing = opts.line_width - opts.layer_height * (1 - math.pi / 4)
        else
            spacing = 0.4
        end
    end
    local use_double = ((opts.perimeters or 2) >= 2) and (scale >= 0.85)
    local adv = 0

    local function map(u, v)
        local su, sv = u * scale, v * scale
        if opts.horizontal then return ox + adv + su, oy + sv end
        return ox - sv, oy + adv + su
    end

    for i = 1, #str do
        local ch = str:sub(i, i)
        local pts = GLYPHS[ch]
        if pts and #pts >= 2 then
            local mapped = {}
            for k = 1, #pts do
                local xk, yk = map(pts[k][1], pts[k][2])
                mapped[k] = {xk, yk}
            end
            if not use_double then
                M.travel_to(w, mapped[1][1], mapped[1][2], opts.layer_z)
                for k = 2, #mapped do
                    M.line_to(w, mapped[k][1], mapped[k][2], epm, opts.speed)
                end
            else
                local half = spacing / 2
                local fwd, closed = offset_polyline(mapped, half)
                local rev = offset_polyline(mapped, -half)
                M.travel_to(w, fwd[1][1], fwd[1][2], opts.layer_z)
                for k = 2, #fwd do
                    M.line_to(w, fwd[k][1], fwd[k][2], epm, opts.speed)
                end
                -- Smoothly step across by `spacing` and return along the second perimeter
                M.line_to(w, rev[#rev][1], rev[#rev][2], epm, opts.speed)
                for k = #rev - 1, 1, -1 do
                    M.line_to(w, rev[k][1], rev[k][2], epm, opts.speed)
                end
                if not closed then
                    M.line_to(w, fwd[1][1], fwd[1][2], epm, opts.speed)
                end
            end
        end
        if ch == "." or ch == "," then
            adv = adv + pitch * 0.65
        else
            adv = adv + pitch
        end
    end
end

return M
