--- StorefrontScreensaverDetail
--- Full-screen detail view for a single screensaver entry.
--- Layout mirrors StorefrontDetailsDialog: back button, bold title,
--- meta line (author · category · 👍/👎 rating widgets), description,
--- action buttons, a horizontal rule, and a large portrait image preview below.

local Blitbuffer   = require("ffi/blitbuffer")
local Button       = require("ui/widget/button")
local Device       = require("device")
local Font         = require("ui/font")
local FrameContainer   = require("ui/widget/container/framecontainer")
local CenterContainer  = require("ui/widget/container/centercontainer")
local LeftContainer    = require("ui/widget/container/leftcontainer")
local RightContainer   = require("ui/widget/container/rightcontainer")
local Geom         = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup  = require("ui/widget/horizontalgroup")
local HorizontalSpan   = require("ui/widget/horizontalspan")
local ImageWidget  = require("ui/widget/imagewidget")
local InputContainer   = require("ui/widget/container/inputcontainer")
local FocusManager     = require("ui/widget/focusmanager")
local LineWidget   = require("ui/widget/linewidget")
local Size         = require("ui/size")
local TextBoxWidget    = require("ui/widget/textboxwidget")
local TextWidget   = require("ui/widget/textwidget")
local UIManager    = require("ui/uimanager")
local VerticalGroup    = require("ui/widget/verticalgroup")
local VerticalSpan     = require("ui/widget/verticalspan")
local OverlapGroup     = require("ui/widget/overlapgroup")
local DataStorage  = require("datastorage")
local Localization = require("localization_storefront")
local _ = function(key, ...) return Localization:t(key, ...) end
local storefront_theme = require("storefront_theme")
local StorefrontUtils = require("storefront_utils")

local function getAssetPath(filename)
    local info = debug.getinfo(1, "S")
    local dir  = info.source:match("^@(.*[/\\])") or ""
    return dir .. "assets/" .. filename
end

local StorefrontScreensaverDetail = FocusManager:extend{
    covers_fullscreen = true,
    item   = nil,   -- screensaver catalog entry table
    parent = nil,   -- Storefront main object (for showRatingDialog)
}

function StorefrontScreensaverDetail:init()
    local sw = Device.screen:getWidth()
    local sh = Device.screen:getHeight()
    local sc = function(val) return Device.screen:scaleBySize(val) end
    local Device_input = Device and Device.input
    self.key_events = self.key_events or {}
    self.key_events.Close = { { "Back" }, { "Escape" } }
    if Device_input and Device_input.group and Device_input.group.Back then
        table.insert(self.key_events.Close, { Device_input.group.Back })
    end

    local item = self.item or {}
    local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
    if ok_ss and StorefrontScreensavers and StorefrontScreensavers.normalizeItem then
        StorefrontScreensavers.normalizeItem(item)
    end

    -- -----------------------------------------------------------------------
    -- 1. Back button
    -- -----------------------------------------------------------------------
    local back_btn = Button:new{
        text       = _("< Back"),
        text_font_size = 20,
        bordersize = 0,
        background = nil,
        allow_flash = false,
        show_parent = self,
        callback   = function() self:onClose() end,
    }

    -- -----------------------------------------------------------------------
    -- 2. Title
    -- -----------------------------------------------------------------------
    local title_label = TextWidget:new{
        text   = item.title or item.name or _("Screensaver"),
        face   = StorefrontUtils.getTitleFace(28),
        bold   = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }

    -- -----------------------------------------------------------------------
    -- 3. Meta line: author · category · 👍 score 👎
    -- -----------------------------------------------------------------------
    local meta_face = Font:getFace("cfont", 16)
    local meta_items = {}

    local function add_sep()
        if #meta_items > 0 then
            table.insert(meta_items, TextWidget:new{
                text    = "  ·  ",
                face    = meta_face,
                fgcolor = Blitbuffer.COLOR_BLACK,
            })
        end
    end

    if item.author and item.author ~= "" then
        table.insert(meta_items, TextWidget:new{
            text    = item.author,
            face    = meta_face,
            fgcolor = Blitbuffer.COLOR_BLACK,
        })
    end

    if item.category and item.category ~= "" then
        add_sep()
        local StorefrontUtils = require("storefront_utils")
        local cat_disp = table.concat(StorefrontUtils.getMappedScreensaverCategories(item.category), ", ")
        table.insert(meta_items, TextWidget:new{
            text    = cat_disp,
            face    = meta_face,
            fgcolor = Blitbuffer.COLOR_BLACK,
        })
    end

    -- Inline rating widgets (mirrors details dialog)
    local ok_ratings, StorefrontRatings = pcall(require, "storefront_ratings")
    local up_btn_ref, down_btn_ref, score_frame_ref

    if ok_ratings and StorefrontRatings then
        local current_vote = StorefrontRatings.getUserVote(item)
        local is_up_active   = (current_vote == "up")
        local is_down_active = (current_vote == "down")
        local live_r = StorefrontRatings.getRating(item)
        local net_score = live_r.up - live_r.down

        local up_img_frame = FrameContainer:new{
            bordersize = 0, padding = 0,
            ImageWidget:new{
                file       = is_up_active and getAssetPath("thumbs-up-filled.svg") or getAssetPath("thumbs-up.svg"),
                width      = sc(16), height = sc(16),
                scale_factor = 0, is_icon = true, alpha = true,
            },
        }
        local down_img_frame = FrameContainer:new{
            bordersize = 0, padding = 0,
            ImageWidget:new{
                file       = is_down_active and getAssetPath("thumbs-down-filled.svg") or getAssetPath("thumbs-down.svg"),
                width      = sc(16), height = sc(16),
                scale_factor = 0, is_icon = true, alpha = true,
            },
        }
        score_frame_ref = FrameContainer:new{
            bordersize = 0, padding = 0,
            TextWidget:new{
                text    = tostring(net_score),
                face    = Font:getFace("cfont", 14),
                bold    = is_up_active or is_down_active,
                fgcolor = Blitbuffer.COLOR_BLACK,
            },
        }
        up_btn_ref   = up_img_frame
        down_btn_ref = down_img_frame

        local self_ref = self

        local function refresh_rating()
            self_ref._vote_toggled = true
            current_vote   = StorefrontRatings.getUserVote(item)
            local nu_a = (current_vote == "up")
            local nd_a = (current_vote == "down")
            local nr   = StorefrontRatings.getRating(item)
            local ns   = nr.up - nr.down

            if up_img_frame[1] and up_img_frame[1].free then up_img_frame[1]:free() end
            up_img_frame[1] = ImageWidget:new{
                file = nu_a and getAssetPath("thumbs-up-filled.svg") or getAssetPath("thumbs-up.svg"),
                width = sc(16), height = sc(16), scale_factor = 0, is_icon = true, alpha = true,
            }
            if down_img_frame[1] and down_img_frame[1].free then down_img_frame[1]:free() end
            down_img_frame[1] = ImageWidget:new{
                file = nd_a and getAssetPath("thumbs-down-filled.svg") or getAssetPath("thumbs-down.svg"),
                width = sc(16), height = sc(16), scale_factor = 0, is_icon = true, alpha = true,
            }
            if score_frame_ref[1] and score_frame_ref[1].free then score_frame_ref[1]:free() end
            score_frame_ref[1] = TextWidget:new{
                text = tostring(ns), face = Font:getFace("cfont", 14),
                bold = nu_a or nd_a, fgcolor = Blitbuffer.COLOR_BLACK,
            }
            UIManager:setDirty(self_ref, "ui")
        end

        local up_ic = InputContainer:new{ up_img_frame }
        up_ic.frame = up_img_frame
        up_ic.show_parent = self
        up_ic.ges_events = { SfssUpTap = { GestureRange:new{ ges = "tap", range = function()
            local d = up_ic.dimen or up_img_frame:getSize()
            return Geom:new{ x = d.x or 0, y = d.y or 0, w = d.w or 0, h = d.h or 0 }
        end } } }
        function up_ic:onSfssUpTap()
            current_vote = StorefrontRatings.getUserVote(item)
            StorefrontRatings.submitVote(item, current_vote == "up" and "none" or "up", "screensaver")
            refresh_rating()
            return true
        end
        up_ic.isFocusable = function(self) return true end
        up_ic.onFocus = function(self)
            if self.frame then self.frame.invert = true; UIManager:setDirty(self.show_parent or self, "fast") end
            return true
        end
        up_ic.onUnfocus = function(self)
            if self.frame then self.frame.invert = false; UIManager:setDirty(self.show_parent or self, "fast") end
            return true
        end
        up_ic.onTapSelect = function(self)
            return self:onSfssUpTap()
        end

        local down_ic = InputContainer:new{ down_img_frame }
        down_ic.frame = down_img_frame
        down_ic.show_parent = self
        down_ic.ges_events = { SfssDownTap = { GestureRange:new{ ges = "tap", range = function()
            local d = down_ic.dimen or down_img_frame:getSize()
            return Geom:new{ x = d.x or 0, y = d.y or 0, w = d.w or 0, h = d.h or 0 }
        end } } }
        function down_ic:onSfssDownTap()
            current_vote = StorefrontRatings.getUserVote(item)
            StorefrontRatings.submitVote(item, current_vote == "down" and "none" or "down", "screensaver")
            refresh_rating()
            return true
        end
        down_ic.isFocusable = function(self) return true end
        down_ic.onFocus = function(self)
            if self.frame then self.frame.invert = true; UIManager:setDirty(self.show_parent or self, "fast") end
            return true
        end
        down_ic.onUnfocus = function(self)
            if self.frame then self.frame.invert = false; UIManager:setDirty(self.show_parent or self, "fast") end
            return true
        end
        down_ic.onTapSelect = function(self)
            return self:onSfssDownTap()
        end

        self.up_ic_widget = up_ic
        self.down_ic_widget = down_ic

        add_sep()
        table.insert(meta_items, up_ic)
        table.insert(meta_items, HorizontalSpan:new{ width = sc(3) })
        table.insert(meta_items, score_frame_ref)
        table.insert(meta_items, HorizontalSpan:new{ width = sc(3) })
        table.insert(meta_items, down_ic)

        local dl_count = (live_r and live_r.downloads) or item.downloads or 0
        add_sep()
        table.insert(meta_items, ImageWidget:new{
            file = getAssetPath("download.svg"),
            width = sc(15), height = sc(15),
            scale_factor = 0, is_icon = true, alpha = true,
        })
        table.insert(meta_items, HorizontalSpan:new{ width = sc(3) })
        local dl_str = dl_count >= 1000 and string.format("%.1fk", dl_count / 1000):gsub("%.0k", "k") or tostring(dl_count)
        table.insert(meta_items, TextWidget:new{
            text = dl_str,
            face = Font:getFace("cfont", 14),
            fgcolor = Blitbuffer.Color8(90),
        })
    end
    local meta_label = HorizontalGroup:new(meta_items)

    -- Credit link for ReaderBackdrop images (their terms ask for a link to the
    -- image's page). Tapping opens it in the browser where KOReader can (Android,
    -- desktop); elsewhere it offers Copy and a QR code, as KOReader does for links
    -- in books.
    local source_widget = nil
    local ok_ssui, SSUI = pcall(require, "storefront_screensavers_ui")
    local source_url = ok_ssui and SSUI and SSUI.getSourcePageUrl and SSUI.getSourcePageUrl(item)
    if source_url then
        local source_label = TextWidget:new{
            text      = source_url:gsub("^https://", ""),
            face      = Font:getFace("cfont", 14),
            fgcolor   = Blitbuffer.COLOR_DARK_GRAY,
            max_width = sw - sc(24),
        }
        source_widget = InputContainer:new{ source_label }
        source_widget.ges_events = {
            SfssSourceTap = {
                GestureRange:new{
                    ges   = "tap",
                    range = function()
                        local d = source_widget.dimen or source_label:getSize()
                        return Geom:new{ x = d.x or 0, y = d.y or 0, w = d.w or 0, h = d.h or 0 }
                    end,
                },
            },
        }
        function source_widget:onSfssSourceTap()
            if Device.canOpenLink and Device:canOpenLink() then
                -- Android hands this to the default installed browser
                Device:openLink(source_url)
                return true
            end
            -- KOReader's own labels, already translated in every language
            local kgettext = require("gettext")
            local ButtonDialog = require("ui/widget/buttondialog")
            local dialog
            local row = {}
            if Device.hasClipboard and Device:hasClipboard() and Device.input and Device.input.setClipboardText then
                table.insert(row, {
                    text = kgettext("Copy"),
                    callback = function()
                        Device.input.setClipboardText(source_url)
                        UIManager:close(dialog)
                    end,
                })
            end
            table.insert(row, {
                text = kgettext("Show QR code"),
                callback = function()
                    UIManager:close(dialog)
                    local ok_qr, QRMessage = pcall(require, "ui/widget/qrmessage")
                    if ok_qr and QRMessage then
                        -- Half the short side: easy to scan, not a full-screen takeover
                        UIManager:show(QRMessage:new{ text = source_url, width = math.floor(math.min(sw, sh) * 0.5) })
                    end
                end,
            })
            dialog = ButtonDialog:new{ title = source_url, buttons = { row } }
            UIManager:show(dialog)
            return true
        end
    end

    -- -----------------------------------------------------------------------
    -- 4. Description (optional freeform text only)
    -- -----------------------------------------------------------------------
    local desc_text = item.description or ""
    local desc_label = (desc_text ~= "") and TextBoxWidget:new{
        text   = desc_text,
        face   = Font:getFace("cfont", 16),
        fgcolor = Blitbuffer.COLOR_BLACK,
        width  = sw - sc(24),
        height_adjust = true,
    } or nil

    -- -----------------------------------------------------------------------
    -- 5. Action buttons (smart context-aware + options sheet)
    -- -----------------------------------------------------------------------
    local btn_area_w = sw - sc(24)
    local btn_h      = sc(44)
    local btn_gap    = sc(8)

    local StorefrontScreensaversUI = require("storefront_screensavers_ui")
    local StorefrontScreensaverMgr = require("storefront_screensaver_mgr")
    local Toast = require("storefront_toast")

    local is_downloaded, local_filepath = StorefrontScreensaverMgr.isWallpaperDownloaded(item)
    local ss_settings = StorefrontScreensaverMgr.getScreensaverSettings()

    local primary_text
    local primary_action

    if is_downloaded then
        if local_filepath and ss_settings.file == local_filepath and ss_settings.effective_mode == "single" then
            primary_text = _("Active Wallpaper ✓")
            primary_action = function()
                Toast:new{ text = _("This wallpaper is currently set as your active screensaver."), timeout = 3 }:show()
            end
        else
            primary_text = _("Set Active Single")
            primary_action = function()
                self:onClose(function()
                    StorefrontScreensaverMgr.setScreensaverMode("single", { file = local_filepath })
                    Toast:new{ text = _("Wallpaper set as active KOReader screensaver!"), timeout = 3 }:show()
                end)
            end
        end
    elseif ss_settings.effective_mode == "shuffle" then
        primary_text = _("+ Add to Shuffle Pool")
        primary_action = function()
            self:onClose(function()
                StorefrontScreensaversUI.downloadToShufflePool(item)
            end)
        end
    else
        primary_text = _("Download & Set Active")
        primary_action = function()
            self:onClose(function()
                StorefrontScreensaversUI.downloadAsSingle(item)
            end)
        end
    end

    local primary_btn = StorefrontUtils.createButton{
        text           = primary_text,
        text_font_size = 17,
        bold           = true,
        background     = Blitbuffer.COLOR_BLACK,
        text_font_color = Blitbuffer.COLOR_WHITE,
        bordersize     = storefront_theme.border_btn or sc(1),
        radius         = sc(4),
        width          = math.floor(btn_area_w * 0.58),
        height         = btn_h,
        show_parent    = self,
        callback       = primary_action,
    }

    local options_btn = StorefrontUtils.createButton{
        text           = _("Options ▾"),
        text_font_size = 15,
        bold           = true,
        background     = Blitbuffer.COLOR_WHITE,
        text_font_color = Blitbuffer.COLOR_BLACK,
        bordersize     = storefront_theme.border_btn or sc(1),
        radius         = sc(4),
        width          = math.floor(btn_area_w * 0.38) - btn_gap,
        height         = btn_h,
        show_parent    = self,
        callback       = function()
            local overlay
            local card_padding = sc(14)
            local card_border = storefront_theme.border_window or sc(2)
            local dialog_w = math.min(sw - sc(20), sc(380))
            local inner_w = dialog_w - (card_padding * 2) - (card_border * 2)

            local title_text = item.title or item.name or _("Wallpaper Options")
            local dynamic_title_size = StorefrontUtils.calcDynamicFontSize(title_text, inner_w, "NotoSerif-Regular.ttf", storefront_theme.title_font_size or 22, 12, true)
            local title_label = TextBoxWidget:new{
                text = title_text,
                face = StorefrontUtils.getTitleFace(dynamic_title_size),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                width = inner_w,
                alignment = "center",
            }

            local row3_gap = sc(10)
            local row3_texts = not is_downloaded and { _("Download Only"), _("⚙ Settings") } or { _("Delete"), _("⚙ Settings") }
            local row3_font_size = StorefrontUtils.calcGroupFontSize(row3_texts, inner_w, row3_gap, "cfont", sc(16))
            local row3_widths = StorefrontUtils.calcProportionalBtnWidths(row3_texts, inner_w, row3_gap, row3_font_size, "cfont")
            local modal_font_size = row3_font_size

            local single_btn = StorefrontUtils.createButton{
                text = _("Set as Active"),
                text_font_size = modal_font_size,
                bold = true,
                bordersize = storefront_theme.border_btn or sc(1),
                radius = storefront_theme.radius_btn or sc(4),
                width = inner_w,
                height = sc(40),
                background = Blitbuffer.COLOR_WHITE,
                text_font_color = Blitbuffer.COLOR_BLACK,
                callback = function()
                    UIManager:close(overlay, "ui")
                    self:onClose(function()
                        if is_downloaded and local_filepath then
                            StorefrontScreensaverMgr.setScreensaverMode("single", { file = local_filepath })
                            Toast:new{ text = _("Wallpaper set as active screensaver!"), timeout = 3 }:show()
                        else
                            StorefrontScreensaversUI.downloadAsSingle(item)
                        end
                    end)
                end,
            }

            local shuffle_btn = StorefrontUtils.createButton{
                text = _("Add to Shuffle"),
                text_font_size = modal_font_size,
                bold = true,
                bordersize = storefront_theme.border_btn or sc(1),
                radius = storefront_theme.radius_btn or sc(4),
                width = inner_w,
                height = sc(40),
                background = Blitbuffer.COLOR_WHITE,
                text_font_color = Blitbuffer.COLOR_BLACK,
                callback = function()
                    UIManager:close(overlay, "ui")
                    self:onClose(function()
                        if is_downloaded then
                            StorefrontScreensaverMgr.setScreensaverMode("shuffle")
                            Toast:new{ text = _("Folder Shuffle enabled with this wallpaper!"), timeout = 3 }:show()
                        else
                            StorefrontScreensaversUI.downloadToShufflePool(item)
                        end
                    end)
                end,
            }

            local row3_left_btn
            if not is_downloaded then
                row3_left_btn = StorefrontUtils.createButton{
                    text = row3_texts[1],
                    text_font_size = modal_font_size,
                    bold = true,
                    bordersize = storefront_theme.border_btn or sc(1),
                    radius = storefront_theme.radius_btn or sc(4),
                    width = row3_widths[1],
                    height = sc(40),
                    background = Blitbuffer.COLOR_WHITE,
                    text_font_color = Blitbuffer.COLOR_BLACK,
                    callback = function()
                        UIManager:close(overlay, "ui")
                        self:onClose(function()
                            StorefrontScreensaversUI.downloadOnly(item)
                        end)
                    end,
                }
            else
                row3_left_btn = StorefrontUtils.createButton{
                    text = row3_texts[1],
                    text_font_size = modal_font_size,
                    bold = true,
                    bordersize = storefront_theme.border_btn or sc(1),
                    radius = storefront_theme.radius_btn or sc(4),
                    width = row3_widths[1],
                    height = sc(40),
                    background = Blitbuffer.COLOR_WHITE,
                    text_font_color = Blitbuffer.COLOR_BLACK,
                    callback = function()
                        UIManager:close(overlay, "ui")
                        StorefrontUtils.showConfirmDialog{
                            title = _("Delete Wallpaper?"),
                            text = string.format(_("Delete '%s' from your device?"), item.title or item.id),
                            ok_text = _("Delete"),
                            cancel_text = _("Cancel"),
                            ok_callback = function()
                                local path_to_del = local_filepath
                                if not path_to_del or path_to_del == "" then
                                    local _, found_path = StorefrontScreensaverMgr.isWallpaperDownloaded(item)
                                    path_to_del = found_path
                                end
                                if path_to_del then
                                    local ok, was_active_single = StorefrontScreensaverMgr.deleteLocalScreensaver(path_to_del)
                                    if ok then
                                        UIManager:nextTick(function()
                                            StorefrontScreensaverMgr.autoFallbackAfterDelete(was_active_single)
                                        end)
                                    end
                                end
                                Toast:new{ text = _("Wallpaper deleted from device."), timeout = 2 }:show()
                                self:onClose()
                            end,
                        }
                    end,
                }
            end

            local settings_btn = StorefrontUtils.createButton{
                text = row3_texts[2],
                text_font_size = modal_font_size,
                bold = true,
                bordersize = storefront_theme.border_btn or sc(1),
                radius = storefront_theme.radius_btn or sc(4),
                width = row3_widths[2],
                height = sc(40),
                background = Blitbuffer.COLOR_WHITE,
                text_font_color = Blitbuffer.COLOR_BLACK,
                callback = function()
                    UIManager:close(overlay, "ui")
                    local StorefrontScreensaverConfig = require("storefront_screensaver_config")
                    StorefrontScreensaverConfig.show(self.parent)
                end,
            }

            local row3_hg = HorizontalGroup:new{
                align = "center",
                row3_left_btn,
                HorizontalSpan:new{ width = row3_gap },
                settings_btn,
            }

            local cancel_btn = StorefrontUtils.createButton{
                text = _("Cancel"),
                text_font_size = modal_font_size,
                bold = true,
                bordersize = storefront_theme.border_btn or sc(1),
                radius = storefront_theme.radius_btn or sc(4),
                width = inner_w,
                height = sc(40),
                background = Blitbuffer.COLOR_WHITE,
                text_font_color = Blitbuffer.COLOR_BLACK,
                callback = function()
                    UIManager:close(overlay, "ui")
                end,
            }

            local content_items = {
                title_label,
                VerticalSpan:new{ width = sc(10) },
                LineWidget:new{
                    dimen = Geom:new{ w = inner_w, h = sc(1) },
                    background = Blitbuffer.COLOR_BLACK,
                },
                VerticalSpan:new{ width = sc(14) },
                single_btn,
                VerticalSpan:new{ width = sc(10) },
                shuffle_btn,
                VerticalSpan:new{ width = sc(10) },
                row3_hg,
                VerticalSpan:new{ width = sc(14) },
                LineWidget:new{
                    dimen = Geom:new{ w = inner_w, h = sc(1) },
                    background = Blitbuffer.COLOR_DARK_GRAY,
                },
                VerticalSpan:new{ width = sc(12) },
                cancel_btn,
            }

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

            local opt_layout = {
                { single_btn },
                { shuffle_btn },
                { row3_left_btn, settings_btn },
                { cancel_btn },
            }
            local opt_key_events = {
                Close = { { "Back" }, { "Escape" } }
            }
            if Device_input and Device_input.group and Device_input.group.Back then
                table.insert(opt_key_events.Close, { Device_input.group.Back })
            end

            overlay = FocusManager:new{
                align = "center",
                vertical_align = "center",
                dimen = Geom:new{ w = sw, h = sh },
                layout = opt_layout,
                selected = { x = 1, y = 1 },
                key_events = opt_key_events,
                card,
            }

            single_btn.show_parent = overlay
            shuffle_btn.show_parent = overlay
            row3_left_btn.show_parent = overlay
            settings_btn.show_parent = overlay
            cancel_btn.show_parent = overlay

            overlay.onClose = function()
                UIManager:close(overlay, "ui")
                return true
            end

            UIManager:show(overlay, "ui")
        end,
    }

    local action_row = HorizontalGroup:new{
        primary_btn,
        HorizontalSpan:new{ width = btn_gap },
        options_btn,
    }

    -- -----------------------------------------------------------------------
    -- 6. Divider
    -- -----------------------------------------------------------------------
    local divider = LineWidget:new{
        background = Blitbuffer.COLOR_DARK_GRAY,
        dimen      = Geom:new{ w = sw - sc(24), h = Size.line.thin },
    }

    -- -----------------------------------------------------------------------
    -- 7. Portrait image preview centred below the divider
    -- -----------------------------------------------------------------------
    local thumb_file = StorefrontScreensaversUI.fetchThumbnail(item)

    -- Measure remaining vertical space
    local header_h = back_btn:getSize().h
                   + sc(8)
                   + title_label:getSize().h
                   + sc(4)
                   + meta_label:getSize().h
                   + (source_widget and (sc(4) + source_widget[1]:getSize().h) or 0)
                   + (desc_label and (sc(12) + desc_label:getSize().h) or 0)
                   + sc(16)
                   + btn_h
                   + sc(16)
                   + Size.line.thin
                   + sc(16)
    local frame_padding = sc(12) * 2
    local avail_h = sh - frame_padding - header_h
    if avail_h < sc(60) then avail_h = sc(60) end

    -- Portrait aspect ~3:4 (e-reader screen)
    local img_h = math.min(avail_h - sc(8), sc(320))
    local img_w = math.floor(img_h * 3 / 4)

    local preview_widget
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end

    if thumb_file and ok_lfs and lfs and lfs.attributes and lfs.attributes(thumb_file, "mode") == "file" then
        local ok_cov, res_cov = pcall(function()
            return StorefrontScreensaversUI.createCoverImageWidget(thumb_file, img_w, img_h)
        end)
        if ok_cov and res_cov then
            preview_widget = res_cov
        end
    end

    if not preview_widget then
        preview_widget = TextWidget:new{
            text    = _("[ Loading preview... ]"),
            face    = Font:getFace("cfont", 16),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
    end

    self._preview_widget = preview_widget

    local image_frame = FrameContainer:new{
        bordersize = 0,
        color      = Blitbuffer.COLOR_BLACK,
        padding    = 0,
        preview_widget,
    }
    local image_container = CenterContainer:new{
        dimen  = Geom:new{ w = sw - sc(24), h = img_h },
        image_frame,
    }

    local tap_wrapper
    -- Tap the image to open a full-screen image modal
    local ok_modal, StorefrontImageModal = pcall(require, "storefront_image_modal")
    if ok_modal and StorefrontImageModal and thumb_file then
        tap_wrapper = InputContainer:new{ image_container }
        tap_wrapper.frame = image_frame
        tap_wrapper.show_parent = self
        tap_wrapper.ges_events = {
            SfssImgTap = {
                GestureRange:new{
                    ges   = "tap",
                    range = function()
                        local d = tap_wrapper.dimen or image_container:getSize()
                        return Geom:new{ x = d.x or 0, y = d.y or 0, w = d.w or 0, h = d.h or 0 }
                    end,
                },
            },
        }
        function tap_wrapper:onSfssImgTap()
            local modal = StorefrontImageModal:new{
                image_path = thumb_file,
                title      = item.title or item.name or _("Screensaver"),
            }
            modal:show()
            return true
        end
        tap_wrapper.isFocusable = function(self) return true end
        tap_wrapper.onFocus = function(self)
            if self.frame then
                self.frame.bordersize = sc(2)
                UIManager:setDirty(self.show_parent or self, "fast")
            end
            return true
        end
        tap_wrapper.onUnfocus = function(self)
            if self.frame then
                self.frame.bordersize = 0
                UIManager:setDirty(self.show_parent or self, "fast")
            end
            return true
        end
        tap_wrapper.onTapSelect = function(self)
            return self:onSfssImgTap()
        end
        image_container = tap_wrapper
    end

    -- -----------------------------------------------------------------------
    -- 8. Assemble full-screen layout (mirrors details dialog)
    -- -----------------------------------------------------------------------
    local content_items = {
        align = "left",
        back_btn,
        VerticalSpan:new{ width = sc(8) },
        title_label,
        VerticalSpan:new{ width = sc(4) },
        meta_label,
        VerticalSpan:new{ width = sc(16) },
        action_row,
        VerticalSpan:new{ width = sc(16) },
        divider,
        VerticalSpan:new{ width = sc(16) },
        image_container,
    }
    if desc_label then
        table.insert(content_items, 5, VerticalSpan:new{ width = sc(8) })
        table.insert(content_items, 6, desc_label)
    end
    if source_widget then
        -- directly under the meta line (author · category)
        for idx, w in ipairs(content_items) do
            if w == meta_label then
                table.insert(content_items, idx + 1, VerticalSpan:new{ width = sc(4) })
                table.insert(content_items, idx + 2, source_widget)
                break
            end
        end
    end
    local content_group = VerticalGroup:new(content_items)

    self[1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding    = sc(12),
        width      = sw,
        height     = sh,
        content_group,
    }

    self.layout = {
        { back_btn },
    }
    if self.up_ic_widget and self.down_ic_widget then
        table.insert(self.layout, { self.up_ic_widget, self.down_ic_widget })
    end
    table.insert(self.layout, { primary_btn, options_btn })
    if tap_wrapper then
        table.insert(self.layout, { tap_wrapper })
    end
    self.selected = { x = 1, y = 1 }
end

function StorefrontScreensaverDetail:onClose(callback)
    self.is_closed = true
    if self._preview_widget and self._preview_widget.free then
        pcall(function() self._preview_widget:free() end)
        self._preview_widget = nil
    end
    UIManager:close(self)
    if self._vote_toggled and self.parent and type(self.parent.reopenBrowser) == "function" then
        self.parent:reopenBrowser(nil, callback)
    else
        UIManager:setDirty(nil, "full")
        if callback then
            UIManager:nextTick(callback)
        end
    end
end

function StorefrontScreensaverDetail:onSwipe(arg, ges)
    if ges and ges.direction == "east" then
        self:onClose()
        return true
    end
end

function StorefrontScreensaverDetail:show()
    UIManager:show(self)
end

return StorefrontScreensaverDetail
