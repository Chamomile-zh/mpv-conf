-- zh_sub.lua - 在 mpv 中一键搜索、下载并替换中文字幕
-- 默认快捷键:
--   Ctrl+f  自动按当前标题与集数搜索中文字幕并弹出选择菜单
--   Alt+f   手动输入关键词搜索中文字幕
--
-- 数据源: 迅雷字幕库公开接口 + SubDL + OpenSubtitles (复用 uosc 内置 ziggy-linux)
-- 配置:   script-opts/zh_sub.conf (已加入 .gitignore 防止 api_key 泄露)
-- 依赖:   curl, unzip (SubDL 解压), uosc/bin/ziggy-linux (OpenSubtitles)
-- 调试:   mpv 播放时按 z / x 可微调主字幕延迟 (±0.042s)

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local input = require("mp.input")
local options = require("mp.options")

local opts = {
    enable_xunlei = true,
    api_url = "https://api-shoulei-ssl.xunlei.com/oracle/subtitle?name=",
    user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
    enable_subdl = true,
    subdl_api_url = "https://api.subdl.com/api/v1/subtitles",
    subdl_dl_base = "https://dl.subdl.com",
    subdl_api_key = "",
    subdl_languages = "ZH,ZH_BG",
    enable_opensubtitles = true,
    os_api_key = "b0rd16N0bp7DETMpO4pYZwIqmQkZbYQr",
    os_agent = "uosc v5.13.0",
    os_languages = "zh-cn,zh-tw",
    sub_dir = "/tmp/mpv-zh-sub",
    -- 每个来源 Tab 默认最大显示结果数（设为 0 时回退使用 max_results）
    max_results = 15,
    max_results_all = 0,
    max_results_xunlei = 0,
    max_results_subdl = 0,
    max_results_opensubtitles = 0,
    timeout = 12,
    -- 设为 true 时，加载新中文字幕后只移除之前由 zh_sub 加载的 [ZH] 轨，保留原外挂字幕（如英文 .vtt）
    replace_zh_only = true,
    key_auto = "Ctrl+f",
    key_manual = "Alt+f",
}

options.read_options(opts, "zh_sub")

local search_seq = 0
local MENU_TYPE = "zh_sub_results"

local SOURCE_DEFS = {
    { id = "xunlei", label = "迅雷", short = "迅雷", rank = 1, limit_opt = "max_results_xunlei" },
    { id = "subdl", label = "SubDL", short = "SubDL", rank = 2, limit_opt = "max_results_subdl" },
    { id = "opensubtitles", label = "OpenSubtitles", short = "OS", rank = 3, limit_opt = "max_results_opensubtitles" },
}

local SOURCE_BY_ID = {}
for _, def in ipairs(SOURCE_DEFS) do
    SOURCE_BY_ID[def.id] = def
end

local ui = {
    open = false,
    query = "",
    active_tab = "all",
    tabs = {},
    sources = {},
    view_items = {},
}

local function get_ziggy_path()
    return os.getenv("MPV_UOSC_ZIGGY")
        or mp.command_native({ "expand-path", "~~/scripts/uosc/bin/ziggy-linux" })
end

local function osd(text, sec)
    mp.osd_message("[zh_sub] " .. text, sec or 3)
end

local function url_encode(str)
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function parse_query()
    local title = mp.get_property("media-title") or mp.get_property("filename/no-ext") or ""
    -- 去掉常见扩展名
    local video_exts = {
        mkv = true, mp4 = true, avi = true, webm = true,
        mov = true, flv = true, ts = true, m4v = true, wmv = true,
    }
    local file_ext = title:match("%.([%w]+)$")
    if file_ext and video_exts[file_ext:lower()] then
        title = title:sub(1, -(#file_ext + 2))
    end
    -- 去掉方括号/圆括号标签 (如 [SubGroup] [1080p])，保留纯数字集数 (如 [03])
    local non_ep_nums = { ["264"] = true, ["265"] = true, ["480"] = true, ["720"] = true, ["1080"] = true, ["2160"] = true }
    title = title:gsub("%[(.-)%]", function(inner)
        local digits = inner:match("^%s*(%d+)%s*$")
        if digits and #digits <= 3 and not non_ep_nums[digits] then
            return " " .. digits .. " "
        end
        return " "
    end)
    title = title:gsub("%b()", " ")

    local function clean_text(s)
        s = s:gsub("[%.%_]+", " "):gsub("%s+", " ")
        return (s:gsub("^[%s%-:]+", ""):gsub("[%s%-:]+$", ""))
    end

    local name, ep

    -- ani-cli 格式: "Steins;Gate Episode 3"
    name, ep = title:match("^(.-)%s+[Ee][Pp][Ii][Ss][Oo][Dd][Ee]%s+(%d+)")
    if not name then
        -- 常见美剧/番剧格式: "Show.S01E03"
        name, ep = title:match("^(.-)[%.%s_%-]+[Ss]%d+[Ee](%d+)")
    end
    if not name then
        -- "Show EP03" / "Show E03"
        name, ep = title:match("^(.-)[%.%s_%-]+[Ee][Pp]?(%d+)")
    end
    if not name then
        -- "Show - 03"
        name, ep = title:match("^(.-)%s+%-%s+(%d+)")
    end

    if name and ep then
        name = clean_text(name)
        local ep_num = tonumber(ep)
        if ep_num then
            return string.format("%s %02d", name, ep_num)
        end
        return name .. " " .. ep
    end

    return clean_text(title)
end

local function lang_rank(langs, fname)
    local joined = ""
    if type(langs) == "table" then
        joined = table.concat(langs, " ")
    end
    local lower = (fname or ""):lower()
    -- 简体优先，其次双语，其次繁体
    if joined:find("简体") or lower:find("%.sc%.") or lower:find("%.chs%.") or lower:find("_sc") then
        return 1
    end
    if joined:find("双语") or lower:find("chs&jpn") or lower:find("scjp") or lower:find("jpsc") then
        return 2
    end
    if joined:find("繁体") or lower:find("%.tc%.") or lower:find("%.cht%.") then
        return 3
    end
    return 4
end

local function ext_rank(ext)
    ext = (ext or ""):lower()
    if ext == "ass" or ext == "ssa" then return 1 end
    if ext == "srt" then return 2 end
    if ext == "vtt" then return 3 end
    return 4
end

local function first_line(str)
    if not str or str == "" then return "" end
    local line = str:match("^%s*([^\r\n]+)") or ""
    if #line > 100 then
        line = line:sub(1, 97) .. "..."
    end
    return line
end

local function ensure_dir(dir)
    local res = mp.command_native({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { "mkdir", "-p", dir },
    })
    if not res or res.status ~= 0 then
        local err = first_line(res and res.stderr)
        msg.error("创建字幕目录失败: " .. (err ~= "" and err or "unknown"))
        return false, err
    end
    return true
end

local function safe_filename(url, ext)
    local hash = 0
    for i = 1, #url do
        hash = (hash * 31 + string.byte(url, i)) % 2147483647
    end
    local e = (ext or "ass"):lower():gsub("[^a-z0-9]", "")
    if e == "" then e = "ass" end
    return string.format("%s/sub_%d.%s", opts.sub_dir, hash, e)
end

local function is_valid_sub_file(path)
    local f = io.open(path, "rb")
    if not f then
        return false, "文件不存在或无法读取"
    end
    local head = f:read(512) or ""
    local size = f:seek("end") or 0
    f:close()
    if size == 0 then
        return false, "下载的文件为空"
    end
    -- 去掉 UTF-8 BOM 和前导空白
    local trimmed = head:gsub("^\239\187\191", ""):gsub("^%s+", "")
    local lower_head = trimmed:lower()
    if lower_head:match("^<!doctype%s+html") or lower_head:match("^<html") then
        return false, "返回内容为 HTML 错误页"
    end
    if trimmed:sub(1, 1) == "{" and (lower_head:find('"error"') or lower_head:find('"code"') or lower_head:find('"message"')) then
        return false, "返回内容为 JSON 错误信息"
    end
    return true
end

local function load_sub_file(target, item, extra_osd)
    local valid, reason = is_valid_sub_file(target)
    if not valid then
        os.remove(target)
        msg.error("字幕内容无效: " .. reason)
        osd("字幕内容无效: " .. reason, 4)
        return
    end

    local old_zh_ids = {}
    if opts.replace_zh_only then
        local tracks = mp.get_property_native("track-list") or {}
        for _, tr in ipairs(tracks) do
            if tr.type == "sub" and tr.external and type(tr.title) == "string" and tr.title:sub(1, 5) == "[ZH] " then
                table.insert(old_zh_ids, tr.id)
            end
        end
    end

    local label = "[ZH] " .. (item.name or "subtitle")
    local ok = mp.commandv("sub-add", target, "select", label)
    if not ok then
        osd("加载字幕失败", 4)
        return
    end

    if opts.replace_zh_only then
        local new_sid = mp.get_property_number("sid")
        if new_sid then
            for _, id in ipairs(old_zh_ids) do
                if id ~= new_sid then
                    mp.commandv("sub-remove", id)
                end
            end
        else
            msg.warn("无法获取新加载字幕的 sid，跳过移除旧 [ZH] 字幕")
        end
    end

    local text = "已加载字幕: " .. (item.name or target)
    if extra_osd and extra_osd ~= "" then
        text = text .. "\n" .. extra_osd
    end
    osd(text .. "\n(按 j 切换字幕轨，z/x 微调延迟)", 4)
end

local function download_opensubtitles(item)
    local ziggy = get_ziggy_path()
    osd("正在从 OpenSubtitles 下载字幕…", 5)
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            ziggy,
            "download-subtitles",
            "--api-key", opts.os_api_key,
            "--agent", opts.os_agent,
            "--file-id", tostring(item.file_id),
            "--destination", opts.sub_dir,
        },
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            local err = first_line(result and (result.stderr ~= "" and result.stderr or result.stdout))
            msg.error("OpenSubtitles 下载失败: " .. (err ~= "" and err or "unknown"))
            osd("OpenSubtitles 下载失败" .. (err ~= "" and ("\n" .. err) or ""), 5)
            return
        end

        local data = utils.parse_json(result.stdout or "")
        if not data or data.error or type(data.file) ~= "string" then
            local err = first_line(data and data.message or result.stdout)
            msg.error("OpenSubtitles 响应异常: " .. (err ~= "" and err or "unknown"))
            osd("OpenSubtitles 下载失败" .. (err ~= "" and ("\n" .. err) or ""), 5)
            return
        end

        local extra = nil
        if data.remaining ~= nil and data.total ~= nil then
            extra = string.format("OpenSubtitles 今日剩余: %s/%s", tostring(data.remaining), tostring(data.total))
        end
        load_sub_file(data.file, item, extra)
    end)
end

local function is_zip_file(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local magic = f:read(4) or ""
    f:close()
    return magic:sub(1, 2) == "PK"
end

local function extract_and_load_zip(zip_path, item)
    local dir = zip_path:gsub("%.zip$", "") .. "_dir"
    mp.command_native({
        name = "subprocess",
        playback_only = false,
        args = { "rm", "-rf", dir },
    })
    local dir_ok, dir_err = ensure_dir(dir)
    if not dir_ok then
        osd("创建解压目录失败" .. (dir_err ~= "" and (": " .. dir_err) or ""), 4)
        return
    end
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = true,
        args = { "unzip", "-o", "-q", zip_path, "-d", dir },
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            local err = first_line(result and result.stderr)
            msg.error("解压字幕包失败: " .. (err ~= "" and err or "unknown"))
            osd("解压字幕包失败" .. (err ~= "" and ("\n" .. err) or ""), 5)
            return
        end
        local find_res = mp.command_native({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { "find", dir, "-type", "f" },
        })
        local candidates = {}
        local ep_num = item.ep_num
        local ep_pat = ep_num and string.format("[^%%d]0?%d[^%%d]", ep_num) or nil
        local ep_pad = ep_num and string.format("%02d", ep_num) or nil
        for line in ((find_res and find_res.stdout) or ""):gmatch("([^\r\n]+)") do
            local ext = (line:match("%.([a-zA-Z0-9]+)$") or ""):lower()
            if ext == "ass" or ext == "ssa" or ext == "srt" or ext == "vtt" then
                local fname = line:match("([^/]+)$") or line
                local padded = " " .. fname:lower() .. " "
                local ep_score = 0
                if ep_num then
                    if padded:find("s%d+e0?" .. ep_num .. "[^%d]")
                        or padded:find("ep?0?" .. ep_num .. "[^%d]")
                        or padded:find("%[" .. ep_pad .. "%]")
                        or (ep_pat and padded:find(ep_pat)) then
                        ep_score = 1
                    end
                end
                table.insert(candidates, {
                    path = line,
                    fname = fname,
                    ext = ext,
                    ep_score = ep_score,
                    lrank = lang_rank(nil, fname),
                    erank = ext_rank(ext),
                })
            end
        end
        if #candidates == 0 then
            osd("压缩包内未找到 ass/srt/vtt 字幕", 4)
            return
        end
        if #candidates == 1 then
            local only = candidates[1]
            load_sub_file(only.path, { name = only.fname }, "来自 SubDL")
            return
        end
        table.sort(candidates, function(a, b)
            if a.ep_score ~= b.ep_score then return a.ep_score > b.ep_score end
            if a.lrank ~= b.lrank then return a.lrank < b.lrank end
            if a.erank ~= b.erank then return a.erank < b.erank end
            return a.fname < b.fname
        end)
        local display = {}
        for i = 1, math.min(#candidates, 40) do
            local c = candidates[i]
            table.insert(display, string.format("[%s] %s", c.ext:upper(), c.fname))
        end
        input.select({
            prompt = "选择压缩包内的字幕: ",
            items = display,
            submit = function(idx)
                local chosen = idx and candidates[idx]
                if chosen then
                    load_sub_file(chosen.path, { name = chosen.fname }, "来自 SubDL")
                end
            end,
        })
    end)
end

local function download_and_load(item)
    local dir_ok, dir_err = ensure_dir(opts.sub_dir)
    if not dir_ok then
        osd("创建字幕目录失败" .. (dir_err ~= "" and (": " .. dir_err) or ""), 4)
        return
    end
    if item.source == "opensubtitles" then
        download_opensubtitles(item)
        return
    end
    local dl_ext = item.source == "subdl" and "zip" or item.ext
    local target = safe_filename(item.url, dl_ext)
    osd("正在下载字幕…", 5)
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = true,
        args = {
            "curl", "-fsSL",
            "-A", opts.user_agent,
            "--max-time", tostring(opts.timeout),
            "-o", target,
            item.url,
        },
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            local err = first_line(result and result.stderr)
            msg.error("字幕下载失败: " .. (err ~= "" and err or "unknown"))
            osd("字幕下载失败" .. (err ~= "" and ("\n" .. err) or ""), 5)
            return
        end
        if item.source == "subdl" or is_zip_file(target) then
            if is_zip_file(target) then
                extract_and_load_zip(target, item)
            else
                load_sub_file(target, item, "来自 SubDL")
            end
            return
        end
        load_sub_file(target, item, nil)
    end)
end

local function escape_pattern(s)
    return (s:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

local function build_matcher(query)
    local q = (query or ""):lower()
    -- 归一化常见全角标点与空白
    for _, ch in ipairs({ "；", "：", "，", "。", "（", "）", "【", "】", "　", "—", "–" }) do
        q = q:gsub(ch, " ")
    end
    local tokens = {}
    for tok in q:gmatch("[^%s%p]+") do
        if tok ~= "" then
            table.insert(tokens, tok)
        end
    end

    local ep_tok = nil
    local title_tokens = tokens
    if #tokens >= 2 and tokens[#tokens]:match("^%d+$") then
        ep_tok = tokens[#tokens]
        title_tokens = {}
        for i = 1, #tokens - 1 do
            table.insert(title_tokens, tokens[i])
        end
    end

    local phrase_pat = nil
    if #title_tokens > 0 then
        local escaped = {}
        for i, tok in ipairs(title_tokens) do
            escaped[i] = escape_pattern(tok)
        end
        phrase_pat = table.concat(escaped, "[%s%p_]-")
        if title_tokens[#title_tokens]:match("^%d+$") then
            phrase_pat = phrase_pat .. "[^%d]"
        end
    end

    local ep_num_str = ep_tok and tostring(tonumber(ep_tok)) or nil
    local ep_pat = ep_tok and ("[^%d]" .. escape_pattern(ep_tok) .. "[^%d]") or nil
    local ep_num_pat = (ep_num_str and ep_num_str ~= ep_tok)
        and ("[^%d]" .. escape_pattern(ep_num_str) .. "[^%d]") or nil

    return function(fname)
        local lower = (fname or ""):lower()
        local padded = " " .. lower .. " "
        local score = 0

        if phrase_pat and padded:find(phrase_pat) then
            score = score + 100
        end

        for _, tok in ipairs(title_tokens) do
            if tok:match("^%d+$") then
                if padded:find("[^%w]" .. escape_pattern(tok) .. "[^%w]") then
                    score = score + 30
                end
            else
                if lower:find(tok, 1, true) then
                    score = score + 10
                end
            end
        end

        if ep_pat and (padded:find(ep_pat) or (ep_num_pat and padded:find(ep_num_pat))) then
            score = score + 5
        end

        return score
    end
end

local function parse_xunlei(raw_json, match_score)
    local out = {}
    local data = utils.parse_json(raw_json)
    if not data or type(data.data) ~= "table" then
        return out
    end
    local seen = {}
    for _, it in ipairs(data.data) do
        local u = it.url
        local ext = (it.ext or ""):lower()
        local path_only = type(u) == "string" and u:gsub("[?#].*$", "") or ""
        local url_ext = path_only:match("%.([a-zA-Z0-9]+)$")
        local resolved_ext = ext ~= "" and ext or (url_ext and url_ext:lower() or "")
        if type(u) == "string" and u:match("^https?://") and not seen[u]
            and (resolved_ext == "ass" or resolved_ext == "ssa" or resolved_ext == "srt" or resolved_ext == "vtt" or resolved_ext == "") then
            seen[u] = true
            local name = it.name or "未知字幕"
            local langs = it.languages
            local lang_tag = "中文"
            if type(langs) == "table" and #langs > 0 then
                lang_tag = table.concat(langs, "/")
            end
            table.insert(out, {
                source = "xunlei",
                source_tag = "迅雷",
                source_rank = 1,
                name = name,
                url = u,
                ext = resolved_ext ~= "" and resolved_ext or "ass",
                lang = lang_tag,
                score = match_score(name),
                lrank = lang_rank(langs, name),
                erank = ext_rank(resolved_ext),
            })
        end
    end
    return out
end

local function os_lang_info(code)
    local low = (code or ""):lower()
    if low == "zh-cn" or low == "zh" or low == "zhs" then
        return "简体", 1
    end
    if low == "zh-tw" or low == "zh-hk" or low == "zht" then
        return "繁体", 3
    end
    return code ~= "" and code or "中文", 4
end

local function split_query_episode(query)
    local q = (query or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local title, ep = q:match("^(.-)%s+[Ee][Pp][Ii][Ss][Oo][Dd][Ee]%s+0*(%d+)$")
    if not title then
        title, ep = q:match("^(.-)%s+[Ee][Pp]?0*(%d+)$")
    end
    if not title then
        title, ep = q:match("^(.-)%s+(%d+)$")
    end
    if title and ep and title ~= "" then
        return title, tonumber(ep)
    end
    return q, nil
end

local function subdl_lang_info(code, lang_name, fname)
    local low_c = (code or ""):lower()
    local low_n = (lang_name or ""):lower()
    local low_f = (fname or ""):lower()
    if low_c == "zh_bg" or low_n:find("big5") or low_n:find("traditional")
        or low_f:find("big5") or low_f:find("%.tc%.") or low_f:find("%.cht%.") or low_f:find("繁") then
        return "繁体", 3
    end
    if low_c == "zh" or low_c == "zh_cn" or low_c == "zhs" or low_n:find("chinese") or low_n:find("simplified") then
        return "简体", 1
    end
    return code ~= "" and code or "中文", 4
end

local function parse_subdl(raw_json, match_score, ep_num)
    local out = {}
    local data = utils.parse_json(raw_json)
    if not data or not data.status or type(data.subtitles) ~= "table" then
        return out
    end
    local seen = {}
    for _, sub in ipairs(data.subtitles) do
        local u = sub.url
        if type(u) == "string" and u ~= "" then
            if not u:match("^https?://") then
                u = opts.subdl_dl_base .. (u:sub(1, 1) == "/" and u or ("/" .. u))
            end
            if not seen[u] then
                seen[u] = true
                local name = sub.release_name or sub.name or sub.file_name or "SubDL subtitle"
                local extra_text = (sub.name or "") .. " " .. (sub.file_name or "")
                local lang_tag, lrank = subdl_lang_info(sub.language, sub.lang_name, name)
                table.insert(out, {
                    source = "subdl",
                    source_tag = "SubDL",
                    source_rank = 2,
                    name = name,
                    url = u,
                    ext = "zip",
                    ep_num = ep_num,
                    lang = lang_tag,
                    score = match_score(name .. " " .. extra_text),
                    lrank = lrank,
                    erank = ext_rank("srt"),
                })
            end
        end
    end
    return out
end

local function parse_opensubtitles(raw_json, match_score)
    local out = {}
    local data = utils.parse_json(raw_json)
    if not data or data.error or type(data.data) ~= "table" then
        return out
    end
    local seen = {}
    for _, sub in ipairs(data.data) do
        local attrs = sub and sub.attributes
        local files = attrs and attrs.files
        local file_id = type(files) == "table" and files[1] and files[1].file_id
        if attrs and attrs.release and file_id and not seen[file_id] then
            seen[file_id] = true
            local name = attrs.release
            local movie_name = attrs.feature_details and attrs.feature_details.movie_name or ""
            local lang_tag, lrank = os_lang_info(attrs.language)
            table.insert(out, {
                source = "opensubtitles",
                source_tag = "OS",
                source_rank = 3,
                name = name,
                file_id = file_id,
                ext = "srt",
                lang = lang_tag,
                score = match_score(name .. " " .. movie_name),
                lrank = lrank,
                erank = ext_rank("srt"),
            })
        end
    end
    return out
end

local function get_limit_for_source(source_id)
    local def = SOURCE_BY_ID[source_id]
    local val = def and tonumber(opts[def.limit_opt]) or 0
    if val and val > 0 then
        return math.floor(val)
    end
    local base = tonumber(opts.max_results) or 15
    if base < 1 then base = 15 end
    return math.floor(base)
end

local function sort_items(list)
    table.sort(list, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        if a.lrank ~= b.lrank then return a.lrank < b.lrank end
        if a.source_rank ~= b.source_rank then return a.source_rank < b.source_rank end
        if a.erank ~= b.erank then return a.erank < b.erank end
        return a.name < b.name
    end)
end

local function dedup_and_cap(items, limit)
    local copy = {}
    for _, it in ipairs(items or {}) do
        table.insert(copy, it)
    end
    sort_items(copy)

    local deduped = {}
    local seen = {}
    for _, it in ipairs(copy) do
        local dedup_key = it.source .. "|" .. it.name:lower() .. "|" .. it.ext
            .. (it.source == "opensubtitles" and ("|" .. it.lang) or "")
        if not seen[dedup_key] then
            seen[dedup_key] = true
            table.insert(deduped, it)
        end
    end

    local total = #deduped
    if limit and limit > 0 and #deduped > limit then
        local capped = {}
        for i = 1, limit do
            capped[i] = deduped[i]
        end
        return capped, total
    end
    return deduped, total
end

local function get_tab_items(tab_id)
    if tab_id == "all" then
        local merged = {}
        local total_available = 0
        for _, def in ipairs(SOURCE_DEFS) do
            local st = ui.sources[def.id]
            if st and st.status == "done" then
                total_available = total_available + (st.total or 0)
                for _, it in ipairs(st.items or {}) do
                    table.insert(merged, it)
                end
            end
        end
        sort_items(merged)
        local all_limit = tonumber(opts.max_results_all) or 0
        if all_limit > 0 and #merged > all_limit then
            local capped = {}
            for i = 1, math.floor(all_limit) do
                capped[i] = merged[i]
            end
            return capped, total_available
        end
        return merged, total_available
    end

    local st = ui.sources[tab_id]
    if not st then return {}, 0 end
    return st.items or {}, st.total or 0
end

local function tab_status_hint(tab_id)
    if tab_id == "all" then
        local loading = false
        local shown = 0
        local total = 0
        local err_count = 0
        for _, def in ipairs(SOURCE_DEFS) do
            local st = ui.sources[def.id]
            if st and st.enabled then
                if st.status == "loading" then
                    loading = true
                elseif st.status == "error" then
                    err_count = err_count + 1
                elseif st.status == "done" then
                    shown = shown + #(st.items or {})
                    total = total + (st.total or 0)
                end
            end
        end
        local all_limit = tonumber(opts.max_results_all) or 0
        if all_limit > 0 and shown > all_limit then
            shown = math.floor(all_limit)
        end
        if loading then
            return shown > 0 and string.format("%d · 搜索中…", shown) or "搜索中…"
        end
        if shown == 0 and err_count > 0 then
            return "失败"
        end
        if total > shown then
            return string.format("%d/%d", shown, total)
        end
        return tostring(shown)
    end

    local st = ui.sources[tab_id]
    if not st or not st.enabled then
        return "未启用"
    end
    if st.status == "loading" then
        return "搜索中…"
    end
    if st.status == "error" then
        return "失败"
    end
    local shown = #(st.items or {})
    local total = st.total or shown
    if total > shown then
        return string.format("%d/%d", shown, total)
    end
    return tostring(shown)
end

local function build_menu_title()
    local parts = {}
    for _, tab in ipairs(ui.tabs) do
        local h = tab_status_hint(tab.id)
        local txt = string.format("%s %s", tab.short, h)
        if tab.id == ui.active_tab then
            table.insert(parts, "【" .. txt .. "】")
        else
            table.insert(parts, txt)
        end
    end
    return "字幕 · " .. table.concat(parts, "  │  ")
end

local function send_uosc_menu(data, is_open_call)
    data.type = MENU_TYPE
    -- 注意: uosc 的 Menu:update 会重建 root 对象，因此每次 update-menu 也必须携带 callback
    data.callback = { "zh_sub", "menu-event" }
    local json = utils.format_json(data)
    if not ui.open or is_open_call then
        ui.open = true
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    else
        mp.commandv("script-message-to", "uosc", "update-menu", json)
    end
end

local function render_results_menu(is_open_call)
    local items = {}
    ui.view_items = {}

    -- Tab 切换栏
    for idx, tab in ipairs(ui.tabs) do
        local is_active = (tab.id == ui.active_tab)
        local count_hint = tab_status_hint(tab.id)
        local limit_text = ""
        if tab.id ~= "all" then
            limit_text = string.format("上限 %d", get_limit_for_source(tab.id))
        elseif (tonumber(opts.max_results_all) or 0) > 0 then
            limit_text = string.format("上限 %d", math.floor(tonumber(opts.max_results_all)))
        end
        local hint = count_hint
        if limit_text ~= "" and count_hint ~= "搜索中…" then
            hint = count_hint .. " · " .. limit_text
        end
        table.insert(items, {
            title = string.format("[%d] %s", idx, tab.label),
            hint = hint,
            icon = is_active and "check_circle" or "radio_button_unchecked",
            active = is_active,
            bold = is_active,
            keep_open = true,
            value = { action = "switch_tab", tab = tab.id },
        })
    end

    table.insert(items, { separator = true, selectable = false })

    local first_result_index = nil
    local list = get_tab_items(ui.active_tab)
    if #list > 0 then
        for i, it in ipairs(list) do
            ui.view_items[i] = it
            local ext_label = it.source == "opensubtitles" and "SUB" or it.ext:upper()
            local hint
            if ui.active_tab == "all" then
                hint = string.format("[%s][%s][%s]", it.source_tag, it.lang, ext_label)
            else
                hint = string.format("[%s][%s]", it.lang, ext_label)
            end
            table.insert(items, {
                title = it.name,
                hint = hint,
                icon = "file_download",
                keep_open = false,
                value = { action = "download", index = i },
            })
            if not first_result_index then
                first_result_index = #items
            end
        end
    else
        local st = ui.active_tab ~= "all" and ui.sources[ui.active_tab] or nil
        if st then
            if st.status == "loading" then
                table.insert(items, {
                    title = "正在从 " .. st.label .. " 搜索…",
                    icon = "spinner",
                    align = "center",
                    muted = true,
                    italic = true,
                    selectable = false,
                })
            elseif st.status == "error" then
                table.insert(items, {
                    title = st.label .. " 搜索失败: " .. (st.error or "未知错误"),
                    icon = "info",
                    align = "center",
                    muted = true,
                    selectable = false,
                })
            else
                table.insert(items, {
                    title = st.label .. " 未找到匹配字幕",
                    align = "center",
                    muted = true,
                    italic = true,
                    selectable = false,
                })
            end
        else
            -- 全部 tab 暂无结果
            local any_loading = false
            local errs = {}
            for _, def in ipairs(SOURCE_DEFS) do
                local s = ui.sources[def.id]
                if s and s.enabled then
                    if s.status == "loading" then
                        any_loading = true
                    elseif s.status == "error" then
                        table.insert(errs, s.label .. ": " .. (s.error or "失败"))
                    end
                end
            end
            if any_loading then
                table.insert(items, {
                    title = "正在搜索各字幕源…",
                    icon = "spinner",
                    align = "center",
                    muted = true,
                    italic = true,
                    selectable = false,
                })
            elseif #errs > 0 then
                table.insert(items, {
                    title = "未获取到字幕（" .. table.concat(errs, "；") .. "）",
                    icon = "info",
                    align = "center",
                    muted = true,
                    selectable = false,
                })
            else
                table.insert(items, {
                    title = "未找到字幕: " .. ui.query,
                    align = "center",
                    muted = true,
                    italic = true,
                    selectable = false,
                })
            end
        end
    end

    local bind_keys = {}
    for i = 1, #ui.tabs do
        bind_keys[i] = tostring(i)
    end

    local payload = {
        title = build_menu_title(),
        footnote = string.format("关键词: %s  ·  ←/→ 或 1-%d 切换 Tab  ·  回车加载  ·  Esc 关闭", ui.query, #ui.tabs),
        search_style = "disabled",
        bind_keys = bind_keys,
        items = items,
    }
    if is_open_call and first_result_index then
        payload.selected_index = first_result_index
    end
    send_uosc_menu(payload, is_open_call)
end

local function switch_tab_by_offset(delta)
    if #ui.tabs == 0 then return end
    local cur = 1
    for i, tab in ipairs(ui.tabs) do
        if tab.id == ui.active_tab then
            cur = i
            break
        end
    end
    local next_idx = ((cur - 1 + delta) % #ui.tabs) + 1
    ui.active_tab = ui.tabs[next_idx].id
    render_results_menu(false)
end

local function on_menu_event(raw_json)
    local ev = utils.parse_json(raw_json or "")
    if type(ev) ~= "table" then return end

    if ev.type == "close" then
        if mp.get_property("user-data/uosc/menu/type") ~= MENU_TYPE then
            ui.open = false
        end
        return
    end

    if not ui.open then
        return
    end

    if ev.type == "activate" and type(ev.value) == "table" then
        local action = ev.value.action
        if action == "switch_tab" and ev.value.tab then
            if ev.value.tab ~= ui.active_tab then
                ui.active_tab = ev.value.tab
                render_results_menu(false)
            end
        elseif action == "download" then
            local chosen = ui.view_items[ev.value.index]
            ui.open = false
            mp.commandv("script-message-to", "uosc", "close-menu", MENU_TYPE)
            if chosen then
                download_and_load(chosen)
            end
        end
        return
    end

    if ev.type == "key" then
        if ev.id == "left" then
            switch_tab_by_offset(-1)
        elseif ev.id == "right" then
            switch_tab_by_offset(1)
        else
            local num = tonumber(ev.id)
            if num and num >= 1 and num <= #ui.tabs then
                local target_tab = ui.tabs[num].id
                if target_tab ~= ui.active_tab then
                    ui.active_tab = target_tab
                    render_results_menu(false)
                end
            end
        end
    end
end

mp.register_script_message("menu-event", on_menu_event)

local function search_subs(query)
    if not query or query == "" then
        osd("关键词为空", 3)
        return
    end
    search_seq = search_seq + 1
    local my_seq = search_seq
    local match_score = build_matcher(query)

    local use_xl = opts.enable_xunlei
    local subdl_key = (opts.subdl_api_key or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local use_subdl = opts.enable_subdl and subdl_key ~= ""
    local use_os = opts.enable_opensubtitles

    local enabled_map = {
        xunlei = use_xl,
        subdl = use_subdl,
        opensubtitles = use_os,
    }

    local tabs = {}
    local sources = {}
    local enabled_count = 0
    for _, def in ipairs(SOURCE_DEFS) do
        local en = enabled_map[def.id]
        sources[def.id] = {
            id = def.id,
            label = def.label,
            enabled = en,
            status = en and "loading" or "disabled",
            items = {},
            total = 0,
            error = nil,
        }
        if en then
            enabled_count = enabled_count + 1
        end
    end

    if enabled_count == 0 then
        if opts.enable_subdl and subdl_key == "" then
            osd("未启用任何字幕源（SubDL 尚未填写 subdl_api_key）", 4)
        else
            osd("未启用任何字幕源", 3)
        end
        return
    end

    if enabled_count > 1 then
        table.insert(tabs, { id = "all", label = "全部", short = "全部" })
    end
    for _, def in ipairs(SOURCE_DEFS) do
        if enabled_map[def.id] then
            table.insert(tabs, { id = def.id, label = def.label, short = def.short })
        end
    end

    ui.query = query
    ui.tabs = tabs
    ui.sources = sources
    ui.active_tab = tabs[1].id

    render_results_menu(not ui.open)

    local function finish_source(source_id, raw_items, err_msg)
        if my_seq ~= search_seq then return end
        local st = ui.sources[source_id]
        if not st then return end
        if err_msg and err_msg ~= "" then
            st.status = "error"
            st.error = err_msg
            st.items = {}
            st.total = 0
        else
            local capped, total = dedup_and_cap(raw_items or {}, get_limit_for_source(source_id))
            st.status = "done"
            st.items = capped
            st.total = total
            st.error = nil
        end
        if ui.open then
            render_results_menu(false)
        end
    end

    if use_xl then
        local api = opts.api_url .. url_encode(query)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = {
                "curl", "-fsSL",
                "-A", opts.user_agent,
                "--max-time", tostring(opts.timeout),
                api,
            },
        }, function(success, result)
            if not success or not result or result.status ~= 0 then
                local err = first_line(result and result.stderr)
                msg.error("迅雷搜索失败: " .. (err ~= "" and err or "unknown"))
                finish_source("xunlei", nil, err ~= "" and err or "请求失败")
                return
            end
            finish_source("xunlei", parse_xunlei(result.stdout or "", match_score), nil)
        end)
    end

    if use_subdl then
        local film_name, ep_num = split_query_episode(query)
        local api = string.format(
            "%s?api_key=%s&film_name=%s&languages=%s&subs_per_page=30",
            opts.subdl_api_url,
            url_encode(subdl_key),
            url_encode(film_name),
            url_encode(opts.subdl_languages or "ZH,ZH_BG")
        )
        if ep_num then
            api = api .. "&episode_number=" .. tostring(ep_num)
        end
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = {
                "curl", "-sS",
                "-A", opts.user_agent,
                "--max-time", tostring(opts.timeout),
                api,
            },
        }, function(success, result)
            if not success or not result or result.status ~= 0 then
                local err = first_line(result and result.stderr)
                msg.error("SubDL 搜索失败: " .. (err ~= "" and err or "unknown"))
                finish_source("subdl", nil, err ~= "" and err or "请求失败")
                return
            end
            local parsed = utils.parse_json(result.stdout or "")
            if not parsed or parsed.status == false then
                local err = first_line(parsed and (parsed.error or parsed.message) or result.stdout)
                msg.error("SubDL 接口错误: " .. (err ~= "" and err or "unknown"))
                finish_source("subdl", nil, err ~= "" and err or "接口错误")
                return
            end
            finish_source("subdl", parse_subdl(result.stdout or "", match_score, ep_num), nil)
        end)
    end

    if use_os then
        local ziggy = get_ziggy_path()
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = {
                ziggy,
                "search-subtitles",
                "--api-key", opts.os_api_key,
                "--agent", opts.os_agent,
                "--languages", opts.os_languages,
                "--page", "1",
                "--query", query,
            },
        }, function(success, result)
            if not success or not result or result.status ~= 0 then
                local err = first_line(result and (result.stderr ~= "" and result.stderr or result.stdout))
                msg.error("OpenSubtitles 搜索失败: " .. (err ~= "" and err or "unknown"))
                finish_source("opensubtitles", nil, err ~= "" and err or "请求失败")
                return
            end
            local parsed = utils.parse_json(result.stdout or "")
            if parsed and parsed.error then
                local err = first_line(parsed.message)
                msg.error("OpenSubtitles 接口错误: " .. (err ~= "" and err or "unknown"))
                finish_source("opensubtitles", nil, err ~= "" and err or "接口错误")
                return
            end
            finish_source("opensubtitles", parse_opensubtitles(result.stdout or "", match_score), nil)
        end)
    end
end

local function auto_search()
    local q = parse_query()
    if q == "" then
        osd("无法从标题提取关键词，请按 " .. opts.key_manual .. " 手动输入", 4)
        return
    end
    search_subs(q)
end

local function manual_search()
    local default_q = parse_query()
    input.get({
        prompt = "搜索中文字幕: ",
        default_text = default_q,
        submit = function(text)
            input.terminate()
            search_subs(text)
        end,
    })
end

-- 等按键松开再打开输入框，避免 Alt+f 按下瞬间把字符 'f' 误输入进去
local function on_manual_binding(event)
    if event and event.event ~= "up" and event.event ~= "press" then
        return
    end
    mp.add_timeout(0.02, manual_search)
end

mp.add_key_binding(opts.key_auto, "zh-sub-auto", auto_search)
mp.add_key_binding(opts.key_manual, "zh-sub-manual", on_manual_binding, { complex = true })
