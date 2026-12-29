-- bangumi_sync.lua - 将 mpv 播放进度同步到 Bangumi (bgm.tv) API v0
-- 配置:   script-opts/bangumi.conf (已加入 .gitignore 防止 token 泄露)
-- 依赖:   curl
-- 快捷键 (在 input.conf 中显式绑定):
--   Ctrl+b        搜索并绑定当前番剧的 Bangumi 条目（绑定后后续集数全自动同步）
--   Alt+b         立即将当前集标记为「看过」（点格子）
--   Shift+b       打开现代化 uosc Bangumi 面板（在看/看过/想看 + 分集高亮）
--   Ctrl+Shift+b  查看当前视频的 Bangumi 匹配与同步状态

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local input = require("mp.input")
local options = require("mp.options")

local opts = {
    access_token = "",
    user_agent = "mpv-bangumi-sync/1.0 (https://github.com/Chamomile-zh/mpv-conf)",
    auto_sync = true,
    sync_threshold = 0.80,
    set_watching = true,
    cache_file = "~~/bangumi-cache.json",
    state_file = "~~/bangumi-state.json",
    timeout = 25,
    retries = 2,
    enable_anilist = true,
    anilist_api = "https://graphql.anilist.co",
    key_bind = "Ctrl+b",
    key_sync = "Alt+b",
    key_panel = "Shift+b",
    key_status = "Ctrl+Shift+b",
}

options.read_options(opts, "bangumi")

local API_BASE = "https://api.bgm.tv"
local ui
local render_episodes

local state = {
    show_key = nil,
    show_name = nil,
    ep_num = nil,
    synced = false,
    syncing = false,
    hinted_unbound = false,
    auto_failed = false,
    file_seq = 0,
    ep_cache = {}, -- subject_id -> { [ep_num] = { id=..., name=... } }
    watching_cache = {}, -- subject_id -> true (已确认在看/看过，跳过重复检查)
}

local function osd(text, sec)
    mp.osd_message("[bangumi] " .. text, sec or 3)
end

local function trim(s)
    return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function first_line(str)
    if not str or str == "" then return "" end
    local line = str:match("^%s*([^\r\n]+)") or ""
    if #line > 100 then
        line = line:sub(1, 97) .. "..."
    end
    return line
end

local function get_cache_path()
    return mp.command_native({ "expand-path", opts.cache_file })
end

local function load_cache()
    local f = io.open(get_cache_path(), "rb")
    if not f then return {} end
    local raw = f:read("*a")
    f:close()
    local data = utils.parse_json(raw or "")
    if type(data) ~= "table" then return {} end
    return data
end

local function save_cache(cache)
    local path = get_cache_path()
    local encoded = utils.format_json(cache)
    if not encoded then return false end
    local f = io.open(path, "wb")
    if not f then
        msg.error("无法写入缓存文件: " .. path)
        return false
    end
    f:write(encoded)
    f:close()
    return true
end

-- ===================== 本地持久化状态 (bangumi-state.json) =====================
-- 结构:
--   me          = { username, nickname }
--   collections = { ["3:0"] = { total, data, updated_at } }
--   episodes    = { ["129807"] = { list = { {id,sort,ep,name,airdate,user_type}, ... }, updated_at } }
--   pending     = { ["783048"] = { ep_id, subject_id, type, sort, title, ts } }

local store = nil

local function get_state_path()
    return mp.command_native({ "expand-path", opts.state_file })
end

local function load_store()
    if store then return store end
    store = { me = nil, collections = {}, episodes = {}, pending = {}, aliases = {}, anilist = {} }
    local f = io.open(get_state_path(), "rb")
    if not f then return store end
    local raw = f:read("*a")
    f:close()
    local data = utils.parse_json(raw or "")
    if type(data) == "table" then
        if type(data.me) == "table" and data.me.username then
            store.me = data.me
        end
        if type(data.collections) == "table" then
            store.collections = data.collections
        end
        if type(data.episodes) == "table" then
            store.episodes = data.episodes
        end
        if type(data.pending) == "table" then
            store.pending = data.pending
        end
        if type(data.aliases) == "table" then
            store.aliases = data.aliases
        end
        if type(data.anilist) == "table" then
            store.anilist = data.anilist
        end
    end
    return store
end

local function save_store()
    if not store then return false end
    local path = get_state_path()
    local tmp = path .. ".tmp"
    local encoded = utils.format_json(store)
    if not encoded then return false end
    local f = io.open(tmp, "wb")
    if not f then
        msg.error("无法写入本地状态文件: " .. tmp)
        return false
    end
    f:write(encoded)
    f:close()
    local ok, err = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        msg.error("替换本地状态文件失败: " .. tostring(err))
        return false
    end
    return true
end

local function count_pending()
    local s = load_store()
    local n = 0
    for _ in pairs(s.pending) do
        n = n + 1
    end
    return n
end

local function apply_pending_to_ep_list(list)
    local s = load_store()
    for _, ep in ipairs(list) do
        local p = s.pending[tostring(ep.id)]
        if p and p.type ~= nil then
            ep.user_type = tonumber(p.type) or ep.user_type
        end
    end
end

local function update_local_collection_ep_status(subject_id)
    local s = load_store()
    local sid_key = tostring(subject_id)
    local ep_rec = s.episodes[sid_key]
    if not ep_rec or type(ep_rec.list) ~= "table" then return end
    local watched = 0
    for _, ep in ipairs(ep_rec.list) do
        if tonumber(ep.user_type) == 2 then
            watched = watched + 1
        end
    end
    for _, col_page in pairs(s.collections) do
        if type(col_page) == "table" and type(col_page.data) == "table" then
            for _, row in ipairs(col_page.data) do
                local sid = tonumber(row.subject_id or (row.subject and row.subject.id))
                if sid == tonumber(subject_id) then
                    row.ep_status = watched
                end
            end
        end
    end
end

local function set_local_episode_type(subject_id, ep_id, target_type, sort_num, title_label)
    local s = load_store()
    local sid_key = tostring(subject_id)
    local ep_rec = s.episodes[sid_key]
    if ep_rec and type(ep_rec.list) == "table" then
        for _, ep in ipairs(ep_rec.list) do
            if tonumber(ep.id) == tonumber(ep_id) then
                ep.user_type = target_type
                break
            end
        end
        update_local_collection_ep_status(subject_id)
    end
    s.pending[tostring(ep_id)] = {
        ep_id = tonumber(ep_id),
        subject_id = tonumber(subject_id),
        type = tonumber(target_type),
        sort = tonumber(sort_num) or 0,
        title = title_label or "",
        ts = os.time(),
    }
    save_store()
end

local function clear_pending_ep(ep_id)
    local s = load_store()
    local k = tostring(ep_id)
    if s.pending[k] ~= nil then
        s.pending[k] = nil
        save_store()
    end
end

local function all_episodes_watched(subject_id)
    local s = load_store()
    local ep_rec = s.episodes[tostring(subject_id)]
    if not ep_rec or type(ep_rec.list) ~= "table" or #ep_rec.list == 0 then
        return false
    end
    for _, ep in ipairs(ep_rec.list) do
        if tonumber(ep.user_type) ~= 2 then
            return false
        end
    end
    return true
end

local function is_subject_in_watching(subject_id)
    local s = load_store()
    local target_sid = tonumber(subject_id)
    for k, col_page in pairs(s.collections) do
        if k:match("^3:") and type(col_page) == "table" and type(col_page.data) == "table" then
            for _, row in ipairs(col_page.data) do
                local sid = tonumber(row.subject_id or (row.subject and row.subject.id))
                if sid == target_sid then
                    return true
                end
            end
        end
    end
    return false
end

local function move_subject_local(subject_id, new_col_type)
    local s = load_store()
    local target_sid = tonumber(subject_id)
    local moved_row = nil
    for _, col_page in pairs(s.collections) do
        if type(col_page) == "table" and type(col_page.data) == "table" then
            for i = #col_page.data, 1, -1 do
                local row = col_page.data[i]
                local sid = tonumber(row.subject_id or (row.subject and row.subject.id))
                if sid == target_sid then
                    if not moved_row then moved_row = row end
                    table.remove(col_page.data, i)
                    if col_page.total and col_page.total > 0 then
                        col_page.total = col_page.total - 1
                    end
                end
            end
        end
    end
    if moved_row then
        moved_row.type = new_col_type
        local dst_key = string.format("%d:0", new_col_type)
        if type(s.collections[dst_key]) ~= "table" then
            s.collections[dst_key] = { total = 0, data = {}, updated_at = os.time() }
        end
        if type(s.collections[dst_key].data) ~= "table" then
            s.collections[dst_key].data = {}
        end
        table.insert(s.collections[dst_key].data, 1, moved_row)
        s.collections[dst_key].total = (tonumber(s.collections[dst_key].total) or 0) + 1
        update_local_collection_ep_status(subject_id)
    end
    if new_col_type == 2 or new_col_type == 3 then
        state.watching_cache[subject_id] = true
    else
        state.watching_cache[subject_id] = nil
    end
    save_store()
end

local function find_local_collection_row(subject_id)
    local s = load_store()
    local target_sid = tonumber(subject_id)
    for k, col_page in pairs(s.collections) do
        if type(col_page) == "table" and type(col_page.data) == "table" then
            for _, row in ipairs(col_page.data) do
                local sid = tonumber(row.subject_id or (row.subject and row.subject.id))
                if sid == target_sid then
                    return row, tonumber(k:match("^(%d+):"))
                end
            end
        end
    end
    return nil, nil
end

local function ensure_subject_in_local_collection(subject_id, col_type, entry, ep_status_hint, subject_hint)
    local s = load_store()
    local target_sid = tonumber(subject_id)
    if not target_sid then return end
    local existing, cur_type = find_local_collection_row(target_sid)
    if existing then
        if cur_type and cur_type ~= col_type then
            move_subject_local(target_sid, col_type)
        end
        return
    end
    local dst_key = string.format("%d:0", col_type)
    if type(s.collections[dst_key]) ~= "table" then
        s.collections[dst_key] = { total = 0, data = {}, updated_at = os.time() }
    end
    if type(s.collections[dst_key].data) ~= "table" then
        s.collections[dst_key].data = {}
    end
    local subj = {}
    if type(subject_hint) == "table" then
        subj = subject_hint
    end
    subj.id = tonumber(subj.id) or target_sid
    if (not subj.name or subj.name == "") and entry and entry.name then
        subj.name = entry.name
    end
    if (not subj.name_cn or subj.name_cn == "") and entry then
        subj.name_cn = entry.name_cn or entry.title or ""
    end
    local new_row = {
        subject_id = target_sid,
        type = col_type,
        ep_status = tonumber(ep_status_hint) or 0,
        rate = 0,
        subject = subj,
    }
    table.insert(s.collections[dst_key].data, 1, new_row)
    s.collections[dst_key].total = (tonumber(s.collections[dst_key].total) or 0) + 1
    update_local_collection_ep_status(target_sid)
    save_store()
end

local function get_local_ep_map(subject_id)
    local s = load_store()
    local ep_rec = s.episodes[tostring(subject_id)]
    if not ep_rec or type(ep_rec.list) ~= "table" or #ep_rec.list == 0 then
        return nil
    end
    local map = {}
    for _, ep in ipairs(ep_rec.list) do
        local info = { id = ep.id, name = ep.name or "" }
        if ep.sort ~= nil then map[tonumber(ep.sort)] = info end
        if ep.ep ~= nil and map[tonumber(ep.ep)] == nil then map[tonumber(ep.ep)] = info end
    end
    return map
end

local function normalize_key(name)
    local k = (name or ""):lower()
    for _, ch in ipairs({ ";", "；", ":", "：", "，", "。", "（", "）", "【", "】", "　", "—", "–" }) do
        k = k:gsub(ch, " ")
    end
    k = k:gsub("[%s%.%_]+", " ")
    return trim(k)
end

-- 用于跨源别名匹配（更宽松，不改动既有 normalize_key 键以保留旧缓存兼容）
local function loose_key(name)
    local k = (name or ""):lower()
    for _, ch in ipairs({ ";", "；", ":", "：", "，", "。", "！", "!", "？", "?", "·", "・", "（", "）", "【", "】", "　", "—", "–", "-", "~", "～", "'", "\"" }) do
        k = k:gsub(ch, " ")
    end
    -- 去掉中文/日文常见括号标注与季数/画质后缀词（仅在独立出现或结尾时）
    for _, tag in ipairs({ "无修版", "无修", "日语版", "日语", "国语版", "国语", "中字", "简体", "繁体", "双语", "bd", "tv", "uncensored" }) do
        k = k:gsub("%s+" .. tag .. "$", "")
    end
    k = k:gsub("[%s%.%_]+", "")
    return k
end

-- 读取 ani_cli.lua 写入的当前源 ID；校验 media_title 防止本地文件误用旧值
local function get_current_source_id()
    local sid = mp.get_property("user-data/ani_cli/source_id")
    local mt = mp.get_property("user-data/ani_cli/media_title")
    local cur = mp.get_property("media-title")
    if sid and sid ~= "" and mt and mt ~= "" and cur == mt then
        return sid
    end
    return nil
end

local function lookup_binding(cache, show_name, source_id)
    if type(cache) ~= "table" then return nil, nil end
    -- 1. 源 ID 精确绑定优先 (id:xf:123 / id:al:456 ...)
    if source_id and source_id ~= "" then
        local by_id = cache["id:" .. source_id]
        if type(by_id) == "table" and by_id.subject_id then
            return by_id, "source_id"
        end
    end
    -- 2. 标题精确匹配（兼容既有 bangumi-cache.json）
    if show_name and show_name ~= "" then
        local by_title = cache[normalize_key(show_name)]
        if type(by_title) == "table" and by_title.subject_id then
            return by_title, "title"
        end
        -- 3. 跨源宽松匹配（复用已绑定条目的日文原名/中文名/旧标题）
        local lk = loose_key(show_name)
        if #lk >= 2 then
            for k, entry in pairs(cache) do
                if type(entry) == "table" and entry.subject_id then
                    local cand_cn = loose_key(entry.name_cn)
                    local cand_jp = loose_key(entry.name)
                    local cand_k = (type(k) == "string" and k:sub(1, 3) ~= "id:") and loose_key(k) or ""
                    if (cand_cn ~= "" and cand_cn == lk)
                        or (cand_jp ~= "" and cand_jp == lk)
                        or (cand_k ~= "" and cand_k == lk) then
                        return entry, "alias"
                    end
                end
            end
        end
    end
    return nil, nil
end

local function parse_media()
    local title = mp.get_property("media-title") or mp.get_property("filename/no-ext") or ""
    local video_exts = {
        mkv = true, mp4 = true, avi = true, webm = true,
        mov = true, flv = true, ts = true, m4v = true, wmv = true,
    }
    local file_ext = title:match("%.([%w]+)$")
    if file_ext and video_exts[file_ext:lower()] then
        title = title:sub(1, -(#file_ext + 2))
    end
    local non_ep_nums = { ["264"] = true, ["265"] = true, ["480"] = true, ["720"] = true, ["1080"] = true, ["2160"] = true }
    title = title:gsub("%[(.-)%]", function(inner)
        local digits = inner:match("^%s*(%d+)%s*$")
        if digits and #digits <= 3 and not non_ep_nums[digits] then
            return " - " .. digits .. " "
        end
        return " "
    end)
    title = title:gsub("%b()", " ")

    local function clean_text(s)
        s = s:gsub("[%.%_]+", " "):gsub("%s+", " ")
        return (s:gsub("^[%s%-:]+", ""):gsub("[%s%-:]+$", ""))
    end

    local name, ep
    -- ani-cli 格式: "Steins;Gate 0 Episode 9"
    name, ep = title:match("^(.-)%s+[Ee][Pp][Ii][Ss][Oo][Dd][Ee]%s+(%d+%.?%d*)")
    if not name then
        -- "Show.S01E03"
        name, ep = title:match("^(.-)[%.%s_%-]+[Ss]%d+[Ee](%d+%.?%d*)")
    end
    if not name then
        -- "Show EP03" / "Show E03"
        name, ep = title:match("^(.-)[%.%s_%-]+[Ee][Pp]?(%d+%.?%d*)")
    end
    if not name then
        -- "Show - 03"
        name, ep = title:match("^(.-)%s+%-%s+(%d+%.?%d*)")
    end

    if name and ep then
        name = clean_text(name)
        return name, tonumber(ep)
    end
    return clean_text(title), nil
end

local function is_valid_token()
    return opts.access_token and trim(opts.access_token) ~= ""
end

local function api_request(method, path, body_tbl, need_auth, callback, attempt)
    attempt = attempt or 1
    local max_attempts = 1 + math.max(0, tonumber(opts.retries) or 0)
    local args = {
        "curl", "-sS",
        "--connect-timeout", "10",
        "--max-time", tostring(opts.timeout),
        "-X", method,
        "-H", "User-Agent: " .. opts.user_agent,
        "-H", "Accept: application/json",
    }
    if need_auth then
        table.insert(args, "-H")
        table.insert(args, "Authorization: Bearer " .. trim(opts.access_token))
    end
    if body_tbl ~= nil then
        local json_body = utils.format_json(body_tbl)
        table.insert(args, "-H")
        table.insert(args, "Content-Type: application/json")
        table.insert(args, "-d")
        table.insert(args, json_body)
    end
    table.insert(args, "-w")
    table.insert(args, "\n%{http_code}")
    table.insert(args, API_BASE .. path)

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            local err = first_line(result and result.stderr)
            if attempt < max_attempts then
                msg.warn(string.format("Bangumi 请求失败，准备第 %d/%d 次重试: %s %s (%s)",
                    attempt + 1, max_attempts, method, path, err ~= "" and err or "network error"))
                osd(string.format("Bangumi 网络波动，正在重试 (%d/%d)…", attempt + 1, max_attempts), 2)
                mp.add_timeout(1, function()
                    api_request(method, path, body_tbl, need_auth, callback, attempt + 1)
                end)
                return
            end
            callback(nil, 0, err ~= "" and err or "网络请求失败")
            return
        end
        local raw = result.stdout or ""
        local body, code_str = raw:match("^(.*)\n(%d%d%d)$")
        local code = tonumber(code_str)
        if not code then
            code = tonumber(raw:match("(%d%d%d)$")) or 0
            body = raw
        end
        callback(body or "", code, nil)
    end)
end

local function parse_api_error(body, code)
    if code == 401 then
        return "Access Token 无效或已过期 (401)"
    end
    local parsed = utils.parse_json(body or "")
    if parsed and (parsed.description or parsed.title) then
        return string.format("%s (%d)", tostring(parsed.description or parsed.title), code)
    end
    return "HTTP " .. tostring(code)
end

local function display_subject_name(entry)
    if not entry then return "未知条目" end
    if entry.name_cn and entry.name_cn ~= "" then
        return entry.name_cn
    end
    return entry.name or tostring(entry.subject_id or "")
end

local function fetch_episodes(subject_id, offset, acc, callback)
    local path = string.format("/v0/episodes?subject_id=%d&type=0&limit=100&offset=%d", subject_id, offset)
    api_request("GET", path, nil, false, function(body, code, net_err)
        if net_err then
            callback(nil, net_err)
            return
        end
        if code < 200 or code >= 300 then
            callback(nil, parse_api_error(body, code))
            return
        end
        local data = utils.parse_json(body)
        if not data or type(data.data) ~= "table" then
            callback(nil, "剧集响应解析失败")
            return
        end
        for _, ep in ipairs(data.data) do
            if ep.id then
                local info = {
                    id = ep.id,
                    name = (ep.name_cn and ep.name_cn ~= "") and ep.name_cn or (ep.name or ""),
                }
                if ep.sort ~= nil then acc[tonumber(ep.sort)] = info end
                if ep.ep ~= nil and acc[tonumber(ep.ep)] == nil then acc[tonumber(ep.ep)] = info end
            end
        end
        local total = tonumber(data.total) or 0
        if offset + #data.data < total and #data.data > 0 then
            fetch_episodes(subject_id, offset + #data.data, acc, callback)
        else
            state.ep_cache[subject_id] = acc
            callback(acc, nil)
        end
    end)
end

local function get_episode_map(subject_id, callback)
    if state.ep_cache[subject_id] then
        callback(state.ep_cache[subject_id], nil)
        return
    end
    local local_map = get_local_ep_map(subject_id)
    if local_map then
        state.ep_cache[subject_id] = local_map
        callback(local_map, nil)
        return
    end
    fetch_episodes(subject_id, 0, {}, callback)
end

local function ensure_watching(subject_id, callback, entry)
    if not opts.set_watching or state.watching_cache[subject_id] then
        callback(true, nil)
        return
    end
    api_request("GET", string.format("/v0/users/-/collections/%d", subject_id), nil, true, function(body, code, net_err)
        if net_err then
            callback(false, net_err)
            return
        end
        local is_new = (code == 404)
        local prev_ep_status = nil
        local prev_subject = nil
        if code == 200 then
            local data = utils.parse_json(body)
            local col_type = data and tonumber(data.type)
            prev_ep_status = data and tonumber(data.ep_status)
            prev_subject = data and data.subject
            -- 2=看过, 3=在看 -> 保留原有状态/评分/标签，若本地缺失则补写到对应分类
            if col_type == 2 or col_type == 3 then
                state.watching_cache[subject_id] = true
                ensure_subject_in_local_collection(subject_id, col_type, entry, prev_ep_status, prev_subject)
                callback(true, nil)
                return
            end
        elseif code ~= 404 then
            callback(false, parse_api_error(body, code))
            return
        end
        api_request("POST", string.format("/v0/users/-/collections/%d", subject_id), { type = 3 }, true, function(pbody, pcode, pnet)
            if pnet then
                callback(false, pnet)
                return
            end
            if pcode >= 200 and pcode < 300 then
                state.watching_cache[subject_id] = true
                -- 同步补写入本地「在看」列表（未收藏的新番直接记入，无需再手动拉取）
                ensure_subject_in_local_collection(
                    subject_id,
                    3,
                    entry,
                    is_new and 1 or (prev_ep_status or 0),
                    prev_subject
                )
                callback(true, nil)
            else
                callback(false, parse_api_error(pbody, pcode))
            end
        end)
    end)
end

local function sync_episode(is_auto)
    if not is_valid_token() then
        if not is_auto then
            osd("请先在 script-opts/bangumi.conf 填写 access_token", 5)
        end
        return
    end
    if state.syncing or state.synced then
        if not is_auto and state.synced then
            osd("当前集已同步过", 3)
        end
        return
    end

    local show_name, ep_num = parse_media()
    if show_name == "" or not ep_num then
        if not is_auto then
            osd("无法从标题识别番名和集数", 4)
        end
        return
    end

    local source_id = get_current_source_id()
    local cache = load_cache()
    local entry = lookup_binding(cache, show_name, source_id)
    if not entry or not entry.subject_id then
        if not is_auto then
            osd("尚未绑定 Bangumi 条目，请先按 " .. opts.key_bind .. " 搜索绑定", 4)
        elseif not state.hinted_unbound then
            state.hinted_unbound = true
            osd("未绑定 Bangumi 条目，按 " .. opts.key_bind .. " 绑定后可自动同步", 4)
        end
        return
    end

    local my_seq = state.file_seq
    state.syncing = true
    if is_auto then
        osd(string.format("已达 %.0f%%，正在自动同步: %s 第 %g 集…", opts.sync_threshold * 100, display_subject_name(entry), ep_num), 4)
    else
        osd(string.format("正在同步: %s 第 %g 集…", display_subject_name(entry), ep_num), 5)
    end

    get_episode_map(entry.subject_id, function(ep_map, ep_err)
        if my_seq ~= state.file_seq then return end
        if ep_err or not ep_map then
            state.syncing = false
            if is_auto then state.auto_failed = true end
            msg.error("获取剧集失败: " .. tostring(ep_err))
            osd("Bangumi 获取剧集失败: " .. tostring(ep_err), 4)
            return
        end

        local ep_info = ep_map[ep_num]
        if not ep_info or not ep_info.id then
            state.syncing = false
            if is_auto then state.auto_failed = true end
            osd(string.format("未在 Bangumi 条目中找到第 %g 集", ep_num), 4)
            return
        end

        -- 先写入本地存档与待同步队列，确保进度不丢且界面立即更新
        set_local_episode_type(entry.subject_id, ep_info.id, 2, ep_num, display_subject_name(entry))
        state.synced = true
        if ui.open and ui.current_ep and ui.current_ep.subject_id == entry.subject_id then
            render_episodes()
        end

        ensure_watching(entry.subject_id, function(ok, col_err)
            if my_seq ~= state.file_seq then return end
            if not ok then
                state.syncing = false
                if is_auto then state.auto_failed = true end
                msg.error("更新收藏状态失败: " .. tostring(col_err))
                osd(string.format("已存本地，上传失败（待同步: %d）\n%s", count_pending(), tostring(col_err)), 5)
                return
            end

            local ep_path = string.format("/v0/users/-/collections/-/episodes/%d", ep_info.id)
            api_request("PUT", ep_path, { type = 2 }, true, function(body, code, net_err)
                if my_seq ~= state.file_seq then return end
                state.syncing = false
                if net_err then
                    if is_auto then state.auto_failed = true end
                    msg.error("同步单集失败: " .. net_err)
                    osd(string.format("已存本地，上传失败（待同步: %d）\n%s", count_pending(), net_err), 5)
                    return
                end
                if code >= 200 and code < 300 then
                    clear_pending_ep(ep_info.id)
                    if ui.open and ui.current_ep and ui.current_ep.subject_id == entry.subject_id then
                        render_episodes()
                    end
                    local ep_label = (ep_info.name ~= "" and (" " .. ep_info.name) or "")
                    local msg_text = string.format("已同步看过: %s 第 %g 集%s", display_subject_name(entry), ep_num, ep_label)
                    if all_episodes_watched(entry.subject_id) and is_subject_in_watching(entry.subject_id) then
                        msg_text = msg_text .. "\n全部集数已看完！可按 " .. opts.key_panel .. " 在分集页底部「移动分类 → 看过」"
                    end
                    osd(msg_text, 5)
                else
                    if is_auto then state.auto_failed = true end
                    local err = parse_api_error(body, code)
                    msg.error("同步单集失败: " .. err)
                    osd(string.format("已存本地，上传失败（待同步: %d）\n%s", count_pending(), err), 5)
                end
            end)
        end, entry)
    end)
end

local function search_and_bind(query, bind_key, bind_source_id)
    query = trim(query)
    if query == "" then
        osd("关键词为空", 3)
        return
    end
    osd("正在搜索 Bangumi: " .. query .. "…", 8)
    api_request("POST", "/v0/search/subjects?limit=15", {
        keyword = query,
        filter = { type = { 2 } },
    }, false, function(body, code, net_err)
        if net_err then
            msg.error("搜索 Bangumi 失败: " .. net_err)
            osd("搜索 Bangumi 失败: " .. net_err, 4)
            return
        end
        if code < 200 or code >= 300 then
            local err = parse_api_error(body, code)
            msg.error("搜索 Bangumi 失败: " .. err)
            osd("搜索 Bangumi 失败: " .. err, 4)
            return
        end
        local data = utils.parse_json(body)
        local list = data and data.data
        if type(list) ~= "table" or #list == 0 then
            osd("Bangumi 未找到条目: " .. query, 4)
            return
        end

        local items = {}
        local display = {}
        for _, s in ipairs(list) do
            if s.id then
                local label = (s.name_cn and s.name_cn ~= "") and s.name_cn or (s.name or "")
                if s.name and s.name ~= "" and s.name ~= label then
                    label = label .. " (" .. s.name .. ")"
                end
                local date = s.date and s.date:sub(1, 4) or ""
                if date ~= "" then
                    label = label .. " [" .. date .. "]"
                end
                table.insert(items, {
                    subject_id = s.id,
                    name = s.name or "",
                    name_cn = s.name_cn or "",
                })
                table.insert(display, label)
            end
        end

        input.select({
            prompt = "绑定 Bangumi 条目 (" .. query .. "): ",
            items = display,
            submit = function(idx)
                local chosen = idx and items[idx]
                if not chosen then return end
                local cache = load_cache()
                if bind_key and bind_key ~= "" then
                    cache[bind_key] = chosen
                end
                if bind_source_id and bind_source_id ~= "" then
                    cache["id:" .. bind_source_id] = chosen
                end
                if save_cache(cache) then
                    state.ep_cache[chosen.subject_id] = nil
                    state.hinted_unbound = false
                    state.auto_failed = false
                    state.synced = false
                    local extra = (bind_source_id and bind_source_id ~= "") and (" [源ID: " .. bind_source_id .. "]") or ""
                    osd(string.format("已绑定: %s (ID:%d)%s\n(后续集数将自动同步，按 %s 可立即同步)", display_subject_name(chosen), chosen.subject_id, extra, opts.key_sync), 5)
                else
                    osd("保存绑定缓存失败", 4)
                end
            end,
        })
    end)
end

local function open_bind()
    local show_name, _ = parse_media()
    if show_name == "" then
        osd("当前没有可识别的视频标题", 3)
        return
    end
    local bind_key = normalize_key(show_name)
    local bind_source_id = get_current_source_id()
    input.get({
        prompt = "搜索 Bangumi 条目: ",
        default_text = show_name,
        submit = function(text)
            input.terminate()
            search_and_bind(text, bind_key, bind_source_id)
        end,
    })
end

-- 等按键松开再打开输入框，避免 Ctrl+b 按下瞬间把字符 'b' 误输入进去
local function on_bind_key(event)
    if event and event.event ~= "up" and event.event ~= "press" then
        return
    end
    mp.add_timeout(0.02, open_bind)
end

local function show_status()
    local show_name, ep_num = parse_media()
    if show_name == "" then
        osd("当前未加载视频", 3)
        return
    end
    local source_id = get_current_source_id()
    local cache = load_cache()
    local entry, match_kind = lookup_binding(cache, show_name, source_id)
    local kind_labels = { source_id = "源ID精确", title = "标题匹配", alias = "跨源别名" }
    local lines = {
        "识别标题: " .. show_name .. (ep_num and ("  第 " .. tostring(ep_num) .. " 集") or " (未识别集数)"),
        "Token: " .. (is_valid_token() and "已配置" or "未配置"),
    }
    if source_id then
        table.insert(lines, "当前源ID: " .. source_id)
    end
    if entry and entry.subject_id then
        local mtag = match_kind and kind_labels[match_kind] or "已绑定"
        table.insert(lines, string.format("绑定条目: %s (ID:%d · %s)", display_subject_name(entry), entry.subject_id, mtag))
        table.insert(lines, "同步状态: " .. (state.synced and "已同步看过" or (state.syncing and "同步中…" or "未同步")))
    else
        table.insert(lines, "绑定条目: 未绑定 (按 " .. opts.key_bind .. " 绑定)")
    end
    osd(table.concat(lines, "\n"), 5)
end

local function on_file_loaded()
    state.file_seq = state.file_seq + 1
    state.synced = false
    state.syncing = false
    state.hinted_unbound = false
    state.auto_failed = false
    state.show_name, state.ep_num = parse_media()
    state.show_key = state.show_name ~= "" and normalize_key(state.show_name) or nil
end

mp.register_event("file-loaded", on_file_loaded)

mp.add_periodic_timer(2, function()
    if not opts.auto_sync or not is_valid_token() then return end
    if state.synced or state.syncing or state.auto_failed then return end
    if mp.get_property_bool("pause", true) then return end
    local duration = mp.get_property_number("duration")
    if not duration or duration < 60 then return end
    local pct = mp.get_property_number("percent-pos")
    if not pct then return end
    if pct >= (opts.sync_threshold * 100) then
        sync_episode(true)
    end
end)

local function url_encode(str)
    return ((str or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function open_browser(url)
    if not url or url == "" then return end
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        detach = true,
        args = { "xdg-open", url },
    }, function() end)
end

-- ===================== uosc 现代化 Bangumi 面板 =====================

local PANEL_TYPE = "bangumi-panel"
local COL_TYPES = {
    { type = 3, label = "在看", icon = "play_circle" },
    { type = 2, label = "看过", icon = "check_circle" },
    { type = 1, label = "想看", icon = "bookmark" },
    { type = 4, label = "搁置", icon = "pause_circle_outline" },
    { type = 5, label = "抛弃", icon = "cancel" },
}
local COL_META = {}
for _, c in ipairs(COL_TYPES) do
    COL_META[c.type] = c
end

ui = {
    open = false,
    seq = 0,
    last_col = nil,   -- { col_type, offset }
    current_ep = nil, -- { subject_id, title, name, name_cn, col_type, offset, list }
    pushing = false,
    pulling = false,
}

local function send_uosc_menu(data)
    data.type = PANEL_TYPE
    -- 注意: uosc 的 Menu:update 会重建 root 对象，因此每次 update-menu 也必须携带 callback
    data.callback = { "bangumi_sync", "menu-event" }
    -- uosc 仅在 open-menu 时绑定 bind_keys，因此这里统一声明 space 供分集页切换已看/未看
    if data.bind_keys == nil then
        data.bind_keys = { "space" }
    end
    if not ui.open then
        ui.open = true
        mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(data))
    else
        mp.commandv("script-message-to", "uosc", "update-menu", utils.format_json(data))
    end
end

local function close_uosc_menu()
    if ui.open then
        ui.open = false
        mp.commandv("script-message-to", "uosc", "close-menu", PANEL_TYPE)
    end
end

local function get_bound_subject_id()
    local show_name, _ = parse_media()
    if show_name == "" then return nil end
    local entry = lookup_binding(load_cache(), show_name, get_current_source_id())
    return entry and entry.subject_id or nil
end

local function render_loading(title_text)
    send_uosc_menu({
        title = title_text or "Bangumi",
        search_style = "disabled",
        items = {
            { title = "正在加载…", icon = "spinner", align = "center", muted = true, italic = true, selectable = false },
        },
    })
end

local function render_error_card(title_text, err_text, back_value)
    local items = {}
    if back_value then
        table.insert(items, {
            title = "返回",
            icon = "arrow_back",
            keep_open = true,
            value = back_value,
        })
    end
    table.insert(items, {
        title = err_text or "请求失败",
        align = "center",
        muted = true,
        italic = true,
        selectable = false,
    })
    send_uosc_menu({
        title = title_text or "Bangumi",
        search_style = "disabled",
        items = items,
    })
end

local function render_home()
    ui.seq = ui.seq + 1
    if not is_valid_token() then
        send_uosc_menu({
            title = "Bangumi 番组计划",
            footnote = "前往 next.bgm.tv/demo/access-token 生成 Token",
            search_style = "disabled",
            items = {
                {
                    title = "尚未配置 access_token",
                    icon = "info",
                    align = "center",
                    bold = true,
                    selectable = false,
                },
                {
                    title = "请在 script-opts/bangumi.conf 中填写 access_token",
                    align = "center",
                    muted = true,
                    selectable = false,
                },
                { separator = true, selectable = false },
                {
                    title = "打开 Token 生成页面",
                    icon = "open_in_new",
                    value = { action = "open_url", url = "https://next.bgm.tv/demo/access-token" },
                },
            },
        })
        return
    end

    local s = load_store()
    local pending_n = count_pending()
    local items = {}
    for _, c in ipairs(COL_TYPES) do
        local page0 = s.collections[string.format("%d:0", c.type)]
        local hint = ""
        if page0 and page0.total ~= nil then
            hint = tostring(page0.total)
        end
        table.insert(items, {
            title = c.label,
            hint = hint,
            icon = c.icon,
            bold = (c.type == 3),
            keep_open = true,
            value = { action = "open_collection", col_type = c.type, offset = 0 },
        })
    end
    table.insert(items, { separator = true, selectable = false })
    if pending_n > 0 then
        table.insert(items, {
            title = string.format("上传待同步进度 (%d)", pending_n),
            hint = ui.pushing and "上传中…" or "补传离线/失败记录",
            icon = "done_all",
            active = true,
            bold = true,
            keep_open = true,
            value = { action = "push_pending" },
        })
    end
    table.insert(items, {
        title = "从 Bangumi 拉取全部收藏",
        hint = ui.pulling and "拉取中…" or "覆盖本地列表缓存",
        icon = "refresh",
        keep_open = true,
        value = { action = "pull_all" },
    })
    table.insert(items, {
        title = "绑定当前视频到 Bangumi",
        hint = opts.key_bind,
        icon = "link",
        value = { action = "bind_current" },
    })
    table.insert(items, {
        title = "当前播放同步状态",
        hint = opts.key_status,
        icon = "info",
        value = { action = "show_status" },
    })

    local footnote = "纯本地秒开 · 手动拉取更新 · Esc 关闭"
    if s.me and s.me.nickname then
        footnote = "已登录: " .. s.me.nickname .. "  ·  " .. footnote
    end

    send_uosc_menu({
        title = "Bangumi 番组计划",
        footnote = footnote,
        search_style = "on_demand",
        items = items,
    })
end

local function fetch_me(callback, force)
    local s = load_store()
    if not force and s.me and s.me.username then
        callback(s.me, nil)
        return
    end
    api_request("GET", "/v0/me", nil, true, function(body, code, net_err)
        if net_err then
            callback(nil, net_err)
            return
        end
        if code < 200 or code >= 300 then
            callback(nil, parse_api_error(body, code))
            return
        end
        local data = utils.parse_json(body)
        if not data or not data.username then
            callback(nil, "获取用户信息失败")
            return
        end
        s.me = {
            username = tostring(data.username),
            nickname = (data.nickname and data.nickname ~= "") and tostring(data.nickname) or tostring(data.username),
        }
        save_store()
        callback(s.me, nil)
    end)
end

local function get_airdate_summary(subject_id, today)
    local s = load_store()
    local ep_rec = s.episodes[tostring(subject_id)]
    if not ep_rec or type(ep_rec.list) ~= "table" or #ep_rec.list == 0 then
        return nil
    end
    today = today or os.date("%Y-%m-%d")
    local total = #ep_rec.list
    local aired = 0
    local watched = 0
    local unwatched_aired = 0
    local next_ep = nil
    for _, ep in ipairs(ep_rec.list) do
        local is_watched = (tonumber(ep.user_type) == 2)
        if is_watched then
            watched = watched + 1
        end
        local ad = ep.airdate or ""
        if ad:match("^%d%d%d%d%-%d%d%-%d%d$") then
            if ad <= today then
                aired = aired + 1
                if not is_watched then
                    unwatched_aired = unwatched_aired + 1
                end
            elseif not next_ep or ad < next_ep.airdate then
                next_ep = { sort = ep.sort, airdate = ad }
            end
        end
    end
    return {
        total = total,
        aired = aired,
        watched = watched,
        unwatched_aired = unwatched_aired,
        next_ep = next_ep,
    }
end

local function format_anilist_countdown(al)
    if type(al) ~= "table" or not al.next_ep or not al.next_airing_at then
        return nil
    end
    local diff = (tonumber(al.next_airing_at) or 0) - os.time()
    local ep = tonumber(al.next_ep) or 0
    if diff <= 0 then
        return string.format("%g集已更新", ep)
    end
    if diff < 3600 then
        return string.format("%g集 %d分后", ep, math.max(1, math.floor(diff / 60)))
    end
    if diff < 86400 then
        return string.format("%g集 %d时%d分后", ep, math.floor(diff / 3600), math.floor((diff % 3600) / 60))
    end
    return string.format("%g集 %d天%d时后", ep, math.floor(diff / 86400), math.floor((diff % 86400) / 3600))
end

local function fetch_anilist_meta(search_term, subject_id, callback)
    if not opts.enable_anilist or not search_term or trim(search_term) == "" then
        callback(nil, "未启用 AniList 或关键词为空")
        return
    end
    local gql = "query($s:String){Media(search:$s,type:ANIME){id title{english romaji native} nextAiringEpisode{episode airingAt}}}"
    local payload = utils.format_json({
        query = gql,
        variables = { s = trim(search_term) },
    })
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            "curl", "-sS",
            "--connect-timeout", "8",
            "--max-time", "12",
            "-X", "POST",
            "-H", "Content-Type: application/json",
            "-H", "Accept: application/json",
            "-H", "User-Agent: " .. opts.user_agent,
            "-d", payload,
            opts.anilist_api,
        },
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            local err = first_line(result and result.stderr)
            callback(nil, err ~= "" and err or "AniList 请求失败")
            return
        end
        local parsed = utils.parse_json(result.stdout or "")
        local media = parsed and parsed.data and parsed.data.Media
        if type(media) ~= "table" then
            callback(nil, "AniList 未匹配到条目")
            return
        end
        local t = media.title or {}
        local next_air = media.nextAiringEpisode or {}
        local rec = {
            id = tonumber(media.id),
            english = (type(t.english) == "string") and t.english or "",
            romaji = (type(t.romaji) == "string") and t.romaji or "",
            next_ep = tonumber(next_air.episode),
            next_airing_at = tonumber(next_air.airingAt),
            updated_at = os.time(),
        }
        if subject_id then
            local s = load_store()
            local sid_key = tostring(subject_id)
            s.anilist[sid_key] = rec
            local best = (rec.english ~= "") and rec.english or rec.romaji
            if best ~= "" then
                s.aliases[sid_key] = best
            end
            save_store()
        end
        callback(rec, nil)
    end)
end

local function render_collection(col_type, offset, payload)
    local meta = COL_META[col_type] or { label = "收藏", icon = "bookmark" }
    local list = payload.data or {}
    local total = tonumber(payload.total) or #list
    local bound_id = get_bound_subject_id()
    local today = os.date("%Y-%m-%d")

    local items = {}

    if #list == 0 then
        table.insert(items, {
            title = "这里还没有条目",
            align = "center",
            muted = true,
            italic = true,
            selectable = false,
        })
    else
        for _, col in ipairs(list) do
            local subj = col.subject or {}
            local sid = tonumber(col.subject_id or subj.id)
            local name_cn = subj.name_cn or ""
            local name = subj.name or ""
            local display_name = name_cn ~= "" and name_cn or (name ~= "" and name or tostring(sid))
            local ep_status = tonumber(col.ep_status) or 0
            local eps_total = tonumber(subj.eps) or 0
            local rate = tonumber(col.rate) or 0

            local hints = {}
            if eps_total > 0 then
                table.insert(hints, string.format("%d/%d", ep_status, eps_total))
            elseif ep_status > 0 then
                table.insert(hints, string.format("看到 %d 集", ep_status))
            end
            if col_type == 3 and sid then
                local al_cd = format_anilist_countdown(load_store().anilist[tostring(sid)])
                local air = get_airdate_summary(sid, today)
                if air and air.aired > 0 then
                    if air.aired < air.total then
                        if air.unwatched_aired > 0 then
                            table.insert(hints, string.format("更至%d集 (待看%d)", air.aired, air.unwatched_aired))
                        elseif al_cd then
                            table.insert(hints, "已追平 · " .. al_cd)
                        elseif air.next_ep then
                            local mmdd = air.next_ep.airdate:sub(6)
                            table.insert(hints, string.format("已追平 · %g集 %s", tonumber(air.next_ep.sort) or 0, mmdd))
                        else
                            table.insert(hints, string.format("已追平 (%d/%d)", air.aired, air.total))
                        end
                    elseif air.unwatched_aired > 0 then
                        table.insert(hints, "已完结")
                    end
                elseif al_cd then
                    table.insert(hints, al_cd)
                end
            end
            if rate > 0 then
                table.insert(hints, string.format("★%d", rate))
            end

            if sid then
                table.insert(items, {
                    title = display_name,
                    hint = table.concat(hints, " · "),
                    icon = meta.icon,
                    active = (bound_id ~= nil and sid == bound_id),
                    bold = (bound_id ~= nil and sid == bound_id),
                    keep_open = true,
                    value = {
                        action = "open_episodes",
                        subject_id = sid,
                        title = display_name,
                        name = name,
                        name_cn = name_cn,
                        col_type = col_type,
                        offset = offset,
                    },
                    actions = {
                        { name = "open_anicli", icon = "play_arrow", label = "在 ani-cli 搜索" },
                        { name = "open_browser", icon = "open_in_new", label = "在浏览器打开" },
                    },
                })
            end
        end
    end

    if offset > 0 or offset + 50 < total then
        table.insert(items, { separator = true, selectable = false })
        if offset > 0 then
            table.insert(items, {
                title = "上一页",
                align = "center",
                bold = true,
                icon = "navigate_before",
                keep_open = true,
                value = { action = "open_collection", col_type = col_type, offset = math.max(0, offset - 50) },
            })
        end
        if offset + 50 < total then
            table.insert(items, {
                title = "下一页",
                align = "center",
                bold = true,
                icon = "navigate_next",
                keep_open = true,
                value = { action = "open_collection", col_type = col_type, offset = offset + 50 },
            })
        end
    end

    table.insert(items, { separator = true, selectable = false })
    table.insert(items, {
        title = "从 Bangumi 重新拉取此列表",
        icon = "refresh",
        keep_open = true,
        value = { action = "pull_collection", col_type = col_type, offset = offset },
    })
    table.insert(items, {
        title = "返回分类",
        icon = "arrow_back",
        keep_open = true,
        value = { action = "home" },
    })

    send_uosc_menu({
        title = string.format("Bangumi · %s (%d)", meta.label, total),
        footnote = "本地缓存秒开 · 回车查看分集 · 右侧按钮搜 ani-cli / 打开网页",
        search_style = "on_demand",
        items = items,
    })
end

local function fetch_collection_page(col_type, offset, force_me, callback)
    fetch_me(function(me, me_err)
        if me_err or not me then
            callback(nil, me_err or "登录信息获取失败")
            return
        end
        local path = string.format(
            "/v0/users/%s/collections?subject_type=2&type=%d&limit=50&offset=%d",
            url_encode(me.username), col_type, offset
        )
        api_request("GET", path, nil, true, function(body, code, net_err)
            if net_err then
                callback(nil, net_err)
                return
            end
            if code < 200 or code >= 300 then
                callback(nil, parse_api_error(body, code))
                return
            end
            local data = utils.parse_json(body)
            if not data or type(data.data) ~= "table" then
                callback(nil, "收藏列表解析失败")
                return
            end
            data.updated_at = os.time()
            local s = load_store()
            s.collections[string.format("%d:%d", col_type, offset)] = data
            save_store()
            callback(data, nil)
        end)
    end, force_me)
end

local function open_collection(col_type, offset, force_refresh)
    local meta = COL_META[col_type] or { label = "收藏", icon = "bookmark" }
    offset = offset or 0
    ui.last_col = { col_type = col_type, offset = offset }
    local s = load_store()
    local cache_key = string.format("%d:%d", col_type, offset)
    if not force_refresh and s.collections[cache_key] then
        render_collection(col_type, offset, s.collections[cache_key])
        return
    end

    ui.seq = ui.seq + 1
    local my_seq = ui.seq
    osd(string.format("正在拉取「%s」列表…", meta.label), 6)
    render_loading("Bangumi · " .. meta.label)

    fetch_collection_page(col_type, offset, force_refresh, function(data, err)
        if err or not data then
            osd(string.format("拉取「%s」失败: %s", meta.label, tostring(err or "未知错误")), 4)
            if my_seq == ui.seq and ui.open then
                render_error_card("Bangumi · " .. meta.label, err or "拉取失败", { action = "home" })
            end
            return
        end
        osd(string.format("拉取成功: 「%s」共 %d 条", meta.label, tonumber(data.total) or #(data.data or {})), 3)
        if my_seq == ui.seq and ui.open then
            render_collection(col_type, offset, data)
        end
    end)
end

local function fetch_user_episodes(subject_id, offset, acc, callback)
    local path = string.format(
        "/v0/users/-/collections/%d/episodes?episode_type=0&limit=100&offset=%d",
        subject_id, offset
    )
    api_request("GET", path, nil, true, function(body, code, net_err)
        if net_err then
            callback(nil, net_err)
            return
        end
        if code < 200 or code >= 300 then
            callback(nil, parse_api_error(body, code))
            return
        end
        local data = utils.parse_json(body)
        if not data or type(data.data) ~= "table" then
            callback(nil, "分集进度解析失败")
            return
        end
        for _, row in ipairs(data.data) do
            local ep = row.episode or {}
            local ep_id = tonumber(ep.id)
            if ep_id then
                table.insert(acc, {
                    id = ep_id,
                    sort = tonumber(ep.sort) or tonumber(ep.ep) or 0,
                    ep = tonumber(ep.ep),
                    name = (ep.name_cn and ep.name_cn ~= "") and ep.name_cn or (ep.name or ""),
                    airdate = ep.airdate or "",
                    user_type = tonumber(row.type) or 0,
                })
            end
        end
        local total = tonumber(data.total) or 0
        if offset + #data.data < total and #data.data > 0 then
            fetch_user_episodes(subject_id, offset + #data.data, acc, callback)
        else
            table.sort(acc, function(a, b) return a.sort < b.sort end)
            callback(acc, nil)
        end
    end)
end

render_episodes = function()
    local cur = ui.current_ep
    if not cur then
        render_home()
        return
    end
    local meta = COL_META[cur.col_type] or { label = "列表" }
    local today = os.date("%Y-%m-%d")
    local watched_count = 0
    local aired_count = 0
    for _, ep in ipairs(cur.list) do
        if ep.user_type == 2 then
            watched_count = watched_count + 1
        end
        local ad = ep.airdate or ""
        if ad:match("^%d%d%d%d%-%d%d%-%d%d$") and ad <= today then
            aired_count = aired_count + 1
        end
    end

    local items = {}

    if #cur.list == 0 then
        table.insert(items, {
            title = "暂无本篇剧集信息",
            align = "center",
            muted = true,
            italic = true,
            selectable = false,
        })
    else
        for i, ep in ipairs(cur.list) do
            local ep_num_label
            if ep.sort < 10 and ep.sort == math.floor(ep.sort) then
                ep_num_label = string.format("EP %02d", ep.sort)
            elseif ep.sort == math.floor(ep.sort) then
                ep_num_label = string.format("EP %d", ep.sort)
            else
                ep_num_label = string.format("EP %g", ep.sort)
            end
            local title = ep_num_label .. (ep.name ~= "" and (" · " .. ep.name) or "")
            local is_watched = (ep.user_type == 2)
            local ad = ep.airdate or ""
            local has_date = ad:match("^%d%d%d%d%-%d%d%-%d%d$") ~= nil
            local icon = "radio_button_unchecked"
            local status_hint = "未看"
            local muted = false
            if is_watched then
                icon = "check_circle"
                status_hint = "已看"
            elseif ep.user_type == 1 then
                icon = "bookmark"
                status_hint = "想看"
            elseif ep.user_type == 3 then
                icon = "cancel"
                status_hint = "抛弃"
                muted = true
            elseif has_date then
                if ad == today then
                    status_hint = "今日播出"
                elseif ad < today then
                    status_hint = "已播出"
                else
                    status_hint = "未播出"
                    muted = true
                end
            end
            if ad ~= "" then
                status_hint = status_hint .. " · " .. ad
            end
            if load_store().pending[tostring(ep.id)] then
                status_hint = status_hint .. " · 待同步"
            end
            table.insert(items, {
                title = title,
                hint = status_hint,
                icon = icon,
                active = is_watched,
                bold = is_watched,
                muted = muted,
                keep_open = true,
                value = {
                    action = "play_episode",
                    index = i,
                    ep_sort = ep.sort,
                    name_cn = cur.name_cn,
                    name = cur.name,
                    title = cur.title,
                    subject_id = cur.subject_id,
                },
                actions = {
                    {
                        name = "toggle_episode",
                        icon = is_watched and "radio_button_unchecked" or "check_circle",
                        label = is_watched and "取消已看" or "标记已看",
                    },
                },
            })
        end
    end

    local pending_n = count_pending()
    table.insert(items, { separator = true, selectable = false })
    if pending_n > 0 then
        table.insert(items, {
            title = string.format("上传待同步进度 (%d)", pending_n),
            icon = "done_all",
            active = true,
            keep_open = true,
            value = { action = "push_pending" },
        })
    end
    table.insert(items, {
        title = string.format("移动分类（当前: %s）", meta.label),
        icon = "bookmark",
        keep_open = true,
        value = { action = "open_move_category" },
    })
    table.insert(items, {
        title = "从 Bangumi 重新拉取此番分集",
        icon = "refresh",
        keep_open = true,
        value = {
            action = "pull_episodes",
            subject_id = cur.subject_id,
            title = cur.title,
            name = cur.name,
            name_cn = cur.name_cn,
            col_type = cur.col_type,
            offset = cur.offset,
        },
    })
    if opts.enable_anilist then
        local al = load_store().anilist[tostring(cur.subject_id)]
        local al_hint = format_anilist_countdown(al) or (al and al.english ~= "" and al.english or "英文名 + 倒计时")
        table.insert(items, {
            title = "从 AniList 刷新英文名与倒计时",
            hint = al_hint,
            icon = "schedule",
            keep_open = true,
            value = {
                action = "refresh_anilist",
                subject_id = cur.subject_id,
                name = cur.name,
                name_cn = cur.name_cn,
                title = cur.title,
            },
        })
    end
    table.insert(items, {
        title = "在 ani-cli 搜索播放此番",
        icon = "play_arrow",
        value = { action = "play_anicli", subject_id = cur.subject_id, name_cn = cur.name_cn, name = cur.name, title = cur.title },
    })
    table.insert(items, {
        title = "在浏览器打开条目页",
        icon = "open_in_new",
        value = { action = "open_url", url = "https://bgm.tv/subject/" .. tostring(cur.subject_id) },
    })
    table.insert(items, {
        title = "返回" .. meta.label,
        icon = "arrow_back",
        keep_open = true,
        value = { action = "open_collection", col_type = cur.col_type, offset = cur.offset },
    })

    local ep_title
    if aired_count > 0 and aired_count < #cur.list then
        ep_title = string.format("%s  (已看 %d / 已出 %d / 共 %d)", cur.title, watched_count, aired_count, #cur.list)
    else
        ep_title = string.format("%s  (%d/%d)", cur.title, watched_count, #cur.list)
    end
    send_uosc_menu({
        title = ep_title,
        footnote = "回车播放此集 · Space / Shift+Enter / 右侧按钮 切换已看 · 灰字为未播出",
        search_style = "disabled",
        bind_keys = { "space" },
        items = items,
    })
end

local function open_episodes(val, force_refresh)
    local s = load_store()
    local sid_key = tostring(val.subject_id)
    local cached = s.episodes[sid_key]
    if not force_refresh and cached and type(cached.list) == "table" then
        ui.current_ep = {
            subject_id = val.subject_id,
            title = val.title,
            name = val.name or "",
            name_cn = val.name_cn or "",
            col_type = val.col_type,
            offset = val.offset,
            list = cached.list,
        }
        render_episodes()
        return
    end

    ui.seq = ui.seq + 1
    local my_seq = ui.seq
    local show_label = val.title or "分集进度"
    osd(string.format("正在拉取分集: %s…", show_label), 6)
    render_loading(show_label)
    fetch_user_episodes(val.subject_id, 0, {}, function(list, err)
        if err or not list then
            osd(string.format("拉取分集失败: %s\n%s", show_label, tostring(err or "未知错误")), 4)
            if my_seq == ui.seq and ui.open then
                render_error_card(
                    show_label,
                    err or "获取分集失败",
                    { action = "open_collection", col_type = val.col_type, offset = val.offset }
                )
            end
            return
        end
        -- 保留尚未上传成功的本地待同步进度，避免被拉取静默覆盖
        apply_pending_to_ep_list(list)
        s.episodes[sid_key] = { list = list, updated_at = os.time() }
        state.ep_cache[val.subject_id] = nil
        update_local_collection_ep_status(val.subject_id)
        save_store()
        osd(string.format("拉取成功: %s（共 %d 集）", show_label, #list), 3)
        if my_seq == ui.seq and ui.open then
            ui.current_ep = {
                subject_id = val.subject_id,
                title = val.title,
                name = val.name or "",
                name_cn = val.name_cn or "",
                col_type = val.col_type,
                offset = val.offset,
                list = list,
            }
            render_episodes()
        end
    end)
end

local ep_op_seq = {}
local ep_debounce_timers = {}

local function toggle_episode_at(idx)
    local cur = ui.current_ep
    if not cur or not cur.list[idx] then return end
    local ep = cur.list[idx]
    local target_type = (ep.user_type == 2) and 0 or 2

    -- 先写本地存档 + 立即刷新高亮（0ms 响应）
    set_local_episode_type(cur.subject_id, ep.id, target_type, ep.sort, cur.title)
    local bound_id = get_bound_subject_id()
    if bound_id == cur.subject_id and state.ep_num == ep.sort then
        state.synced = (target_type == 2)
    end
    render_episodes()

    -- 若「在看」的全部本篇集数都已标记为看过，提示可移到「看过」
    if target_type == 2 and cur.col_type == 3 and all_episodes_watched(cur.subject_id) then
        osd("全部集数已看完！可在底部「移动分类 → 看过」", 5)
    end

    -- 递增单集序号并做 0.4s 防抖：手滑误按再立即取消时不会发出多余/乱序请求
    local my_seq = (ep_op_seq[ep.id] or 0) + 1
    ep_op_seq[ep.id] = my_seq
    if ep_debounce_timers[ep.id] then
        ep_debounce_timers[ep.id]:kill()
        ep_debounce_timers[ep.id] = nil
    end

    local function upload_now()
        ep_debounce_timers[ep.id] = nil
        if ep_op_seq[ep.id] ~= my_seq then return end
        local action_label = (target_type == 2) and "已看" or "未看"
        osd(string.format("正在上传: %s EP %g → %s…", cur.title, ep.sort, action_label), 4)

        local function do_put()
            if ep_op_seq[ep.id] ~= my_seq then return end
            local ep_path = string.format("/v0/users/-/collections/-/episodes/%d", ep.id)
            api_request("PUT", ep_path, { type = target_type }, true, function(body, code, net_err)
                if ep_op_seq[ep.id] ~= my_seq then return end
                if net_err then
                    osd(string.format("上传失败（待同步: %d）: %s EP %g\n%s", count_pending(), cur.title, ep.sort, net_err), 4)
                    return
                end
                if code >= 200 and code < 300 then
                    clear_pending_ep(ep.id)
                    osd(string.format("上传成功: %s EP %g（%s）", cur.title, ep.sort, action_label), 3)
                    if ui.open and ui.current_ep == cur then
                        render_episodes()
                    end
                else
                    osd(string.format("上传失败（待同步: %d）: %s EP %g\n%s", count_pending(), cur.title, ep.sort, parse_api_error(body, code)), 4)
                end
            end)
        end

        if target_type == 2 then
            ensure_watching(cur.subject_id, function(ok, col_err)
                if ep_op_seq[ep.id] ~= my_seq then return end
                if not ok then
                    osd(string.format("已存本地，在看状态上传失败（待同步: %d）\n%s", count_pending(), tostring(col_err)), 4)
                    return
                end
                do_put()
            end, cur)
        else
            do_put()
        end
    end

    ep_debounce_timers[ep.id] = mp.add_timeout(0.4, upload_now)
end

local function render_move_category()
    local cur = ui.current_ep
    if not cur then
        render_home()
        return
    end
    local items = {}
    for _, c in ipairs(COL_TYPES) do
        local is_cur = (c.type == cur.col_type)
        table.insert(items, {
            title = c.label,
            hint = is_cur and "当前" or "",
            icon = c.icon,
            active = is_cur,
            bold = is_cur,
            keep_open = true,
            value = { action = "move_category", col_type = c.type },
        })
    end
    table.insert(items, { separator = true, selectable = false })
    table.insert(items, {
        title = "返回分集",
        icon = "arrow_back",
        keep_open = true,
        value = { action = "back_to_episodes" },
    })
    send_uosc_menu({
        title = "移动分类 · " .. cur.title,
        footnote = "回车移动到目标分类（保留原有评分/标签/短评）",
        search_style = "disabled",
        items = items,
    })
end

local function move_subject_category(new_col_type)
    local cur = ui.current_ep
    if not cur then return end
    local meta = COL_META[new_col_type] or { label = "分类" }
    if new_col_type == cur.col_type then
        render_episodes()
        return
    end

    -- 先更新本地存档并切回分集视图（0ms 响应）
    move_subject_local(cur.subject_id, new_col_type)
    cur.col_type = new_col_type
    cur.offset = 0
    render_episodes()
    osd(string.format("正在将「%s」移动到「%s」…", cur.title, meta.label), 3)

    local path = string.format("/v0/users/-/collections/%d", cur.subject_id)
    api_request("PATCH", path, { type = new_col_type }, true, function(body, code, net_err)
        if net_err then
            msg.error("移动分类失败: " .. net_err)
            osd(string.format("已改本地，上传分类失败: %s", net_err), 5)
            return
        end
        if code >= 200 and code < 300 then
            osd(string.format("已移动到「%s」: %s", meta.label, cur.title), 3)
        else
            local err = parse_api_error(body, code)
            msg.error("移动分类失败: " .. err)
            osd(string.format("已改本地，上传分类失败: %s", err), 5)
        end
    end)
end

local function push_pending()
    if ui.pushing then
        osd("正在上传待同步队列…", 2)
        return
    end
    local s = load_store()
    local queue = {}
    for _, p in pairs(s.pending) do
        table.insert(queue, p)
    end
    if #queue == 0 then
        osd("没有待同步的记录", 2)
        return
    end
    table.sort(queue, function(a, b) return (a.ts or 0) < (b.ts or 0) end)

    ui.pushing = true
    local ok_count, fail_count = 0, 0
    osd(string.format("开始上传 %d 条待同步进度…", #queue), 5)

    local function step(i)
        if i > #queue then
            ui.pushing = false
            osd(string.format("待同步完成: 成功 %d，失败 %d（剩余: %d）", ok_count, fail_count, count_pending()), 4)
            if ui.open then
                if ui.current_ep then
                    render_episodes()
                else
                    render_home()
                end
            end
            return
        end
        local item = queue[i]
        local function do_put()
            local ep_path = string.format("/v0/users/-/collections/-/episodes/%d", item.ep_id)
            api_request("PUT", ep_path, { type = item.type }, true, function(body, code, net_err)
                if not net_err and code >= 200 and code < 300 then
                    clear_pending_ep(item.ep_id)
                    ok_count = ok_count + 1
                else
                    fail_count = fail_count + 1
                    msg.warn("待同步上传失败: " .. tostring(net_err or parse_api_error(body, code)))
                end
                step(i + 1)
            end)
        end
        if item.type == 2 then
            ensure_watching(item.subject_id, function(ok, col_err)
                if not ok then
                    fail_count = fail_count + 1
                    msg.warn("待同步更新在看失败: " .. tostring(col_err))
                    step(i + 1)
                    return
                end
                do_put()
            end, { subject_id = item.subject_id, name_cn = item.title })
        else
            do_put()
        end
    end
    step(1)
end

local function pull_all_collections()
    if ui.pulling then
        osd("正在拉取全部收藏…", 2)
        return
    end
    ui.pulling = true
    ui.seq = ui.seq + 1
    local my_seq = ui.seq
    state.watching_cache = {}
    osd("正在从 Bangumi 拉取全部收藏…", 10)
    if ui.open then render_loading("正在拉取全部收藏…") end

    local ok_count, fail_count = 0, 0
    local function step(i)
        if i > #COL_TYPES then
            ui.pulling = false
            local summary = string.format("拉取完成: 成功 %d/%d 分类", ok_count, #COL_TYPES)
            if fail_count > 0 then
                summary = summary .. string.format("，失败 %d", fail_count)
            end
            osd(summary, 4)
            if ui.open and my_seq == ui.seq then
                render_home()
            end
            return
        end
        local c = COL_TYPES[i]
        fetch_collection_page(c.type, 0, (i == 1), function(data, err)
            if data then
                ok_count = ok_count + 1
            else
                fail_count = fail_count + 1
                msg.warn("拉取分类失败 (" .. c.label .. "): " .. tostring(err))
            end
            step(i + 1)
        end)
    end
    step(1)
end

local function is_latin_title(s)
    if type(s) ~= "string" then return false end
    local t = trim(s)
    if #t < 2 then return false end
    return t:match("^[\32-\126]+$") ~= nil and t:match("%a") ~= nil
end

local function extract_english_alias(infobox)
    if type(infobox) ~= "table" then return "" end
    local explicit = nil
    local candidates = {}
    for _, item in ipairs(infobox) do
        local key = tostring(item.key or "")
        local val = item.value
        local is_en_key = (key == "英文名" or key:lower() == "english name" or key:lower() == "english")
        if is_en_key or key == "别名" then
            local vals = {}
            if type(val) == "string" then
                table.insert(vals, val)
            elseif type(val) == "table" then
                for _, entry in ipairs(val) do
                    if type(entry) == "table" and type(entry.v) == "string" then
                        table.insert(vals, entry.v)
                    elseif type(entry) == "string" then
                        table.insert(vals, entry)
                    end
                end
            end
            for _, v in ipairs(vals) do
                local t = trim(v)
                if is_latin_title(t) then
                    if is_en_key and not explicit then
                        explicit = t
                    elseif not is_en_key then
                        table.insert(candidates, t)
                    end
                end
            end
        end
    end
    if explicit then return explicit end
    if #candidates == 0 then return "" end
    -- 多个拉丁别名时优先较短的英文译名（如 "Nia Liston: The Merciless Maiden" 优于超长罗马音）
    table.sort(candidates, function(a, b) return #a < #b end)
    return candidates[1]
end

local function launch_anicli_search(query, target_ep, cn_query)
    local ep_arg = (target_ep ~= nil and tostring(target_ep) ~= "") and tostring(target_ep) or ""
    local cn_arg = (cn_query and cn_query ~= "") and cn_query or ""
    if cn_arg ~= "" then
        mp.commandv("script-message-to", "ani_cli", "search", query, ep_arg, cn_arg)
    elseif ep_arg ~= "" then
        mp.commandv("script-message-to", "ani_cli", "search", query, ep_arg)
    else
        mp.commandv("script-message-to", "ani_cli", "search", query)
    end
end

local function notify_and_launch(primary, fallback, target_ep, name_cn)
    local q = (primary and primary ~= "") and primary or fallback
    local cn = (name_cn and name_cn ~= "") and name_cn or ""
    if cn ~= "" and cn ~= q then
        osd(string.format("搜番: Miruro用「%s」 / 中文源用「%s」", q, cn), 3)
    elseif primary and primary ~= "" then
        osd("使用英文名搜索: " .. q, 2)
    else
        osd("未找到英文名，使用原名搜索: " .. q, 3)
    end
    launch_anicli_search(q, target_ep, cn)
end

local function trigger_anicli_search(name_cn, name, title, target_ep, subject_id)
    local fallback = (name and name ~= "") and name or ((title and title ~= "") and title or (name_cn or ""))
    close_uosc_menu()

    local sid_key = subject_id and tostring(subject_id) or nil
    if sid_key then
        local s = load_store()
        local cached = s.aliases[sid_key]
        if cached ~= nil then
            notify_and_launch(cached, fallback, target_ep, name_cn)
            return
        end

        local function fallback_to_bangumi()
            osd("正在从 Bangumi 获取英文名…", 4)
            api_request("GET", "/v0/subjects/" .. sid_key, nil, false, function(body, code, net_err)
                local en = ""
                if not net_err and code >= 200 and code < 300 then
                    local data = utils.parse_json(body)
                    en = extract_english_alias(data and data.infobox)
                    s.aliases[sid_key] = en
                    save_store()
                else
                    msg.warn("获取 Bangumi 英文名失败: " .. tostring(net_err or parse_api_error(body, code)))
                end
                notify_and_launch(en, fallback, target_ep, name_cn)
            end)
        end

        if opts.enable_anilist then
            osd("正在从 AniList 获取英文名…", 4)
            fetch_anilist_meta(fallback, subject_id, function(rec, al_err)
                if rec then
                    local best = (rec.english ~= "") and rec.english or rec.romaji
                    if best ~= "" then
                        notify_and_launch(best, fallback, target_ep, name_cn)
                        return
                    end
                else
                    msg.warn("AniList 查询失败，回退 Bangumi: " .. tostring(al_err))
                end
                fallback_to_bangumi()
            end)
            return
        end

        fallback_to_bangumi()
        return
    end

    notify_and_launch("", fallback, target_ep, name_cn)
end

local function open_panel()
    if ui.open then
        close_uosc_menu()
        return
    end
    render_home()
end

mp.register_script_message("menu-event", function(raw)
    local ev = utils.parse_json(raw or "")
    if not ev then return end
    if ev.type == "close" then
        ui.open = false
        ui.seq = ui.seq + 1
        return
    end
    if ev.type == "key" then
        if ev.id == "space" and ui.current_ep and ev.selected_item
            and type(ev.selected_item.value) == "table"
            and ev.selected_item.value.action == "play_episode" then
            toggle_episode_at(ev.selected_item.value.index)
        end
        return
    end
    if ev.type ~= "activate" or type(ev.value) ~= "table" then
        return
    end
    local val = ev.value
    if ev.action == "open_browser" and val.subject_id then
        open_browser("https://bgm.tv/subject/" .. tostring(val.subject_id))
        return
    end
    if ev.action == "open_anicli" then
        trigger_anicli_search(val.name_cn, val.name, val.title, nil, val.subject_id)
        return
    end
    if ev.action == "toggle_episode" and val.index then
        toggle_episode_at(val.index)
        return
    end
    local act = val.action
    if act == "home" then
        ui.current_ep = nil
        render_home()
    elseif act == "open_collection" then
        ui.current_ep = nil
        open_collection(val.col_type, val.offset or 0, false)
    elseif act == "pull_collection" then
        ui.current_ep = nil
        open_collection(val.col_type, val.offset or 0, true)
    elseif act == "open_episodes" then
        open_episodes(val, false)
    elseif act == "pull_episodes" then
        open_episodes(val, true)
    elseif act == "play_episode" then
        if ev.shift then
            toggle_episode_at(val.index)
        else
            trigger_anicli_search(val.name_cn, val.name, val.title, val.ep_sort, val.subject_id)
        end
    elseif act == "toggle_episode" then
        toggle_episode_at(val.index)
    elseif act == "open_move_category" then
        render_move_category()
    elseif act == "move_category" then
        move_subject_category(val.col_type)
    elseif act == "back_to_episodes" then
        render_episodes()
    elseif act == "push_pending" then
        push_pending()
    elseif act == "pull_all" then
        pull_all_collections()
    elseif act == "refresh_anilist" then
        local q = (val.name and val.name ~= "") and val.name or ((val.title and val.title ~= "") and val.title or val.name_cn)
        osd("正在从 AniList 刷新英文名与倒计时…", 4)
        fetch_anilist_meta(q, val.subject_id, function(rec, err)
            if err or not rec then
                osd("AniList 刷新失败: " .. tostring(err or "未知错误"), 4)
                return
            end
            local label = (rec.english ~= "") and rec.english or (rec.romaji ~= "" and rec.romaji or "无英文名")
            local cd = format_anilist_countdown(rec)
            osd("AniList 已更新: " .. label .. (cd and ("\n" .. cd) or ""), 4)
            if ui.open and ui.current_ep and ui.current_ep.subject_id == val.subject_id then
                render_episodes()
            end
        end)
    elseif act == "play_anicli" then
        trigger_anicli_search(val.name_cn, val.name, val.title, nil, val.subject_id)
    elseif act == "open_url" then
        open_browser(val.url)
    elseif act == "bind_current" then
        close_uosc_menu()
        mp.add_timeout(0.05, open_bind)
    elseif act == "show_status" then
        close_uosc_menu()
        show_status()
    end
end)

mp.add_key_binding(opts.key_bind, "bind", on_bind_key, { complex = true })
mp.add_key_binding(opts.key_sync, "sync", function() sync_episode(false) end)
mp.add_key_binding(opts.key_panel, "panel", open_panel)
mp.add_key_binding(opts.key_status, "status", show_status)
