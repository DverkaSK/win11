# Shared settings. Machine-specific values (users, target disk, ISO, certs) live in config.local.psd1
# (git-ignored; template: config.local.example.psd1), which overrides any key here.
@{
    # --- Where -------------------------------------------------------------------------
    TargetRoot       = 'W:'                        # letter the new Windows partition gets while we run from the old one
    WorkDir          = 'D:\WinInstall'             # durable place on another disk: ISO, drivers, BCD/hive backups, logs, Wi-Fi export

    # --- Windows image -----------------------------------------------------------------
    ImageName        = 'Windows 11 Pro'            # picked from install.wim by name (index differs between ISOs)
    Locale           = 'ru-RU'

    # --- What to copy ------------------------------------------------------------------
    # Profile root is copied whole except these (AppData is handled selectively below).
    ProfileExcludeDirs  = @('AppData')
    ProfileExcludeFiles = @('NTUSER.DAT*', 'ntuser.dat*', 'ntuser.ini', 'UsrClass.dat*', 'desktop.ini')
    # Roaming: everything except these.
    RoamingExclude   = @('Microsoft', 'NVIDIA')
    # Local: only these (the rest is caches or comes back with installers).
    LocalInclude     = @('Programs', 'Yandex', 'CapCut', 'Everything', 'Zed', 'OpenCode',
                         'rustdesk', 'TeamSpeak', 'Battlestate Games', 'BatteryHub', 'agy', 'ffcompress')
    LocalLowInclude  = @('CyberneticWalrus', 'Battlestate Games')
    # Bits of Roaming\Microsoft / Local\Microsoft that carry user settings.
    MicrosoftDirs    = @('Roaming\Microsoft\Windows\Themes', 'Local\Microsoft\Windows\Themes', 'Local\Microsoft\Windows\Fonts',
                         'Roaming\Microsoft\Windows\Start Menu\Programs', 'Roaming\Microsoft\Internet Explorer\Quick Launch',
                         'Roaming\Microsoft\Windows\PowerShell', 'Roaming\Microsoft\Windows\Recent\AutomaticDestinations',
                         'Local\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState')
    # Folders in C:\ root to copy as-is.
    RootDirs         = @('adb', 'demo', 'fake-libreoffice', 'ghidra', 'home', 'opt', 'SCANNER', 'tmp', 'wt')
    # Extra C:\Windows content (custom cursor scheme etc.).
    WindowsDirs      = @('Cursors\W11 Cursor Dark Free')
    # Parked on ParkDir instead of the new system disk (paths relative to the profile).
    ParkPaths        = @('AppData\Roaming\PrismLauncher', 'AppData\Roaming\.minecraft', 'AppData\Roaming\Minecraft Bedrock',
                         'AppData\Local\Programs\PrismLauncher')

    # --- Apps ----------------------------------------------------------------------------
    Claudex          = $true                       # Codex CLI, Warp, framed input and live permissions
    WingetTimeoutMin = 20                          # per package in first-boot\setup.ps1; a hung download is killed and logged as 'timeout'
    # winget ids installed on the new system in addition to `winget export` of the old one.
    ExtraWingetIds   = @('Mozilla.Firefox.ru', 'DBeaver.DBeaver.Community', 'qBittorrent.qBittorrent',
                         'RustDesk.RustDesk', 'TimKosse.FileZilla.Client',
                         'File-New-Project.EarTrumpet', 'mitmproxy.mitmproxy')

    # --- Win11Debloat (detected on the old system with tools\w11d-detect.ps1) ----------------
    DebloatApps      = @('Clipchamp.Clipchamp', 'Microsoft.BingNews', 'Microsoft.BingSearch', 'Microsoft.BingWeather', 'Microsoft.GetHelp',
                         'Microsoft.MicrosoftOfficeHub', 'Microsoft.MicrosoftSolitaireCollection', 'Microsoft.MicrosoftStickyNotes',
                         'Microsoft.PowerAutomateDesktop', 'Microsoft.ScreenSketch', 'Microsoft.Todos', 'Microsoft.WindowsAlarms',
                         'Microsoft.WindowsCamera', 'Microsoft.WindowsFeedbackHub', 'Microsoft.WindowsSoundRecorder', 'Microsoft.Xbox.TCUI',
                         'Microsoft.YourPhone', 'MicrosoftCorporationII.QuickAssist')
    # OneDrive is removed by first-boot\remove-onedrive.ps1, NOT by Win11Debloat: that one would uninstall it
    # without first moving the files that really are on disk.
    RemoveOneDrive   = $true
    NeverSleep       = $true    # power plan: no sleep / hibernate / monitor-off timers
    CleanDesktop     = $true    # after installs: delete every .lnk/.url from the desktops (folders stay)
    NoWindowsHello   = $true    # no PIN / Windows Hello: password sign-in only, Hello policies off (first-boot\remove-hello.ps1)
    NoFirewallPrompts = $true   # firewall stays on, but never pops "allow this app on public networks?" (NotifyOnListen off)
    # Do-not-disturb does not switch itself on for full-screen apps and games (first-boot\no-auto-dnd.ps1): its bell
    # shifted the tray and the BatteryHub mouse battery 28 px each time the Telegram photo/video viewer opened.
    NoAutoDnd        = $true
    # Autostart entries turned off like Task Manager does (first-boot\disable-startup.ps1). Value names of the Run keys
    # or file names in the Startup folders, wildcards allowed; `disable-startup.ps1 -List` shows what there is.
    # Default browser for web links and web files (first-boot\default-browser.ps1): a policy Windows applies at every
    # sign-in, so it stays even if Edge or an update resets the choice. Types = what the browser takes over (as Windows
    # names them; the browser must register each). ftp is left out (Firefox has no FTP), images and .mht stay as they are.
    DefaultBrowser   = @{ Name = 'Firefox'
                          Types = @('http', 'https', 'mailto', '.htm', '.html', '.shtml', '.xht', '.xhtml', '.svg', '.pdf') }
    StartupDisabled  = @('Discord', 'Docker Desktop', 'EADM', 'LGHUB', 'MicrosoftEdgeAutoLaunch_*', 'Steam', 'WingetUI',
                         'RadminVPN')
    # BatteryHub tray card opens only on click, not on hover (setup.ps1 writes ...\Taskbar\CardOnClick and \CardOpen).
    # Device keys as in ...\Taskbar\Known (vendor:VID:PID); every device already in Known gets it too.
    BatteryHubCardOnClick = @('mchose:3837:1018')   # MCHOSE A7 V3 Ultra+ (2.4 GHz receiver)
    # Microphone processing with Equalizer APO instead of SteelSeries GG / Sonar (first-boot\mic-apo.ps1): the chain in
    # first-boot\mic-apo.txt (own plugin: noise suppression, tone, auto level, limiter) on the mic whose name contains Device.
    # LevelDb = the mic's level in Windows (the AM8 ignores it: its real gain is the knob on the body, the plugin levels the rest); DefaultMic / DefaultPlayback = make them the defaults.
    # DisableMics = mics turned off (by name), here the webcam's: Windows made it the default when it was plugged in.
    MicApo           = @{ Device = 'fifine Microphone'; Chain = 'mic-apo.txt'; LevelDb = 27.5; ApoVersion = '1.4.2'
                          DefaultMic = $true; DefaultPlayback = 'Realtek HD Audio 2nd output'
                          DisableMics = @('HD Pro Webcam C920') }
    # Webcam image settings (first-boot\webcam.ps1), set in the camera for every app and put back by the task
    # "Webcam settings" at logon / when plugged in. Names: Brightness Contrast Saturation Sharpness Gain WhiteBalance
    # BacklightComp PowerlineFreq (picture) and Exposure Focus Zoom Pan Tilt (camera); a number or 'auto'.
    # C920: brightness a bit under the default. Auto exposure meters the whole frame (dark wood around), so with a white
    # page on the monitor the face got over 190 of 255 and the window clipped at the default and above; at 110 nothing clips.
    # Share = several apps at once (OBS and a call): Windows camera policy AutoShare, otherwise the first app locks it.
    Webcam           = @{ Device = 'HD Pro Webcam C920'; Settings = @{ BacklightComp = 0; Brightness = 110; Contrast = 128 }
                          Share = $true }
    # OBS scene collections + profiles saved to first-boot\obs\ by tools\obs-export.ps1 and put back by first-boot\obs-scenes.ps1
    # (audio devices / monitors by name, secrets in the git-ignored first-boot\obs\secrets.psd1).
    ObsScenes        = @{ Collections = @('Stream', 'Запись'); Profiles = @('Stream', 'Запись') }
    # OBS replay buffer (first-boot\obs-replay.ps1): OBS starts in the tray at logon and keeps the last Minutes of the
    # primary monitor + PC sound + mic in memory; Hotkey saves them to %USERPROFILE%\<Folder>. Kbps = H.264 NVENC VBR target.
    # ExtraSound = output devices recorded besides the default one (by name; for setups that split sound into several).
    # SaveSound = played when the replay is saved (a file from C:\Windows\Media or a full path); no sound = not saved.
    # SeparateTracks = extra audio tracks (PC only, mic only) for editors; off: the Windows trim keeps only one, the mic.
    ObsReplay        = @{ Minutes = 5; Hotkey = 'Alt+F10'; Folder = 'Videos\Replays'; Fps = 60; Kbps = 20000
                         ExtraSound = @()
                         SaveSound = 'Windows Notify System Generic.wav'; SeparateTracks = $false }
    DebloatSwitches  = @('DisableTelemetry', 'DisableSuggestions', 'DisableNotifications', 'DisableLockscreenTips', 'DisableStartAllApps',
                         'DisableStartPhoneLink', 'DisableBing', 'DisableSettings365Ads', 'EnableDarkMode', 'RevertContextMenu',
                         'DisableMouseAcceleration', 'DisableStickyKeys', 'HideSearchTb', 'HideTaskview', 'HideChat', 'DisableFastStartup',
                         'ExplorerToThisPC', 'ShowKnownFileExt', 'ShowHiddenFolders', 'DisableWidgets', 'DisableCopilot', 'DisableRecall',
                         # The old system hid "Recently added" via the HideRecentlyAddedApps policy (06 copies it), but the
                         # 26H2 Start menu ignores it and shows a "Recent" block; HideRecommendedSection hides it (2026-12-19).
                         'DisableStartRecommended')
}
