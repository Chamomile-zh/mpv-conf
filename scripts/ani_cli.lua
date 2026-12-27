-- ani_cli.lua - 在 mpv 内直接调用 ani-cli (miruro) 搜番、选集、切集与续播
-- 特点:
--   - 纯 mpv 内置 mp.input 菜单，无需终端或 rofi/dmenu
--   - 动态复用 /usr/bin/ani-cli 内部函数 (不修改 ani-cli 本体，升级自动跟随)
--   - 播放时自动设置 force-media-title，无缝配合 zh_sub.lua (Ctrl+f 搜中文字幕)
--   - 播放时同步写入 ani-cli 历史文件 (~/.local/state/ani-cli/ani-hsts)
--
-- 默认快捷键 (需在 input.conf 中显式绑定，已避开现有键位):
--   Ctrl+a   搜索番剧
--   Alt+a    从 ani-cli 历史续播
--   Alt+e    重选当前番剧的集数
--   Alt+]    播放下一集
--   Alt+[    播放上一集

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local input = require("mp.input")

local opts = {
    ani_cli_bin = os.getenv("ANI_CLI_BIN") or "ani-cli",
    mode = os.getenv("ANI_CLI_MODE") or "sub",       -- sub / dub
    quality = os.getenv("ANI_CLI_QUALITY") or "best", -- best / worst / 1080p / 720p ...
    update_history = true,
    key_search = "Ctrl+a",
    key_history = "Alt+a",
    key_episodes = "Alt+e",
    key_next = "Alt+]",
    key_prev = "Alt+[",
}

local state = {
    anime_id = nil,
    anime_title = nil,
    ep_list = {},
    ep_no = nil,
    req_seq = 0,
}

-- 通过 sh 动态加载 ani-cli "# MAIN" 之前的纯函数定义，所有参数均通过 $1..$N 传递避免注入与转义问题
local HELPER_SH = [[
set -u
cmd="$1"
shift
ani_bin="$1"
shift

if ! command -v "$ani_bin" >/dev/null 2>&1; then
    if [ -x /usr/bin/ani-cli ]; then
        ani_bin=/usr/bin/ani-cli
    else
        echo "ani-cli not found" >&2
        exit 127
    fi
else
    ani_bin="$(command -v "$ani_bin")"
fi

# 仅加载 # MAIN 之前的函数定义，无交互副作用
funcs="$(sed '/^# MAIN$/,$d' "$ani_bin")"
if [ -z "$funcs" ]; then
    echo "Failed to load functions from $ani_bin" >&2
    exit 1
fi
eval "$funcs"

miruro_base="${ANI_CLI_MIRURO_BASE:-https://miruro.cx}"
agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
curl_exe=$(dep_ch_failover "curl_firefox135,curl_chrome136,curl_chrome116,curl_ff117,curl") || die "Program curl not found"
hist_dir="${ANI_CLI_HIST_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ani-cli}"
histfile="$hist_dir/ani-hsts"

case "$cmd" in
    search)
        q="$(printf '%s' "$1" | sed 's| |+|g')"
        miruro_search "$q"
        ;;
    episodes)
        miruro_episodes "$1"
        ;;
    play)
        anime_id="$1"
        ep_no="$2"
        mode="$3"
        quality="$4"
        anime_title="$5"
        do_hist="$6"
        ep_list="$(miruro_episodes "$anime_id")" || exit 1
        miruro_media "$ep_no" "$mode" || die "No sources found for $mode!"
        select_quality "$quality"
        [ -n "${video_link:-}" ] || die "Episode not available or no valid source!"
        if [ "$do_hist" = "1" ]; then
            mkdir -p "$hist_dir" 2>/dev/null || true
            [ -f "$histfile" ] || : >"$histfile" 2>/dev/null || true
            if [ -w "$histfile" ]; then
                update_history 2>/dev/null || true
            fi
        fi
        printf 'VIDEO=%s\nREFR=%s\nORIGIN=%s\nHLS=%s\nAUDIO=%s\nSUB=%s\n' \
            "${video_link:-}" "${refr:-}" "${origin:-}" "${hls:-0}" "${audio_link:-}" "${sub_link:-}"
        ;;
    history)
        [ -f "$histfile" ] || exit 0
        cat "$histfile"
        ;;
    resolve_history)
        target_al="$1"
        anime_title="$2"
        last_ep="$3"
        res="$(miruro_search "$(printf '%s' "$anime_title" | sed 's| |+|g')")" || exit 1
        addr="$(printf '%s\n' "$res" | grep -m 1 "^${target_al}:" | cut -f 1)"
        if [ -z "$addr" ]; then
            die "History entry '$anime_title' could not be resolved"
        fi
        eps="$(miruro_episodes "$addr")" || exit 1
        _ep_rx="$(printf '%s' "$last_ep" | sed 's|[.]|\\.|g')"
        next_ep="$(printf '%s\n' "$eps" | sed -n "/^${_ep_rx}$/{n;p;}" | head -n 1)"
        printf 'ID=%s\nNEXT=%s\n' "$addr" "${next_ep:-}"
        printf '%s\n' "$eps" | sed 's/^/EP=/'
        ;;
    *)
        echo "Unknown command: $cmd" >&2
        exit 2
        ;;
esac
]]

local function osd(text, sec)
    mp.osd_message("[ani_cli] " .. text, sec or 3)
end

local function clean_error(str)
    if not str or str == "" then return "" end
    local s = str:gsub("\27%[[0-9;]*[A-Za-z]", "")
    s = s:gsub("\r", "\n")
    local line = s:match("^%s*([^\n]+)") or ""
    if #line > 120 then
        line = line:sub(1, 117) .. "..."
    end
    return line
end

local function run_helper(cmd, extra_args, callback)
    state.req_seq = state.req_seq + 1
    local my_seq = state.req_seq
    local args = { "sh", "-c", HELPER_SH, "ani_cli_helper", cmd, opts.ani_cli_bin }
    for _, v in ipairs(extra_args or {}) do
        table.insert(args, tostring(v))
    end
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    }, function(success, result)
        if my_seq ~= state.req_seq then return end
        if not success or not result or result.status ~= 0 then
            local err = clean_error(result and (result.stderr ~= "" and result.stderr or result.stdout))
            callback(nil, err ~= "" and err or "操作失败")
            return
        end
        callback(result.stdout or "", nil)
    end)
end

local function split_lines(text)
    local out = {}
    for line in (text or ""):gmatch("([^\r\n]+)") do
        if line ~= "" then
            table.insert(out, line)
        end
    end
    return out
end

local function parse_kv(text)
    local kv = {}
    for _, line in ipairs(split_lines(text)) do
        local k, v = line:match("^([A-Z_]+)=(.*)$")
        if k then
            kv[k] = v
        end
    end
    return kv
end

local function find_ep_index(ep_list, ep_no)
    for i, ep in ipairs(ep_list) do
        if ep == ep_no then
            return i
        end
    end
    return nil
end

local function play_episode(anime_id, anime_title, ep_list, ep_no)
    osd(string.format("正在解析: %s 第 %s 集…", anime_title, ep_no), 15)
    run_helper("play", {
        anime_id,
        ep_no,
        opts.mode,
        opts.quality,
        anime_title,
        opts.update_history and "1" or "0",
    }, function(stdout, err)
        if err then
            msg.error("解析播放链接失败: " .. err)
            osd("解析失败: " .. err, 5)
            return
        end

        local info = parse_kv(stdout)
        local video = info.VIDEO
        if not video or video == "" then
            osd("未获取到有效播放地址", 4)
            return
        end

        local title_str = string.format("%s Episode %s", anime_title, ep_no)
        local load_opts = {
            ["force-media-title"] = title_str,
        }
        if info.REFR and info.REFR ~= "" then
            load_opts["referrer"] = info.REFR
        end
        if info.ORIGIN and info.ORIGIN ~= "" then
            load_opts["http-header-fields"] = "Origin: " .. info.ORIGIN
        end
        if info.HLS == "1" and (not info.SUB or info.SUB == "") then
            load_opts["demuxer-lavf-format"] = "hls"
        end
        if info.AUDIO and info.AUDIO ~= "" then
            load_opts["audio-file"] = info.AUDIO
        end
        if info.SUB and info.SUB ~= "" then
            load_opts["sub-file"] = info.SUB
        end

        state.anime_id = anime_id
        state.anime_title = anime_title
        state.ep_list = ep_list or {}
        state.ep_no = ep_no

        local ok, load_err = pcall(function()
            mp.command_native({
                name = "loadfile",
                url = video,
                flags = "replace",
                index = -1,
                options = load_opts,
            })
        end)
        if not ok then
            msg.error("loadfile 失败: " .. tostring(load_err))
            osd("加载视频失败", 4)
            return
        end

        osd("正在播放: " .. title_str .. "\n(按 Ctrl+f 可搜索中文字幕)", 4)
    end)
end

local function select_episode(anime_id, anime_title, ep_list, default_ep)
    if not ep_list or #ep_list == 0 then
        osd("未找到可用集数", 4)
        return
    end
    if #ep_list == 1 then
        play_episode(anime_id, anime_title, ep_list, ep_list[1])
        return
    end
    local items = {}
    local default_item = 1
    for i, ep in ipairs(ep_list) do
        table.insert(items, "Episode " .. ep)
        if default_ep and ep == default_ep then
            default_item = i
        end
    end
    input.select({
        prompt = "选择集数 (" .. anime_title .. "): ",
        items = items,
        default_item = default_item,
        submit = function(idx)
            if idx and ep_list[idx] then
                play_episode(anime_id, anime_title, ep_list, ep_list[idx])
            end
        end,
    })
end

local function fetch_episodes_and_select(anime_id, anime_title)
    osd("正在获取集数列表: " .. anime_title .. "…", 8)
    run_helper("episodes", { anime_id }, function(stdout, err)
        if err then
            msg.error("获取集数失败: " .. err)
            osd("获取集数失败: " .. err, 5)
            return
        end
        local ep_list = split_lines(stdout)
        select_episode(anime_id, anime_title, ep_list, state.anime_id == anime_id and state.ep_no or nil)
    end)
end

local function do_search(query)
    if not query or query:match("^%s*$") then
        osd("关键词为空", 3)
        return
    end
    osd("正在搜索番剧: " .. query .. "…", 8)
    run_helper("search", { query }, function(stdout, err)
        if err then
            msg.error("搜索番剧失败: " .. err)
            osd("搜索失败: " .. err, 5)
            return
        end
        local results = {}
        local display = {}
        for _, line in ipairs(split_lines(stdout)) do
            local id, title = line:match("^([^\t]+)\t(.+)$")
            if id and title then
                table.insert(results, { id = id, title = title })
                table.insert(display, title)
            end
        end
        if #results == 0 then
            osd("未找到番剧: " .. query, 4)
            return
        end
        input.select({
            prompt = "选择番剧 (" .. query .. "): ",
            items = display,
            submit = function(idx)
                if idx and results[idx] then
                    fetch_episodes_and_select(results[idx].id, results[idx].title)
                end
            end,
        })
    end)
end

local function open_search()
    input.get({
        prompt = "搜索番剧 (ani-cli): ",
        default_text = "",
        submit = function(text)
            input.terminate()
            do_search(text)
        end,
    })
end

-- 等按键松开再打开输入框，避免 Ctrl+a 按下瞬间把字符 'a' 误输入进去
local function on_search_binding(event)
    if event and event.event ~= "up" and event.event ~= "press" then
        return
    end
    mp.add_timeout(0.02, open_search)
end

local function open_history()
    run_helper("history", {}, function(stdout, err)
        if err then
            msg.error("读取历史失败: " .. err)
            osd("读取历史失败: " .. err, 4)
            return
        end
        local entries = {}
        local display = {}
        local lines = split_lines(stdout)
        -- 倒序显示，最近看过的排在最上面
        for i = #lines, 1, -1 do
            local ep_no, raw_id, title = lines[i]:match("^([^\t]+)\t([^\t]+)\t([^\t]+)")
            if ep_no and raw_id and title then
                local al = raw_id:gsub("^al:", ""):gsub(":.*$", "")
                table.insert(entries, { ep_no = ep_no, al_id = al, title = title })
                table.insert(display, string.format("%s  (上次看到第 %s 集)", title, ep_no))
            end
        end
        if #entries == 0 then
            osd("ani-cli 历史记录为空", 3)
            return
        end
        input.select({
            prompt = "从 ani-cli 历史续播: ",
            items = display,
            submit = function(idx)
                local entry = idx and entries[idx]
                if not entry then return end
                osd("正在解析历史番剧: " .. entry.title .. "…", 10)
                run_helper("resolve_history", { entry.al_id, entry.title, entry.ep_no }, function(out, rerr)
                    if rerr then
                        msg.error("解析历史失败: " .. rerr)
                        osd("解析历史失败: " .. rerr, 5)
                        return
                    end
                    local resolved_id, next_ep
                    local ep_list = {}
                    for _, line in ipairs(split_lines(out)) do
                        local k, v = line:match("^([A-Z]+)=(.*)$")
                        if k == "ID" then
                            resolved_id = v
                        elseif k == "NEXT" then
                            next_ep = v ~= "" and v or nil
                        elseif k == "EP" and v ~= "" then
                            table.insert(ep_list, v)
                        end
                    end
                    if not resolved_id or #ep_list == 0 then
                        osd("未能获取剧集列表: " .. entry.title, 4)
                        return
                    end
                    if next_ep then
                        play_episode(resolved_id, entry.title, ep_list, next_ep)
                    else
                        osd("已看到最新一集，请手动选择集数", 4)
                        select_episode(resolved_id, entry.title, ep_list, entry.ep_no)
                    end
                end)
            end,
        })
    end)
end

local function open_current_episodes()
    if not state.anime_id or not state.ep_list or #state.ep_list == 0 then
        osd("当前没有正在播放的 ani-cli 番剧，请先按 " .. opts.key_search .. " 搜索", 4)
        return
    end
    select_episode(state.anime_id, state.anime_title, state.ep_list, state.ep_no)
end

local function step_episode(delta)
    if not state.anime_id or not state.ep_list or #state.ep_list == 0 or not state.ep_no then
        osd("当前没有正在播放的 ani-cli 番剧", 3)
        return
    end
    local idx = find_ep_index(state.ep_list, state.ep_no)
    if not idx then
        osd("无法定位当前集数", 3)
        return
    end
    local target_ep = state.ep_list[idx + delta]
    if not target_ep then
        osd(delta > 0 and "已经是最后一集" or "已经是第一集", 3)
        return
    end
    play_episode(state.anime_id, state.anime_title, state.ep_list, target_ep)
end

mp.add_key_binding(opts.key_search, "search", on_search_binding, { complex = true })
mp.add_key_binding(opts.key_history, "history", open_history)
mp.add_key_binding(opts.key_episodes, "episodes", open_current_episodes)
mp.add_key_binding(opts.key_next, "next", function() step_episode(1) end)
mp.add_key_binding(opts.key_prev, "prev", function() step_episode(-1) end)
mp.register_script_message("search", function(query)
    if query and query ~= "" then
        do_search(query)
    else
        open_search()
    end
end)
