-- Keyboard shortcuts for tools and zoom.
--
-- Hold `s`: rectangle selection while held. Tap then hold `s`: lasso (region)
-- selection while held. Releasing `s` always returns to the pen, keeping the
-- selection (recolor, Delete, copy... still act on it). The plugin
-- API only reports key presses, so this listens to the main window's key
-- press/release events through lgi; without lgi, `s` falls back to a plain
-- "switch to rectangle selection" shortcut.
--
-- Hold `a` or the middle mouse button: autoscroll. The cursor's position
-- becomes an anchor fixed on screen (drawn as a ring); while held the page
-- scrolls toward the cursor, faster the further the cursor is from the anchor.
-- Release to stop. (A stylus button mapped to middle click works too.)
--
-- Follow writing (toolbar button). Single click: continuous mode on/off: once
-- the writing nears the view's right or bottom edge, the page moves with it
-- like a conveyor, at the writing speed. Double click: "bring the space to the
-- pen": lift the pen and hover where you want to continue; the page slides the
-- empty space after your last stroke under it. Forward only in both modes.
--
-- Zoom: one press = one zoom step; two presses within DOUBLE_PRESS_MS jump to a
-- preset (ZOOM_IN_PRESET for writing, ZOOM_OUT_PRESET to see the whole page).

local DOUBLE_PRESS_MS = 300 -- max gap for a double press / tap-then-hold
local REPEAT_GAP_MS = 40    -- a release followed by a press within this is key auto-repeat (X11)
local ZOOM_IN_PRESET, ZOOM_OUT_PRESET = 2.0, 1.2

-- The GTK binding is "lgi" on Linux distros and "LuaGObject" in newer builds.
local function require_lgi()
    for _, name in ipairs({ "lgi", "LuaGObject" }) do
        local ok, lgi = pcall(require, name)
        if ok then return lgi end
    end
end
local lgi = require_lgi()
-- xournalpp is GTK 3; pin it before lgi.Gtk / lgi.Gdk default to a newer one.
if lgi and not pcall(lgi.require, "Gtk", "3.0") then lgi = nil end

-- Wall-clock milliseconds. os.time() only has 1-second resolution (that made
-- any two presses in the same second count as a double press), and os.clock()
-- is CPU time, so use GLib's monotonic clock; without lgi, double press is off.
local function now_ms()
    return lgi and lgi.GLib.get_monotonic_time() / 1000 or nil
end

-- lgi hands signal handlers a generic Gdk.Event, so fields are read through
-- getters; their value is the last return whether or not a success flag comes first.
local function last(...) return (select(select("#", ...), ...)) end

-- Is any of the named bits set in a Gdk.ModifierType? lgi hands these over
-- either as a table of flags or as a number, depending on the binding.
local function mask_has(state, ...)
    for _, name in ipairs({ ... }) do
        if type(state) == "table" then
            if state[name] then return true end
        elseif (tonumber(state) or 0) & lgi.Gdk.ModifierType[name] ~= 0 then
            return true
        end
    end
    return false
end

local function select_tool(tool)
    pcall(app.changeActionState, "select-tool", tool)
end

-- ===== Tools =====

function eraser()
    app.uiAction({ ["action"] = "ACTION_TOOL_ERASER" })
end

function pen()
    app.uiAction({ ["action"] = "ACTION_TOOL_PEN" })
end

function floating()
    app.uiAction({ ["action"] = "ACTION_TOOL_FLOATING_TOOLBOX" })
end

-- Fallback when key events cannot be hooked (no lgi): `s` just switches tool.
function select_rect()
    select_tool(app.C.Tool_selectRect)
end

-- ===== Hold-`s` selection =====

local sHeld = false
local lastRelease = -math.huge -- ms of the last real release of `s`
local pendingPen = nil         -- timer that returns to the pen after a release

local function is_plain(event, keyval)
    if last(event:get_keyval()) ~= keyval then return false end
    return not mask_has(last(event:get_state()), "CONTROL_MASK", "MOD1_MASK", "SUPER_MASK", "META_MASK")
end

-- Typing an `s` (text tool, or any text field in the main window) must stay typing.
local function typing(window)
    local ok, tool = pcall(app.getActionState, "select-tool")
    if ok and tool == app.C.Tool_text then return true end
    local focus = window:get_focus()
    local Gtk = lgi.Gtk
    return focus ~= nil and (Gtk.Entry:is_type_of(focus) or Gtk.TextView:is_type_of(focus))
end

-- ===== Hold-`a` autoscroll =====
-- The anchor and the cursor are both in main-window coordinates, i.e. fixed on
-- screen: scrolling the page under them changes neither, so the page keeps
-- moving in the anchor -> cursor direction for as long as `a` is held.
local AUTO_DEAD = 7    -- px around the anchor where nothing moves (matches the ring)
local AUTO_GAIN = 0.001 -- speed (px/ms) = AUTO_GAIN * (distance - AUTO_DEAD)^1.5
local AUTO_MAX = 8      -- px/ms cap
local AUTO_RING = 7    -- radius of the anchor ring, px
local AUTO_PAD = 12     -- margin around the indicator when repainting it, px

local cursorX, cursorY  -- latest pointer position (mouse or hovering pen), window coordinates
local auto = nil        -- while active: { x, y, timer, pendingStop }
local keepAlive = {}    -- GTK 3 widgets don't own their controllers: keep them alive

-- The canvas is the largest scrolled window in the main window.
local function canvas_scroller(window)
    local Gtk = lgi.Gtk
    local best, bestArea = nil, 0
    local function walk(w)
        if Gtk.ScrolledWindow:is_type_of(w) then
            local area = w:get_allocated_width() * w:get_allocated_height()
            if area > bestArea then best, bestArea = w, area end
        end
        if Gtk.Container:is_type_of(w) then
            for _, child in ipairs(w:get_children()) do walk(child) end
        end
    end
    walk(window)
    return best
end

-- Position of the event being handled, in main-window coordinates, taken from
-- its root (window-level) coordinates. GTK's widget-relative coordinates are
-- converted through the canvas's inner panel, which moves while the page
-- scrolls: at high speed that put the line off the cursor by however far the
-- page had moved. Root coordinates don't depend on the scroll.
local function event_position(window)
    local ok, x, y = pcall(function()
        local ev = lgi.Gtk.get_current_event()
        if not ev then return nil end
        local r = table.pack(ev:get_root_coords())
        local o = table.pack(window:get_window():get_origin())
        return r[r.n - 1] - o[o.n - 1], r[r.n] - o[o.n]
    end)
    if ok and x then return x, y end
end

-- Cursor position: tracked from motion events; if none arrived yet, ask GDK.
local function cursor_position(window)
    if cursorX then return cursorX, cursorY end
    local ok, x, y = pcall(function()
        local pointer = lgi.Gdk.Display.get_default():get_default_seat():get_pointer()
        local _, px, py = window:get_window():get_device_position(pointer)
        return px, py
    end)
    if ok and x then return x, y end
end

-- Repaint the box around the anchor and the cursor, plus where the cursor was
-- last drawn, so the line follows the cursor without leaving trails.
local drawnX, drawnY -- cursor position at the last repaint
local function redraw_anchor(window)
    if not auto then return end
    local cx, cy = cursorX or auto.x, cursorY or auto.y
    local px, py = drawnX or cx, drawnY or cy
    local left = math.min(auto.x - AUTO_RING, cx, px) - AUTO_PAD
    local top = math.min(auto.y - AUTO_RING, cy, py) - AUTO_PAD
    local right = math.max(auto.x + AUTO_RING, cx, px) + AUTO_PAD
    local bottom = math.max(auto.y + AUTO_RING, cy, py) + AUTO_PAD
    window:queue_draw_area(math.floor(left), math.floor(top), math.ceil(right - left), math.ceil(bottom - top))
    drawnX, drawnY = cx, cy
end

local function stop_autoscroll(window)
    if not auto then return end
    if auto.timer then lgi.GLib.source_remove(auto.timer) end
    if auto.pendingStop then lgi.GLib.source_remove(auto.pendingStop) end
    redraw_anchor(window) -- erase the ring and line
    auto, drawnX, drawnY = nil, nil, nil
end

local function start_autoscroll(window)
    local x, y = cursor_position(window)
    local scroller = canvas_scroller(window)
    if not x or not scroller then return end
    local h, v = scroller:get_hadjustment(), scroller:get_vadjustment()
    auto = { x = x, y = y }
    local prev = now_ms()
    auto.timer = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, 16, function()
        if not auto then return false end
        local t = now_ms()
        local dt = math.min(t - prev, 50) -- a stalled frame must not jump the page
        prev = t
        local cx, cy = cursor_position(window)
        local dx, dy = (cx or auto.x) - auto.x, (cy or auto.y) - auto.y
        local dist = math.sqrt(dx * dx + dy * dy)
        if dist > AUTO_DEAD then
            local speed = math.min(AUTO_MAX, AUTO_GAIN * (dist - AUTO_DEAD) ^ 1.5)
            h:set_value(h:get_value() + dx / dist * speed * dt)
            v:set_value(v:get_value() + dy / dist * speed * dt)
        end
        redraw_anchor(window)
        return true
    end)
    redraw_anchor(window)
end

-- Ring at the anchor plus a short stroke toward the cursor, drawn on top of
-- the whole window (this handler runs after the window's contents are drawn).
local function draw_anchor(_, cr)
    if not auto then return false end
    local cx, cy = cursorX or auto.x, cursorY or auto.y
    local dx, dy = cx - auto.x, cy - auto.y
    local dist = math.sqrt(dx * dx + dy * dy)
    cr:save()
    cr:set_line_cap("ROUND")
    for pass = 1, 2 do -- dark halo, then white: visible on any page color
        if pass == 1 then
            cr:set_source_rgba(0, 0, 0, 0.75)
            cr:set_line_width(5.5)
        else
            cr:set_source_rgba(1, 1, 1, 1)
            cr:set_line_width(2.5)
        end
        cr:new_path()
        cr:arc(auto.x, auto.y, AUTO_RING, 0, 2 * math.pi)
        cr:stroke()
        if dist > AUTO_RING then -- line from the ring's edge all the way to the cursor
            cr:move_to(auto.x + dx / dist * AUTO_RING, auto.y + dy / dist * AUTO_RING)
            cr:line_to(cx, cy)
            cr:stroke()
        end
    end
    cr:set_source_rgba(0, 0, 0, 0.85)
    cr:arc(auto.x, auto.y, 2.5, 0, 2 * math.pi) -- anchor center
    cr:fill()
    if dist > AUTO_RING then
        cr:arc(cx, cy, 3, 0, 2 * math.pi) -- cursor end
        cr:fill()
    end
    cr:restore()
    return false
end

local function autoscroll_press(window)
    if auto then
        if auto.pendingStop then -- release+press pair = X11 auto-repeat: keep going
            lgi.GLib.source_remove(auto.pendingStop)
            auto.pendingStop = nil
        end
        return true -- auto-repeat
    end
    start_autoscroll(window)
    return true
end

local function autoscroll_release(window)
    if not auto then return false end
    if not auto.pendingStop then
        auto.pendingStop = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, REPEAT_GAP_MS, function()
            if auto then auto.pendingStop = nil end
            stop_autoscroll(window)
            return false
        end)
    end
    return true
end

-- ===== Follow writing =====
-- Never touches stroke input: there is no gesture on the pen tip. Pen samples
-- come from the same motion tracker autoscroll uses; per event it only stores
-- a few numbers (no allocation, no xournalpp calls), so xournalpp receives and
-- draws strokes exactly as without the plugin.
--
-- "Bring the space to the pen" (double click): when a finished stroke leaves less than
-- FOLLOW_MARGIN_X grid squares to the view's right edge (or FOLLOW_MARGIN_Y
-- to the bottom edge), the follow is armed. Lift the pen and hover it where
-- you want to keep writing; once it settles, one eased glide slides the page
-- so the empty spot right after the last stroke (or just below it, for a new
-- line) lands under the pen. The glide always restores at least the margin,
-- so writing never runs off the view even if the hand stays put. Pen down
-- cancels; forward only (right / down); never during a stroke.
local SQUARE = 14.17                                -- xournalpp's default grid square (5mm), in pt
local FOLLOW_MARGIN_X = 8                           -- grid squares of room kept to the right edge
local FOLLOW_MARGIN_Y = 9                           -- ...and to the bottom edge
local FOLLOW_SPOT_GAP = 0.5                         -- grid squares between the last stroke and "the next spot"
local FOLLOW_PAUSE_MS = 70                         -- pen lifted at least this long before a glide
local FOLLOW_SETTLE_MS = 70                        -- hovering pen still (within FOLLOW_SETTLE_GRID) this long
local FOLLOW_SETTLE_GRID = 0.5
local FOLLOW_GLIDE_SPEED = 1.6                      -- px/ms average; a glide lasts FOLLOW_GLIDE_MIN..MAX ms,
local FOLLOW_GLIDE_MIN, FOLLOW_GLIDE_MAX = 180, 350 -- short enough to finish inside a gap between words
local FOLLOW_TICK_MS = 30                           -- how often a pause is checked for (not per event)
local FOLLOW_TOAST_MS = 1200

-- Continuous mode (single click on the toolbar button): the paper also moves while
-- writing, like a conveyor. Speed = how far the writing sits past the margin
-- divided by CONT_RESPONSE_MS, so in steady writing it settles at the writing
-- speed with the hand staying put on screen. It is driven by the writing's
-- position on screen, not page progress, so the plugin's own scrolling slows
-- it down instead of feeding it (no runaway). Velocity eases toward that
-- target with time constant CONT_EASE_MS: no steps, no jumps, never backwards.
-- A pen pressed but not moving for CONT_STILL_MS lets the paper ease to a
-- stop (a resting pen must not draw a line across moving paper).
local CONT_RESPONSE_MS = 450
local CONT_EASE_MS = 220
local CONT_STILL_MS = 150
local CONT_STOP_EASE_MS = 90 -- faster ease when the pen rests on the paper: stop firmly
local CONT_IDLE_MS = 2000    -- after this long without writing the conveyor is off until the next stroke
local CONT_STOP_SPEED = 0.01 -- px/ms (~0.15 px per frame): below this it counts as stopped
local CONT_NEW_LINE_GRID = 6 -- a stroke this far back starts a new line / column
local DOUBLE_CLICK_MS = 400
local FOLLOW_AT_STARTUP = true -- continuous mode is on when xournalpp starts

local follow = { on = false, continuous = false, down = false, liftedAt = -math.huge, grid = SQUARE }
local mainWindow, toast -- toast = { text, untilMs }

-- Did the view move away from (h0, v0)? Used to notice the user's own scrolling.
local function view_moved(h0, v0)
    return math.abs(follow.h:get_value() - h0) > 0.5 or math.abs(follow.v:get_value() - v0) > 0.5
end

-- Cancel the GLib timer stored in follow[key], if any.
local function cancel_timer(key)
    if follow[key] then
        lgi.GLib.source_remove(follow[key])
        follow[key] = nil
    end
end

local function writing_tool()
    local ok, tool = pcall(app.getActionState, "select-tool")
    return ok and (tool == app.C.Tool_pen or tool == app.C.Tool_highlighter)
end

local function stop_glide()
    cancel_timer("glide")
end

local function stop_follow_scroll()
    cancel_timer("glide")
    cancel_timer("cont")
    cancel_timer("tick")
    follow.armed = nil
end

-- One grid square in screen pixels at the current zoom.
-- shortcut: assumes getZoom() is pixels per pt; if margins look too small/large, scale by the display DPI.
local function grid_px()
    local ok, zoom = pcall(app.getZoom)
    if not ok or type(zoom) ~= "number" or not (zoom > 0) then zoom = 1 end -- also rejects NaN
    return SQUARE * math.max(0.05, math.min(zoom, 50)) -- an absurd zoom must not make margins infinite
end

-- Pen state from the motion tracker. Cheap on purpose: runs for every sample.
local function button_down()
    return mask_has(last(lgi.Gtk.get_current_event_state()), "BUTTON1_MASK")
end

-- Is the pen (or mouse button) pressed right now? Asked from the timers, not
-- per event: catches a pen resting on the paper that sends no motion. The
-- device is remembered when the pen goes down or lifts (rare, cheap).
local function pen_pressed()
    if not follow.device or not mainWindow then return false end
    local ok, down = pcall(function()
        local r = table.pack(mainWindow:get_window():get_device_position(follow.device))
        return mask_has(r[r.n], "BUTTON1_MASK")
    end)
    return ok and down
end

local function remember_device()
    local ok, dev = pcall(lgi.Gtk.get_current_event_device)
    if ok and dev then follow.device = dev end
end

-- Stroke finished: arm the follow if it left too little room ahead.
local function follow_lifted()
    if not follow.down then return end
    follow.down = false
    follow.liftedAt = now_ms()
    remember_device()
    local st = follow.current
    follow.current = nil
    if not st then return end
    local h, v, g = follow.h, follow.v, follow.grid
    local roomX = h:get_value() + h:get_page_size() - st.maxX
    local roomY = v:get_value() + v:get_page_size() - st.maxY
    local armX, armY = roomX < FOLLOW_MARGIN_X * g, roomY < FOLLOW_MARGIN_Y * g
    follow.armed = (armX or armY) and { x = armX, y = armY, stroke = st } or nil
end

-- x, y: window coordinates of a pen/mouse sample.
local function follow_motion(x, y)
    if not button_down() then
        follow_lifted()
        -- hovering: remember where the pen settles (cheap: a few comparisons)
        local g = follow.grid * FOLLOW_SETTLE_GRID
        if not follow.hoverX or math.abs(x - follow.hoverX) > g or math.abs(y - follow.hoverY) > g then
            follow.hoverX, follow.hoverY, follow.hoverAt = x, y, now_ms()
        end
        return
    end
    -- A pen sample far from the last one after a gap is a new stroke even if no
    -- hover sample arrived in between (keeps two strokes from merging).
    if follow.down and follow.lastX and now_ms() - follow.lastSample > 40
        and math.abs(x - follow.lastX) + math.abs(y - follow.lastY) > 3 * follow.grid then
        follow_lifted()
    end
    if not follow.down then
        follow.down = true
        stop_glide()       -- never move the paper under the pen
        remember_device()
        follow.armed = nil -- writing where the pen is: nothing to bring
        follow.current = nil
        follow.hoverX = nil
        -- once per stroke, not per sample: tool, zoom, where the canvas sits
        follow.writing = writing_tool()
        follow.grid = grid_px()
        follow.originX, follow.originY = follow.scroller:translate_coordinates(mainWindow, 0, 0)
    end
    if follow.lastX and math.abs(x - follow.lastX) + math.abs(y - follow.lastY) > 0.5 then
        follow.handMovedAt = now_ms() -- continuous mode: is the hand actually writing?
    end
    follow.lastSample, follow.lastX, follow.lastY = now_ms(), x, y
    if not follow.writing then return end
    follow.contArmed = true -- continuous mode: only actual writing arms the conveyor
    -- scroll space = position in the viewport + scroll offset (stable while the view moves)
    local hv, vv = follow.h:get_value(), follow.v:get_value()
    -- view position at the last pen sample: a pan after it cancels a pending glide
    follow.liftH, follow.liftV = hv, vv
    local sx = x - follow.originX + hv
    local sy = y - follow.originY + vv
    -- writing frontier for continuous mode; a stroke well behind it starts a
    -- new line (x) or a new vertical column (y), which resets that axis
    local back = CONT_NEW_LINE_GRID * follow.grid
    if not follow.current then
        if not follow.frontX or sx < follow.frontX - back then follow.frontX = sx end
        if not follow.frontY or sy < follow.frontY - back then follow.frontY = sy end
    end
    if sx > follow.frontX then follow.frontX = sx end
    if sy > follow.frontY then follow.frontY = sy end
    local st = follow.current
    if not st then
        follow.current = { minX = sx, maxX = sx, minY = sy, maxY = sy }
    else
        if sx < st.minX then st.minX = sx elseif sx > st.maxX then st.maxX = sx end
        if sy < st.minY then st.minY = sy elseif sy > st.maxY then st.maxY = sy end
    end
end

local function start_glide(th, tv)
    local h, v = follow.h, follow.v
    local fromH, fromV = h:get_value(), v:get_value()
    local toH, toV = th or fromH, tv or fromV
    local dist = math.max(math.abs(toH - fromH), math.abs(toV - fromV))
    if dist < 1 then return end
    local duration = math.max(FOLLOW_GLIDE_MIN, math.min(FOLLOW_GLIDE_MAX, dist / FOLLOW_GLIDE_SPEED))
    local start, expectH, expectV = now_ms(), fromH, fromV
    follow.glide = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, 16, function()
        if follow.down or pen_pressed() then
            follow.glide = nil
            follow.armed = nil
            return false
        end
        if view_moved(expectH, expectV) then
            follow.glide = nil -- the user scrolled: their move wins
            return false
        end
        local p = math.min(1, (now_ms() - start) / duration)
        local e = p < 0.5 and 2 * p * p or 1 - (-2 * p + 2) ^ 2 / 2 -- ease in-out
        h:set_value(fromH + (toH - fromH) * e)
        v:set_value(fromV + (toV - fromV) * e)
        expectH, expectV = h:get_value(), v:get_value()
        if p >= 1 then
            follow.glide = nil
            return false
        end
        return true
    end)
end

-- Scroll value that puts `spot` (scroll space) under `pen` (viewport position)
-- while keeping `room` ahead of `edge`; forward only, stopped by the page edge.
local function align(adj, spot, pen, edge, room)
    local view, size = adj:get_value(), adj:get_page_size()
    local target = math.max(spot - pen, edge + room - size) -- under the pen, but at least the margin
    target = math.min(target, adj:get_upper() - size)
    return target > view + 0.5 and target or nil
end

-- Low-rate check: armed, pen lifted long enough, hovering pen settled.
local function follow_check()
    if not follow.on then
        follow.tick = nil
        return false
    end
    -- A release followed by no hover/leave event (e.g. pen lifted straight out
    -- of range): no samples for a while and the pen isn't pressed = lifted.
    if follow.down and now_ms() - (follow.lastSample or 0) > 120 and not pen_pressed() then follow_lifted() end
    if follow.continuous then follow.armed = nil return true end -- the conveyor handles it
    local a = follow.armed
    if not a or follow.down or follow.glide then return true end
    if pen_pressed() then
        follow.armed = nil
        return true
    end -- pen resting on the paper
    -- the user scrolled since lifting (e.g. panned away): don't pull the view back
    if view_moved(follow.liftH or 0, follow.liftV or 0) then
        follow.armed = nil
        return true
    end
    local t = now_ms()
    if t - follow.liftedAt < FOLLOW_PAUSE_MS then return true end
    if follow.hoverX and t - follow.hoverAt < FOLLOW_SETTLE_MS then return true end -- hand still moving
    follow.armed = nil
    local st, g = a.stroke, follow.grid
    local h, v = follow.h, follow.v
    -- the pen's position in the viewport (if it is hovering; else just restore the margin)
    local penX = follow.hoverX and follow.hoverX - follow.originX
    local penY = follow.hoverY and follow.hoverY - follow.originY
    local th = a.x and align(h, st.maxX + FOLLOW_SPOT_GAP * g, penX or -math.huge, st.maxX, FOLLOW_MARGIN_X * g)
    local tv = a.y and align(v, st.maxY + FOLLOW_SPOT_GAP * g, penY or -math.huge, st.maxY, FOLLOW_MARGIN_Y * g)
    if th or tv then start_glide(th, tv) end
    return true
end

-- Continuous mode frame: one axis of the conveyor.
local function conveyor_axis(adj, front, margin, writing, dt, vel)
    if not front then return 0 end
    local size = adj:get_page_size()
    local excess = (front - adj:get_value()) - (size - margin * follow.grid) -- how far past the margin, on screen
    local target = (writing and excess > 0) and excess / CONT_RESPONSE_MS or 0
    local ease = writing and CONT_EASE_MS or CONT_STOP_EASE_MS
    vel = vel + (target - vel) * math.min(1, dt / ease)
    if target == 0 and vel < CONT_STOP_SPEED then return 0 end
    adj:set_value(adj:get_value() + vel * dt) -- clamped by GTK at the page edge
    return vel
end

local function start_conveyor()
    local h, v = follow.h, follow.v
    local prev, expectH, expectV = now_ms(), h:get_value(), v:get_value()
    follow.velX, follow.velY = 0, 0
    follow.cont = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, 16, function()
        if not follow.on or not follow.continuous then follow.cont = nil return false end
        local t = now_ms()
        local dt = math.min(t - prev, 50)
        prev = t
        if view_moved(expectH, expectV) then
            follow.velX, follow.velY = 0, 0
            follow.contArmed = false -- the user scrolled: their move wins until the next stroke
        end
        -- moving only while the hand writes, or after lifting (to bring the margin back)
        local writing = not follow.down or t - (follow.handMovedAt or 0) < CONT_STILL_MS
        if follow.down and not follow.writing then writing = false end
        if not follow.contArmed then writing = false end
        follow.velX = conveyor_axis(h, follow.frontX, FOLLOW_MARGIN_X, writing, dt, follow.velX)
        follow.velY = conveyor_axis(v, follow.frontY, FOLLOW_MARGIN_Y, writing, dt, follow.velY)
        expectH, expectV = h:get_value(), v:get_value()
        -- after lifting: once settled at the margin (both stopped), or after
        -- idling, the conveyor is off until the next stroke (so panning works)
        if follow.contArmed and not follow.down and t - follow.liftedAt > 100
            and ((follow.velX == 0 and follow.velY == 0) or t - follow.liftedAt > CONT_IDLE_MS) then
            follow.contArmed = false
        end
        return true
    end)
end

local function start_following()
    local scroller = canvas_scroller(mainWindow)
    if not scroller then return false end
    follow.scroller, follow.h, follow.v = scroller, scroller:get_hadjustment(), scroller:get_vadjustment()
    follow.originX, follow.originY = scroller:translate_coordinates(mainWindow, 0, 0)
    follow.down, follow.current, follow.armed, follow.hoverX = false, nil, nil, nil
    follow.grid = grid_px()
    follow.frontX, follow.frontY, follow.contArmed = nil, nil, false
    -- the tick still detects lifts; the glide logic only runs in normal mode
    follow.tick = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, FOLLOW_TICK_MS, follow_check)
    if follow.continuous then start_conveyor() end
    return true
end

-- A short "Follow writing: on/off" notice over the canvas (plain plugin
-- toolbar buttons can't show a pressed state).
local function draw_toast(window, cr)
    if not toast or now_ms() > toast.untilMs then return false end
    local scroller = canvas_scroller(window)
    local alloc = scroller and scroller:get_allocation()
    local cx = alloc and alloc.x + alloc.width / 2 or window:get_allocated_width() / 2
    local top = alloc and alloc.y + 24 or 24
    cr:save()
    cr:select_font_face("Sans", "NORMAL", "BOLD")
    cr:set_font_size(15)
    local ext = cr:text_extents(toast.text)
    local w, hgt = ext.width + 28, 34
    cr:set_source_rgba(0, 0, 0, 0.75)
    cr:rectangle(cx - w / 2, top, w, hgt)
    cr:fill()
    cr:set_source_rgba(1, 1, 1, 1)
    cr:move_to(cx - ext.width / 2 - ext.x_bearing, top + hgt / 2 - ext.height / 2 - ext.y_bearing)
    cr:show_text(toast.text)
    cr:restore()
    return false
end

local function show_toast(text)
    if not mainWindow then return end
    toast = { text = text, untilMs = now_ms() + FOLLOW_TOAST_MS }
    mainWindow:queue_draw()
    lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, FOLLOW_TOAST_MS + 50, function()
        if mainWindow then mainWindow:queue_draw() end -- erase it
        return false
    end)
end

function toggle_follow_writing()
    if not lgi then
        return app.openDialog("Follow writing needs the lgi Lua module.", { "OK" }, "")
    end
    -- Single click: continuous mode on/off. Double click: on, "bring the space
    -- to the pen" mode.
    local t = now_ms()
    local double = t - (follow.lastClick or -math.huge) <= DOUBLE_CLICK_MS
    follow.lastClick = double and -math.huge or t -- a third click starts over
    if double then
        follow.on, follow.continuous = true, false
    else
        follow.on, follow.continuous = not follow.on, true
    end
    stop_follow_scroll()
    if follow.on and not (mainWindow and start_following()) then follow.on = false end
    show_toast(not follow.on and "Follow writing: off"
        or follow.continuous and "Follow writing: continuous" or "Follow writing: bring to pen")
end

-- ===== Key handlers =====

local function on_key_press(window, event)
    local isA, isS = is_plain(event, lgi.Gdk.KEY_a), is_plain(event, lgi.Gdk.KEY_s)
    if not (isA or isS) or typing(window) then return false end
    if isA then return autoscroll_press(window) end
    if pendingPen then
        -- A press right after a release is auto-repeat (X11 sends release+press
        -- pairs while a key is held): keep the selection tool.
        lgi.GLib.source_remove(pendingPen)
        pendingPen = nil
        sHeld = true
        return true
    end
    if sHeld then return true end -- auto-repeat (Wayland repeats presses only)
    sHeld = true
    local tapThenHold = now_ms() - lastRelease <= DOUBLE_PRESS_MS
    select_tool(tapThenHold and app.C.Tool_selectRegion or app.C.Tool_selectRect)
    return true
end

-- Refs of everything selected (strokes, texts, images).
local function selected_refs()
    local refs = {}
    for _, getter in ipairs({ app.getStrokes, app.getTexts, app.getImages }) do
        local ok, items = pcall(getter, "selection")
        for _, item in ipairs(ok and type(items) == "table" and items or {}) do refs[#refs + 1] = item.ref end
    end
    return refs
end

-- Switching tool drops the selection, so re-select the same elements after
-- switching to the pen. The refs are read just before the switch, so they are
-- live (a stale ref could crash xournalpp).
local function pen_keeping_selection()
    local refs = selected_refs()
    select_tool(app.C.Tool_pen)
    if #refs > 0 then
        pcall(app.clearSelection)
        pcall(app.addToSelection, refs)
    end
end

local function on_key_release(window, event)
    if last(event:get_keyval()) == lgi.Gdk.KEY_a then return autoscroll_release(window) end
    if not sHeld or last(event:get_keyval()) ~= lgi.Gdk.KEY_s then return false end
    sHeld = false
    local releasedAt = now_ms()
    pendingPen = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, REPEAT_GAP_MS, function()
        pendingPen = nil
        lastRelease = releasedAt
        pen_keeping_selection()
        return false
    end)
    return true
end

-- The main window may not exist yet when initUi runs: look for it on idle.
-- It is the toplevel titled "... Xournal++".
-- Turn continuous mode on at startup, once the canvas is laid out: before that
-- it may have no size yet, and the sidebar could look like the biggest
-- scrolled window. Retries every 200 ms for up to ~10 s.
local function follow_at_startup()
    local tries = 0
    lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, 200, function()
        tries = tries + 1
        if not mainWindow or follow.on then return false end -- closed, or already toggled by hand
        local scroller = canvas_scroller(mainWindow)
        if scroller and scroller:get_allocated_width() > 200 and scroller:get_allocated_height() > 200 then
            follow.on, follow.continuous = true, true
            if not start_following() then follow.on = false end
            return false
        end
        return tries < 50
    end)
end

local function hook_main_window()
    local tries = 0
    lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, 200, function()
        tries = tries + 1
        for _, w in ipairs(lgi.Gtk.Window.list_toplevels()) do
            local title = w:get_title() or ""
            if title:find("Xournal++", 1, true) then
                w.on_key_press_event = on_key_press
                w.on_key_release_event = on_key_release
                -- Autoscroll: follow the cursor (seen before the canvas swallows
                -- the event), draw the anchor on top, stop if focus is lost
                -- (the key release would never arrive).
                -- (EventControllerMotion needs GTK >= 3.24; without it the
                -- cursor is read from GDK instead.)
                pcall(function()
                    local motion = lgi.Gtk.EventControllerMotion.new(w)
                    motion:set_propagation_phase("CAPTURE")
                    function motion.on_motion(_, x, y)
                        if auto then -- precise position only needed while autoscrolling
                            local ex, ey = event_position(w)
                            x, y = ex or x, ey or y
                        end
                        cursorX, cursorY = x, y
                        if follow.on then follow_motion(x, y) end
                    end

                    -- pen out of range / pointer left the window: treat as lifted
                    function motion.on_leave() if follow.on then follow_lifted() end end

                    keepAlive[#keepAlive + 1] = motion
                end)
                pcall(function() w.on_draw:connect(draw_anchor, nil, true) end)
                mainWindow = w
                if FOLLOW_AT_STARTUP then follow_at_startup() end
                pcall(function() w.on_draw:connect(draw_toast, nil, true) end)
                -- Middle button: same autoscroll while held. Claimed in the
                -- capture phase, so xournalpp's canvas never sees the middle
                -- button and doesn't also act on it.
                pcall(function()
                    local middle = lgi.Gtk.GestureDrag.new(w)
                    middle:set_button(2)
                    middle:set_propagation_phase("CAPTURE")
                    local startX, startY
                    function middle.on_drag_begin(g, x, y)
                        g:set_state("CLAIMED")
                        stop_autoscroll(w)
                        local ex, ey = event_position(w)
                        x, y = ex or x, ey or y
                        startX, startY, cursorX, cursorY = x, y, x, y
                        start_autoscroll(w)
                    end

                    function middle.on_drag_update(_, dx, dy)
                        if not startX then return end
                        local ex, ey = event_position(w)
                        cursorX, cursorY = ex or startX + dx, ey or startY + dy
                    end

                    local function stop_middle()
                        startX = nil
                        stop_autoscroll(w)
                    end
                    middle.on_drag_end = stop_middle
                    middle.on_cancel = stop_middle

                    keepAlive[#keepAlive + 1] = middle
                end)
                w.on_focus_out_event = function()
                    stop_autoscroll(w)
                    return false
                end
                -- window going away (xournalpp closing): no timer may touch dead widgets
                w.on_destroy = function()
                    stop_autoscroll(w)
                    stop_follow_scroll()
                    follow.on = false
                    mainWindow = nil
                end
                return false
            end
        end
        return tries < 150 -- give up after ~30s
    end)
end

-- ===== Zoom =====

local lastZoomIn, lastZoomOut = -math.huge, -math.huge

local function zoom_step(action, legacy)
    if not pcall(app.activateAction, action) then
        app.uiAction({ ["action"] = legacy })
    end
end

local function zoom(lastPress, action, legacy, preset)
    local t = now_ms()
    if t and t - lastPress <= DOUBLE_PRESS_MS then
        app.setZoom(preset)
        return -math.huge -- a third quick press steps again instead of re-applying the preset
    end
    zoom_step(action, legacy)
    return t or -math.huge
end

function zoomIn()
    lastZoomIn = zoom(lastZoomIn, "zoom-in", "ACTION_ZOOM_IN", ZOOM_IN_PRESET)
end

function zoomOut()
    lastZoomOut = zoom(lastZoomOut, "zoom-out", "ACTION_ZOOM_OUT", ZOOM_OUT_PRESET)
end

-- ===== Registration =====

-- Toolbar icons ship in <plugin>/icons. Adding that folder to GTK's icon search
-- path lets registerUi find them by name (initUi runs before the toolbar is
-- built). Symbolic icons follow the theme color like the built-in ones.
local function plugin_icon(name, fallback)
    local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])")
    if not lgi or not dir then return fallback end
    local ok, found = pcall(function()
        local theme = lgi.Gtk.IconTheme.get_default()
        theme:append_search_path(dir .. "icons")
        return theme:lookup_icon(name, 24, {}) ~= nil -- has_icon() ignores loose files on the search path
    end)
    return ok and found and name or fallback
end

function initUi()
    app.registerUi({ ["menu"] = "Turn on eraser tool", ["callback"] = "eraser", ["accelerator"] = "e" });
    app.registerUi({ ["menu"] = "Turn on pen tool", ["callback"] = "pen", ["accelerator"] = "p" });
    app.registerUi({ ["menu"] = "Floating toolbar", ["callback"] = "floating", ["accelerator"] = "t" });
    app.registerUi({ ["menu"] = "Zoom in", ["callback"] = "zoomIn", ["accelerator"] = "<Ctrl><Alt>equal" });
    app.registerUi({ ["menu"] = "Zoom out", ["callback"] = "zoomOut", ["accelerator"] = "<Ctrl><Alt>minus" });
    app.registerUi({
        ["menu"] = "Follow writing (auto-scroll)",
        ["toolbarId"] = "CUSTOM_FOLLOW_WRITING",
        ["callback"] = "toggle_follow_writing",
        ["iconName"] = plugin_icon("xopp-follow-writing-symbolic", "media-seek-forward-symbolic")
    });
    if lgi then
        hook_main_window()
    else
        app.registerUi({ ["menu"] = "Turn on select tool", ["callback"] = "select_rect", ["accelerator"] = "s" });
    end
end
