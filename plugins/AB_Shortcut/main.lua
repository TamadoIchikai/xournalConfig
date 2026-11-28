-- Keyboard shortcuts for tools and zoom.
--
-- Hold `s`: rectangle selection while held. Tap then hold `s`: lasso (region)
-- selection while held. Releasing `s` always returns to the pen. The plugin
-- API only reports key presses, so this listens to the main window's key
-- press/release events through lgi; without lgi, `s` falls back to a plain
-- "switch to rectangle selection" shortcut.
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

local function is_plain_s(event)
    if last(event:get_keyval()) ~= lgi.Gdk.KEY_s then return false end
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

local function on_key_press(window, event)
    if not is_plain_s(event) or typing(window) then return false end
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

local function on_key_release(_, event)
    if not sHeld or last(event:get_keyval()) ~= lgi.Gdk.KEY_s then return false end
    sHeld = false
    local releasedAt = now_ms()
    pendingPen = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, REPEAT_GAP_MS, function()
        pendingPen = nil
        lastRelease = releasedAt
        select_tool(app.C.Tool_pen)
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
