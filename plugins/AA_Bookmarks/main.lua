-- Drawn bookmarks, modelled on Stylus Labs Write: a stroke drawn entirely
-- inside the page's left margin (about 2 grid squares) marks a bookmark; the
-- entry is every stroke whose center lies on the same ruled line (or a 40pt
-- band on unruled pages). Nothing is stored and nothing is saved: entries are
-- rebuilt from the live, in-memory strokes every time.
--
-- Checkpoints work the same way, anywhere outside the margin: a stroke in
-- CHECKPOINT_COLOR marks its line. The list groups them under the bookmark
-- that precedes them.
--
-- Legacy text bookmarks ("* Title", "-> Sub", "--> Subsub") are converted to
-- strokes (a margin dash + outlined text) the first time a file is scanned.

local SQUARE = 14.17       -- xournalpp default graph square (5mm)
local MARGIN_SQUARES = 2   -- activation zone width, in squares
local UNRULED_BAND = 40
local CHECKPOINT_COLOR = 0x33D17A
-- Two columns of ROW_W + page label fit the 760px Hyprland float rule.
local ROW_W, ROW_H, HEADER_H, ROW_PAD = 300, 56, 36, 4
local CHECKPOINT_INDENT = 24
local DRAG_THRESHOLD = 6 -- px a press must move before it scrolls instead of clicking
-- Flick inertia: velocities are px/ms; each 16ms frame keeps COAST_FRICTION of it.
local MIN_FLING, COAST_FRICTION, COAST_STOP, FLING_MAX_PAUSE = 0.3, 0.95, 0.1, 80
-- A tap only stops a coast (without opening the row) while it is still this
-- fast; on a slower, nearly-stopped list the tap opens the row as usual.
local TAP_STOP_SPEED = 0.6

-- The GTK binding is "lgi" on Linux distros and "LuaGObject" in newer builds.
local function require_lgi()
  for _, name in ipairs({ "lgi", "LuaGObject" }) do
    local ok, lgi = pcall(require, name)
    if ok then return lgi end
  end
end

-- Mouse position via non-deprecated APIs only (get_pointer() is a known
-- source of native crashes through LGI on Windows). Failure yields nil.
local function get_mouse_position(lgi)
  local ok, x, y = pcall(function()
    local pointer = lgi.Gdk.Display.get_default():get_default_seat():get_pointer()
    local _, px, py = pointer:get_position()
    return px, py
  end)
  if ok then return x, y end
end

-- lgi hands signal handlers a generic Gdk.Event, so fields are read through
-- getters (get_button, get_root_coords...). Their value is the last return
-- whether or not the binding also returns a success flag first.
local function last(...) return (select(select("#", ...), ...)) end

local function set_current_layer_compat(layer)
  if not pcall(app.setCurrentLayer, layer, false) then
    pcall(app.setCurrentLayer, layer)
  end
end

-- ===== Geometry =====

-- Left margin and line ruling of a page. Values are xournalpp's built-in
-- background defaults (lined/ruled: header 80pt, 24pt lines), overridable by
-- the page's r1 config; the API does not expose them otherwise.
function page_ruling(pageInfo)
  local fmt = pageInfo.pageTypeFormat or ""
  local r1 = tonumber((pageInfo.pageTypeConfig or ""):match("r1=([%d.]+)"))
  if r1 and r1 < 1 then r1 = nil end -- r1=0 from a crafted file would divide by zero in band_for
  local square = (fmt == "graph" and r1) or SQUARE
  local ruling = { margin = MARGIN_SQUARES * square }
  if fmt == "lined" or fmt == "ruled" then
    ruling.offset, ruling.spacing = 80, r1 or 24
  end
  return ruling
end

local function band_for(r, cy)
  if r.spacing then
    local top = r.offset + math.floor((cy - r.offset) / r.spacing) * r.spacing
    return top, top + r.spacing
  end
  return cy - UNRULED_BAND / 2, cy + UNRULED_BAND / 2
end

local function stroke_bbox(s)
  local pad = (s.width or 1) / 2
  local l, r, t, b = math.huge, -math.huge, math.huge, -math.huge
  for i = 1, #s.x do
    local x, y = s.x[i], s.y[i]
    if x < l then l = x end
    if x > r then r = x end
    if y < t then t = y end
    if y > b then b = y end
  end
  return { left = l - pad, right = r + pad, top = t - pad, bottom = b + pad }
end

local function center_y(s) return (s.bbox.top + s.bbox.bottom) / 2 end

-- Union bounding box of strokes that carry .bbox.
local function bounds(strokes)
  local b = { left = math.huge, right = -math.huge, top = math.huge, bottom = -math.huge }
  for _, s in ipairs(strokes) do
    b.left, b.right = math.min(b.left, s.bbox.left), math.max(b.right, s.bbox.right)
    b.top, b.bottom = math.min(b.top, s.bbox.top), math.max(b.bottom, s.bbox.bottom)
  end
  return b
end

-- Group the `anchors` of page p into line bands; each band becomes an entry
-- holding every stroke of `list` whose center lies in it. Entries are
-- { page, layer, top, bottom, strokes, box }; top/bottom is the band, box
-- the strokes' union bbox, layer the first anchor's layer.
local function band_entries(p, list, r, anchors)
  table.sort(anchors, function(a, b) return center_y(a) < center_y(b) end)

  local entries, cur = {}, nil
  for _, a in ipairs(anchors) do
    local c = center_y(a)
    if not (cur and c >= cur.top and c < cur.bottom) then
      local top, bottom = band_for(r, c)
      if cur and top < cur.bottom then top = cur.bottom end -- no overlapping unruled bands
      cur = { page = p, layer = a.layer, top = top, bottom = bottom, strokes = {} }
      entries[#entries + 1] = cur
    end
  end

  for _, e in ipairs(entries) do
    for _, s in ipairs(list) do
      local c = center_y(s)
      if c >= e.top and c < e.bottom then table.insert(e.strokes, s) end
    end
    e.box = bounds(e.strokes)
  end
  return entries
end

local function by_position(a, b)
  if a.page ~= b.page then return a.page < b.page end
  return a.top < b.top
end

local function is_checkpoint(s) return (s.color or 0) % 0x1000000 == CHECKPOINT_COLOR end

-- strokes: list with .page/.x/.y/.width/.color; pages: structure.pages.
-- Returns bookmarks, checkpoints (both sorted by page then position). A
-- checkpoint on a bookmark's line is left out: the bookmark already shows it.
function find_entries(strokes, pages)
  local byPage = {}
  for _, s in ipairs(strokes) do
    if s.page and s.tool ~= "eraser" and s.x and #s.x > 0 then
      s.bbox = stroke_bbox(s)
      byPage[s.page] = byPage[s.page] or {}
      table.insert(byPage[s.page], s)
    end
  end

  local bookmarks, checkpoints = {}, {}
  for p, list in pairs(byPage) do
    local r = page_ruling(pages[p] or {})
    local marks, checks = {}, {}
    for _, s in ipairs(list) do
      if s.bbox.right < r.margin then
        marks[#marks + 1] = s
      elseif is_checkpoint(s) then
        checks[#checks + 1] = s
      end
    end

    local pageMarks = band_entries(p, list, r, marks)
    for _, b in ipairs(pageMarks) do bookmarks[#bookmarks + 1] = b end
    for _, c in ipairs(band_entries(p, list, r, checks)) do
      local mid, onBookmarkLine = (c.top + c.bottom) / 2, false
      for _, b in ipairs(pageMarks) do
        if mid >= b.top and mid < b.bottom then onBookmarkLine = true break end
      end
      if not onBookmarkLine then checkpoints[#checkpoints + 1] = c end
    end
  end

  table.sort(bookmarks, by_position)
  table.sort(checkpoints, by_position)
  return bookmarks, checkpoints
end

-- Split sorted checkpoints into runs under the bookmark preceding them:
-- { { bookmark = b or nil (before the first bookmark), items = {...} }, ... }
function group_checkpoints(bookmarks, checkpoints)
  local groups, bi, cur = {}, 0, nil
  for _, c in ipairs(checkpoints) do
    while bookmarks[bi + 1] and not by_position(c, bookmarks[bi + 1]) do bi = bi + 1 end
    if not cur or cur.bookmark ~= bookmarks[bi] then
      cur = { bookmark = bookmarks[bi], items = {} }
      groups[#groups + 1] = cur
    end
    table.insert(cur.items, c)
  end
  return groups
end

-- ===== Text bookmark conversion =====

function parse_bookmark(txt)
  local prefix, content = txt:match("^(%*)%s*(.*)")
  if not prefix then
    prefix, content = txt:match("^(%-+>)%s*(.*)")
  end
  return prefix, content
end

-- Outline `text` with Pango and return it as plain pen strokes (one per glyph
-- contour). xournalpp lays text out at 72 dpi with its top-left at (x, y).
function text_to_strokes(lgi, text, fontName, fontSize, x, y, color)
  local cairo, Pango, PangoCairo = lgi.cairo, lgi.Pango, lgi.PangoCairo
  local cr = cairo.Context.create(cairo.ImageSurface.create("ARGB32", 1, 1))
  local layout = PangoCairo.create_layout(cr)
  PangoCairo.context_set_resolution(layout:get_context(), 72)
  layout:context_changed()
  layout:set_font_description(Pango.FontDescription.from_string(fontName .. " " .. fontSize))
  layout:set_text(text, -1)
  cr:move_to(x, y)
  PangoCairo.layout_path(cr, layout)

  local strokes, cur = {}, nil
  local function finish()
    if cur and #cur.x > 1 then strokes[#strokes + 1] = cur end
    cur = nil
  end
  for kind, pts in cr:copy_path_flat():pairs() do
    if kind == "MOVE_TO" then
      finish()
      cur = { x = { pts[1].x }, y = { pts[1].y } }
    elseif kind == "LINE_TO" and cur then
      cur.x[#cur.x + 1], cur.y[#cur.y + 1] = pts[1].x, pts[1].y
    elseif kind == "CLOSE_PATH" and cur then
      cur.x[#cur.x + 1], cur.y[#cur.y + 1] = cur.x[1], cur.y[1]
      finish()
    end
  end
  finish()

  for _, s in ipairs(strokes) do
    s.tool, s.width, s.color, s.fill, s.lineStyle = "pen", 0.6, color, -1, "plain"
  end
  return strokes
end

-- Convert the text bookmarks of the current page/layer to strokes: a margin
-- dash (shorter and further right for deeper "-->" levels) plus the title
-- outlined just right of the margin. Returns true if anything changed.
local function convert_layer_text_bookmarks(lgi, pageInfo)
  local ok, texts = pcall(app.getTexts, "layer")
  if not ok or type(texts) ~= "table" then return false end

  local margin = page_ruling(pageInfo).margin
  local refs, strokes = {}, {}
  for _, t in ipairs(texts) do
    local prefix, content = parse_bookmark(t.text or "")
    if prefix then
      local font = t.font or {}
      -- Bound work on hostile files: font size and title length come from the document.
      local size = math.min(math.max(tonumber(font.size) or 12, 4), 144)
      local cut = utf8.offset(content, 201)
      if cut then content = content:sub(1, cut - 1) end
      local color = t.color or 0
      local depth = prefix == "*" and 0 or #prefix - 1
      local cy = (t.y or 0) + size * 0.6
      local x1 = math.min(4 + depth * 4, margin - 8)
      strokes[#strokes + 1] = { x = { x1, margin - 4 }, y = { cy, cy }, tool = "pen",
                                width = 2, color = color, fill = -1, lineStyle = "plain" }
      local tx = math.max(t.x or 0, margin + 4)
      for _, s in ipairs(text_to_strokes(lgi, content, font.name or "Sans", size, tx, t.y or 0, color)) do
        strokes[#strokes + 1] = s
      end
      refs[#refs + 1] = t.ref
    end
  end
  if #refs == 0 then return false end

  app.clearSelection()
  app.addToSelection(refs)
  app.activateAction("delete")
  app.clearSelection()
  app.addStrokes({ strokes = strokes, allowUndoRedoAction = "grouped" })
  return true
end

-- ===== Reading the document =====

-- Visit the given pages (default: all) and every real layer on them, with that
-- page/layer made current; the original page and layer are restored. These
-- calls do not scroll the view or change layer visibility.
local function for_each_layer(structure, pages, fn)
  local origPage = structure.currentPage or 1
  pcall(function()
    for _, p in ipairs(pages) do
      app.setCurrentPage(p)
      -- layers is 0-indexed: [0]=background, [1..N]=real layers; `#` counts the real ones.
      for l = 1, math.max(1, #(structure.pages[p].layers or {})) do
        set_current_layer_compat(l)
        fn(p, l)
      end
    end
  end)
  pcall(app.setCurrentPage, origPage)
  set_current_layer_compat(structure.pages[origPage] and structure.pages[origPage].currentLayer or 1)
end

local function all_pages(structure)
  local pages = {}
  for p = 1, #structure.pages do pages[p] = p end
  return pages
end

-- Files already scanned for text bookmarks this session.
local scannedFiles = {}

-- Convert legacy text bookmarks once per file per session. Unsaved documents
-- (no filename) are scanned every time.
local function convert_text_bookmarks_once(structure)
  local file = structure.xoppFilename or ""
  if scannedFiles[file] then return end
  local lgi = require_lgi()
  if not lgi then return end
  local changed = false
  for_each_layer(structure, all_pages(structure), function(p)
    changed = convert_layer_text_bookmarks(lgi, structure.pages[p]) or changed
  end)
  if changed then app.refreshPage() end
  if file ~= "" then scannedFiles[file] = true end
end

-- Live strokes of the given pages, each tagged with .page and .layer. No disk access, so
-- unsaved strokes show up immediately.
function read_strokes(structure, pages)
  local strokes = {}
  for_each_layer(structure, pages, function(p, l)
    local ok, list = pcall(app.getStrokes, "layer")
    if ok and type(list) == "table" then
      for _, s in ipairs(list) do
        s.page, s.layer = p, l
        strokes[#strokes + 1] = s
      end
    end
  end)
  return strokes
end

-- Returns bookmarks, checkpoints, structure.
local function load_entries(pages)
  local structure = app.getDocumentStructure()
  if not structure or not structure.pages or #structure.pages == 0 then return {}, {}, structure end
  convert_text_bookmarks_once(structure)
  local bookmarks, checkpoints = find_entries(read_strokes(structure, pages or all_pages(structure)), structure.pages)
  return bookmarks, checkpoints, structure
end

-- ===== UI =====

-- The checkpoint toolbar icon ships in <plugin>/icons. Adding that folder to
-- GTK's icon search path lets registerUi find it by name; initUi runs before
-- xournalpp builds the toolbar. Falls back to a stock icon without lgi.
local CHECKPOINT_ICON = "xopp-checkpoint-symbolic" -- recolored to the theme like other toolbar icons
local function checkpoint_icon()
  local lgi = require_lgi()
  local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])")
  if not lgi or not dir then return "bookmark-new-symbolic" end
  local ok, found = pcall(function()
    local theme = lgi.require("Gtk", "3.0").IconTheme.get_default()
    theme:append_search_path(dir .. "icons")
    return theme:lookup_icon(CHECKPOINT_ICON, 24, {}) ~= nil -- has_icon() ignores loose files on the search path
  end)
  return ok and found and CHECKPOINT_ICON or "bookmark-new-symbolic"
end

function initUi()
  app.registerUi({menu="Previous Bookmark", toolbarId="CUSTOM_PREVIOUS_BOOKMARK", callback="search_bookmark", mode=-1, iconName="go-previous"})
  app.registerUi({menu="Next Bookmark", toolbarId="CUSTOM_NEXT_BOOKMARK", callback="search_bookmark", mode=1, iconName="go-next"})
  app.registerUi({menu="View Bookmarks", toolbarId="CUSTOM_VIEW_DRAWN_BOOKMARKS", callback="view_drawn_bookmarks", iconName="user-bookmarks-symbolic", ["accelerator"]="<Shift>B"})
  app.registerUi({menu="Add Checkpoint", toolbarId="CUSTOM_NEW_CHECKPOINT", callback="add_checkpoint", iconName=checkpoint_icon(), ["accelerator"]="B"})
end

-- A folded-ribbon icon (a strip folded into a "∩∪" with a notched tail at each
-- end), `h` tall with its top-left at (x0, y0), as ONE green pen stroke: it is
-- detected as a checkpoint, and a single tap with the select tool picks up
-- the whole icon. Points are the centers of the icon's lines in a 512-unit
-- design grid; the pen never lifts, so each move between parts retraces a
-- line already drawn (the top and bottom edges, a tail's inner edge).
local CHECKPOINT_SPAN = 435 -- design-grid height (y 30..465)
local CHECKPOINT_ASPECT = 420 / CHECKPOINT_SPAN -- width / height
function checkpoint_shape(x0, y0, h)
  local k = h / CHECKPOINT_SPAN
  local xs, ys = {}, {}
  local function to(x, y) xs[#xs + 1], ys[#ys + 1] = x0 + (x - 45) * k, y0 + (y - 30) * k end
  -- Quarter-circle corner from the current direction, centered at (cx, cy).
  local function arc(cx, cy, r, fromDeg, toDeg)
    for step = 1, 4 do
      local a = math.rad(fromDeg + (toDeg - fromDeg) * step / 4)
      to(cx + r * math.cos(a), cy + r * math.sin(a))
    end
  end

  to(145, 255); to(95, 220); to(45, 255)          -- left tail: notch
  to(45, 75); arc(90, 75, 45, 180, 270)           -- outer edge up, top-left corner
  to(145, 30); to(145, 255); to(145, 30)          -- left tail inner edge (down and back)
  to(205, 30); to(205, 420); arc(250, 420, 45, 180, 90) -- middle strip's left edge, bottom-left corner
  to(420, 465); arc(420, 420, 45, 90, 0)          -- bottom edge, bottom-right corner
  to(465, 255); to(415, 290); to(365, 255)        -- right tail: outer edge up, notch
  to(365, 465); to(305, 465)                      -- right tail inner edge, back along the bottom
  to(305, 75); arc(260, 75, 45, 0, -90)           -- middle strip's right edge, top-right corner
  to(205, 30)                                     -- close the top edge

  return { { x = xs, y = ys, tool = "pen", width = h * 0.065, color = CHECKPOINT_COLOR,
             fill = -1, lineStyle = "plain" } }
end

-- Spawn a checkpoint one grid square tall and select it, so it can be dragged
-- into place. The API cannot tell where the view or pointer is, so it goes at
-- the start of the selection's line, else of the line holding the most recent
-- stroke on this layer (layer strokes come in drawing order), else near the
-- top of the page. It is always kept right of the bookmark margin.
function add_checkpoint()
  local structure = app.getDocumentStructure()
  local r = page_ruling(structure.pages[structure.currentPage] or {})
  local h = SQUARE

  -- Non-empty strokes of the selection or current layer, with bboxes.
  local function drawn(kind)
    local ok, list = pcall(app.getStrokes, kind)
    local out = {}
    for _, s in ipairs(ok and type(list) == "table" and list or {}) do
      if s.x and #s.x > 0 then
        s.bbox = stroke_bbox(s)
        out[#out + 1] = s
      end
    end
    return out
  end

  local target = drawn("selection")
  if #target == 0 then
    local writing = {}
    for _, s in ipairs(drawn("layer")) do
      if not is_checkpoint(s) and s.bbox.right >= r.margin then writing[#writing + 1] = s end
    end
    local last = writing[#writing]
    target = last and band_entries(structure.currentPage, writing, r, { last })[1].strokes or {}
  end

  local x0, y0 = r.margin + h * 0.5, 2 * h
  if #target > 0 then
    local b = bounds(target)
    x0, y0 = math.max(b.left - h * (CHECKPOINT_ASPECT + 0.25), r.margin + 2), (b.top + b.bottom) / 2 - h / 2
  end

  local refs = app.addStrokes({ strokes = checkpoint_shape(x0, y0, h), allowUndoRedoAction = "grouped" })
  app.clearSelection()
  if refs and #refs > 0 then app.addToSelection(refs) end
  app.refreshPage()
end

-- Jump to the nearest page in `mode` direction (+1/-1) that has a bookmark.
-- Reads one page at a time, so it stops as soon as one is found.
function search_bookmark(mode)
  local structure = app.getDocumentStructure()
  local n = #structure.pages
  local page = structure.currentPage
  for _ = 1, n do
    page = (page - 1 + mode) % n + 1
    if #(load_entries({ page })) > 0 then
      app.setCurrentPage(page)
      app.scrollToPage(page)
      return
    end
  end
  app.openDialog("No bookmark found.", {"Ok"}, "")
end

-- Redraw an entry's strokes as vectors, scaled to fit the row.
-- shortcut: constant stroke width (pressure ignored) and no shape fill; draw
-- per-segment widths / fill if thumbnails look too thin or hollow.
local function draw_entry(cr, e, w, h, shade)
  cr:set_source_rgb(shade, shade, shade)
  cr:paint()
  local box = e.box
  local bw = math.max(box.right - box.left, 1)
  local bh = math.max(box.bottom - box.top, 1)
  local scale = math.min((w - 2 * ROW_PAD) / bw, (h - 2 * ROW_PAD) / bh, 1.5)
  cr:translate(ROW_PAD, (h - bh * scale) / 2)
  cr:scale(scale, scale)
  cr:translate(-box.left, -box.top)
  pcall(function() cr:set_line_cap("ROUND"); cr:set_line_join("ROUND") end)

  for _, s in ipairs(e.strokes) do
    local c = s.color or 0
    local alpha = s.tool == "highlighter" and 0.5 or 1
    cr:set_source_rgba(math.floor(c / 65536) % 256 / 255, math.floor(c / 256) % 256 / 255, c % 256 / 255, alpha)
    cr:set_line_width(math.max(s.width or 1, 0.8 / scale))
    cr:move_to(s.x[1], s.y[1])
    for i = 2, #s.x do cr:line_to(s.x[i], s.y[i]) end
    if #s.x == 1 then cr:line_to(s.x[1], s.y[1]) end -- dot
    cr:stroke()
  end
end

-- Refs of the current layer's strokes whose center lies in the entry's band,
-- read live so edits made while the list was open cannot leave stale refs
-- (a dangling ref would crash xournalpp).
local function live_entry_refs(e)
  local ok, list = pcall(app.getStrokes, "layer")
  local refs = {}
  for _, s in ipairs(ok and type(list) == "table" and list or {}) do
    if s.x and #s.x > 0 and s.tool ~= "eraser" then
      local box = stroke_bbox(s)
      local c = (box.top + box.bottom) / 2
      if c >= e.top and c < e.bottom then refs[#refs + 1] = s.ref end
    end
  end
  return refs
end

-- Scroll the entry into view, then select (highlight) its strokes.
-- Selecting does not scroll, so: scroll to the page top, then down by the
-- entry's offset. scrollToPos(x, y, false) is absolute from the document's
-- top-left (page 1), so the offset is a relative scroll in screen pixels.
-- shortcut: assumes getZoom() is pixels per pt; if jumps land a bit low/high, scale by the display DPI.
local function scroll_to_entry(e)
  pcall(app.scrollToPage, e.page)
  local ok, zoom = pcall(app.getZoom)
  if ok and type(zoom) == "number" then
    pcall(app.scrollToPos, 0, math.max(e.box.top - SQUARE, 0) * zoom, true)
  end
end

-- addToSelection only takes strokes of the *current* page and layer, and
-- scrolling can make another page current, so set page/layer right before
-- selecting, then verify; retry briefly, and report instead of failing silently.
local SELECT_TRIES, SELECT_RETRY_MS = 10, 30
function select_entry(lgi, e)
  scroll_to_entry(e)
  local tries = 0
  local function attempt()
    tries = tries + 1
    local ok, result = pcall(function()
      app.setCurrentPage(e.page)
      set_current_layer_compat(e.layer or 1)
      local refs = live_entry_refs(e)
      if #refs == 0 then return "gone" end
      app.clearSelection()
      app.addToSelection(refs)
      local okSel, sel = pcall(app.getStrokes, "selection")
      return okSel and type(sel) == "table" and #sel > 0 and "done" or "retry"
    end)
    if ok and result == "done" then return false end
    if ok and result == "gone" then
      app.openDialog("This item is no longer on page " .. e.page .. ".\nIt may have been erased or moved.", {"OK"}, "")
      return false
    end
    if tries < SELECT_TRIES then return true end
    app.openDialog("Could not select the item on page " .. e.page .. "."
      .. (ok and "" or "\n\n" .. tostring(result)), {"OK"}, "", true)
    return false
  end
  if attempt() then lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, SELECT_RETRY_MS, attempt) end
end

function view_drawn_bookmarks()
  local lgi = require_lgi()
  if not lgi then
    return app.openDialog("Lua lgi-module is required to view bookmarks.", {"OK"}, "")
  end
  local ok, err = pcall(view_drawn_bookmarks_impl, lgi)
  if not ok then
    app.openDialog("An error occurred while opening bookmarks.\n\n" .. tostring(err), {"OK"}, "", true)
  end
end

local function thumbnail(Gtk, e, height, shade)
  local area = Gtk.DrawingArea {}
  area:set_size_request(ROW_W, height)
  function area:on_draw(cr)
    draw_entry(cr, e, self:get_allocated_width(), self:get_allocated_height(), shade)
    return true
  end
  return area
end

-- A list whose rows remember the entry selected when they are clicked.
local function entry_list(Gtk)
  local list = Gtk.ListBox { selection_mode = "NONE" }
  return { widget = list, entries = {}, n = 0, add = function(self, row, e)
    self.widget:insert(row, -1)
    self.n = self.n + 1
    self.entries[self.n] = e
  end }
end

-- One row per entry: page number on a page's first row, grey divider under its
-- last row. prevPage is the page already labelled just above (a parent bookmark).
local function add_entry_rows(Gtk, list, entries, indent, prevPage)
  for i, e in ipairs(entries) do
    local above = prevPage
    if i > 1 then above = entries[i - 1].page end
    local firstOfPage = e.page ~= above
    local lastOfPage = i == #entries or entries[i + 1].page ~= e.page
    local label = Gtk.Label { label = firstOfPage and tostring(e.page) or "", width_chars = 4 }
    local row = Gtk.Box { orientation = "HORIZONTAL", spacing = 6, margin_start = indent,
                          label, thumbnail(Gtk, e, ROW_H, i % 2 == 0 and 0.93 or 1.0) }
    if lastOfPage then
      row = Gtk.Box { orientation = "VERTICAL", row, Gtk.Separator { orientation = "HORIZONTAL" } }
    end
    list:add(row, e)
  end
end

function view_drawn_bookmarks_impl(lgi)
  local Gtk = lgi.require("Gtk", "3.0")
  local bookmarks, checkpoints, structure = load_entries()
  if #bookmarks == 0 and #checkpoints == 0 then
    return app.openDialog("No bookmarks or checkpoints.\n\nDraw a mark inside the left page margin next to a heading, "
      .. "or draw in the checkpoint color (#33D17A) anywhere else.", {"OK"}, "")
  end

  local bookmarkList = entry_list(Gtk)
  add_entry_rows(Gtk, bookmarkList, bookmarks, 0)

  -- Checkpoints indented under their bookmark; the page number sits on the
  -- bookmark and repeats on a checkpoint only when the page changes.
  local checkpointList = entry_list(Gtk)
  for _, g in ipairs(group_checkpoints(bookmarks, checkpoints)) do
    local b = g.bookmark
    local header = b and Gtk.Box { orientation = "HORIZONTAL", spacing = 6,
                                   Gtk.Label { label = tostring(b.page), width_chars = 4 },
                                   thumbnail(Gtk, b, HEADER_H, 0.85) }
                   or Gtk.Label { label = "Before the first bookmark:", xalign = 0, margin = 6 }
    checkpointList:add(header, b)
    add_entry_rows(Gtk, checkpointList, g.items, CHECKPOINT_INDENT, b and b.page)
  end
  checkpointList.widget:set_placeholder(Gtk.Label { label = "No checkpoints.\nDraw in #33D17A outside the margin.", margin = 12 })

  local window
  -- Timers queued below may fire after the window is gone; touching destroyed
  -- widgets could crash xournalpp.
  local closed = false
  local function column(title, list)
    local scrolled = Gtk.ScrolledWindow { hscrollbar_policy = "NEVER", vexpand = true, list.widget }

    -- Press and drag (pen or mouse) to scroll: dragging up scrolls down. A
    -- press that moved past DRAG_THRESHOLD is a scroll, not a click. Lifting
    -- while still moving flicks: the list coasts and slows down.
    local function root_y(event) return last(event:get_root_coords()) end
    local function left_button(event) return last(event:get_button()) == 1 end
    local function time(event) return last(event:get_time()) end
    local startY, startValue, dragged
    local lastY, lastT, velocity, coast = 0, 0, 0, nil

    local function stop_coast()
      if coast then lgi.GLib.source_remove(coast) coast = nil end
    end
    local function start_coast()
      coast = lgi.GLib.timeout_add(lgi.GLib.PRIORITY_DEFAULT, 16, function()
        if closed then coast = nil return false end
        local adj = scrolled:get_vadjustment()
        local before = adj:get_value()
        adj:set_value(before + velocity * 16)
        velocity = velocity * COAST_FRICTION
        if math.abs(velocity) < COAST_STOP or adj:get_value() == before then coast = nil return false end
        return true
      end)
    end

    list.widget:add_events(lgi.Gdk.EventMask.BUTTON_MOTION_MASK)
    function list.widget.on_button_press_event(_, event)
      local stopsFastCoast = coast ~= nil and math.abs(velocity) > TAP_STOP_SPEED
      stop_coast()
      if left_button(event) then
        startY, startValue, dragged = root_y(event), scrolled:get_vadjustment():get_value(), stopsFastCoast
        lastY, lastT, velocity = startY, time(event), 0
      end
      return false
    end
    function list.widget.on_motion_notify_event(_, event)
      if not startY then return false end
      local y, t = root_y(event), time(event)
      if math.abs(startY - y) > DRAG_THRESHOLD then dragged = true end
      if dragged then scrolled:get_vadjustment():set_value(startValue + startY - y) end
      if t > lastT then velocity = 0.8 * (lastY - y) / (t - lastT) + 0.2 * velocity end
      lastY, lastT = y, t
      return dragged
    end
    function list.widget.on_button_release_event(_, event)
      if not left_button(event) then return false end
      startY = nil
      if dragged and time(event) - lastT < FLING_MAX_PAUSE and math.abs(velocity) > MIN_FLING then start_coast() end
      return false
    end

    function list.widget.on_row_activated(_, row)
      if dragged then dragged = false return end
      local e = list.entries[row:get_index() + 1]
      if not e then return end
      window:destroy()
      select_entry(lgi, e)
    end
    return Gtk.Box { orientation = "VERTICAL", spacing = 4,
                     Gtk.Label { label = title, xalign = 0, margin_start = 6 }, scrolled }, scrolled
  end
  local bookmarkColumn, bookmarkScroll = column("Bookmarks", bookmarkList)
  local checkpointColumn, checkpointScroll = column("Checkpoints", checkpointList)

  window = Gtk.Window {
    title = "Xournalpp - Drawn Bookmarks",
    default_width = 2 * (ROW_W + 80), default_height = 480,
    type_hint = "DIALOG",
    Gtk.Box { orientation = "HORIZONTAL", spacing = 8, homogeneous = true, bookmarkColumn, checkpointColumn },
  }

  function window:on_destroy() closed = true end

  function window:on_key_press_event(event)
    if last(event:get_keyval()) == lgi.Gdk.KEY_Escape then window:destroy() return true end
    return false
  end

  local mx, my = get_mouse_position(lgi)
  window:show_all()
  if mx and my then
    window:move(math.floor(mx - window:get_allocated_width() / 2), math.floor(my - window:get_allocated_height() / 2))
  end

  -- Start both lists near the current page.
  local current = structure.currentPage or 1
  local function scroll_to_current(list, scrolled)
    for i = 1, list.n do
      local e = list.entries[i]
      if e and e.page >= current then
        local row = list.widget:get_row_at_index(i - 1)
        lgi.GLib.idle_add(lgi.GLib.PRIORITY_DEFAULT_IDLE, function()
          if closed then return false end
          scrolled:get_vadjustment():set_value(row:get_allocation().y)
          return false
        end)
        return
      end
    end
  end
  scroll_to_current(bookmarkList, bookmarkScroll)
  scroll_to_current(checkpointList, checkpointScroll)
end
