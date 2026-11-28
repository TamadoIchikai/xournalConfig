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
    local state = last(event:get_state())
    local M = lgi.Gdk.ModifierType
    if type(state) == "table" then
        return not (state.CONTROL_MASK or state.MOD1_MASK or state.SUPER_MASK or state.META_MASK)
    end
    local mods = M.CONTROL_MASK | M.MOD1_MASK | M.SUPER_MASK | M.META_MASK
    return (tonumber(state) or 0) & mods == 0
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
local AUTO_DEAD = 12     -- px around the anchor where nothing moves
local AUTO_GAIN = 0.001  -- speed (px/ms) = AUTO_GAIN * (distance - AUTO_DEAD)^1.5
local AUTO_MAX = 8       -- px/ms cap
local AUTO_RING = 10     -- radius of the anchor ring, px
local AUTO_REDRAW = 60   -- half-size of the area redrawn around the anchor, px

local cursorX, cursorY -- latest pointer position (mouse or hovering pen), window coordinates
local auto = nil       -- while active: { x, y, timer, pendingStop }
local keepAlive = {}   -- GTK 3 widgets don't own their controllers: keep them alive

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

local function redraw_anchor(window)
    if auto then
        window:queue_draw_area(math.floor(auto.x - AUTO_REDRAW), math.floor(auto.y - AUTO_REDRAW),
            2 * AUTO_REDRAW, 2 * AUTO_REDRAW)
    end
end

local function stop_autoscroll(window)
    if not auto then return end
    if auto.timer then lgi.GLib.source_remove(auto.timer) end
    if auto.pendingStop then lgi.GLib.source_remove(auto.pendingStop) end
    redraw_anchor(window) -- erase the ring
    auto = nil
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
        if pass == 1 then cr:set_source_rgba(0, 0, 0, 0.75) cr:set_line_width(5.5)
        else cr:set_source_rgba(1, 1, 1, 1) cr:set_line_width(2.5) end
        cr:new_path()
        cr:arc(auto.x, auto.y, AUTO_RING, 0, 2 * math.pi)
        cr:stroke()
        if dist > AUTO_DEAD then
            local len = math.min(dist, AUTO_REDRAW - 8)
            cr:move_to(auto.x + dx / dist * AUTO_RING, auto.y + dy / dist * AUTO_RING)
            cr:line_to(auto.x + dx / dist * len, auto.y + dy / dist * len)
            cr:stroke()
        end
    end
    cr:set_source_rgba(0, 0, 0, 0.85)
    cr:arc(auto.x, auto.y, 2.5, 0, 2 * math.pi)
    cr:fill()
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
                    function motion.on_motion(_, x, y) cursorX, cursorY = x, y end
                    keepAlive[#keepAlive + 1] = motion
                end)
                pcall(function() w.on_draw:connect(draw_anchor, nil, true) end)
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
                        startX, startY, cursorX, cursorY = x, y, x, y
                        start_autoscroll(w)
                    end
                    function middle.on_drag_update(_, dx, dy)
                        if startX then cursorX, cursorY = startX + dx, startY + dy end
                    end
                    function middle.on_drag_end() startX = nil stop_autoscroll(w) end
                    function middle.on_cancel() startX = nil stop_autoscroll(w) end
                    keepAlive[#keepAlive + 1] = middle
                end)
                w.on_focus_out_event = function() stop_autoscroll(w) return false end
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

function initUi()
    app.registerUi({ ["menu"] = "Turn on eraser tool", ["callback"] = "eraser", ["accelerator"] = "e" });
    app.registerUi({ ["menu"] = "Turn on pen tool", ["callback"] = "pen", ["accelerator"] = "p" });
    app.registerUi({ ["menu"] = "Floating toolbar", ["callback"] = "floating", ["accelerator"] = "t" });
    app.registerUi({ ["menu"] = "Zoom in", ["callback"] = "zoomIn", ["accelerator"] = "<Ctrl><Alt>equal" });
    app.registerUi({ ["menu"] = "Zoom out", ["callback"] = "zoomOut", ["accelerator"] = "<Ctrl><Alt>minus" });
    if lgi then
        hook_main_window()
    else
        app.registerUi({ ["menu"] = "Turn on select tool", ["callback"] = "select_rect", ["accelerator"] = "s" });
    end
end
