local storefront_utils = {}

function storefront_utils.softWrapLongTokens(text, max_len)
    max_len = tonumber(max_len) or 60
    if not text or text == "" then
        return ""
    end
    text = tostring(text)
    return text:gsub("(%S+)", function(token)
        if #token <= max_len then
            return token
        end
        if token:match("[\128-\255]") then
            return token
        end
        local parts = {}
        local i = 1
        while i <= #token do
            parts[#parts + 1] = token:sub(i, i + max_len - 1)
            i = i + max_len
        end
        return table.concat(parts, "\n")
    end)
end

function storefront_utils.normalizeMetaPath(path)
    if not path or path == "" then
        return nil
    end
    local normalized = path:gsub("^/+", "")
    if normalized == "_meta.lua" then
        return normalized
    end
    if normalized:match("/_meta%.lua$") then
        return normalized
    end
    if not normalized:match("%.koplugin$") then
        normalized = normalized .. ".koplugin"
    end
    return normalized .. "/_meta.lua"
end

function storefront_utils.sanitizeMetaPath(path, fallback)
    if path and path ~= "" then
        local normalized = storefront_utils.normalizeMetaPath(path)
        if normalized then
            return normalized
        end
    end
    if fallback and fallback ~= "" then
        return storefront_utils.normalizeMetaPath(fallback)
    end
end

function storefront_utils.firstNonEmpty(...)
    for i = 1, select("#", ...) do
        local value = select(i, ...)
        if value ~= nil then
            if type(value) == "string" then
                if value ~= "" then
                    return value
                end
            else
                return value
            end
        end
    end
end

local function parseVersionDescriptor(v_str)
    if not v_str then
        return { nums = {}, pre = nil }
    end
    v_str = tostring(v_str):match("^%s*(.-)%s*$"):lower()
    v_str = v_str
        :gsub("^release[-_]?", "")
        :gsub("^version[-_]?", "")
        :gsub("^plugin[-_]?", "")
        :gsub("^koreader[-_/]", "")
        :gsub("^koplugin[-_/]", "")
        :gsub("^v%-?", "")
    local main_str, pre_str = v_str:match("^([%d%.]+)%-?(.*)$")
    local nums = {}
    if main_str and main_str ~= "" then
        for part in main_str:gmatch("%d+") do
            table.insert(nums, tonumber(part) or 0)
        end
    end

    local pre_info = nil
    if main_str and pre_str and pre_str ~= "" then
        -- The number may follow a separator: "beta2", "beta.2" and "beta-2" are the same.
        local pre_type, pre_num = pre_str:match("^([a-zA-Z]+)[%.%-_]?(%d*)$")
        if not pre_type then
            pre_type = pre_str
            pre_num = "0"
        end
        local ranks = {
            dev = 1,
            alpha = 2,
            beta = 3,
            preview = 4,
            rc = 5,
        }
        pre_info = {
            type_rank = ranks[pre_type:lower()] or 0,
            type_name = pre_type:lower(),
            num = tonumber(pre_num) or 0,
        }
    end

    return {
        nums = nums,
        pre = pre_info,
    }
end

storefront_utils.parseVersionDescriptor = parseVersionDescriptor

function storefront_utils.isValidVersion(v_str)
    if not v_str or v_str == "" then
        return false
    end
    local d = parseVersionDescriptor(v_str)
    return #d.nums > 0
end

--- Checks whether a GitHub release attaches at least one `.zip` asset whose
-- filename contains `"koplugin"` (case-insensitive).
---@param release table|nil GitHub release object
---@return boolean
function storefront_utils.hasKopluginZipAsset(release)
    if type(release) ~= "table" or type(release.assets) ~= "table" then
        return false
    end
    for _, asset in ipairs(release.assets) do
        local name = type(asset) == "table" and asset.name
        if type(name) == "string" then
            local lower = name:lower()
            if lower:match("%.zip$") and lower:find("koplugin", 1, true) then
                return true
            end
        end
    end
    return false
end

--- Returns true if a single non-draft release appears to be a KOReader plugin release
-- (either it attaches a `*koplugin*.zip` asset or has a valid version tag).
---@param release table|nil GitHub release object
---@return boolean
function storefront_utils.isPluginRelease(release)
    if type(release) ~= "table" or release.draft == true then
        return false
    end
    if storefront_utils.hasKopluginZipAsset(release) then
        return true
    end
    local tag = release.tag_name or release.name
    return storefront_utils.isValidVersion(tag)
end

--- Filters a list of GitHub releases to those belonging to the KOReader plugin:
-- 1. Excludes drafts.
-- 2. If any non-draft release has a `*koplugin*.zip` asset, keeps only those releases.
-- 3. Otherwise, keeps releases with valid KOReader version tags.
-- 4. Falls back to all non-draft releases if none match (e.g. repos with only scoped tags).
---@param releases table|nil Array of GitHub release objects
---@return table Filtered array of non-draft releases
function storefront_utils.filterPluginReleases(releases)
    if type(releases) ~= "table" then
        return {}
    end
    local non_draft = {}
    local asset_matched = {}
    local tag_matched = {}
    for _, rel in ipairs(releases) do
        if type(rel) == "table" and rel.draft ~= true then
            table.insert(non_draft, rel)
            if storefront_utils.hasKopluginZipAsset(rel) then
                table.insert(asset_matched, rel)
            end
            local tag = rel.tag_name or rel.name
            if storefront_utils.isValidVersion(tag) then
                table.insert(tag_matched, rel)
            end
        end
    end
    if #asset_matched > 0 then
        return asset_matched
    end
    if #tag_matched > 0 then
        return tag_matched
    end
    return non_draft
end

--- Compares two git commit/blob SHAs to determine if they refer to different commits.
-- Handles short SHAs (7+ hex chars), case insensitivity, and surrounding whitespace.
-- If either SHA is missing or empty, returns false (cannot determine difference).
function storefront_utils.isShaDifferent(sha1, sha2)
    if not sha1 or not sha2 then
        return false
    end
    local s1 = tostring(sha1):lower():match("^%s*(%x+)%s*$")
    local s2 = tostring(sha2):lower():match("^%s*(%x+)%s*$")
    if not s1 or not s2 or s1 == "" or s2 == "" then
        return false
    end
    if #s1 >= 7 and #s2 >= 7 then
        local cmp_len = math.min(#s1, #s2)
        return s1:sub(1, cmp_len) ~= s2:sub(1, cmp_len)
    end
    return s1 ~= s2
end

function storefront_utils.isVersionNewer(v1_str, v2_str)
    if not v1_str or not v2_str then
        return false
    end
    v1_str = tostring(v1_str)
    v2_str = tostring(v2_str)
    if v1_str == v2_str then
        return false
    end

    local d1 = parseVersionDescriptor(v1_str)
    local d2 = parseVersionDescriptor(v2_str)

    if #d1.nums == 0 or #d2.nums == 0 then
        return false
    end

    local max_len = math.max(#d1.nums, #d2.nums)
    for i = 1, max_len do
        local a = d1.nums[i] or 0
        local b = d2.nums[i] or 0
        if a > b then
            return true
        end
        if a < b then
            return false
        end
    end

    if not d1.pre and d2.pre then
        return true
    end
    if d1.pre and not d2.pre then
        return false
    end

    if d1.pre and d2.pre then
        if d1.pre.type_rank ~= d2.pre.type_rank then
            return d1.pre.type_rank > d2.pre.type_rank
        end
        if d1.pre.type_name ~= d2.pre.type_name then
            return d1.pre.type_name > d2.pre.type_name
        end
        if d1.pre.num ~= d2.pre.num then
            return d1.pre.num > d2.pre.num
        end
    end

    return false
end

function storefront_utils.normalizeDescription(value)
    if type(value) ~= "string" then
        return ""
    end
    if value:match("^function:%s*0x%x+$") then
        return ""
    end
    return value
end

function storefront_utils.parseGitHubTimestamp(value)
    if type(value) ~= "string" then
        return 0
    end
    local year, month, day, hour, min, sec = value:match("^(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)")
    if not year then
        return 0
    end
    return os.time({
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = tonumber(hour),
        min = tonumber(min),
        sec = tonumber(sec),
    }) or 0
end

function storefront_utils.repoStarsValue(repo)
    if type(repo) ~= "table" then return 0 end
    local s = tonumber(repo.stars)
    if s and s > 0 then return s end
    if repo.data then
        s = tonumber(repo.data.stargazers_count) or tonumber(repo.data.stars)
        if s and s > 0 then return s end
    end
    return s or 0
end

function storefront_utils.repoIsFork(repo)
    if type(repo) ~= "table" then return false end
    if repo.fork ~= nil then return repo.fork == true end
    if repo.data and repo.data.fork ~= nil then return repo.data.fork == true end
    return false
end

function storefront_utils.getMappedScreensaverCategories(cat_input)
    if not cat_input then
        return { "Art" }
    end

    local raw_list = {}
    if type(cat_input) == "table" then
        for _, v in ipairs(cat_input) do
            if type(v) == "string" and v ~= "" then
                table.insert(raw_list, v)
            end
        end
        if #raw_list == 0 then
            for _, v in pairs(cat_input) do
                if type(v) == "string" and v ~= "" then
                    table.insert(raw_list, v)
                end
            end
        end
    elseif type(cat_input) == "string" then
        if cat_input == "" then return { "Art" } end
        for part in string.gmatch(cat_input, "[^,]+") do
            table.insert(raw_list, part)
        end
    end

    if #raw_list == 0 then
        return { "Art" }
    end

    local result = {}
    local seen = {}
    for _, part in ipairs(raw_list) do
        local c = part:match("^%s*(.-)%s*$"):lower()
        local mapped
        if c:find("transparent") or c:find("overlay") then
            mapped = "Transparent"
        elseif c:find("space") or c:find("astronomy") or c:find("sci") then
            mapped = "Sci-Fi"
        elseif c:find("nature") or c:find("landscape") then
            mapped = "Nature"
        elseif c:find("pop") or c:find("culture") then
            mapped = "Pop Culture"
        elseif c:find("cozy") or c:find("minimal") then
            mapped = "Minimalist"
        elseif c:find("abstract") or c:find("dark") then
            mapped = "Abstract"
        elseif c:find("anime") then
            mapped = "Anime"
        elseif c:find("architect") or c:find("miniature") then
            mapped = "Architecture"
        elseif c:find("fantasy") then
            mapped = "Fantasy"
        elseif c:find("quote") then
            mapped = "Quotes"
        elseif c:find("art") or c:find("ceramic") or c:find("drawing") or c:find("paint")
            or c:find("print") or c:find("sculpture") or c:find("installation") or c:find("funerary") then
            mapped = "Art"
        else
            local clean = part:match("^%s*(.-)%s*$")
            if clean ~= "" then
                mapped = clean:sub(1,1):upper() .. clean:sub(2):lower()
            else
                mapped = "Art"
            end
        end
        if mapped and not seen[mapped:lower()] then
            seen[mapped:lower()] = true
            table.insert(result, mapped)
        end
    end
    if #result == 0 then table.insert(result, "Art") end
    return result
end

--- Safely retrieves a valid font face object with progressive fallback
-- to standard KOReader UI tokens ("cfont", "tfont", "smallinfofont", "infofont").
function storefront_utils.getFace(face_name, size)
    local Font = require("ui/font")
    local ok, face
    if face_name then
        ok, face = pcall(Font.getFace, Font, face_name, size)
        if ok and face then return face end
    end
    local fallbacks = { "cfont", "tfont", "smallinfofont", "infofont" }
    for _, fb in ipairs(fallbacks) do
        if fb ~= face_name then
            ok, face = pcall(Font.getFace, Font, fb, size)
            if ok and face then return face end
        end
    end
    ok, face = pcall(Font.getFace, Font, "cfont")
    if ok and face then return face end
    return nil
end

--- Returns title/serif face if available, otherwise cleanly falls back to cfont
function storefront_utils.getTitleFace(size)
    return storefront_utils.getFace("NotoSerif-Regular.ttf", size)
end

function storefront_utils.calcDynamicFontSize(text, max_width, face_name, max_font_size, min_font_size, bold)
    if not text or text == "" or not max_width or max_width <= 0 then
        return max_font_size or 22
    end
    face_name = face_name or "NotoSerif-Regular.ttf"
    max_font_size = max_font_size or 22
    min_font_size = min_font_size or 11
    if bold == nil then bold = true end

    local TextWidget = require("ui/widget/textwidget")

    for sz = max_font_size, min_font_size, -1 do
        local face = storefront_utils.getFace(face_name, sz)
        if not face then
            return min_font_size
        end
        local tw = TextWidget:new{ text = text, face = face, bold = bold }
        if tw:getSize().w <= max_width then
            return sz
        end
    end
    return min_font_size
end

function storefront_utils.calcGroupFontSize(
    texts, total_avail_width, gap, face_name, padding_per_item, max_font_size, min_font_size
)
    face_name = face_name or "cfont"
    local Device = require("device")
    local TextWidget = require("ui/widget/textwidget")
    local sc = function(val)
        return (Device and Device.screen and Device.screen.scaleBySize and Device.screen:scaleBySize(val)) or val
    end
    padding_per_item = padding_per_item or sc(16)
    max_font_size = max_font_size or 18
    min_font_size = min_font_size or 10
    local num = #texts
    if num == 0 then return max_font_size end
    local gaps_total = gap * math.max(0, num - 1)
    for sz = max_font_size, min_font_size, -1 do
        local face = storefront_utils.getFace(face_name, sz)
        local total_w = gaps_total
        for _, text in ipairs(texts) do
            if face then
                local tw = TextWidget:new{ text = text, face = face, bold = true }
                local tw_sz = tw.getSize and tw:getSize()
                local tw_w = (tw_sz and tw_sz.w) or (#text * 8)
                total_w = total_w + tw_w + padding_per_item
            else
                total_w = total_w + (#text * 8) + padding_per_item
            end
        end
        if total_w <= total_avail_width then
            return sz
        end
    end
    return min_font_size
end

function storefront_utils.calcProportionalBtnWidths(button_texts, total_avail_width, gap, font_size, face_name)
    local num_btns = #button_texts
    if num_btns == 0 then return {} end
    if num_btns == 1 then return { total_avail_width } end

    local Device = require("device")
    local TextWidget = require("ui/widget/textwidget")
    local sc = function(val)
        return (Device and Device.screen and Device.screen.scaleBySize and Device.screen:scaleBySize(val)) or val
    end

    font_size = font_size or 18
    face_name = face_name or "cfont"
    local usable_width = total_avail_width - gap * (num_btns - 1)

    local ideal_widths = {}
    local total_ideal = 0
    local padding_per_btn = sc(16)
    local face = storefront_utils.getFace(face_name, font_size)

    for i, text in ipairs(button_texts) do
        local ideal = (#text * 8) + padding_per_btn
        if face then
            local tw = TextWidget:new{ text = text, face = face, bold = true }
            local sz = tw.getSize and tw:getSize()
            local tw_w = (sz and sz.w) or (#text * 8)
            ideal = tw_w + padding_per_btn
        end
        ideal_widths[i] = ideal
        total_ideal = total_ideal + ideal
    end

    local widths = {}
    local sum = 0
    for i = 1, num_btns do
        if i == num_btns then
            widths[i] = usable_width - sum
        else
            local w = math.floor(usable_width * (ideal_widths[i] / total_ideal))
            widths[i] = w
            sum = sum + w
        end
    end

    return widths
end

function storefront_utils.createButton(opts)
    opts = opts or {}
    local storefront_theme = require("storefront_theme")
    local Device = require("device")
    local Blitbuffer = require("ffi/blitbuffer")
    local Button = require("ui/widget/button")
    local TextWidget = require("ui/widget/textwidget")
    local sc = function(val)
        return (Device and Device.screen and Device.screen.scaleBySize and Device.screen:scaleBySize(val)) or val
    end

    local btn_w = opts.width
    local btn_h = opts.height or sc(38)
    -- Use truthiness (not `~= nil`) before comparing against Blitbuffer cdata colors,
    -- because LuaJIT invokes Blitbuffer's __eq metamethod on nil/cdata comparisons.
    local is_primary = (opts.primary == true)
        or (opts.background and Blitbuffer.COLOR_BLACK and opts.background == Blitbuffer.COLOR_BLACK)
        or false
    local border_size = opts.bordersize or (storefront_theme.border_btn or sc(1))
    local border_color = opts.color or Blitbuffer.COLOR_BLACK
    local radius = opts.radius or (storefront_theme.radius_btn or sc(4))

    local face_name = opts.face_name or "cfont"
    local initial_font_size = opts.text_font_size or 18
    local chosen_font_size = initial_font_size

    local pad_h = opts.padding_h or opts.padding
    local pad_v = opts.padding_v or opts.padding
    if not pad_h and not pad_v and not btn_w then
        pad_h = sc(12)
        pad_v = sc(6)
    end

    local min_font_size = opts.min_font_size or 9
    if btn_w and opts.text and opts.text ~= "" then
        local max_text_w = math.max(10, btn_w - (pad_h and (2 * pad_h) or sc(16)))
        for sz = initial_font_size, min_font_size, -1 do
            local test_face = storefront_utils.getFace(face_name, sz)
            if test_face then
                local tw = TextWidget:new{
                    text = opts.text,
                    face = test_face,
                    bold = (opts.bold ~= false),
                }
                local tw_sz = tw.getSize and tw:getSize()
                local tw_w = (tw_sz and tw_sz.w) or (#opts.text * 8)
                if tw_w <= max_text_w then
                    chosen_font_size = sz
                    break
                end
            end
            chosen_font_size = sz
        end
    end

    local btn_opts = {
        text = opts.text or "",
        text_font_size = chosen_font_size,
        text_font_bold = (opts.bold ~= false),
        bordersize = border_size,
        border_color = border_color,
        padding = opts.padding or (btn_w and 0 or nil),
        padding_h = pad_h,
        padding_v = pad_v,
        radius = radius,
        width = btn_w,
        height = btn_h,
        preselect = (opts.preselect ~= nil) and opts.preselect or is_primary,
        allow_flash = (opts.allow_flash == true),
        show_parent = opts.show_parent,
        callback = opts.callback,
    }

    if is_primary then
        btn_opts.background = nil
        btn_opts.text_font_color = nil
    else
        btn_opts.background = nil
        btn_opts.text_font_color = opts.text_font_color or Blitbuffer.COLOR_BLACK
    end

    local btn = Button:new(btn_opts)
    if is_primary and btn.frame then
        btn.frame.invert = true
    end

    return btn
end

--- Storefront's styled dialog (see rules/style_guide.md).
---@param opts table
---  title, text, ok_text, cancel_text, ok_callback, cancel_callback
---  divider: draw a line under the title
---  text_alignment: "center" (default) or "left", for several paragraphs
---  single_button: only show the Cancel button, for plain notices
---  extra_button: { text, callback } on its own row; leaves the dialog open
---  modal: keep the dialog above windows opened later
function storefront_utils.showConfirmDialog(opts)
    opts = opts or {}
    local storefront_theme = require("storefront_theme")
    local Device = require("device")
    local Geom = require("ui/geometry")
    local Blitbuffer = require("ffi/blitbuffer")
    local UIManager = require("ui/uimanager")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local Localization = require("localization_storefront")
    local _ = function(key, ...) return Localization:t(key, ...) end

    local sc = function(val)
        return (Device and Device.screen and Device.screen.scaleBySize and Device.screen:scaleBySize(val)) or val
    end

    local sw = Device.screen:getWidth()
    local sh = Device.screen:getHeight()
    local card_padding = sc(14)
    local card_border = storefront_theme.border_window or sc(2)
    local dialog_w = math.min(sw - sc(20), sc(380))
    local inner_w = dialog_w - (card_padding * 2) - (card_border * 2)

    local ui_font_size = storefront_theme.face_label_size or 18
    local title_font_size = storefront_theme.title_font_size or 22

    local overlay

    local title_text = opts.title or _("Confirm")
    local dynamic_title_size = storefront_utils.calcDynamicFontSize(
        title_text, inner_w, "NotoSerif-Regular.ttf", title_font_size, 12, true
    )
    local title_label = TextBoxWidget:new{
        text = title_text,
        face = storefront_utils.getTitleFace(dynamic_title_size),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
        width = inner_w,
        alignment = "center",
    }

    local content_items = { title_label }
    if opts.divider then
        local LineWidget = require("ui/widget/linewidget")
        table.insert(content_items, VerticalSpan:new{ width = sc(10) })
        table.insert(content_items, LineWidget:new{
            dimen = Geom:new{ w = inner_w, h = storefront_theme.border_line_h or sc(1) },
            background = Blitbuffer.COLOR_BLACK,
        })
    end

    if opts.text and opts.text ~= "" then
        local body_widget = TextBoxWidget:new{
            text = opts.text,
            face = storefront_utils.getFace("cfont", ui_font_size),
            fgcolor = Blitbuffer.COLOR_BLACK,
            width = inner_w,
            alignment = opts.text_alignment or "center",
        }
        table.insert(content_items, VerticalSpan:new{ width = sc(12) })
        table.insert(content_items, body_widget)
    end

    local btn_gap = sc(12)
    local cancel_text = opts.cancel_text or _("Cancel")
    local ok_text = opts.ok_text or _("OK")
    local btn_font_size = storefront_utils.calcGroupFontSize(
        { cancel_text, ok_text }, inner_w, btn_gap, "cfont", sc(16), 18, 10
    )
    local btn_widths = storefront_utils.calcProportionalBtnWidths(
        { cancel_text, ok_text }, inner_w, btn_gap, btn_font_size, "cfont"
    )

    local FocusManager = require("ui/widget/focusmanager")

    local cancel_btn = storefront_utils.createButton{
        text = cancel_text,
        text_font_size = btn_font_size,
        bold = true,
        bordersize = storefront_theme.border_btn or sc(1),
        radius = storefront_theme.radius_btn or sc(4),
        width = opts.single_button and inner_w or btn_widths[1],
        height = sc(38),
        background = Blitbuffer.COLOR_WHITE,
        text_font_color = Blitbuffer.COLOR_BLACK,
        callback = function()
            if overlay then UIManager:close(overlay, "ui") end
            if opts.cancel_callback then opts.cancel_callback() end
        end,
    }

    local ok_btn = storefront_utils.createButton{
        text = ok_text,
        text_font_size = btn_font_size,
        bold = true,
        bordersize = storefront_theme.border_btn or sc(1),
        radius = storefront_theme.radius_btn or sc(4),
        width = btn_widths[2],
        height = sc(38),
        background = Blitbuffer.COLOR_BLACK,
        text_font_color = Blitbuffer.COLOR_WHITE,
        callback = function()
            if overlay then UIManager:close(overlay, "ui") end
            if opts.ok_callback then opts.ok_callback() end
        end,
    }

    local layout = {}
    table.insert(content_items, VerticalSpan:new{ width = sc(16) })

    local extra_btn
    if opts.extra_button then
        extra_btn = storefront_utils.createButton{
            text = opts.extra_button.text,
            text_font_size = btn_font_size,
            bold = true,
            bordersize = storefront_theme.border_btn or sc(1),
            radius = storefront_theme.radius_btn or sc(4),
            width = inner_w,
            height = sc(38),
            background = Blitbuffer.COLOR_WHITE,
            text_font_color = Blitbuffer.COLOR_BLACK,
            callback = opts.extra_button.callback,
        }
        table.insert(content_items, extra_btn)
        table.insert(content_items, VerticalSpan:new{ width = sc(8) })
        table.insert(layout, { extra_btn })
    end

    if opts.single_button then
        table.insert(content_items, cancel_btn)
        table.insert(layout, { cancel_btn })
    else
        table.insert(content_items, HorizontalGroup:new{
            cancel_btn,
            HorizontalSpan:new{ width = btn_gap },
            ok_btn,
        })
        table.insert(layout, { cancel_btn, ok_btn })
    end

    local content_vg = VerticalGroup:new{
        align = "center",
        unpack(content_items)
    }

    local card = FrameContainer:new{
        bordersize = card_border,
        radius = storefront_theme.radius_window or 0,
        color = Blitbuffer.COLOR_BLACK,
        padding = card_padding,
        background = storefront_theme.color_bg or Blitbuffer.COLOR_WHITE,
        content_vg,
    }

    local Input = Device and Device.input
    local key_events = {
        Close = { { "Back" }, { "Escape" } }
    }
    if Input and Input.group and Input.group.Back then
        table.insert(key_events.Close, { Input.group.Back })
    end

    overlay = FocusManager:new{
        align = "center",
        vertical_align = "center",
        dimen = Geom:new{ w = sw, h = sh },
        layout = layout,
        selected = { x = opts.single_button and 1 or 2, y = #layout },
        modal = opts.modal,
        card,
    }
    -- Has to be set afterwards: FocusManager replaces key_events passed to new().
    overlay.key_events = overlay.key_events or {}
    overlay.key_events.Close = key_events.Close

    cancel_btn.show_parent = overlay
    ok_btn.show_parent = overlay
    if extra_btn then extra_btn.show_parent = overlay end

    overlay.onClose = function()
        UIManager:close(overlay, "ui")
        if opts.cancel_callback then opts.cancel_callback() end
        return true
    end

    UIManager:show(overlay, "ui")
    return overlay
end

function storefront_utils.getMemoryInfo(meminfo_path)
    local path = meminfo_path or "/proc/meminfo"
    local f = io.open(path, "r")
    if not f then return nil end
    local info = {}
    for line in f:lines() do
        local key, val = line:match("^(%w+):%s+(%d+)%s+kB")
        if key and val then
            info[key] = tonumber(val)
        end
    end
    f:close()
    local total_kb = info["MemTotal"] or 0
    local free_kb = info["MemFree"] or 0
    local buffers_kb = info["Buffers"] or 0
    local cached_kb = info["Cached"] or 0
    local shmem_kb = info["Shmem"] or 0
    local clean_cached = math.max(0, cached_kb - shmem_kb)
    local available_kb = info["MemAvailable"] or (free_kb + buffers_kb + clean_cached)
    return {
        total_kb = total_kb,
        free_kb = free_kb,
        available_kb = available_kb,
        buffers_kb = buffers_kb,
        cached_kb = cached_kb,
        shmem_kb = shmem_kb,
    }
end

function storefront_utils.isLowMemoryDevice(meminfo_path)
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and Device.isKindle and Device:isKindle() then
        return true
    end
    local mem = storefront_utils.getMemoryInfo(meminfo_path)
    if mem and mem.total_kb > 0 and mem.total_kb <= (512 * 1024) then
        return true
    end
    return false
end

--- Writes content to path. Write errors (such as a full disk) usually only show up
--- at flush or close, so all three are checked; on failure the partial file is removed.
---@param path string
---@param content string
---@param mode string|nil io.open mode, "w" by default
---@return boolean ok
---@return string|nil err
function storefront_utils.writeFileChecked(path, content, mode)
    local f, open_err = io.open(path, mode or "w")
    if not f then return false, tostring(open_err) end
    local ok_write, write_err = f:write(content)
    local ok_flush, flush_err = f:flush()
    local ok_close, close_err = f:close()
    if not (ok_write and ok_flush and ok_close) then
        os.remove(path)
        return false, tostring(write_err or flush_err or close_err or "write failed")
    end
    return true
end

--- Replaces path with content only once the new content is fully on disk, so a failed
--- write leaves the previous file untouched.
---@param path string
---@param content string
---@param mode string|nil
---@return boolean ok
---@return string|nil err
function storefront_utils.writeFileAtomic(path, content, mode)
    -- ".writing" stays clear of the ".tmp" staging files the catalog subprocess fills
    local temp_path = path .. ".writing"
    local ok, err = storefront_utils.writeFileChecked(temp_path, content, mode)
    if not ok then return false, err end
    local ok_rename, rename_err = os.rename(temp_path, path)
    if not ok_rename then
        os.remove(temp_path)
        return false, tostring(rename_err)
    end
    return true
end

function storefront_utils.isLowMemory(threshold_kb, meminfo_path)
    local is_low_dev = storefront_utils.isLowMemoryDevice(meminfo_path)
    if not threshold_kb then
        threshold_kb = is_low_dev and (45 * 1024) or (30 * 1024)
    end
    local mem = storefront_utils.getMemoryInfo(meminfo_path)
    if not mem or mem.available_kb <= 0 then
        return false, nil, nil
    end
    return mem.available_kb < threshold_kb, mem.available_kb, mem.total_kb
end

return storefront_utils

