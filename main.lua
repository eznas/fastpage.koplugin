--[[--
fastpage.koplugin — 极速翻页（FAST 瞬时刷新）。

把快速刷新降级为最快的 FAST 波形：无黑闪、无动画、残影累积（手动全刷
清除）。Swipe_Animation issue #34 极速模式的独立版。

作用范围（启用为主开关，未启用时全部无效）：
  翻页极速（启用+翻页）：只降级翻页周期内的 partial/ui/flash 系/full——
      ReaderView.onPageUpdate 标记、UIManager._repaint 释放；
  全局（启用+可选）：界面与文件管理器的所有 partial/ui/flash 系一并降级；
      显式 full（手动全刷/旋转/开关书）保留，天然定期清残影。

生效方式：纯运行时包裹（磁盘零改动，不打补丁、不改系统文件）——
  ReaderView.onPageUpdate → 标记翻页到来的绘制周期（paging/rolling 通用锚点）
  UIManager._refresh      → 入队时降级（partial→full 周期性提升自然被绕过）
  UIManager._repaint      → 绘制周期结束释放翻页标记

开关实时读取设置，改动即时生效，无需重启。删除插件目录即完全卸载。
版本护栏：pcall(require) + 方法存在性检查，任一不符则静默失效、回退原生。
]]

local Device = require("device")
local logger = require("logger")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local ENABLED_KEY = "fastpage_enabled"
local GLOBAL_KEY = "fastpage_global"
local PULL_REFRESH_KEY = "fastpage_pull_refresh"
local PULL_REFRESH_WIDTH_RATIO = 0.5   -- 中央横向 50% 区域
local PULL_REFRESH_Y_RATIO = 0.30      -- 上半屏 30% 处开始
local PULL_REFRESH_HEIGHT_RATIO = 0.40 -- 向下覆盖到 70% 高度
local PULL_REFRESH_MIN_DISTANCE_RATIO = 0.15 -- 至少下拉屏幕高度 15%

-- 双语文案：按界面语言取中文或英文（插件不依赖 .po 翻译）。
local function isZhUi()
    local lang = G_reader_settings and G_reader_settings:readSetting("language")
    return tostring(lang or ""):find("^zh") ~= nil
end

local function L(zh, en)
    if isZhUi() then return zh end
    return en
end

local function isEnabled()
    return G_reader_settings ~= nil and G_reader_settings:isTrue(ENABLED_KEY)
end

-- 全局模式：界面/文件管理器的所有 partial/ui 也降级；显式 full 保留。
-- 依赖启用主开关（菜单置灰由 enabled_func 表达）。
local function isGlobal()
    return G_reader_settings ~= nil and G_reader_settings:isTrue(GLOBAL_KEY)
end

-- 中央下拉全刷：独立于主开关，始终可用
local function isPullRefresh()
    return G_reader_settings ~= nil and G_reader_settings:isTrue(PULL_REFRESH_KEY)
end

-- 翻页标记：onPageUpdate 置位，_repaint 结束清位。
local pending = false
local hooks_installed = false

local function installHooks()
    if hooks_installed then return end
    hooks_installed = true

    if not Screen or type(Screen.refreshFast) ~= "function" then
        logger.warn("fastpage: Screen:refreshFast unavailable, stay idle")
        return
    end

    -- 1) 翻页锚点：paging/rolling 翻页都走 ReaderView:onPageUpdate，
    --    标记本次绘制周期的刷新应走 FAST（类级包裹，跨书籍复用）。
    local ok_rv, ReaderView = pcall(require, "apps/reader/modules/readerview")
    if ok_rv and ReaderView and ReaderView.onPageUpdate
        and not ReaderView._fastpage_orig_onPageUpdate then
        ReaderView._fastpage_orig_onPageUpdate = ReaderView.onPageUpdate
        ReaderView.onPageUpdate = function(view, ...)
            pending = true
            return ReaderView._fastpage_orig_onPageUpdate(view, ...)
        end
    end

    -- 2) 入队时降级：赶在 _refresh 内 partial→full 周期性提升之前，
    --    所以 full_refresh_count=1 也不会在翻页时闪屏。
    --    启用为主开关：未启用时一切不降级（全局仅在其上叠加）。
    --    翻页极速（启用+pending）：partial/ui/flash 系/full 全降级；
    --    全局模式（启用+全局）：partial/ui/flash 系全降级，显式 full
    --    保留（旋转/手动全刷/开关书清残影）。
    if not UIManager._fastpage_orig_refresh then
        UIManager._fastpage_orig_refresh = UIManager._refresh
        UIManager._refresh = function(self, mode, region, dither)
            if isEnabled() and (pending or isGlobal()) then
                if mode == "partial" or mode == "ui"
                    or mode == "flashui" or mode == "flashpartial" then
                    -- 菜单关闭（TouchMenu:onCloseWidget）排的是 flashui，一并降级
                    mode = "fast"
                elseif mode == "full" and pending then
                    mode = "fast"
                end
            end
            return UIManager._fastpage_orig_refresh(self, mode, region, dither)
        end
    end

    -- 3) 绘制周期结束释放标记：菜单、高亮等非翻页刷新保持原波形。
    if not UIManager._fastpage_orig_repaint then
        UIManager._fastpage_orig_repaint = UIManager._repaint
        UIManager._repaint = function(self, ...)
            local ret = UIManager._fastpage_orig_repaint(self, ...)
            pending = false
            return ret
        end
    end
end

local FastPage = WidgetContainer:extend{
    name = "fastpage",
}

function FastPage:init()
    installHooks()
    self:registerPullRefreshZone()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

-- 屏幕中央下拉手势 → 整屏全刷（清 FAST 累积的残影）。
-- 用 InputContainer 的 touch zone 机制：在中上部区域注册 swipe-down，
-- 覆盖 paging/rolling 的 swipe/pan，避免下拉被吃掉变成翻页/滚动。
-- 实时读取开关，关闭时 handler 返回 false 让手势继续传递。
function FastPage:registerPullRefreshZone()
    if not Device:isTouchDevice() or not self.ui or not self.ui.registerTouchZones then return end
    local zone = {
        ratio_x = (1 - PULL_REFRESH_WIDTH_RATIO) / 2,
        ratio_y = PULL_REFRESH_Y_RATIO,
        ratio_w = PULL_REFRESH_WIDTH_RATIO,
        ratio_h = PULL_REFRESH_HEIGHT_RATIO,
    }
    local overrides = {
        "paging_swipe", "rolling_swipe",
        "paging_pan", "rolling_pan",
        "paging_pan_release",
    }
    self.ui:registerTouchZones({
        {
            id = "fastpage_pull_refresh",
            ges = "swipe",
            screen_zone = zone,
            overrides = overrides,
            handler = function(ges)
                if not isPullRefresh() then return false end
                if ges.direction ~= "south" then return false end
                local min_dist = Screen:getHeight() * PULL_REFRESH_MIN_DISTANCE_RATIO
                if (ges.distance or 0) < min_dist then return false end
                logger.dbg("fastpage: center pull-down full refresh")
                UIManager:setDirty(nil, "full")
                return true
            end,
        },
    })
    -- 同时屏蔽 pan/pan_release，避免下拉被当成滚动
    self.ui:registerTouchZones({
        {
            id = "fastpage_pull_refresh_pan",
            ges = "pan",
            screen_zone = zone,
            overrides = { "paging_pan", "rolling_pan" },
            handler = function() return isPullRefresh() end,
        },
        {
            id = "fastpage_pull_refresh_pan_release",
            ges = "pan_release",
            screen_zone = zone,
            overrides = { "paging_pan_release" },
            handler = function() return isPullRefresh() end,
        },
    })
end

function FastPage:showAbout()
    -- 与 vterm 的"关于"同款: 名称版本+简介+GitHub, smallinfofont 小字号, 无图标
    local Font = require("ui/font")
    local InfoMessage = require("ui/widget/infomessage")
    local version = "0.5.4"
    local text = table.concat({
        L("极速翻页", "Instant page turn") .. " v" .. version,
        "",
        L("翻页/界面刷新降级为最快的 FAST 波形：无黑闪、无动画，残影会累积，手动全刷清除。",
          "Downgrades page/UI refreshes to the fastest FAST waveform: no flash, no animation. Ghosting accumulates; clear with a manual full refresh."),
        L("新增：屏幕中央下拉全刷——开启后在屏幕中央上 30%~70% 区域向下滑动即可整屏刷新清残影。",
          "New: center pull-down full refresh — swipe down in the central 30%~70% band to clear ghosting."),
        "",
        "https://github.com/eznas/fastpage.koplugin",
    }, "\n")
    UIManager:show(InfoMessage:new{
        text = text,
        show_icon = false,
        face = Font:getFace("smallinfofont"),
    })
end

function FastPage:addToMainMenu(menu_items)
    -- 缩短设置点击次数(2026-11-21): 主菜单项自带复选框 —— 点左侧框直接开关
    -- (checkmark_callback), 点文字进子菜单只剩"全局"; 从"更多工具"移到"工具"
    -- 顶层 tab。KOReader 原生 checked_func+checkmark_callback+sub_item_table
    -- 三者可共存(touchmenu.lua: onMenuSelect 优先处理复选框区)。
    menu_items.fastpage = {
        text = L("极速翻页", "Instant page turn"),
        sorting_hint = "tools",
        checked_func = isEnabled,
        checkmark_callback = function()
            G_reader_settings:saveSetting(ENABLED_KEY, not isEnabled())
        end,
        help_text = L(
            "翻页时用最快的 FAST 波形刷新：无黑闪、无动画，但残影会累积，可用菜单全刷清除。点左侧方框即可开关。",
            "Fastest FAST waveform for page turns: no flash, no animation. Ghosting accumulates; clear with a manual full refresh. Tap the checkbox to toggle."),
        sub_item_table = {
            {
                text = L("全局（界面也极速）", "Global (all UI, not just reading)"),
                enabled_func = isEnabled,
                checked_func = isGlobal,
                callback = function()
                    G_reader_settings:saveSetting(GLOBAL_KEY, not isGlobal())
                end,
                help_text = L(
                    "需先启用主开关。文件管理器、菜单等所有界面刷新也走 FAST。手动全刷、旋转屏幕、开关书等显式全刷仍保留，会顺带清残影。界面图标灰阶会随残影累积而变淡，定期手动全刷恢复。",
                    "Requires the master switch. Also applies FAST to file manager, menus and all UI. Explicit full refreshes (manual, rotation, book open/close) are kept and clear ghosting. UI grays may fade from ghosting; a manual full refresh restores them."),
            },
            {
                text = L("屏幕中央下拉全刷", "Center pull-down full refresh"),
                checked_func = isPullRefresh,
                callback = function()
                    G_reader_settings:saveSetting(PULL_REFRESH_KEY, not isPullRefresh())
                end,
                help_text = L(
                    "独立于主开关，随时可用。开启后在屏幕中央（横向中间 50%、纵向 30%~70% 区域）向下滑动，立即整屏全刷清除残影。",
                    "Independent of the master switch. When enabled, swipe down in the screen center (middle 50% width, 30%~70% height) to immediately full-refresh and clear ghosting."),
            },
            {
                text = L("关于", "About"),
                callback = function() self:showAbout() end,
            },
        },
    }
end

local ok, err = pcall(installHooks)
if not ok then
    hooks_installed = false
    logger.warn("fastpage: install failed, native refresh stays: ", tostring(err))
end
-- 菜单归位(2026-11-21): insert_menu.add 往 more_tools 插名, 紧接着 moveToTools
-- 把 "fastpage" 搬到 tools —— 与"更多工具"入口同层。v0.5.2 菜单消失的真因是
-- "关于"条目用了未 require 的 gettext 全局 `_`(KOReader 全局里是数字),
-- addToMainMenu 注册即崩、menu_items.fastpage 不存在(v0.5.3 修复)——与 order
-- 表机制无关, 搬家逻辑一直活着。防重入不用顶层标志字段: 那会污染 MenuSorter
-- 对 order 的 pairs 遍历("menu id not found" 警告); 搬走后 more_tools 已无此名,
-- 天然幂等。
local ok_im, insert_menu = pcall(require, "ui/plugin/insert_menu")
if ok_im then insert_menu.add("fastpage") end
local function moveToTools(order)
    if type(order) ~= "table" or type(order.tools) ~= "table"
        or type(order.more_tools) ~= "table" then return end
    for i, name in ipairs(order.more_tools) do
        if name == "fastpage" then
            table.remove(order.more_tools, i)
            table.insert(order.tools, "fastpage")
            break
        end
    end
end
local ok_r, reader_order = pcall(require, "ui/elements/reader_menu_order")
if ok_r then moveToTools(reader_order) end
local ok_f, fm_order = pcall(require, "ui/elements/filemanager_menu_order")
if ok_f then moveToTools(fm_order) end

return FastPage
