-- OBS script: plays a sound when the replay buffer has been saved, so you know the hotkey worked
-- (no sound = nothing was saved). obs-replay.ps1 copies it to %APPDATA%\obs-studio and adds it to the Replay
-- scene collection with the sound from ObsReplay.SaveSound. By hand: OBS -> Tools -> Scripts -> "+", pick a .wav.
--
-- The sound goes to the default output device through PlaySound (winmm), so the next replay records it too.

local obs = obslua
local ffi = require("ffi")

ffi.cdef [[
int PlaySoundW(const wchar_t *sound, void *hmod, unsigned int flags);
int MultiByteToWideChar(unsigned int cp, unsigned long flags, const char *src, int srclen, wchar_t *dst, int dstlen);
]]
local winmm = ffi.load("winmm")

local SND_ASYNC, SND_NODEFAULT, SND_FILENAME = 0x0001, 0x0002, 0x00020000
local DEFAULT_SOUND = "C:\\Windows\\Media\\Windows Notify System Generic.wav"

local sound = nil   -- UTF-16 copy of the path; kept alive while PlaySound plays it asynchronously

local function wide(s)   -- OBS gives UTF-8, PlaySoundW wants UTF-16 (the path may be non-ASCII)
    local buf = ffi.new("wchar_t[?]", #s + 1)
    ffi.C.MultiByteToWideChar(65001, 0, s, -1, buf, #s + 1)
    return buf
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVED and sound ~= nil then
        winmm.PlaySoundW(sound, nil, SND_FILENAME + SND_NODEFAULT + SND_ASYNC)
        obs.script_log(obs.LOG_INFO, "replay saved, sound played")
    end
end

function script_description()
    return "Plays a sound when the replay buffer has been saved."
end

function script_properties()
    local props = obs.obs_properties_create()
    obs.obs_properties_add_path(props, "sound", "Sound", obs.OBS_PATH_FILE, "Sound (*.wav)", "C:\\Windows\\Media")
    return props
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "sound", DEFAULT_SOUND)
end

function script_update(settings)
    local path = obs.obs_data_get_string(settings, "sound")
    sound = (path ~= nil and path ~= "") and wide(path) or nil
end

function script_load(settings)
    obs.obs_frontend_add_event_callback(on_event)
end
