-- anilist_sync.lua - 将 mpv 播放进度同步到 AniList (GraphQL API)
-- 配置:   script-opts/anilist.conf (已加入 .gitignore 防止 token 泄露)
-- 依赖:   curl, uosc
-- 特点:
--   - 播放 miruro 源时自动读取 user-data/ani_cli/source_id (al:<id>)，免绑定全自动同步
--   - 支持自动复用 Bangumi 已绑定条目的 AniList ID（来自 bangumi-state.json）
--   - 支持本地优先缓存 + 离线待同步队列 + 删除收藏 (DeleteMediaListEntry)
--   - 播到 80% 自动同步时保护云端「看过/搁置/抛弃」与更高进度不回退
--
-- 快捷键 (在 input.conf 中显式绑定，避免与 l / L / Bangumi 键位冲突):
--   Ctrl+l        搜索并绑定当前番剧的 AniList 条目
--   Alt+l         立即同步当前集到 AniList
--   Ctrl+Shift+l  打开 AniList 现代化 uosc 面板
--   Alt+Shift+l   查看当前视频的 AniList 匹配与同步状态

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local input = require("mp.input")
local options = require("mp.options")

local opts = {
    access_token = "",
    api_url = "https://graphql.anilist.co",
    user_agent = "mpv-anilist-sync/1.0 (https://github.com/Chamomile-zh/mpv-conf)",
    auto_sync = true,
    sync_threshold = 0.80,
    set_watching = true,
    bridge_bangumi = true,
    cache_file = "~~/anilist-cache.json",
    state_file = "~~/anilist-state.json",
    bgm_cache_file = "~~/bangumi-cache.json",
    bgm_state_file = "~~/bangumi-state.json",
    timeout = 15,
    retries = 1,
    key_bind = "Ctrl+l",
    key_sync = "Alt+l",
    key_panel = "Ctrl+Shift+l",
    key_status = "Alt+Shift+l",
}

options.read_options(opts, "anilist")

local PANEL_TYPE = "anilist-panel"

local STATUS_DEFS = {
    { id = "CURRENT", label = "在看", icon = "play_circle" },
    { id = "PLANNING", label = "想看", icon = "bookmark" },
    { id = "COMPLETED", label = "看过", icon = "check_circle" },
    { id = "PAUSED", label = "搁置", icon = "pause_circle_outline" },
    { id = "DROPPED", label = "抛弃", icon = "cancel" },
}

local STATUS_META = {}
for _, d in ipairs(STATUS_DEFS) do
    STATUS_META[d.id] = d
end

local state = {
    file_seq = 0,
    synced = false,
    syncing = false,
    hinted_unbound = false,
    auto_failed = false,
    show_name = nil,
    ep_num = nil,
}

local ui = {
    open = false,
    seq = 0,
    current_status = nil,
    current_media = nil,
    confirm_delete = false,
    pulling = false,
    pushing = false,
}

local store = nil

local function osd(text, sec)
    mp.osd_message("[anilist] " .. text, sec or 3)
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

local function is_valid_token()
    return opts.access_token and trim(opts.access_token) ~= ""
end

local function expand_path(p)
    return mp.command_native({ "expand-path", p })
end

local function read_json_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    local data = utils.parse_json(raw or "")
    if type(data) ~= "table" then return nil end
    return data
end

local function write_json_atomic(path, tbl)
    local tmp = path .. ".tmp"
    local encoded = utils.format_json(tbl)
    if not encoded then return false end
    local f = io.open(tmp, "wb")
    if not f then
        msg.error("无法写入文件: " .. tmp)
        return false
    end
    f:write(encoded)
    f:close()
    local ok, err = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        msg.error("替换文件失败: " .. tostring(err))
        return false
    end
    return true
end

local function load_cache()
    return read_json_file(expand_path(opts.cache_file)) or {}
end

local function save_cache(cache)
    return write_json_atomic(expand_path(opts.cache_file), cache)
end

local function load_store()
    if store then return store end
    store = { viewer = nil, lists = {}, pending = {} }
    local data = read_json_file(expand_path(opts.state_file))
    if data then
        if type(data.viewer) == "table" and data.viewer.id then
            store.viewer = data.viewer
        end
        if type(data.lists) == "table" then
            store.lists = data.lists
        end
        if type(data.pending) == "table" then
            store.pending = data.pending
        end
    end
    return store
end

local function save_store()
    if not store then return false end
    return write_json_atomic(expand_path(opts.state_file), store)
end

local function count_pending()
    local n = 0
    for _ in pairs(load_store().pending) do
        n = n + 1
    end
    return n
end

local function normalize_key(name)
    local k = (name or ""):lower()
    for _, ch in ipairs({ ";", "；", ":", "：", "，", "。", "（", "）", "【", "】", "　", "—", "–" }) do
        k = k:gsub(ch, " ")
    end
    k = k:gsub("[%s%.%_]+", " ")
    return trim(k)
end

local function loose_key(name)
    local k = (name or ""):lower()
    for _, ch in ipairs({ ";", "；", ":", "：", "，", "。", "！", "!", "？", "?", "·", "・", "（", "）", "【", "】", "　", "—", "–", "-", "~", "～", "'", "\"" }) do
        k = k:gsub(ch, " ")
    end
    for _, tag in ipairs({ "无修版", "无修", "日语版", "日语", "国语版", "国语", "中字", "简体", "繁体", "双语", "bd", "tv", "uncensored" }) do
        k = k:gsub("%s+" .. tag .. "$", "")
    end
    k = k:gsub("[%s%.%_]+", "")
    return k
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
    name, ep = title:match("^(.-)%s+[Ee][Pp][Ii][Ss][Oo][Dd][Ee]%s+(%d+%.?%d*)")
    if not name then
        name, ep = title:match("^(.-)[%.%s_%-]+[Ss]%d+[Ee](%d+%.?%d*)")
    end
    if not name then
        name, ep = title:match("^(.-)[%.%s_%-]+[Ee][Pp]?(%d+%.?%d*)")
    end
    if not name then
        name, ep = title:match("^(.-)%s+%-%s+(%d+%.?%d*)")
    end
    if name and ep then
        return clean_text(name), tonumber(ep)
    end
    return clean_text(title), nil
end

local function get_current_source_id()
    local sid = mp.get_property("user-data/ani_cli/source_id")
    local mt = mp.get_property("user-data/ani_cli/media_title")
    local cur = mp.get_property("media-title")
    if sid and sid ~= "" and mt and mt ~= "" and cur == mt then
        return sid
    end
    return nil
end

local function lookup_generic_cache(cache, show_name, source_id)
    if type(cache) ~= "table" then return nil, nil end
    if source_id and source_id ~= "" then
        local by_id = cache["id:" .. source_id]
        if type(by_id) == "table" then return by_id, "source_id" end
    end
    if show_name and show_name ~= "" then
        local by_title = cache[normalize_key(show_name)]
        if type(by_title) == "table" then return by_title, "title" end
        local lk = loose_key(show_name)
        if #lk >= 2 then
            for k, entry in pairs(cache) do
                if type(entry) == "table" then
                    local c1 = loose_key(entry.english or entry.name)
                    local c2 = loose_key(entry.romaji or entry.name_cn)
                    local c3 = loose_key(entry.native)
                    local c4 = (type(k) == "string" and k:sub(1, 3) ~= "id:") and loose_key(k) or ""
                    if (c1 ~= "" and c1 == lk) or (c2 ~= "" and c2 == lk)
                        or (c3 ~= "" and c3 == lk) or (c4 ~= "" and c4 == lk) then
                        return entry, "alias"
                    end
                end
            end
        end
    end
    return nil, nil
end

-- 解析当前播放视频的 AniList media_id（优先 miruro 的 al:<id>，其次手动绑定，最后复用 Bangumi 桥接）
local function resolve_current_media(show_name, source_id)
    -- 1. miruro 源直接携带 AniList ID，零绑定全自动
    if source_id and source_id:sub(1, 3) == "al:" then
        local al_id = tonumber(source_id:sub(4))
        if al_id then
            return { media_id = al_id, title = show_name }, "miruro"
        end
    end

    -- 2. 本地 anilist-cache.json
    local entry, kind = lookup_generic_cache(load_cache(), show_name, source_id)
    if entry and entry.media_id then
        return entry, kind
    end

    -- 3. 复用 Bangumi 已绑定且缓存过 AniList 元数据的条目
    if opts.bridge_bangumi then
        local bgm_entry = lookup_generic_cache(read_json_file(expand_path(opts.bgm_cache_file)), show_name, source_id)
        if bgm_entry and bgm_entry.subject_id then
            local bgm_state = read_json_file(expand_path(opts.bgm_state_file))
            local al = bgm_state and type(bgm_state.anilist) == "table" and bgm_state.anilist[tostring(bgm_entry.subject_id)]
            if al and tonumber(al.id) then
                return {
                    media_id = tonumber(al.id),
                    english = al.english or "",
                    romaji = al.romaji or "",
                    native = bgm_entry.name or "",
                    title = (al.english and al.english ~= "") and al.english or (al.romaji or bgm_entry.name_cn or show_name),
                }, "bangumi_bridge"
            end
        end
    end

    return nil, nil
end

local function display_media_title(m)
    if not m then return "未知条目" end
    if m.english and m.english ~= "" then return m.english end
    if m.romaji and m.romaji ~= "" then return m.romaji end
    if m.title and m.title ~= "" then return m.title end
    if m.native and m.native ~= "" then return m.native end
    return "ID:" .. tostring(m.media_id or m.id or "")
end

local function format_countdown(al)
    if not al or not al.next_ep or not al.next_airing_at then return nil end
    local diff = (tonumber(al.next_airing_at) or 0) - os.time()
    local ep = tonumber(al.next_ep) or 0
    if diff <= 0 then
        return string.format("EP %g 已更新", ep)
    end
    if diff < 3600 then
        return string.format("EP %g %d分后", ep, math.max(1, math.floor(diff / 60)))
    end
    if diff < 86400 then
        return string.format("EP %g %d时%d分后", ep, math.floor(diff / 3600), math.floor((diff % 3600) / 60))
    end
    return string.format("EP %g %d天%d时后", ep, math.floor(diff / 86400), math.floor((diff % 86400) / 3600))
end

local function gql_request(query, variables, need_auth, callback, attempt)
    attempt = attempt or 1
    local max_attempts = 1 + math.max(0, tonumber(opts.retries) or 0)
    local payload = utils.format_json({
        query = query,
        variables = variables or {},
    })
    local args = {
        "curl", "-sS",
        "--connect-timeout", "8",
        "--max-time", tostring(opts.timeout),
        "-X", "POST",
        "-H", "Content-Type: application/json",
        "-H", "Accept: application/json",
        "-H", "User-Agent: " .. opts.user_agent,
    }
    if need_auth then
        table.insert(args, "-H")
        table.insert(args, "Authorization: Bearer " .. trim(opts.access_token))
    end
    table.insert(args, "-d")
    table.insert(args, payload)
    table.insert(args, opts.api_url)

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
                osd(string.format("AniList 网络波动，正在重试 (%d/%d)…", attempt + 1, max_attempts), 2)
                mp.add_timeout(1, function()
                    gql_request(query, variables, need_auth, callback, attempt + 1)
                end)
                return
            end
            callback(nil, err ~= "" and err or "网络请求失败")
            return
        end
        local parsed = utils.parse_json(result.stdout or "")
        if not parsed then
            callback(nil, "AniList 响应解析失败")
            return
        end
        if type(parsed.errors) == "table" and #parsed.errors > 0 then
            local msg_text = parsed.errors[1].message or "GraphQL 错误"
            callback(nil, tostring(msg_text))
            return
        end
        callback(parsed.data, nil)
    end)
end

-- ===================== 本地列表辅助 =====================

local function find_local_entry(media_id)
    local s = load_store()
    local target = tonumber(media_id)
    for status, list in pairs(s.lists) do
        if type(list) == "table" then
            for idx, item in ipairs(list) do
                if tonumber(item.media_id) == target then
                    return item, status, idx
                end
            end
        end
    end
    return nil, nil, nil
end

local function upsert_local_entry(media_id, status, progress, meta)
    local s = load_store()
    local target = tonumber(media_id)
    local existing, old_status, old_idx = find_local_entry(target)
    local item = existing
    if existing and old_status and old_idx then
        if old_status ~= status then
            table.remove(s.lists[old_status], old_idx)
        end
    end
    if not item then
        item = {
            media_id = target,
            entry_id = meta and meta.entry_id or nil,
            english = meta and meta.english or "",
            romaji = meta and meta.romaji or "",
            native = meta and meta.native or "",
            episodes = meta and meta.episodes or nil,
            score = meta and meta.score or 0,
            next_ep = meta and meta.next_ep or nil,
            next_airing_at = meta and meta.next_airing_at or nil,
            progress = 0,
            status = status,
        }
    end
    if meta then
        if meta.entry_id then item.entry_id = meta.entry_id end
        if meta.english and meta.english ~= "" then item.english = meta.english end
        if meta.romaji and meta.romaji ~= "" then item.romaji = meta.romaji end
        if meta.native and meta.native ~= "" then item.native = meta.native end
        if meta.episodes then item.episodes = meta.episodes end
        if meta.next_ep then item.next_ep = meta.next_ep end
        if meta.next_airing_at then item.next_airing_at = meta.next_airing_at end
    end
    item.status = status
    item.progress = tonumber(progress) or item.progress or 0

    if type(s.lists[status]) ~= "table" then
        s.lists[status] = {}
    end
    if not existing or old_status ~= status then
        table.insert(s.lists[status], 1, item)
    end
    save_store()
    return item
end

local function remove_local_entry(media_id)
    local s = load_store()
    local existing, old_status, old_idx = find_local_entry(media_id)
    if existing and old_status and old_idx then
        table.remove(s.lists[old_status], old_idx)
    end
    s.pending[tostring(media_id)] = nil
    save_store()
end

local function set_pending(media_id, status, progress, title)
    local s = load_store()
    s.pending[tostring(media_id)] = {
        media_id = tonumber(media_id),
        status = status,
        progress = tonumber(progress) or 0,
        title = title or "",
        ts = os.time(),
    }
    save_store()
end

local function clear_pending(media_id)
    local s = load_store()
    local k = tostring(media_id)
    if s.pending[k] ~= nil then
        s.pending[k] = nil
        save_store()
    end
end

-- ===================== 核心同步逻辑 =====================

local Q_MEDIA_STATUS = [[
query($id: Int) {
  Media(id: $id, type: ANIME) {
    id
    episodes
    title { english romaji native }
    nextAiringEpisode { episode airingAt }
    mediaListEntry { id status progress score }
  }
}
]]

local M_SAVE_ENTRY = [[
mutation($mediaId: Int, $status: MediaListStatus, $progress: Int) {
  SaveMediaListEntry(mediaId: $mediaId, status: $status, progress: $progress) {
    id
    status
    progress
    mediaId
  }
}
]]

local M_DELETE_ENTRY = [[
mutation($id: Int) {
  DeleteMediaListEntry(id: $id) {
    deleted
  }
}
]]

local Q_VIEWER = [[
query {
  Viewer { id name }
}
]]

local Q_LISTS = [[
query($userId: Int) {
  MediaListCollection(userId: $userId, type: ANIME) {
    lists {
      status
      entries {
        id
        status
        progress
        score
        media {
          id
          episodes
          title { english romaji native }
          nextAiringEpisode { episode airingAt }
        }
      }
    }
  }
}
]]

local Q_SEARCH = [[
query($s: String) {
  Page(perPage: 15) {
    media(search: $s, type: ANIME) {
      id
      episodes
      seasonYear
      title { english romaji native }
    }
  }
}
]]

local function sync_episode(is_auto)
    if not is_valid_token() then
        if not is_auto then
            osd("请先在 script-opts/anilist.conf 填写 access_token", 5)
        end
        return
    end
    if state.syncing or state.synced then
        if not is_auto and state.synced then
            osd("当前集已同步到 AniList", 3)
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
    local target_ep = math.floor(ep_num)
    if target_ep < 1 then return end

    local source_id = get_current_source_id()
    local entry = resolve_current_media(show_name, source_id)
    if not entry or not entry.media_id then
        if not is_auto then
            osd("未匹配到 AniList 条目，请按 " .. opts.key_bind .. " 搜索绑定", 4)
        elseif not state.hinted_unbound then
            state.hinted_unbound = true
            osd("未绑定 AniList 条目，按 " .. opts.key_bind .. " 绑定后可自动同步", 4)
        end
        return
    end

    local my_seq = state.file_seq
    state.syncing = true
    local label = display_media_title(entry)
    if is_auto then
        osd(string.format("已达 %.0f%%，正在同步 AniList: %s EP %d…", opts.sync_threshold * 100, label, target_ep), 4)
    else
        osd(string.format("正在同步 AniList: %s EP %d…", label, target_ep), 4)
    end

    -- 先查云端最新状态，避免把「看过」覆盖回「在看」或让进度倒退
    gql_request(Q_MEDIA_STATUS, { id = entry.media_id }, true, function(data, err)
        if my_seq ~= state.file_seq then return end
        if err or not data or not data.Media then
            state.syncing = false
            if is_auto then state.auto_failed = true end
            set_pending(entry.media_id, "CURRENT", target_ep, label)
            osd(string.format("AniList 同步失败（已记入待同步: %d）\n%s", count_pending(), tostring(err or "未找到条目")), 5)
            return
        end

        local m = data.Media
        local t = m.title or {}
        local na = m.nextAiringEpisode or {}
        local meta = {
            english = t.english or "",
            romaji = t.romaji or "",
            native = t.native or "",
            episodes = tonumber(m.episodes),
            next_ep = tonumber(na.episode),
            next_airing_at = tonumber(na.airingAt),
        }
        local cloud = m.mediaListEntry
        local cloud_status = cloud and cloud.status or nil
        local cloud_prog = cloud and tonumber(cloud.progress) or 0
        if cloud and cloud.id then meta.entry_id = tonumber(cloud.id) end

        local next_status = cloud_status
        if not next_status then
            next_status = "CURRENT"
        elseif next_status == "PLANNING" and opts.set_watching then
            next_status = "CURRENT"
        end
        -- COMPLETED / PAUSED / DROPPED 均保留云端原分类不覆盖

        local next_prog = math.max(cloud_prog, target_ep)
        local final_label = display_media_title(meta)

        if cloud and cloud_prog >= target_ep and next_status == cloud_status then
            state.syncing = false
            state.synced = true
            clear_pending(entry.media_id)
            upsert_local_entry(entry.media_id, cloud_status, cloud_prog, meta)
            osd(string.format("AniList 已是最新进度: %s (%d/%s)", final_label, cloud_prog, meta.episodes and tostring(meta.episodes) or "?"), 3)
            return
        end

        upsert_local_entry(entry.media_id, next_status, next_prog, meta)
        set_pending(entry.media_id, next_status, next_prog, final_label)

        gql_request(M_SAVE_ENTRY, {
            mediaId = entry.media_id,
            status = next_status,
            progress = next_prog,
        }, true, function(sdata, serr)
            if my_seq ~= state.file_seq then return end
            state.syncing = false
            if serr or not sdata or not sdata.SaveMediaListEntry then
                if is_auto then state.auto_failed = true end
                osd(string.format("已存本地，AniList 上传失败（待同步: %d）\n%s", count_pending(), tostring(serr or "保存失败")), 5)
                return
            end
            local saved = sdata.SaveMediaListEntry
            meta.entry_id = tonumber(saved.id) or meta.entry_id
            clear_pending(entry.media_id)
            upsert_local_entry(entry.media_id, saved.status, saved.progress, meta)
            state.synced = true
            local tip = string.format("AniList 同步成功: %s EP %d", final_label, tonumber(saved.progress) or next_prog)
            if meta.episodes and (tonumber(saved.progress) or 0) >= meta.episodes and saved.status == "CURRENT" then
                tip = tip .. "\n全部集数已看完！可在面板「移动分类 → 看过」"
            end
            osd(tip, 4)
        end)
    end)
end

local function search_and_bind(query, bind_key, bind_source_id)
    query = trim(query)
    if query == "" then
        osd("关键词为空", 3)
        return
    end
    osd("正在搜索 AniList: " .. query .. "…", 6)
    gql_request(Q_SEARCH, { s = query }, false, function(data, err)
        if err or not data or not data.Page or type(data.Page.media) ~= "table" then
            osd("搜索 AniList 失败: " .. tostring(err or "响应异常"), 4)
            return
        end
        local list = data.Page.media
        if #list == 0 then
            osd("AniList 未找到条目: " .. query, 4)
            return
        end
        local items = {}
        local display = {}
        for _, m in ipairs(list) do
            if m.id then
                local t = m.title or {}
                local label = (t.english and t.english ~= "") and t.english or (t.romaji or t.native or tostring(m.id))
                if t.native and t.native ~= "" and t.native ~= label then
                    label = label .. " (" .. t.native .. ")"
                end
                if m.seasonYear then
                    label = label .. " [" .. tostring(m.seasonYear) .. "]"
                end
                table.insert(items, {
                    media_id = tonumber(m.id),
                    english = t.english or "",
                    romaji = t.romaji or "",
                    native = t.native or "",
                    episodes = tonumber(m.episodes),
                })
                table.insert(display, label)
            end
        end
        input.select({
            prompt = "绑定 AniList 条目 (" .. query .. "): ",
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
                    state.hinted_unbound = false
                    state.auto_failed = false
                    state.synced = false
                    osd(string.format("已绑定 AniList: %s (al:%d)\n(按 %s 可立即同步)", display_media_title(chosen), chosen.media_id, opts.key_sync), 5)
                else
                    osd("保存 AniList 绑定失败", 4)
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
        prompt = "搜索 AniList 条目: ",
        default_text = show_name,
        submit = function(text)
            input.terminate()
            search_and_bind(text, bind_key, bind_source_id)
        end,
    })
end

local function on_bind_key(event)
    if event and event.event ~= "up" and event.event ~= "press" then return end
    mp.add_timeout(0.02, open_bind)
end

local function show_status()
    local show_name, ep_num = parse_media()
    if show_name == "" then
        osd("当前未加载视频", 3)
        return
    end
    local source_id = get_current_source_id()
    local entry, kind = resolve_current_media(show_name, source_id)
    local kind_map = {
        miruro = "miruro 自动(al:ID)",
        source_id = "源ID精确",
        title = "标题匹配",
        alias = "跨源别名",
        bangumi_bridge = "Bangumi 桥接",
    }
    local lines = {
        "识别标题: " .. show_name .. (ep_num and ("  EP " .. tostring(ep_num)) or " (未识别集数)"),
        "Token: " .. (is_valid_token() and "已配置" or "未配置"),
    }
    if entry and entry.media_id then
        table.insert(lines, string.format("AniList: %s (al:%d · %s)", display_media_title(entry), entry.media_id, kind_map[kind] or "已匹配"))
        table.insert(lines, "同步状态: " .. (state.synced and "已同步" or (state.syncing and "同步中…" or "未同步")))
    else
        table.insert(lines, "AniList: 未匹配 (按 " .. opts.key_bind .. " 绑定)")
    end
    osd(table.concat(lines, "\n"), 5)
end

-- ===================== uosc AniList 面板 =====================

local function send_uosc_menu(data)
    data.type = PANEL_TYPE
    data.callback = { "anilist_sync", "menu-event" }
    local json = utils.format_json(data)
    if not ui.open then
        ui.open = true
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    else
        mp.commandv("script-message-to", "uosc", "update-menu", json)
    end
end

local function close_uosc_menu()
    if ui.open then
        ui.open = false
        mp.commandv("script-message-to", "uosc", "close-menu", PANEL_TYPE)
    end
end

local function open_browser(url)
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        detach = true,
        args = { "xdg-open", url },
    }, function() end)
end

local function render_home()
    ui.seq = ui.seq + 1
    ui.current_status = nil
    ui.current_media = nil
    ui.confirm_delete = false

    if not is_valid_token() then
        send_uosc_menu({
            title = "AniList",
            footnote = "配置完成后重启 mpv 即可同步",
            search_style = "disabled",
            items = {
                { title = "尚未配置 access_token", icon = "info", align = "center", bold = true, selectable = false },
                { title = "请在 script-opts/anilist.conf 中填写 access_token", align = "center", muted = true, selectable = false },
                { separator = true, selectable = false },
                {
                    title = "打开 AniList Developer 设置页",
                    icon = "open_in_new",
                    value = { action = "open_url", url = "https://anilist.co/settings/developer" },
                },
            },
        })
        return
    end

    local s = load_store()
    local pending_n = count_pending()
    local items = {}
    for _, st in ipairs(STATUS_DEFS) do
        local list = s.lists[st.id]
        local hint = type(list) == "table" and tostring(#list) or ""
        table.insert(items, {
            title = st.label,
            hint = hint,
            icon = st.icon,
            bold = (st.id == "CURRENT"),
            keep_open = true,
            value = { action = "open_list", status = st.id },
        })
    end
    table.insert(items, { separator = true, selectable = false })
    if pending_n > 0 then
        table.insert(items, {
            title = string.format("上传待同步进度 (%d)", pending_n),
            hint = ui.pushing and "上传中…" or "补传失败记录",
            icon = "done_all",
            active = true,
            bold = true,
            keep_open = true,
            value = { action = "push_pending" },
        })
    end
    table.insert(items, {
        title = "从 AniList 拉取全部列表",
        hint = ui.pulling and "拉取中…" or "覆盖本地缓存",
        icon = "refresh",
        keep_open = true,
        value = { action = "pull_all" },
    })
    table.insert(items, {
        title = "绑定当前视频到 AniList",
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
    local foot = "纯本地秒开 · 手动拉取更新 · Esc 关闭"
    if s.viewer and s.viewer.name then
        foot = "已登录: " .. s.viewer.name .. "  ·  " .. foot
    end
    send_uosc_menu({
        title = "AniList",
        footnote = foot,
        search_style = "on_demand",
        items = items,
    })
end

local function render_list(status)
    ui.current_status = status
    ui.current_media = nil
    ui.confirm_delete = false
    local meta = STATUS_META[status] or { label = status, icon = "bookmark" }
    local list = load_store().lists[status] or {}
    local pending = load_store().pending
    local cur_show = parse_media()
    local cur_entry = resolve_current_media(cur_show, get_current_source_id())
    local cur_id = cur_entry and cur_entry.media_id or nil

    local items = {}
    if #list == 0 then
        table.insert(items, {
            title = "这里还没有条目（可在首页拉取全部列表）",
            align = "center",
            muted = true,
            italic = true,
            selectable = false,
        })
    else
        for _, it in ipairs(list) do
            local prog = tonumber(it.progress) or 0
            local total = tonumber(it.episodes) or 0
            local hints = {}
            table.insert(hints, total > 0 and string.format("%d/%d", prog, total) or string.format("EP %d", prog))
            local cd = format_countdown(it)
            if cd then table.insert(hints, cd) end
            if it.score and tonumber(it.score) > 0 then
                table.insert(hints, string.format("★%g", tonumber(it.score)))
            end
            if pending[tostring(it.media_id)] then
                table.insert(hints, "待同步")
            end
            local is_cur = (cur_id ~= nil and cur_id == tonumber(it.media_id))
            table.insert(items, {
                title = display_media_title(it),
                hint = table.concat(hints, " · "),
                icon = meta.icon,
                active = is_cur,
                bold = is_cur,
                keep_open = true,
                value = { action = "open_detail", media_id = it.media_id, status = status },
                actions = {
                    { name = "play_next", icon = "play_arrow", label = "播放下一集" },
                    { name = "open_browser", icon = "open_in_new", label = "在浏览器打开" },
                },
            })
        end
    end

    table.insert(items, { separator = true, selectable = false })
    table.insert(items, {
        title = "从 AniList 重新拉取全部列表",
        icon = "refresh",
        keep_open = true,
        value = { action = "pull_all" },
    })
    table.insert(items, {
        title = "返回分类",
        icon = "arrow_back",
        keep_open = true,
        value = { action = "home" },
    })

    send_uosc_menu({
        title = string.format("AniList · %s (%d)", meta.label, #list),
        footnote = "回车管理进度/分类/删除 · 右侧按钮直接搜 ani-cli 下一集",
        search_style = "on_demand",
        items = items,
    })
end

local function render_detail(media_id)
    local item, status = find_local_entry(media_id)
    if not item then
        render_list(ui.current_status or "CURRENT")
        return
    end
    ui.current_media = item
    local meta = STATUS_META[status] or { label = status }
    local prog = tonumber(item.progress) or 0
    local total = tonumber(item.episodes) or 0
    local next_ep = prog + 1
    local cd = format_countdown(item)

    local items = {
        {
            title = string.format("播放下一集（EP %d）", next_ep),
            hint = cd or "",
            icon = "play_arrow",
            bold = true,
            value = { action = "play_next_item", media_id = item.media_id },
        },
        {
            title = string.format("进度 +1（%d → %d）", prog, next_ep),
            icon = "check_circle",
            keep_open = true,
            value = { action = "step_progress", media_id = item.media_id, delta = 1 },
        },
        {
            title = string.format("进度 -1（%d → %d）", prog, math.max(0, prog - 1)),
            icon = "radio_button_unchecked",
            keep_open = true,
            value = { action = "step_progress", media_id = item.media_id, delta = -1 },
        },
        { separator = true, selectable = false },
    }

    for _, st in ipairs(STATUS_DEFS) do
        local is_cur = (st.id == status)
        table.insert(items, {
            title = "移至: " .. st.label,
            hint = is_cur and "当前" or "",
            icon = st.icon,
            active = is_cur,
            bold = is_cur,
            keep_open = true,
            value = { action = "move_status", media_id = item.media_id, status = st.id },
        })
    end

    table.insert(items, { separator = true, selectable = false })
    if ui.confirm_delete then
        table.insert(items, {
            title = "确认从 AniList 删除此收藏（不可撤销）",
            icon = "delete",
            active = true,
            bold = true,
            keep_open = true,
            value = { action = "confirm_delete", media_id = item.media_id },
        })
    else
        table.insert(items, {
            title = "从 AniList 删除收藏",
            icon = "delete",
            keep_open = true,
            value = { action = "ask_delete", media_id = item.media_id },
        })
    end
    table.insert(items, {
        title = "在浏览器打开条目页",
        icon = "open_in_new",
        value = { action = "open_url", url = "https://anilist.co/anime/" .. tostring(item.media_id) },
    })
    table.insert(items, {
        title = "返回" .. meta.label,
        icon = "arrow_back",
        keep_open = true,
        value = { action = "open_list", status = status },
    })

    send_uosc_menu({
        title = string.format("%s  (%d/%s)", display_media_title(item), prog, total > 0 and tostring(total) or "?"),
        footnote = "本地即时生效并后台同步到 AniList",
        search_style = "disabled",
        items = items,
    })
end

local function save_entry_remote(media_id, status, progress)
    local item = find_local_entry(media_id)
    local label = display_media_title(item)
    upsert_local_entry(media_id, status, progress, item)
    set_pending(media_id, status, progress, label)
    osd(string.format("正在上传 AniList: %s → %s EP %d…", label, (STATUS_META[status] and STATUS_META[status].label or status), progress), 4)
    gql_request(M_SAVE_ENTRY, { mediaId = media_id, status = status, progress = progress }, true, function(sdata, err)
        if err or not sdata or not sdata.SaveMediaListEntry then
            osd(string.format("AniList 上传失败（待同步: %d）\n%s", count_pending(), tostring(err or "保存失败")), 4)
            return
        end
        local saved = sdata.SaveMediaListEntry
        clear_pending(media_id)
        upsert_local_entry(media_id, saved.status, saved.progress, { entry_id = tonumber(saved.id) })
        osd(string.format("AniList 上传成功: %s（EP %d）", label, tonumber(saved.progress) or progress), 3)
        if ui.open and ui.current_media and tonumber(ui.current_media.media_id) == tonumber(media_id) then
            render_detail(media_id)
        end
    end)
end

local function delete_entry_remote(media_id)
    local item = find_local_entry(media_id)
    if not item or not item.entry_id then
        osd("缺少条目 entry_id，请先拉取一次全部列表再删除", 4)
        return
    end
    local label = display_media_title(item)
    osd("正在从 AniList 删除: " .. label .. "…", 4)
    gql_request(M_DELETE_ENTRY, { id = tonumber(item.entry_id) }, true, function(data, err)
        if err or not data or not data.DeleteMediaListEntry or not data.DeleteMediaListEntry.deleted then
            osd("AniList 删除失败: " .. tostring(err or "未知错误"), 4)
            return
        end
        remove_local_entry(media_id)
        osd("已从 AniList 删除: " .. label, 3)
        if ui.open then
            render_list(ui.current_status or "CURRENT")
        end
    end)
end

local function pull_all_lists()
    if ui.pulling then
        osd("正在拉取 AniList 列表…", 2)
        return
    end
    ui.pulling = true
    osd("正在从 AniList 拉取全部列表…", 6)

    local function fetch_with_user(user_id)
        gql_request(Q_LISTS, { userId = user_id }, true, function(data, err)
            ui.pulling = false
            if err or not data or not data.MediaListCollection then
                osd("拉取 AniList 列表失败: " .. tostring(err or "响应异常"), 4)
                return
            end
            local new_lists = { CURRENT = {}, PLANNING = {}, COMPLETED = {}, PAUSED = {}, DROPPED = {} }
            local total_count = 0
            for _, group in ipairs(data.MediaListCollection.lists or {}) do
                for _, e in ipairs(group.entries or {}) do
                    local m = e.media or {}
                    local t = m.title or {}
                    local na = m.nextAiringEpisode or {}
                    local st = e.status
                    if st and new_lists[st] and m.id then
                        table.insert(new_lists[st], {
                            entry_id = tonumber(e.id),
                            media_id = tonumber(m.id),
                            status = st,
                            progress = tonumber(e.progress) or 0,
                            score = tonumber(e.score) or 0,
                            episodes = tonumber(m.episodes),
                            english = t.english or "",
                            romaji = t.romaji or "",
                            native = t.native or "",
                            next_ep = tonumber(na.episode),
                            next_airing_at = tonumber(na.airingAt),
                        })
                        total_count = total_count + 1
                    end
                end
            end
            local s = load_store()
            s.lists = new_lists
            -- 保留尚未上传成功的 pending 覆盖
            for _, p in pairs(s.pending) do
                upsert_local_entry(p.media_id, p.status, p.progress, nil)
            end
            save_store()
            osd(string.format("AniList 拉取成功: 共 %d 部番", total_count), 3)
            if ui.open then
                if ui.current_status then
                    render_list(ui.current_status)
                else
                    render_home()
                end
            end
        end)
    end

    local s = load_store()
    if s.viewer and s.viewer.id then
        fetch_with_user(tonumber(s.viewer.id))
        return
    end
    gql_request(Q_VIEWER, {}, true, function(data, err)
        if err or not data or not data.Viewer or not data.Viewer.id then
            ui.pulling = false
            osd("获取 AniList 用户信息失败: " .. tostring(err or "Token 无效"), 4)
            return
        end
        s.viewer = { id = tonumber(data.Viewer.id), name = tostring(data.Viewer.name or "") }
        save_store()
        fetch_with_user(s.viewer.id)
    end)
end

local function push_pending()
    if ui.pushing then
        osd("正在上传待同步队列…", 2)
        return
    end
    local queue = {}
    for _, p in pairs(load_store().pending) do
        table.insert(queue, p)
    end
    if #queue == 0 then
        osd("没有待同步的记录", 2)
        return
    end
    table.sort(queue, function(a, b) return (a.ts or 0) < (b.ts or 0) end)
    ui.pushing = true
    local ok_n, fail_n = 0, 0
    osd(string.format("开始上传 %d 条 AniList 待同步进度…", #queue), 4)

    local function step(i)
        if i > #queue then
            ui.pushing = false
            osd(string.format("AniList 待同步完成: 成功 %d，失败 %d（剩余: %d）", ok_n, fail_n, count_pending()), 4)
            if ui.open then render_home() end
            return
        end
        local p = queue[i]
        gql_request(M_SAVE_ENTRY, { mediaId = p.media_id, status = p.status, progress = p.progress }, true, function(sdata, err)
            if not err and sdata and sdata.SaveMediaListEntry then
                clear_pending(p.media_id)
                upsert_local_entry(p.media_id, sdata.SaveMediaListEntry.status, sdata.SaveMediaListEntry.progress, { entry_id = tonumber(sdata.SaveMediaListEntry.id) })
                ok_n = ok_n + 1
            else
                fail_n = fail_n + 1
            end
            step(i + 1)
        end)
    end
    step(1)
end

local function play_next_via_anicli(item)
    if not item then return end
    local q = (item.english and item.english ~= "") and item.english or (item.romaji or item.native or "")
    local next_ep = (tonumber(item.progress) or 0) + 1
    close_uosc_menu()
    mp.commandv("script-message-to", "ani_cli", "search", q, tostring(next_ep))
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
        if mp.get_property("user-data/uosc/menu/type") ~= PANEL_TYPE then
            ui.open = false
            ui.seq = ui.seq + 1
        end
        return
    end
    if ev.type ~= "activate" or type(ev.value) ~= "table" then return end
    local val = ev.value
    if ev.action == "open_browser" and val.media_id then
        open_browser("https://anilist.co/anime/" .. tostring(val.media_id))
        return
    end
    if ev.action == "play_next" and val.media_id then
        play_next_via_anicli(find_local_entry(val.media_id))
        return
    end
    local act = val.action
    if act == "home" then
        render_home()
    elseif act == "open_list" then
        render_list(val.status)
    elseif act == "open_detail" then
        ui.confirm_delete = false
        render_detail(val.media_id)
    elseif act == "play_next_item" then
        play_next_via_anicli(find_local_entry(val.media_id))
    elseif act == "step_progress" then
        local it = find_local_entry(val.media_id)
        if it then
            local np = math.max(0, (tonumber(it.progress) or 0) + val.delta)
            save_entry_remote(it.media_id, it.status, np)
            render_detail(it.media_id)
        end
    elseif act == "move_status" then
        local it = find_local_entry(val.media_id)
        if it and it.status ~= val.status then
            save_entry_remote(it.media_id, val.status, tonumber(it.progress) or 0)
            render_detail(it.media_id)
        end
    elseif act == "ask_delete" then
        ui.confirm_delete = true
        render_detail(val.media_id)
    elseif act == "confirm_delete" then
        ui.confirm_delete = false
        delete_entry_remote(val.media_id)
    elseif act == "pull_all" then
        pull_all_lists()
    elseif act == "push_pending" then
        push_pending()
    elseif act == "bind_current" then
        close_uosc_menu()
        mp.add_timeout(0.05, open_bind)
    elseif act == "show_status" then
        close_uosc_menu()
        show_status()
    elseif act == "open_url" then
        open_browser(val.url)
    end
end)

local function on_file_loaded()
    state.file_seq = state.file_seq + 1
    state.synced = false
    state.syncing = false
    state.hinted_unbound = false
    state.auto_failed = false
    state.show_name, state.ep_num = parse_media()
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

mp.add_key_binding(opts.key_bind, "bind", on_bind_key, { complex = true })
mp.add_key_binding(opts.key_sync, "sync", function() sync_episode(false) end)
mp.add_key_binding(opts.key_panel, "panel", open_panel)
mp.add_key_binding(opts.key_status, "status", show_status)
