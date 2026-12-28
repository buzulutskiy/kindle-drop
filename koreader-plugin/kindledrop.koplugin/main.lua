-- Kindle Drop KOReader plugin:
-- Automatically pulls new books from a private GitHub repository (inbox/)
-- straight into /mnt/us/documents/Books/ whenever Wi-Fi connects (or on manual tap).

local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local json = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local _ = require("gettext")

local KindleDrop = WidgetContainer:extend{
    name = "kindledrop",
    is_doc_only = false,
}

local SETTINGS_PATH = DataStorage:getSettingsDir() .. "/kindledrop.lua"
local _syncing = false
local _last_auto_sync = 0

local function url_encode_segment(str)
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function encode_path(path)
    local out = {}
    for seg in path:gmatch("[^/]+") do
        out[#out + 1] = url_encode_segment(seg)
    end
    return table.concat(out, "/")
end

local function load_config()
    local s = LuaSettings:open(SETTINGS_PATH)
    return {
        settings = s,
        owner = s:readSetting("owner") or "buzulutskiy",
        repo = s:readSetting("repo") or "kindle-inbox",
        inbox_dir = s:readSetting("inbox_dir") or "inbox",
        dest_dir = s:readSetting("dest_dir") or "/mnt/us/documents/Books",
        token = s:readSetting("token") or "",
    }
end

local function https_request(opts)
    local https = require("ssl.https")
    socketutil:set_timeout(15, 45)
    local ok, code, headers = https.request(opts)
    socketutil:reset_timeout()
    return ok, tonumber(code) or 0, headers
end

local function gh_api_json(cfg, method, api_path, body_table)
    local resp = {}
    local payload = body_table and json.encode(body_table) or nil
    local headers = {
        ["User-Agent"] = "KindleDrop-KOReader/1.0",
        ["Accept"] = "application/vnd.github+json",
        ["Authorization"] = "Bearer " .. cfg.token,
        ["X-GitHub-Api-Version"] = "2022-11-28",
    }
    local source = nil
    if payload then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#payload)
        source = ltn12.source.string(payload)
    end
    local ok, code = https_request{
        url = "https://api.github.com" .. api_path,
        method = method,
        headers = headers,
        source = source,
        sink = ltn12.sink.table(resp),
    }
    local raw = table.concat(resp)
    if not ok then
        return nil, 0, "network error"
    end
    local decoded = nil
    if raw and #raw > 0 then
        local ok_j, parsed = pcall(json.decode, raw)
        if ok_j then decoded = parsed end
    end
    return decoded, code, raw
end

local function download_raw_file(cfg, item_sha, dest_file, expected_size)
    local tmp_file = dest_file .. ".kdpart"
    local fh, err = io.open(tmp_file, "wb")
    if not fh then
        return false, "open tmp failed: " .. tostring(err)
    end
    local ok, code = https_request{
        url = string.format(
            "https://api.github.com/repos/%s/%s/git/blobs/%s",
            cfg.owner, cfg.repo, item_sha
        ),
        method = "GET",
        headers = {
            ["User-Agent"] = "KindleDrop-KOReader/1.0",
            ["Accept"] = "application/vnd.github.raw",
            ["Authorization"] = "Bearer " .. cfg.token,
            ["X-GitHub-Api-Version"] = "2022-11-28",
        },
        sink = ltn12.sink.file(fh),
    }
    if not ok or code ~= 200 then
        os.remove(tmp_file)
        return false, "HTTP " .. tostring(code)
    end
    local attr = lfs.attributes(tmp_file)
    local got = attr and attr.size or 0
    if expected_size and expected_size > 0 and got ~= expected_size then
        os.remove(tmp_file)
        return false, string.format("size mismatch (%d vs %d)", got, expected_size)
    end
    os.remove(dest_file)
    local renamed, rerr = os.rename(tmp_file, dest_file)
    if not renamed then
        os.remove(tmp_file)
        return false, "rename failed: " .. tostring(rerr)
    end
    return true
end

function KindleDrop:init()
    self.ui.menu:registerToMainMenu(self)
end

function KindleDrop:addToMainMenu(menu_items)
    menu_items.kindledrop = {
        text = "Kindle Drop",
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = "Проверить новые книги",
                keep_menu_open = false,
                callback = function()
                    NetworkMgr:runWhenOnline(function()
                        self:syncNow(false)
                    end)
                end,
            },
            {
                text = "Настроить GitHub Token",
                keep_menu_open = false,
                callback = function()
                    self:showTokenDialog()
                end,
            },
        },
    }
end

function KindleDrop:showTokenDialog()
    local cfg = load_config()
    local dlg
    dlg = InputDialog:new{
        title = "Kindle Drop — GitHub Token",
        input = cfg.token,
        input_hint = "github_pat_...",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local val = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        cfg.settings:saveSetting("owner", cfg.owner)
                        cfg.settings:saveSetting("repo", cfg.repo)
                        cfg.settings:saveSetting("inbox_dir", cfg.inbox_dir)
                        cfg.settings:saveSetting("dest_dir", cfg.dest_dir)
                        cfg.settings:saveSetting("token", val)
                        cfg.settings:flush()
                        UIManager:close(dlg)
                        Notification:notify("Kindle Drop: токен сохранён")
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function KindleDrop:onNetworkConnected()
    local now = os.time()
    if now - _last_auto_sync < 15 then return end
    _last_auto_sync = now
    UIManager:scheduleIn(2, function()
        if NetworkMgr:isOnline() then
            pcall(self.syncNow, self, true)
        end
    end)
end

function KindleDrop:syncNow(silent)
    if _syncing then return end
    local cfg = load_config()
    if not cfg.token or cfg.token == "" then
        if not silent then
            UIManager:show(InfoMessage:new{
                text = "Kindle Drop: сначала укажи GitHub Token в настройках плагина.",
            })
        end
        return
    end

    _syncing = true
    local ok_run, err_run = pcall(function()
        if not silent then
            Notification:notify("Kindle Drop: проверяю очередь…")
        end
        local items, code = gh_api_json(
            cfg, "GET",
            string.format("/repos/%s/%s/contents/%s", cfg.owner, cfg.repo, encode_path(cfg.inbox_dir))
        )
        if code == 404 or type(items) ~= "table" then
            if not silent then
                if code == 401 or code == 403 then
                    Notification:notify("Kindle Drop: ошибка токена (HTTP " .. tostring(code) .. ")")
                elseif code == 404 then
                    Notification:notify("Kindle Drop: новых книг нет")
                else
                    Notification:notify("Kindle Drop: нет связи с GitHub (" .. tostring(code) .. ")")
                end
            end
            return
        end

        local books = {}
        for _, item in ipairs(items) do
            if type(item) == "table" and item.type == "file" and type(item.name) == "string" and not item.name:match("^%.") then
                books[#books + 1] = item
            end
        end

        if #books == 0 then
            if not silent then
                Notification:notify("Kindle Drop: новых книг нет")
            end
            return
        end

        lfs.mkdir(cfg.dest_dir)
        local downloaded = {}
        local failed = 0

        for _, item in ipairs(books) do
            local safe_name = item.name:gsub("[/\\]", "_")
            local dest_file = cfg.dest_dir .. "/" .. safe_name
            local ok_dl, derr = download_raw_file(cfg, item.sha, dest_file, item.size)
            if ok_dl then
                downloaded[#downloaded + 1] = safe_name
                -- Remove delivered book from GitHub inbox queue
                pcall(gh_api_json, cfg, "DELETE",
                    string.format("/repos/%s/%s/contents/%s", cfg.owner, cfg.repo, encode_path(item.path)),
                    { message = "Delivered to Kindle: " .. safe_name, sha = item.sha }
                )
            else
                failed = failed + 1
                logger.warn("KindleDrop download failed:", item.name, tostring(derr))
            end
        end

        if #downloaded > 0 then
            -- Refresh FileManager shelf if currently open
            local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
            if ok_fm and FileManager and FileManager.instance and FileManager.instance.onRefresh then
                pcall(function() FileManager.instance:onRefresh() end)
            end
            local msg
            if #downloaded == 1 then
                msg = "Kindle Drop: загружена книга\n" .. downloaded[1]
            else
                msg = string.format("Kindle Drop: загружено книг — %d", #downloaded)
            end
            Notification:notify(msg)
        elseif failed > 0 and not silent then
            Notification:notify("Kindle Drop: не удалось скачать книги")
        end
    end)

    _syncing = false
    if not ok_run then
        logger.err("KindleDrop sync error:", tostring(err_run))
        if not silent then
            Notification:notify("Kindle Drop: ошибка синхронизации")
        end
    end
end

return KindleDrop
