-- ani_cli.lua - 在 mpv 内直接调用多源 ani-cli 搜番、选集、切集与续播
-- 特点:
--   - 优先复用 ~/thridparty/ani-cli/ani-cli (支持稀饭/叽哔/七色/樱花/Miruro 五源)
--   - 使用 uosc 分源 Tab 面板并行流式搜索，支持按源单独设置最大显示条数
--   - 播放时自动设置 force-media-title，无缝配合 zh_sub.lua (Ctrl+f 搜中文字幕)
--   - 播放时写入 user-data/ani_cli/source_id，配合 bangumi_sync.lua 实现精确双键绑定
--   - 播放时同步写入 ani-cli 历史文件 (~/.local/state/ani-cli/ani-hsts)
--
-- 配置: script-opts/ani_cli.conf (可选)
-- 依赖: jq, base64, curl, uosc
--
-- 默认快捷键 (需在 input.conf 中显式绑定):
--   Ctrl+a   搜索番剧 (分源 Tab)
--   Alt+a    从 ani-cli 历史续播
--   Alt+e    重选当前番剧的集数
--   Alt+]    播放下一集
--   Alt+[    播放上一集

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local input = require("mp.input")
local options = require("mp.options")

local opts = {
    ani_cli_bin = os.getenv("ANI_CLI_BIN") or "/home/rui/thridparty/ani-cli/ani-cli",
    mode = os.getenv("ANI_CLI_MODE") or "sub",        -- sub / dub (miruro)
    quality = os.getenv("ANI_CLI_QUALITY") or "best", -- best / worst / 1080p / 720p ...
    update_history = true,
    enable_xifan = true,
    enable_jibi = true,
    enable_7sefun = true,
    enable_yinghua = true,
    enable_miruro = true,
    -- 每个来源 Tab 默认最大显示结果数（设 0 时回退使用 max_results）
    max_results = 15,
    max_results_all = 0,
    max_results_xifan = 0,
    max_results_jibi = 0,
    max_results_7sefun = 0,
    max_results_yinghua = 0,
    max_results_miruro = 0,
    key_search = "Ctrl+a",
    key_history = "Alt+a",
    key_episodes = "Alt+e",
    key_next = "Alt+]",
    key_prev = "Alt+[",
}

options.read_options(opts, "ani_cli")

local MENU_TYPE = "ani_cli_search"

local SOURCE_DEFS = {
    { id = "xifan", label = "稀饭", short = "稀饭", badge = "稀饭", enable_opt = "enable_xifan", limit_opt = "max_results_xifan" },
    { id = "jibi", label = "叽哔", short = "叽哔", badge = "叽哔", enable_opt = "enable_jibi", limit_opt = "max_results_jibi" },
    { id = "7sefun", label = "七色", short = "七色", badge = "七色", enable_opt = "enable_7sefun", limit_opt = "max_results_7sefun" },
    { id = "yinghua", label = "樱花", short = "樱花", badge = "樱花", enable_opt = "enable_yinghua", limit_opt = "max_results_yinghua" },
    { id = "miruro", label = "Miruro", short = "Miru", badge = "Miru", enable_opt = "enable_miruro", limit_opt = "max_results_miruro" },
}

local SOURCE_BY_ID = {}
for _, def in ipairs(SOURCE_DEFS) do
    SOURCE_BY_ID[def.id] = def
end

local state = {
    anime_id = nil,
    anime_title = nil,
    ep_list = {},
    ep_no = nil,
    op_seq = 0,
    search_seq = 0,
    target_ep = nil, -- 由 Bangumi 分集页跳转时携带的目标集数，选番后直接播放该集
    pending_subs = nil, -- { media_title, en, zh } 在 file-loaded 时按轨挂载，避免 URL 中 ":" 被 sub-files 拆分
}

local ui = {
    open = false,
    query = "",
    cn_query = nil,
    active_tab = "all",
    tabs = {},
    sources = {},
    view_items = {},
}

local render_search_menu

local function close_search_menu()
    ui.open = false
    mp.commandv("script-message-to", "uosc", "close-menu", MENU_TYPE)
end

local function reopen_search_menu_after_fail(my_op_seq)
    if #ui.tabs == 0 then return end
    mp.add_timeout(0.25, function()
        if not ui.open and my_op_seq == state.op_seq and #ui.tabs > 0 then
            render_search_menu(true)
        end
    end)
end

-- 通过 sh 动态加载 ani-cli "# MAIN" 之前的纯函数定义，所有参数均通过 $1..$N 传递避免注入与转义问题
local HELPER_SH = [[
set -u
cmd="$1"
shift
ani_bin="$1"
shift

resolve_bin() {
    case "$1" in
        \~/*) cand="$HOME/${1#\~/}" ;;
        *) cand="$1" ;;
    esac
    if [ -n "$cand" ] && [ -x "$cand" ]; then
        printf '%s' "$cand"
        return 0
    fi
    if command -v "$cand" >/dev/null 2>&1; then
        command -v "$cand"
        return 0
    fi
    if [ -x "$HOME/thridparty/ani-cli/ani-cli" ]; then
        printf '%s' "$HOME/thridparty/ani-cli/ani-cli"
        return 0
    fi
    if [ -x /usr/bin/ani-cli ]; then
        printf '%s' "/usr/bin/ani-cli"
        return 0
    fi
    return 1
}

ani_bin="$(resolve_bin "$ani_bin")" || {
    echo "ani-cli not found" >&2
    exit 127
}

# 仅加载 # MAIN 之前的函数定义，无交互副作用
funcs="$(sed '/^# MAIN$/,$d' "$ani_bin")"
if [ -z "$funcs" ]; then
    echo "Failed to load functions from $ani_bin" >&2
    exit 1
fi
eval "$funcs"

miruro_base="${ANI_CLI_MIRURO_BASE:-https://miruro.cx}"
xifan_base="https://next.xifanacg.com"
xifan_api="https://api.xifanacg.com"
xifan_key="sb_publishable_OBIVAWACIX6lPXrO98_z24_HcsmalkA"
jibi_base="https://www.jibi.cc"
sefun_base="https://www.7sefun.top"
yinghua_base="https://www.yinghua2.com"
menu_header=""
_srch_tmp=""
xifan_ep_map=""
xifan_source_id=""
sefun_sid=""
yinghua_sids=""
agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
curl_exe=$(dep_ch_failover "curl_firefox135,curl_chrome136,curl_chrome116,curl_ff117,curl") || die "Program curl not found"
hist_dir="${ANI_CLI_HIST_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ani-cli}"
histfile="$hist_dir/ani-hsts"

has_fn() {
    command -v "$1" >/dev/null 2>&1
}

case "$cmd" in
    search)
        provider="$1"
        raw_q="$2"
        case "$provider" in
            miruro)
                q="$(printf '%s' "$raw_q" | sed 's| |+|g')"
                miruro_search "$q"
                ;;
            xifan)
                has_fn xifan_search || die "当前 ani-cli 不支持 xifan"
                xifan_search "$raw_q"
                ;;
            jibi)
                has_fn jibi_search || die "当前 ani-cli 不支持 jibi"
                jibi_search "$raw_q"
                ;;
            7sefun)
                has_fn sefun_search || die "当前 ani-cli 不支持 7sefun"
                sefun_search "$raw_q"
                ;;
            yinghua)
                has_fn yinghua_search || die "当前 ani-cli 不支持 yinghua"
                yinghua_search "$raw_q"
                ;;
            *)
                die "Unknown provider: $provider"
                ;;
        esac
        ;;
    episodes)
        anime_id="$1"
        if has_fn provider_episodes; then
            provider_episodes "$anime_id"
        else
            miruro_episodes "$anime_id"
        fi
        ;;
    play)
        anime_id="$1"
        ep_no="$2"
        mode="$3"
        quality="$4"
        anime_title="$5"
        do_hist="$6"
        if has_fn provider_for_id; then
            provider="$(provider_for_id "$anime_id")"
        else
            provider="miruro"
        fi
        if has_fn provider_episodes; then
            ep_list="$(provider_episodes "$anime_id")" || exit 1
        else
            ep_list="$(miruro_episodes "$anime_id")" || exit 1
        fi
        if has_fn provider_media; then
            provider_media "$ep_no" "$mode" || die "No sources found for $provider ($mode)!"
        else
            miruro_media "$ep_no" "$mode" || die "No sources found for $mode!"
        fi
        select_quality "$quality"
        [ -n "${video_link:-}" ] || die "Episode not available or no valid source!"
        if [ "$do_hist" = "1" ]; then
            mkdir -p "$hist_dir" 2>/dev/null || true
            [ -f "$histfile" ] || : >"$histfile" 2>/dev/null || true
            if [ -w "$histfile" ]; then
                update_history 2>/dev/null || true
            fi
        fi
        case "$anime_id" in
            xf:* | jb:* | 7s:* | yh:*) _hist_id="$anime_id" ;;
            *)
                _al="${anime_id#al:}"
                _al="${_al%%:*}"
                _hist_id="al:$_al"
                ;;
        esac
        printf 'VIDEO=%s\nREFR=%s\nORIGIN=%s\nHLS=%s\nAUDIO=%s\nSUB=%s\nSUB_ZH=%s\nHIST_ID=%s\n' \
            "${video_link:-}" "${refr:-}" "${origin:-}" "${hls:-0}" "${audio_link:-}" "${sub_link:-}" "${sub_zh_link:-}" "$_hist_id"
        ;;
    history)
        [ -f "$histfile" ] || exit 0
        cat "$histfile"
        ;;
    resolve_history)
        raw_id="$1"
        anime_title="$2"
        last_ep="$3"
        case "$raw_id" in
            xf:* | jb:* | 7s:* | yh:*)
                addr="$raw_id"
                if has_fn provider_episodes; then
                    eps="$(provider_episodes "$addr")" || exit 1
                else
                    die "当前 ani-cli 不支持历史源 $raw_id"
                fi
                ;;
            *)
                _al="${raw_id#al:}"
                _al="${_al%%:*}"
                res="$(miruro_search "$(printf '%s' "$anime_title" | sed 's| |+|g')")" || exit 1
                addr="$(printf '%s\n' "$res" | grep -m 1 "^${_al}:" | cut -f 1)"
                if [ -z "$addr" ]; then
                    die "History entry '$anime_title' could not be resolved"
                fi
                eps="$(miruro_episodes "$addr")" || exit 1
                ;;
        esac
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

local function provider_for_id(id)
    if type(id) ~= "string" then return "miruro" end
    if id:sub(1, 3) == "xf:" then return "xifan" end
    if id:sub(1, 3) == "jb:" then return "jibi" end
    if id:sub(1, 3) == "7s:" then return "7sefun" end
    if id:sub(1, 3) == "yh:" then return "yinghua" end
    return "miruro"
end

local function canonical_source_id(id)
    if type(id) ~= "string" or id == "" then return "" end
    if id:match("^xf:") or id:match("^jb:") or id:match("^7s:") or id:match("^yh:") then
        return id
    end
    local al = id:gsub("^al:", ""):match("^([^:]+)")
    if al and al ~= "" then
        return "al:" .. al
    end
    return id
end

local function run_helper_raw(cmd, extra_args, callback)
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
        if not success or not result or result.status ~= 0 then
            local err = clean_error(result and (result.stderr ~= "" and result.stderr or result.stdout))
            callback(nil, err ~= "" and err or "操作失败")
            return
        end
        callback(result.stdout or "", nil)
    end)
end

local function run_helper(cmd, extra_args, callback)
    state.op_seq = state.op_seq + 1
    local my_seq = state.op_seq
    run_helper_raw(cmd, extra_args, function(stdout, err)
        if my_seq ~= state.op_seq then return end
        callback(stdout, err)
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
    osd(string.format("正在解析 [%s]: %s 第 %s 集…", SOURCE_BY_ID[provider_for_id(anime_id)].badge, anime_title, ep_no), 15)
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
        local src_id = (info.HIST_ID and info.HIST_ID ~= "") and info.HIST_ID or canonical_source_id(anime_id)
        local load_opts = {
            ["force-media-title"] = title_str,
        }
        if info.REFR and info.REFR ~= "" then
            load_opts["referrer"] = info.REFR
        end
        if info.ORIGIN and info.ORIGIN ~= "" then
            load_opts["http-header-fields"] = "Origin: " .. info.ORIGIN
        end
        local has_sub = (info.SUB and info.SUB ~= "") or (info.SUB_ZH and info.SUB_ZH ~= "")
        if info.HLS == "1" and not has_sub then
            load_opts["demuxer-lavf-format"] = "hls"
        end
        if info.AUDIO and info.AUDIO ~= "" then
            load_opts["audio-file"] = info.AUDIO
        end

        state.anime_id = anime_id
        state.anime_title = anime_title
        state.ep_list = ep_list or {}
        state.ep_no = ep_no
        if has_sub then
            state.pending_subs = {
                media_title = title_str,
                en = (info.SUB and info.SUB ~= "") and info.SUB or nil,
                zh = (info.SUB_ZH and info.SUB_ZH ~= "") and info.SUB_ZH or nil,
            }
        else
            state.pending_subs = nil
        end

        -- 供 bangumi_sync.lua 读取当前源的精确 ID，并用 media_title 防止本地文件误用旧值
        mp.set_property("user-data/ani_cli/source_id", src_id)
        mp.set_property("user-data/ani_cli/media_title", title_str)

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

        osd(string.format("正在播放 [%s]: %s\n(Ctrl+f 搜中文字幕 · Ctrl+b 绑定 Bangumi)", SOURCE_BY_ID[provider_for_id(anime_id)].badge, title_str), 4)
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

local function find_matching_ep(ep_list, target)
    if not target or target == "" then return nil end
    local target_num = tonumber(target)
    for _, ep in ipairs(ep_list) do
        if ep == target then return ep end
        if target_num and tonumber(ep) == target_num then return ep end
    end
    return nil
end

local function fetch_episodes_and_select(anime_id, anime_title)
    local badge = SOURCE_BY_ID[provider_for_id(anime_id)].badge
    local my_op_seq = state.op_seq + 1
    local wanted_ep = state.target_ep
    osd(string.format("正在获取集数 [%s]: %s…", badge, anime_title), 8)
    run_helper("episodes", { anime_id }, function(stdout, err)
        if err then
            msg.error("获取集数失败: " .. err)
            osd(string.format("获取集数失败 [%s]: %s\n(已返回搜索列表)", badge, err), 5)
            reopen_search_menu_after_fail(my_op_seq)
            return
        end
        local ep_list = split_lines(stdout)
        if #ep_list == 0 then
            osd(string.format("[%s] 未找到可用集数\n(已返回搜索列表)", badge), 4)
            reopen_search_menu_after_fail(my_op_seq)
            return
        end
        if wanted_ep and wanted_ep ~= "" then
            local matched = find_matching_ep(ep_list, wanted_ep)
            state.target_ep = nil
            if matched then
                osd(string.format("自动跳转到第 %s 集", matched), 3)
                play_episode(anime_id, anime_title, ep_list, matched)
                return
            end
            osd(string.format("该源未找到第 %s 集，请手动选择", wanted_ep), 4)
        end
        select_episode(anime_id, anime_title, ep_list, state.anime_id == anime_id and state.ep_no or nil)
    end)
end

-- ===================== uosc 分源 Tab 搜番面板 =====================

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

local function parse_search_output(source_id, stdout)
    local def = SOURCE_BY_ID[source_id]
    local out = {}
    local seen = {}
    for _, line in ipairs(split_lines(stdout)) do
        local id, title = line:match("^([^\t]+)\t(.+)$")
        if id and title and not seen[id] then
            seen[id] = true
            table.insert(out, {
                id = id,
                title = title,
                source = source_id,
                badge = def and def.badge or source_id,
            })
        end
    end
    local total = #out
    local limit = get_limit_for_source(source_id)
    if limit > 0 and #out > limit then
        local capped = {}
        for i = 1, limit do
            capped[i] = out[i]
        end
        return capped, total
    end
    return out, total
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
    return "番剧 · " .. table.concat(parts, "  │  ")
end

local function send_uosc_menu(data, is_open_call)
    data.type = MENU_TYPE
    -- 注意: uosc 的 Menu:update 会重建 root 对象，因此每次 update-menu 也必须携带 callback
    data.callback = { "ani_cli", "menu-event" }
    local json = utils.format_json(data)
    if not ui.open or is_open_call then
        ui.open = true
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    else
        mp.commandv("script-message-to", "uosc", "update-menu", json)
    end
end

render_search_menu = function(is_open_call)
    local items = {}
    ui.view_items = {}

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
            table.insert(items, {
                title = it.title,
                hint = (ui.active_tab == "all") and ("[" .. it.badge .. "]") or "",
                icon = "play_arrow",
                keep_open = false,
                value = { action = "pick", index = i },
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
                    title = st.label .. " 未找到番剧",
                    align = "center",
                    muted = true,
                    italic = true,
                    selectable = false,
                })
            end
        else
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
                    title = "正在并行搜索各番剧源…",
                    icon = "spinner",
                    align = "center",
                    muted = true,
                    italic = true,
                    selectable = false,
                })
            elseif #errs > 0 then
                table.insert(items, {
                    title = "未找到番剧（" .. table.concat(errs, "；") .. "）",
                    icon = "info",
                    align = "center",
                    muted = true,
                    selectable = false,
                })
            else
                table.insert(items, {
                    title = "未找到番剧: " .. ui.query,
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

    local q_desc
    if ui.cn_query and ui.cn_query ~= ui.query then
        q_desc = string.format("Miru: %s / 中文源: %s", ui.query, ui.cn_query)
    else
        q_desc = "关键词: " .. ui.query
    end
    local foot
    if state.target_ep and state.target_ep ~= "" then
        foot = string.format("%s  ·  目标: 第 %s 集（回车直达播放）  ·  ←/→ 或 1-%d 切 Tab  ·  Esc 关闭", q_desc, state.target_ep, #ui.tabs)
    else
        foot = string.format("%s  ·  ←/→ 或 1-%d 切换 Tab  ·  回车选集  ·  Esc 关闭", q_desc, #ui.tabs)
    end
    local payload = {
        title = build_menu_title(),
        footnote = foot,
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
    render_search_menu(false)
end

local function on_menu_event(raw_json)
    local ev = utils.parse_json(raw_json or "")
    if type(ev) ~= "table" then return end

    if ev.type == "close" then
        -- 防止旧菜单被同类型新菜单替换时迟到的 close 误把 ui.open 置为 false
        if mp.get_property("user-data/uosc/menu/type") ~= MENU_TYPE then
            ui.open = false
            state.target_ep = nil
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
                render_search_menu(false)
            end
        elseif action == "pick" then
            local chosen = ui.view_items[ev.value.index]
            close_search_menu()
            if chosen then
                fetch_episodes_and_select(chosen.id, chosen.title)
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
                    render_search_menu(false)
                end
            end
        end
    end
end

mp.register_script_message("menu-event", on_menu_event)

local function do_search(query, target_ep, cn_query)
    if not query or query:match("^%s*$") then
        osd("关键词为空", 3)
        return
    end
    state.search_seq = state.search_seq + 1
    local my_seq = state.search_seq
    state.target_ep = (target_ep and tostring(target_ep) ~= "") and tostring(target_ep) or nil
    local cn_q = (cn_query and not cn_query:match("^%s*$")) and cn_query or nil

    local tabs = {}
    local sources = {}
    local enabled_defs = {}
    for _, def in ipairs(SOURCE_DEFS) do
        local en = not not opts[def.enable_opt]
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
            table.insert(enabled_defs, def)
        end
    end

    if #enabled_defs == 0 then
        osd("未启用任何番剧源", 3)
        return
    end

    if #enabled_defs > 1 then
        table.insert(tabs, { id = "all", label = "全部", short = "全部" })
    end
    for _, def in ipairs(enabled_defs) do
        table.insert(tabs, { id = def.id, label = def.label, short = def.short })
    end

    ui.query = query
    ui.cn_query = cn_q
    ui.tabs = tabs
    ui.sources = sources
    ui.active_tab = tabs[1].id

    render_search_menu(not ui.open)

    local function finish_source(source_id, stdout, err_msg)
        if my_seq ~= state.search_seq then return end
        local st = ui.sources[source_id]
        if not st then return end
        if err_msg and err_msg ~= "" then
            st.status = "error"
            st.error = err_msg
            st.items = {}
            st.total = 0
        else
            local capped, total = parse_search_output(source_id, stdout)
            st.status = "done"
            st.items = capped
            st.total = total
            st.error = nil
        end
        if ui.open then
            render_search_menu(false)
        end
    end

    for _, def in ipairs(enabled_defs) do
        local sid = def.id
        local source_query = (sid == "miruro") and query or (cn_q or query)
        run_helper_raw("search", { sid, source_query }, function(stdout, err)
            if err then
                msg.error(def.label .. " 搜索失败: " .. err)
            end
            finish_source(sid, stdout, err)
        end)
    end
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
                local badge = SOURCE_BY_ID[provider_for_id(raw_id)].badge
                table.insert(entries, { ep_no = ep_no, raw_id = raw_id, title = title })
                table.insert(display, string.format("[%s] %s  (上次看到第 %s 集)", badge, title, ep_no))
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
                run_helper("resolve_history", { entry.raw_id, entry.title, entry.ep_no }, function(out, rerr)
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

local function on_file_loaded()
    local ps = state.pending_subs
    if not ps then return end
    state.pending_subs = nil
    local cur = mp.get_property("media-title")
    if not cur or cur ~= ps.media_title then return end
    if ps.en then
        mp.commandv("sub-add", ps.en, ps.zh and "auto" or "select", "[Miruro] English")
    end
    if ps.zh then
        mp.commandv("sub-add", ps.zh, "select", "[Miruro] 中文")
    end
end

mp.register_event("file-loaded", on_file_loaded)

mp.add_key_binding(opts.key_search, "search", on_search_binding, { complex = true })
mp.add_key_binding(opts.key_history, "history", open_history)
mp.add_key_binding(opts.key_episodes, "episodes", open_current_episodes)
mp.add_key_binding(opts.key_next, "next", function() step_episode(1) end)
mp.add_key_binding(opts.key_prev, "prev", function() step_episode(-1) end)
mp.register_script_message("search", function(query, target_ep, cn_query)
    if query and query ~= "" then
        do_search(query, target_ep, cn_query)
    else
        open_search()
    end
end)
