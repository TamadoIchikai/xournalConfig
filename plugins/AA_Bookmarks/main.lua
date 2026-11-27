-- Drawn bookmarks, modelled on Stylus Labs Write: a stroke drawn entirely
-- inside the page's left margin (about 2 grid squares) marks a bookmark; the
-- entry is every stroke whose center lies on the same ruled line (or a 40pt
-- band on unruled pages). Nothing is stored and nothing is saved: entries are
-- rebuilt from the live, in-memory strokes every time.
--
-- Legacy text bookmarks ("* Title", "-> Sub", "--> Subsub") are converted to
-- strokes (a margin dash + outlined text) the first time a file is scanned.

local SQUARE = 14.17       -- xournalpp default graph square (5mm)
local MARGIN_SQUARES = 2   -- activation zone width, in squares
local UNRULED_BAND = 40
local ROW_W, ROW_H, ROW_PAD = 400, 56, 4 -- fits the 477px Hyprland float rule with the page label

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

-- strokes: list with .page/.x/.y/.width; pages: structure.pages.
-- Returns entries { page, layer, top, bottom, left, right, boxTop, boxBottom,
-- strokes } sorted by page then position; layer is the first anchor's layer.
function find_stroke_bookmarks(strokes, pages)
  local byPage = {}
  for _, s in ipairs(strokes) do
    if s.page and s.tool ~= "eraser" and s.x and #s.x > 0 then
      s.bbox = stroke_bbox(s)
      byPage[s.page] = byPage[s.page] or {}
      table.insert(byPage[s.page], s)
    end
  end

  local entries = {}
  for p, list in pairs(byPage) do
    local r = page_ruling(pages[p] or {})
    local anchors = {}
    for _, s in ipairs(list) do
      if s.bbox.right < r.margin then anchors[#anchors + 1] = s end
    end
    table.sort(anchors, function(a, b) return center_y(a) < center_y(b) end)

    local pageEntries, cur = {}, nil
    for _, a in ipairs(anchors) do
      local c = center_y(a)
      if not (cur and c >= cur.top and c < cur.bottom) then
        local top, bottom = band_for(r, c)
        if cur and top < cur.bottom then top = cur.bottom end -- no overlapping unruled bands
        cur = { page = p, layer = a.layer, top = top, bottom = bottom, strokes = {} }
        pageEntries[#pageEntries + 1] = cur
      end
    end

    for _, e in ipairs(pageEntries) do
      e.left, e.right, e.boxTop, e.boxBottom = math.huge, -math.huge, math.huge, -math.huge
      for _, s in ipairs(list) do
        local c = center_y(s)
        if c >= e.top and c < e.bottom then
          table.insert(e.strokes, s)
          e.left = math.min(e.left, s.bbox.left)
          e.right = math.max(e.right, s.bbox.right)
          e.boxTop = math.min(e.boxTop, s.bbox.top)
          e.boxBottom = math.max(e.boxBottom, s.bbox.bottom)
        end
      end
      entries[#entries + 1] = e
    end
  end

  table.sort(entries, function(a, b)
    if a.page ~= b.page then return a.page < b.page end
    return a.top < b.top
  end)
  return entries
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
      local size = font.size or 12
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

local function load_bookmarks(pages)
  local structure = app.getDocumentStructure()
  if not structure or not structure.pages or #structure.pages == 0 then return {}, structure end
  convert_text_bookmarks_once(structure)
  return find_stroke_bookmarks(read_strokes(structure, pages or all_pages(structure)), structure.pages), structure
end

-- ===== UI =====

function initUi()
  app.registerUi({menu="Previous Bookmark", toolbarId="CUSTOM_PREVIOUS_BOOKMARK", callback="search_bookmark", mode=-1, iconName="go-previous"})
  app.registerUi({menu="Next Bookmark", toolbarId="CUSTOM_NEXT_BOOKMARK", callback="search_bookmark", mode=1, iconName="go-next"})
  app.registerUi({menu="View Bookmarks", toolbarId="CUSTOM_VIEW_DRAWN_BOOKMARKS", callback="view_drawn_bookmarks", iconName="user-bookmarks-symbolic", ["accelerator"]="<Shift>B"})
end

-- Jump to the nearest page in `mode` direction (+1/-1) that has a bookmark.
-- Reads one page at a time, so it stops as soon as one is found.
function search_bookmark(mode)
  local structure = app.getDocumentStructure()
  local n = #structure.pages
  local page = structure.currentPage
  for _ = 1, n do
    page = (page - 1 + mode) % n + 1
    if #load_bookmarks({ page }) > 0 then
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
  local bw = math.max(e.right - e.left, 1)
  local bh = math.max(e.boxBottom - e.boxTop, 1)
  local scale = math.min((w - 2 * ROW_PAD) / bw, (h - 2 * ROW_PAD) / bh, 1.5)
  cr:translate(ROW_PAD, (h - bh * scale) / 2)
  cr:scale(scale, scale)
  cr:translate(-e.left, -e.boxTop)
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

-- Jump by selecting the bookmark's strokes on its anchor layer: xournalpp
-- scrolls to a selection and highlights it.
function select_entry(e)
  app.setCurrentPage(e.page)
  app.scrollToPage(e.page)
  set_current_layer_compat(e.layer or 1)
  -- Only select refs that still exist (the list may be stale): a dangling ref would crash xournalpp.
  local live = {}
  local ok, list = pcall(app.getStrokes, "layer")
  for _, s in ipairs(ok and list or {}) do live[s.ref] = true end
  local refs = {}
  for _, s in ipairs(e.strokes) do
    if s.layer == e.layer and live[s.ref] then refs[#refs + 1] = s.ref end
  end
  app.clearSelection()
  if #refs > 0 then app.addToSelection(refs) end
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

function view_drawn_bookmarks_impl(lgi)
  local Gtk = lgi.require("Gtk", "3.0")
  local entries, structure = load_bookmarks()
  if #entries == 0 then
    return app.openDialog("No bookmarks.\n\nDraw a mark inside the left page margin next to a heading.", {"OK"}, "")
  end

  local list = Gtk.ListBox { selection_mode = "NONE" }
  local current = structure.currentPage or 1
  local scrollTo = nil
  for i, e in ipairs(entries) do
    local area = Gtk.DrawingArea {}
    area:set_size_request(ROW_W, ROW_H)
    local shade = i % 2 == 0 and 0.93 or 1.0
    function area:on_draw(cr)
      draw_entry(cr, e, self:get_allocated_width(), self:get_allocated_height(), shade)
      return true
    end
    -- Page number only on a page's first row; grey divider under its last row.
    local firstOfPage = i == 1 or entries[i - 1].page ~= e.page
    local lastOfPage = i == #entries or entries[i + 1].page ~= e.page
    local label = Gtk.Label { label = firstOfPage and tostring(e.page) or "", width_chars = 4 }
    local row = Gtk.Box { orientation = "HORIZONTAL", spacing = 6, label, area }
    if lastOfPage then
      row = Gtk.Box { orientation = "VERTICAL", row, Gtk.Separator { orientation = "HORIZONTAL" } }
    end
    list:insert(row, -1)
    if not scrollTo and e.page >= current then scrollTo = i end
  end

  local scrolled = Gtk.ScrolledWindow { hscrollbar_policy = "NEVER", list }
  local window = Gtk.Window {
    title = "Xournalpp - Drawn Bookmarks",
    default_width = ROW_W + 70, default_height = 480,
    type_hint = "DIALOG",
    scrolled,
  }

  function list:on_row_activated(row)
    local e = entries[row:get_index() + 1]
    if not e then return end
    window:destroy()
    select_entry(e)
  end

  function window:on_key_press_event(event)
    if event.keyval == lgi.Gdk.KEY_Escape then window:destroy() return true end
    return false
  end

  local mx, my = get_mouse_position(lgi)
  window:show_all()
  if mx and my then
    window:move(math.floor(mx - window:get_allocated_width() / 2), math.floor(my - window:get_allocated_height() / 2))
  end
  -- Start the list near the current page.
  local row = scrollTo and list:get_row_at_index(scrollTo - 1)
  if row then
    lgi.GLib.idle_add(lgi.GLib.PRIORITY_DEFAULT_IDLE, function()
      scrolled:get_vadjustment():set_value(row:get_allocation().y)
      return false
    end)
  end
end
