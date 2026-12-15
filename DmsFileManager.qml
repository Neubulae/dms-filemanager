import QtQuick
import QtQuick.Controls
import Qt.labs.folderlistmodel
import Qt.labs.platform as Platform
import Qt5Compat.GraphicalEffects
import Quickshell
import Quickshell.Wayland
import Quickshell.Widgets
import Quickshell.Io
import qs.Common
import qs.Common as DmsCommon
import qs.Widgets
import qs.Services
import qs.Modules.Plugins
import qs.Modals.Common
import QtQuick.Dialogs
import QtMultimedia
import "./dms-common"
import "./components"

DesktopPluginComponent {
    id: root

    property var screen: null
    property bool acceptsKeyboardFocus: true
    property bool _previewBusy: false

    // DesktopWidgetContent assigns instanceId/instanceData *after* creating us,
    // so the first evaluation of targetFolderUrl falls back to "home". Once the
    // real instance config arrives, make sure the view reflects targetFolderUrl
    // without forcing a blank-and-reload on unrelated setting updates.
    onPluginDataChanged: Qt.callLater(() => {
        if (root.currentFolderKey === "trash") {
            if (!trashListProc.running && root._trashEntries.length === 0)
                root.reloadTrash();
            return;
        }
        var url = root.targetFolderUrl;
        if (!url)
            return;
        var target = Qt.resolvedUrl(url);
        if (root._cleanPath(String(folderModel.folder)) !== root._cleanPath(String(target))) {
            folderModel.folder = Qt.binding(() => root.targetFolderUrl ? Qt.resolvedUrl(root.targetFolderUrl) : "");
        }
    })

    // In-plugin notification pill (empty trash progress/result etc.)
    property string _inlineToastText: ""
    property bool _inlineToastError: false
    property bool _inlineToastVisible: false

    function showInlineToast(text, isError) {
        _inlineToastText = text;
        _inlineToastError = !!isError;
        _inlineToastVisible = true;
        _inlineToastTimer.restart();
    }

    Timer {
        id: _inlineToastTimer
        interval: 2600
        onTriggered: root._inlineToastVisible = false
    }

    layer.enabled: true
    layer.effect: OpacityMask {
        maskSource: Rectangle {
            width: root.width
            height: root.height
            radius: 12
        }
    }


    // Desktop widget dimensions
    minWidth: 200
    minHeight: 200
    
    // Default initial size if not set
    widgetWidth: pluginData.widgetWidth ?? 1010
    widgetHeight: pluginData.widgetHeight ?? 497

    // Settings config
    readonly property bool followSystemBackgroundOpacity: pluginData.followSystemBackgroundOpacity ?? false
    readonly property bool followSystemBorderOpacity: pluginData.followSystemBorderOpacity ?? false
    readonly property bool followSystemSidebarOpacity: pluginData.followSystemSidebarOpacity ?? false
    readonly property real backgroundOpacity: followSystemBackgroundOpacity ? Theme.popupTransparency : (pluginData.backgroundOpacity ?? 0) / 100
    readonly property real borderOpacity: followSystemBorderOpacity
        ? ((typeof BlurService !== "undefined" && BlurService.standaloneBorderWidth === 0) ? 0 : Theme.layerOutlineOpacity)
        : (pluginData.borderOpacity ?? 39) / 100
    readonly property real folderDropdownOpacity: followSystemSidebarOpacity
        ? Theme.popupTransparency
        : (pluginData.folderDropdownOpacity !== undefined ? (pluginData.folderDropdownOpacity / 100) : Theme.popupTransparency)
    property string popupColor: pluginData.popupColor ?? ""
    property string sidebarColor: pluginData.sidebarColor ?? ""
    readonly property color _dmsMenuSurface: root.popupColor !== ""
        ? Theme.withAlpha(root.popupColor, Theme.popupTransparency)
        : Theme.readableSurface
    readonly property color _dmsMenuBorder: (typeof BlurService !== "undefined" && BlurService.standaloneBorderColor !== undefined)
        ? BlurService.standaloneBorderColor
        : Theme.outlineMedium
    readonly property int _dmsMenuBorderWidth: (typeof BlurService !== "undefined" && BlurService.standaloneBorderWidth !== undefined)
        ? BlurService.standaloneBorderWidth
        : 1
    readonly property color _dmsSidebarSurface: root.sidebarColor !== ""
        ? Qt.alpha(root.sidebarColor, root.folderDropdownOpacity)
        : (root.followSystemSidebarOpacity ? Theme.readableSurface : Theme.withAlpha(Theme.readableSurface, root.folderDropdownOpacity))
    property bool showHidden: pluginData.showHidden ?? false
    property int cellSize: pluginData.cellSize ?? 78
    readonly property double sizeScale: cellSize / 84.0
    readonly property string sortBy: pluginData.sortBy ?? "type"
    // FolderListModel re-sorts internally without emitting countChanged,
    // so the filtered copy must be rebuilt when the sort field changes.
    onSortByChanged: Qt.callLater(updateFilteredModel)
    readonly property string viewMode: pluginData.viewMode ?? "grid"
    onViewModeChanged: {
        if (typeof fileGrid !== "undefined" && fileGrid) {
            fileGrid.contentX = 0;
            fileGrid.contentY = 0;
        }
    }
    readonly property string headerPosition: pluginData.headerPosition ?? "bottom"
    property bool showHeader: pluginData.showHeader ?? true
    readonly property bool showSidebar: pluginData.showSidebar ?? true
    readonly property bool _sidebarDocked: showSidebar && sidebarPinned
    readonly property bool useSystemIconTheme: pluginData.useSystemIconTheme ?? true
    onShowSidebarChanged: {
        if (!showSidebar) {
            if (folderDropdown.opened) folderDropdown.close();
            if (driveListPopup.visible) driveListPopup.close();
        }
    }
    readonly property var pinnedPaths: pluginData.pinnedPaths ?? []
    onPinnedPathsChanged: { updateFilteredModel(); buildFolderDropdownModel(); }

    // Close-on-outside-click for all popups: the modal grab only covers this
    // surface, so presses outside the plugin never reach the Popups. Track
    // the Niri focused toplevel instead — clicking another app or the desktop
    // shifts focus and closes them; clicking inside the plugin leaves focus
    // (and open popups) untouched.
    readonly property int _niriFocusedWindowId: {
        const wins = CompositorService.isNiri ? NiriService.windows : [];
        for (var i = 0; i < wins.length; i++)
            if (wins[i].is_focused)
                return wins[i].id;
        return -1;
    }
    on_NiriFocusedWindowIdChanged: closeAllTransientPopups()

    function closeAllTransientPopups() {
        if (viewModeDropdown.visible) viewModeDropdown.close();
        if (settingsDropdown.visible) settingsDropdown.close();
        if (quickMenu.opened) quickMenu.hide();
        if (trashActionPopup.opened) trashActionPopup.hide();
        if (blankContextMenu.opened) blankContextMenu.hide();
        // Overwrite dialog has no outside-close policy of its own; dismissing
        // it on focus loss also discards the pending paste ops.
        if (overwriteDialog.opened) { overwriteDialog.close(); root._pastePendingOps = []; root._pasteOverwriteAll = false; }
        // Pinned sidebar is a persistent panel — only close when unpinned.
        if (!root._sidebarDocked && folderDropdown.opened) folderDropdown.close();
        if (emptyTrashConfirm.visible) emptyTrashConfirm.close();
        if (driveListPopup.visible) driveListPopup.close();
        if (createDropdown.opened) createDropdown.hide();
        if (sortByDropdown.visible) sortByDropdown.close();
        if (filterDropdown.visible) filterDropdown.close();
        if (previewPopup.visible) previewPopup.close();
        if (folderPathEditMode) {
            folderPathEditMode = false;
            pathCompletionPopup.close();
            _pathCompletions = [];
            _pathCompletionIndex = -1;
        }
    }

    property var folderDropdownModel: []

    // ── Dropdown drag-to-reorder state ──
    property bool _dropDragActive: false
    property int _dropDragFromIdx: -1
    property int _dropDragToIdx: -1
    property string _dropDragOrderKey: "folderDropdownOrder"

    property var stacks: pluginData.stacks ?? []
    onStacksChanged: updateFilteredModel()
    property var expandedStackIds: []

    // ── Plugin I18n ──────────────────────────────────────────────────────────────
    property string pluginLanguage: pluginData.pluginLanguage ?? "en"
    onPluginLanguageChanged: {
        _applyPluginLanguage(pluginLanguage);
        buildFolderDropdownModel();
    }
    property var _pluginFlatTranslations: ({})
    property bool _pluginI18nReady: false

    // ── Reactive Language Sync ──
    // DesktopPluginComponent binds pluginData = instanceConfig for instances.
    // Global settings changes (e.g. language in FolderViewSettings) update
    // the pluginService store and emit pluginDataChanged, but the instanceConfig
    // reference stays the same → QML does NOT see a change → pluginLanguage
    // never updates → translations never reload.
    //
    // Fix: poll pluginService.loadPluginData() on a timer.  ~800 ms latency
    // on language switch is imperceptible and this bypasses every QML binding /
    // signal wiring issue in one shot.
    Timer {
        id: languageSyncTimer
        interval: 800
        repeat: true
        running: true
        onTriggered: {
            if (!pluginService) return;
            var lang = pluginService.loadPluginData(pluginId, "pluginLanguage", "system");
            if (lang !== pluginLanguage)
                pluginLanguage = lang;
        }
    }

    // Poll mounted drives so hot-plugged USB / newly mounted partitions
    // appear in the folderDropdown without requiring a restart.
    Timer {
        id: drivePollTimer
        interval: 5000
        repeat: true
        running: true
        onTriggered: {
            if (folderDropdown && (folderDropdown.visible || folderDropdown.opened))
                buildFolderDropdownModel();
        }
    }

    // Background lsblk scan for unmounted drive detection
    Timer {
        id: driveScanTimer
        interval: 6000
        repeat: true
        running: true
        onTriggered: {
            lsblkProc.running = true;
            if (!gvfsMountProc.running) gvfsMountProc.running = true;
        }
    }

    // Model arrays that auto-rebuild when translations change (non-readonly so i18n()
    // bindings re-evaluate when _pluginFlatTranslations or I18n.translations change)
    property var _viewModeOptions: [
        { label: i18n("Grid View"), value: "grid", icon: "grid_view" },
        { label: i18n("Column Grid"), value: "grid_vertical", icon: "view_column" },
        { label: i18n("List View"), value: "list", icon: "view_list" },
        { label: i18n("Compact View"), value: "compact", icon: "view_module" }
    ]
    property var _createNewOptions: [
        { label: i18n("New Folder"), value: "folder", icon: "create_new_folder" },
        { label: i18n("New Document"), value: "file", icon: "note_add" },
        { label: i18n("New App"), value: "app", icon: "add_to_home_screen" }
    ]
    property var _sortOptions: [
        { label: i18n("Sort by Name"), value: "name", icon: "sort_by_alpha" },
        { label: i18n("Sort by Date"), value: "time", icon: "schedule" },
        { label: i18n("Sort by Size"), value: "size", icon: "bar_chart" },
        { label: i18n("Sort by Type"), value: "type", icon: "category" }
    ]
    property var _fileTypeOptions: [
        { label: i18n("All Files"), value: "all", icon: "menu" },
        { label: i18n("Folders Only"), value: "folders", icon: "folder" },
        { label: i18n("Files Only"), value: "files", icon: "description" },
        { label: i18n("Images Only"), value: "images", icon: "image" },
        { label: i18n("Documents Only"), value: "documents", icon: "article" },
        { label: i18n("Audio & Video"), value: "audio_video", icon: "movie" }
    ]
    property var _timeFilterOptions: [
        { label: i18n("Any Time"), value: "all", icon: "schedule" },
        { label: i18n("Last 24 Hours"), value: "today", icon: "today" },
        { label: i18n("Last 7 Days"), value: "week", icon: "date_range" },
        { label: i18n("Last 30 Days"), value: "month", icon: "calendar_month" },
        { label: i18n("Last 365 Days"), value: "year", icon: "history" }
    ]
    property var _headerPositionOptions: [
        { label: i18n("Top"), val: "top" },
        { label: i18n("Bottom"), val: "bottom" }
    ]

    readonly property bool isScrolledDown: viewMode === "grid"
        ? (typeof fileGrid !== "undefined" && fileGrid ? fileGrid.contentY > 50 : false)
        : viewMode === "grid_vertical"
        ? (typeof fileGrid !== "undefined" && fileGrid ? fileGrid.contentX > 50 : false)
        : viewMode === "list"
        ? (typeof fileList !== "undefined" && fileList ? fileList.contentY > 50 : false)
        : viewMode === "compact"
        ? (typeof fileCompact !== "undefined" && fileCompact ? fileCompact.contentY > 50 : false)
        : false

    // Resolved Folder Settings & URL
    property string folderType: pluginData.folderType ?? "home"
    // Aggregated trash contents (home trash + every mounted volume's trash).
    // gio trash writes to the volume's own trash, so reading only the home
    // trash hid files deleted from other mounts (e.g. /projects).
    property var _trashEntries: []
    property bool _trashReloadQueued: false
    onCurrentFolderKeyChanged: {
        if (currentFolderKey === "trash") reloadTrash();
    }
    // Empty-state check that works for the aggregated trash view too:
    // folderModel still points at the home trash, which can be empty while
    // other volumes' trash is not.
    readonly property bool _folderIsEmpty: root.currentFolderKey === "trash"
        ? root._trashEntries.length === 0
        : folderModel.count === 0
    property string customFolderPath: pluginData.customFolderPath ?? ""
    // Set to true when browsing a mounted drive partition (from driveListPopup)
    property bool _isOnDrive: false
    // Current drive info (label, path, icon) for showing drive entry in folderDropdown
    property var _currentDriveInfo: ({})

    // ── Idle slideshow (screensaver) ─────────────────────────────────────────
    // Plays images from a folder inside the plugin after the configured
    // period of inactivity.
    property bool slideshowEnabled: pluginData.slideshowEnabled ?? false
    property string slideshowPath: pluginData.slideshowPath ?? ""
    property real slideshowIdleMinutes: pluginData.slideshowIdleMinutes ?? 5
    property bool _slideshowPending: false
    // True while the idle slideshow is driving the normal preview popup.
    property bool _idlePreviewActive: false

    // ── Startup location ──────────────────────────────────────────────────────
    // A file manager is most useful when it comes back to where you left it, so
    // `lastFolderPath` is written on every navigation.  Users who prefer a fixed
    // start directory can turn `rememberLastFolder` off and set
    // `startupFolderPath` in the plugin settings.
    property bool rememberLastFolder: pluginData.rememberLastFolder ?? true
    property string startupFolderPath: pluginData.startupFolderPath ?? ""
    property string lastFolderPath: pluginData.lastFolderPath ?? ""
    // Session-only: where the user navigated to during *this* run. It is never
    // persisted, so on the next start the launch folder (remembered folder, or
    // the fixed startup folder when remembering is off) applies again.
    property string sessionFolderPath: ""
    onRememberLastFolderChanged: root.sessionFolderPath = ""
    onStartupFolderPathChanged: root.sessionFolderPath = ""

    function folderPathToUrl(path) {
        let p = String(path ?? "").trim();
        if (p === "")
            return "";
        if (p.startsWith("file://"))
            return p;
        if (p.startsWith("~/"))
            return Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString() + p.substring(1);
        return "file://" + p;
    }

    readonly property string targetFolderUrl: {
        // 0) navigation done in this session wins over the launch folder
        if (sessionFolderPath.trim() !== "") {
            const session = folderPathToUrl(sessionFolderPath);
            if (session !== "")
                return session;
        }
        // 1) remember last visited folder (default)
        if (rememberLastFolder && lastFolderPath.trim() !== "") {
            const restored = folderPathToUrl(lastFolderPath);
            if (restored !== "")
                return restored;
        }
        // 2) explicit startup folder when "remember" is switched off
        if (!rememberLastFolder && startupFolderPath.trim() !== "") {
            const startup = folderPathToUrl(startupFolderPath);
            if (startup !== "")
                return startup;
        }
        // 3) legacy behaviour: standard folder chosen from the dropdown
        switch (folderType) {
            case "home":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString();
            case "downloads":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DownloadLocation).toString();
            case "music":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.MusicLocation).toString();
            case "pictures":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.PicturesLocation).toString();
            case "videos":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.MoviesLocation).toString();
            case "documents":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DocumentsLocation).toString();
            case "trash":
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString() + "/.local/share/Trash/files";
            case "custom": {
                if (customFolderPath && customFolderPath.trim() !== "") {
                    const clean = customFolderPath.trim();
                    if (clean.startsWith("~/")) {
                        return Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString() + clean.substring(1);
                    }
                    return "file://" + clean;
                }
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DesktopLocation).toString();
            }
            default:
                return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DesktopLocation).toString();
        }
    }

    // Which sidebar entry matches the folder that is actually shown?  `folderType`
    // alone is stale (it is persisted from the last navigation), so derive the
    // key from the rendered URL instead.
    readonly property string currentFolderKey: {
        const cur = root._cleanPath(String(root.targetFolderUrl));
        if (cur === "")
            return "custom";
        if (cur === "/")
            return "root";
        const keys = ["home", "desktop", "downloads", "music", "pictures", "videos", "documents", "trash"];
        for (let i = 0; i < keys.length; ++i) {
            const std = root._cleanPath(root.resolveStandardFolderPath(keys[i]));
            if (std !== "" && std === cur)
                return keys[i];
        }
        return "custom";
    }

    function folderBaseName(path) {
        const clean = String(path ?? "").trim().replace(/^file:\/\//, "").replace(/\/+$/, "");
        if (clean === "")
            return "";
        const last = clean.split("/").pop();
        return last || "/";
    }

    property string folderDisplayName: {
        // The header must describe the folder that is actually shown, not the
        // legacy `folderType` value it was restored from.
        if (currentFolderKey === "trash")
            return i18n("Trash");
        if (sessionFolderPath.trim() !== "") {
            const sessionName = folderBaseName(sessionFolderPath);
            if (sessionName !== "")
                return sessionName;
        }
        if (rememberLastFolder && lastFolderPath.trim() !== "") {
            const last = folderBaseName(lastFolderPath);
            if (last !== "")
                return last;
        }
        if (!rememberLastFolder && startupFolderPath.trim() !== "") {
            const start = folderBaseName(startupFolderPath);
            if (start !== "")
                return start;
        }
        switch (folderType) {
            case "home": {
                var homePath = Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString();
                // Extract username from the last segment of the home path
                var parts = homePath.split("/");
                return parts[parts.length - 1] || i18n("Home");
            }
            case "desktop": return i18n("Desktop");
            case "downloads": return i18n("Downloads");
            case "music": return i18n("Music");
            case "pictures": return i18n("Pictures");
            case "videos": return i18n("Videos");
            case "documents": return i18n("Documents");
            case "trash": return i18n("Trash");
            case "custom":
                if (customFolderPath) {
                    const parts = customFolderPath.trim().split("/");
                    return parts[parts.length - 1] || i18n("Folder");
                }
                return i18n("Folder");
            default: return i18n("Folder");
        }
    }

    // Sorting field mapper
    readonly property int folderSortField: {
        switch (sortBy) {
            case "time": return FolderListModel.Time;
            case "size": return FolderListModel.Size;
            case "type": return FolderListModel.Type;
            default: return FolderListModel.Name;
        }
    }

    // Selected file tracking
    property var selectedFilePaths: []
    property var selectedPathsSet: ({})
    property string lastSelectedFilePath: ""
    property string searchPattern: ""
    property string selectedFileInfo: ""
    property bool extractAppIcons: pluginData.extractAppIcons !== false
    onExtractAppIconsChanged: { if (extractAppIcons) refreshCurrentFolder(); }
    readonly property string _appIconCacheDir: String(Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation)).replace(/^file:\/\//, "") + "/.config/DankMaterialShell/appicons"
    property var _cachedAppIcons: ({})
    // Session-level "no icon found" markers — avoids re-running the (slow)
    // extraction pipeline for icon-less AppImages on every folder refresh
    property var _extractFailedApps: ({})
    // One extraction at a time (same as dmsconky launcher) — parallel chains
    // would rm -rf each other's tmp dirs and race on cache writes
    property bool _iconExtractBusy: false
    property var _iconPendingApp: null
    property string emptyColor: pluginData.emptyColor ?? "#FFEA00"
    // Resolved color for the empty indicator dot: "" (follow theme) → primary
    readonly property string emptyIndicatorColor: emptyColor !== "" ? emptyColor : Theme.primary
    property string folderColor: pluginData.folderColor ?? "#00BCD4"
    // Color of folder/file names — used by the file views and the sidebar list.
    // "" follows the default text color (see FileItemDelegate._nameColor).
    property string nameColor: pluginData.nameColor ?? ""
    readonly property var favoritePaths: pluginData.favoritePaths ?? []
    onFavoritePathsChanged: buildFolderDropdownModel()

    function toggleFavorite(filePath) {
        if (!pluginService) return;
        var favs = root.favoritePaths.slice();
        var idx = favs.indexOf(filePath);
        if (idx !== -1) favs.splice(idx, 1);
        else favs.push(filePath);
        pluginService.savePluginData(pluginId, "favoritePaths", favs);
    }

    function _gtkBookmarksPath() {
        return root._cleanPath(Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString()) + "/.config/gtk-3.0/bookmarks";
    }

    FileView {
        id: gtkBookmarksFile
        preload: false
        atomicWrites: true
        onSaved: root.buildFolderDropdownModel()
        onSaveFailed: ToastService.showToast(i18n("Failed to update bookmarks"), ToastService.levelError)
    }

    function _readGtkBookmarksLines() {
        try {
            const xhr = new XMLHttpRequest();
            xhr.open("GET", "file://" + encodeURI(root._gtkBookmarksPath()), false);
            xhr.send();
            if (xhr.status === 0 || xhr.status === 200) {
                const raw = xhr.responseText || "";
                const out = [];
                for (const line of raw.split(/\r?\n/)) {
                    if (line.trim() !== "")
                        out.push(line);
                }
                return out;
            }
        } catch (e) {}
        return [];
    }

    function removeBookmark(filePath) {
        // Remove from in-memory model immediately
        const newModel = [];
        for (let i = 0; i < root.folderDropdownModel.length; i++) {
            const item = root.folderDropdownModel[i];
            if (!(item.value === "bookmark" && item.path === filePath)) {
                newModel.push(item);
            }
        }
        root.folderDropdownModel = newModel;

        const cleanTarget = root._cleanPath(filePath);
        const encoded = encodeURIComponent(cleanTarget).replace(/%2F/g, "/");
        const lines = root._readGtkBookmarksLines();
        const kept = lines.filter(line => {
            const uriPart = line.split(" ")[0];
            return uriPart.indexOf(encoded) === -1 && line.indexOf(cleanTarget) === -1;
        });
        gtkBookmarksFile.path = "";
        gtkBookmarksFile.path = root._gtkBookmarksPath();
        gtkBookmarksFile.setText(kept.length > 0 ? (kept.join("\n") + "\n") : "");
    }

    // Inline rename state: file path of the item currently renamed in place
    // ("" when no item is being renamed). _inlineRenameArmPath holds the path
    // queued by inlineRenameArmTimer until it fires.
    property string renamingFilePath: ""
    property string _inlineRenameArmPath: ""

    // Clipboard copy/paste (replaces drag-and-drop)
    property var copiedFilePaths: []
    property bool cutMode: false
    property var _pastePendingOps: []  // Array of {src, dest, isCut, conflict} pending user confirmation
    property bool _pasteOverwriteAll: false

    // Paste progress & queue state (native QML + cp/mv/ln/wl-paste)
    property bool pasteActive: false
    property string pastePhase: "running"  // running | done | failed | cancelled
    property string pasteCurrentName: ""
    property real pasteDone: 0
    property real pasteTotal: 0
    property int pasteOkCount: 0
    property int pasteFailCount: 0
    property bool _pasteHadJobs: false  // whether the last run actually transferred anything
    property string _pasteAction: "copy" // copy | move | link
    property bool _pasteIsMove: false   // true when the current run moves (cut) instead of copies
    property string _pasteLastError: ""  // last stderr error message from transfer worker
    property string _pasteStderr: ""     // stderr tail for failure diagnosis
    property var _pasteErrors: []
    property var _pasteQueue: []
    property int _pasteIndex: 0
    property bool _pasteImageMode: false

    function _syncToSystemClipboard() {
        if (root.copiedFilePaths.length === 0) return;
        var uris = root.copiedFilePaths.map(function(p) {
            return "file://" + root._cleanPath(p);
        }).join("\n");
        Quickshell.execDetached(["wl-copy", "-t", "text/uri-list", uris]);
    }

    Shortcut {
        sequence: StandardKey.Copy
        onActivated: {
            if (root.selectedFilePaths.length > 0) {
                root.copiedFilePaths = root.selectedFilePaths.slice();
                root.cutMode = false;
                root._syncToSystemClipboard();
            }
        }
    }
    Shortcut {
        sequence: StandardKey.Cut
        onActivated: {
            if (root.selectedFilePaths.length > 0) {
                root.copiedFilePaths = root.selectedFilePaths.slice();
                root.cutMode = true;
                root._syncToSystemClipboard();
            }
        }
    }
    Shortcut {
        sequence: StandardKey.Paste
        onActivated: root.pasteFiles()
    }
    Shortcut {
        sequence: "Del"
        onActivated: {
            if (root.selectedFilePaths.length > 0) {
                if (root.currentFolderKey === "trash") {
                    root.deleteFromTrashPermanently(root.selectedFilePaths[0]);
                } else {
                    const paths = root.selectedFilePaths.slice();
                    root.clearSelection();
                    root.trashPaths(paths);
                }
            }
        }
    }
    Shortcut {
        sequences: ["F2"]
        onActivated: {
            if (root.selectedFilePaths.length === 1) {
                root.armInlineRename(root.selectedFilePaths[0]);
            }
        }
    }
    Keys.priority: Keys.BeforeItem
    Keys.onPressed: event => {
        // Empty — Space is now handled by a Shortcut so it no longer depends
        // on `keyHandler` having activeFocus. Previously focus drift after popup
        // closes caused Space to silently stop working until a DMS restart.
    }
    // Space preview — Shortcut (focus-independent). Avoid "Space" string form
    // because it conflicts with TextInput/search typing; using Qt.Key_Space via
    // Keys.onPressed was the cause of the focus bug. Keep as Shortcut with the
    // activeFocus guard so search/rename/preview-content typing still get space.
    Shortcut {
        sequences: ["Space"]
        enabled: root.selectedFilePaths.length === 1
                 && !headerSearchField.activeFocus
                 && !previewPopup.opened
                 && !renameDialog.opened
                 && !createModal.opened
                 && !createDropdown.opened
                 && !createAppDialog.opened
                 && !createStackDialog.opened
                 && !overwriteDialog.opened
                 && !infoDialog.opened
                 && !quickMenu.opened
                 && !trashActionPopup.opened
                 && !blankContextMenu.opened
                 && !settingsDropdown.opened
        onActivated: {
            if (root._previewBusy) {
                // Stuck from a previous failed open → clear and retry
                root._previewBusy = false;
            }
            root._previewBusy = true;
            var path = root.selectedFilePaths[0];
            var entry = root._modelEntryByPath(path);
            if (!entry || entry.item.fileIsDir) {
                root._previewBusy = false;
                return;
            }
            previewPopup._currentIndex = entry.index;
            previewPopup.filePath = path;
            previewPopup.open();
        }
    }
    Shortcut {
        sequence: "Ctrl+H"
        onActivated: {
            root.showHidden = !root.showHidden;
            if (root.pluginService)
                root.pluginService.savePluginData(root.pluginId, "showHidden", root.showHidden);
        }
    }
    Shortcut {
        sequence: StandardKey.SelectAll
        onActivated: {
            var arr = [];
            var set = {};
            for (var i = 0; i < filteredModel.count; i++) {
                var fp = filteredModel.get(i).filePath;
                if (fp.startsWith("stack://")) continue;
                arr.push(fp);
                set[fp] = true;
            }
            root.selectedFilePaths = arr;
            root.selectedPathsSet = set;
        }
    }
    Shortcut {
        sequence: "Ctrl+F"
        onActivated: {
            headerSearchContainer.expanded = true;
            headerSearchField.forceActiveFocus();
        }
    }

    function clearSelection() {
        selectedFilePaths = [];
        selectedPathsSet = ({});
        lastSelectedFilePath = "";
    }

    function toggleSelection(filePath) {
        let arr = [];
        for (let i = 0; i < root.selectedFilePaths.length; i++)
            arr.push(root.selectedFilePaths[i]);
        let idx = arr.indexOf(filePath);
        if (idx === -1) {
            arr.push(filePath);
        } else {
            arr.splice(idx, 1);
        }
        let set = ({});
        for (let i = 0; i < arr.length; i++)
            set[arr[i]] = true;
        selectedPathsSet = set;
        selectedFilePaths = arr;
        lastSelectedFilePath = filePath;
    }

    function selectSingle(filePath) {
        let set = ({});
        set[filePath] = true;
        selectedPathsSet = set;
        selectedFilePaths = [filePath];
        lastSelectedFilePath = filePath;
    }

    function selectRangeTo(currentIndex) {
        if (lastSelectedFilePath === "") {
            if (filteredModel.count > currentIndex) {
                selectSingle(filteredModel.get(currentIndex).filePath);
            }
            return;
        }

        let anchorEntry = root._modelEntryByPath(lastSelectedFilePath);
        let lastIndex = anchorEntry ? anchorEntry.index : -1;

        if (lastIndex === -1) {
            if (filteredModel.count > currentIndex) {
                selectSingle(filteredModel.get(currentIndex).filePath);
            }
            return;
        }

        let start = Math.min(lastIndex, currentIndex);
        let end = Math.max(lastIndex, currentIndex);
        let newSelection = [];
        for (let i = 0; i < root.selectedFilePaths.length; i++)
            newSelection.push(root.selectedFilePaths[i]);

        let newSet = ({});
        for (let i = 0; i < newSelection.length; i++)
            newSet[newSelection[i]] = true;

        for (let i = start; i <= end; i++) {
            let path = filteredModel.get(i).filePath;
            if (!newSet[path]) {
                newSet[path] = true;
                newSelection.push(path);
            }
        }
        selectedPathsSet = newSet;
        selectedFilePaths = newSelection;
    }

    function _cleanPath(url) {
        let path = String(url);
        if (path.startsWith("file://")) {
            path = path.substring(7);
        }
        if (path.startsWith("localhost/")) {
            path = path.substring(9);
        }
        return path;
    }

    // Single source of truth for renaming, shared by the inline editor and the
    // rename dialog. Handles both virtual stacks and on-disk files; the
    // extension is preserved from oldName for files.
    function applyRename(rawPath, oldName, isDir, newBaseName) {
        try {
            const trimmed = String(newBaseName).trim();
            if (trimmed.length === 0)
                return;

            // A slash would turn the rename into a move into another directory
            // (or an invalid path), so reject it.
            if (trimmed.indexOf("/") !== -1) {
                ToastService.showToast(i18n("Rename failed") + ": " + i18n("Name cannot contain slashes"), ToastService.levelError);
                return;
            }

            let newName = trimmed;
            // If user typed a name without extension, re-use old extension
            if (!isDir && trimmed.indexOf(".") === -1) {
                const lastDot = String(oldName).lastIndexOf(".");
                if (lastDot > 0)
                    newName = trimmed + String(oldName).substring(lastDot);
            }
            if (newName === String(oldName))
                return;

            let pathStr = String(rawPath);
            if (pathStr.startsWith("stack://")) {
                root.renameStack(pathStr.substring(8), trimmed);
                return;
            }

            pathStr = root._cleanPath(pathStr);
            if (!pathStr || pathStr.length === 0)
                return;

            const parts = pathStr.split("/");
            parts.pop();
            const newPath = parts.join("/") + "/" + newName;
            Proc.runCommand("rename-" + Math.random(), ["sh", "-c",
                "mv " + _shellQuote(pathStr) + " " + _shellQuote(newPath) + " 2>&1"
            ], function(out, code) {
                if (code !== 0) {
                    var err = out && out.trim() ? out.trim() : "";
                    if (err.length > 120) err = err.substring(0, 120) + "…";
                    ToastService.showToast(i18n("Rename failed") + (err ? ": " + err : ""), ToastService.levelError);
                }
            }, 0, Proc.noTimeout);
        } catch (e) {
            ToastService.showToast(i18n("Rename failed") + ": " + e.message, ToastService.levelError);
        }
    }

    function armInlineRename(filePath) {
        root._inlineRenameArmPath = filePath;
        inlineRenameArmTimer.restart();
    }

    // Shared by all three view delegates: a left click on the name label of an
    // item that is already the sole selection arms an inline rename; any other
    // left click just (re)selects the item.
    function handleItemLabelClick(mouseArea, labelItem, mouseX, mouseY, filePath) {
        // Rename is F2-only; click always selects
        root.selectSingle(filePath);
    }

    function isPathInFilteredModel(path) {
        return root._modelEntryByPath(path) !== null;
    }

    // ── Trash with permission fallback ─────────────────────────────────────
    // Trash the given paths with a single gio call. On permission failure
    // (root-owned entries), retries permanently via polkit — the system
    // password prompt appears and the delete runs as root.
    property var _pendingTrashPaths: []
    property var _elevatedDeletePaths: []

    function trashPaths(paths) {
        const clean = paths.map(p => root._cleanPath(p));
        if (clean.length === 0) return;
        // Large batches can take a while — give immediate feedback
        if (clean.length >= 10)
            ToastService.showToast(i18n("Deleting…") + " (" + clean.length + ")", ToastService.levelInfo);
        _pendingTrashPaths = clean;
        trashProc.command = ["gio", "trash"].concat(clean);
        trashProc.running = true;
    }

    function beginInlineRename(filePath) {
        inlineRenameArmTimer.stop();
        // The item may have vanished during the arm delay (e.g. deleted by
        // another process). Don't enter a rename that no delegate can ever
        // dismiss, which would leave renamingFilePath stuck non-empty.
        if (!isPathInFilteredModel(filePath))
            return;
        root.renamingFilePath = filePath;
    }

    function endInlineRename() {
        inlineRenameArmTimer.stop();
        Qt.callLater(() => { root.renamingFilePath = ""; });
    }

    // Launch a file with the application registered for its content type.
    // `gio open` is not used here: GIO resolves a local file URI through the
    // x-scheme-handler/file handler, which on some desktops (e.g. DMS) is an
    // app chooser such as dms-open.desktop — the browser would pop up a picker
    // instead of opening the file. Resolve content type -> default app ->
    // `gio launch` and only fall back to the chooser when nothing is registered.
    function openWithDefaultApp(filePath) {
        const clean = root._cleanPath(filePath);
        const script = [
            'f="$1"',
            'mime=$(xdg-mime query filetype "$f" 2>/dev/null) || exit 2',
            '[ -n "$mime" ] || exit 2',
            'id=$(xdg-mime query default "$mime" 2>/dev/null) || exit 3',
            '[ -n "$id" ] || exit 3',
            'IFS=:',
            'for base in "$HOME/.local/share" $XDG_DATA_DIRS; do',
            '  if [ -f "$base/applications/$id" ]; then',
            '    exec gio launch "$base/applications/$id" "$f"',
            '  fi',
            'done',
            'exit 4'
        ].join('\n');
        Proc.runCommand("openDefault-" + Math.random(), ["bash", "-c", script, "open-default", clean], function(_out, code) {
            if (code !== 0) {
                // No default handler: let the desktop's app chooser decide.
                Quickshell.execDetached(["dms", "open", clean]);
            }
        });
    }

    // Wrapper for file execution — avoids needing Quickshell import in delegates
    function execFile(filePath) {
        let clean = root._cleanPath(filePath);
        if (clean.endsWith(".AppImage") || clean.endsWith(".appimage")) {
            Quickshell.execDetached([clean]);
            return;
        }
        // Check if file has execute permission; if so run directly,
        // otherwise open it with the default application for its type.
        Proc.runCommand("execCheck-" + Math.random(), ["sh", "-c",
            "test -x " + _shellQuote(clean) + " && echo EXEC || echo NOTEXEC"
        ], function(out) {
            if (String(out).trim() === "EXEC") {
                Quickshell.execDetached([clean]);
            } else {
                root.openWithDefaultApp(clean);
            }
        });
    }

    // Wrapper for rename timer — avoids direct property access from delegates
    function stopRenameArmTimer() { inlineRenameArmTimer.stop(); }
    function restartRenameArmTimer() { inlineRenameArmTimer.restart(); }

    // Open a DMS DContextMenu on the screen's Wayland overlay context-menu layer
    function _openOverlayMenu(menu, x, y) {
        const win = root.QsWindow?.window ?? null;
        const scr = win?.screen ?? root.screen ?? null;
        if (scr && win) {
            const wpos = root.mapToItem(null, x, y);
            const ox = win.anchors?.left
                ? (win.margins?.left ?? 0)
                : (win.anchors?.right ? scr.width - (win.margins?.right ?? 0) - win.width : 0);
            const oy = win.anchors?.top
                ? (win.margins?.top ?? 0)
                : (win.anchors?.bottom ? scr.height - (win.margins?.bottom ?? 0) - win.height : 0);
            menu.open(scr, wpos.x + ox, wpos.y + oy, false);
        } else {
            menu.openAtItem(root, x, y, false);
        }
    }

    // Wrapper for showing the quick context menu from a delegate
    function showQuickMenu(filePath, fileName, fileIsDir, x, y) {
        if (root.selectedFilePaths.indexOf(filePath) === -1)
            root.selectSingle(filePath);
        trashActionPopup.hide();
        blankContextMenu.hide();
        quickMenu.currentPath = filePath;
        quickMenu.currentName = fileName;
        quickMenu.currentIsDir = fileIsDir;
        root._openOverlayMenu(quickMenu, x, y);
    }

    // Wrapper for showing the trash action popup from a delegate
    function showTrashActionPopup(filePath, fileName, x, y) {
        if (root.selectedFilePaths.indexOf(filePath) === -1)
            root.selectSingle(filePath);
        quickMenu.hide();
        blankContextMenu.hide();
        trashActionPopup.currentPath = filePath;
        trashActionPopup.currentName = fileName;
        root._openOverlayMenu(trashActionPopup, x, y);
    }

    property int _clipProbeToken: 0

    // Blank-space middle-click context menu (New Folder, New Document, Paste, Paste as Link)
    function showBlankContextMenu(x, y) {
        if (root.currentFolderKey === "trash")
            return;
        quickMenu.hide();
        trashActionPopup.hide();
        createDropdown.hide();
        blankContextMenu._clipHasFiles = false;
        blankContextMenu._clipHasImage = false;
        root._openOverlayMenu(blankContextMenu, x, y);

        const tok = ++root._clipProbeToken;
        Proc.runCommand("clipProbe-" + tok, ["wl-paste", "--list-types"], function(out, code) {
            if (tok !== root._clipProbeToken || !blankContextMenu.opened)
                return;
            if (code !== 0 || !out)
                return;
            const types = [];
            for (const line of String(out).split(/\r?\n/)) {
                const t = line.trim();
                if (t)
                    types.push(t);
            }
            blankContextMenu._clipHasImage = types.some(t => t.startsWith("image/"));
            const hasFileMime = types.indexOf("x-special/gnome-copied-files") !== -1
                || types.indexOf("text/uri-list") !== -1;
            if (hasFileMime) {
                blankContextMenu._clipHasFiles = true;
                return;
            }
            const plainMime = types.indexOf("text/plain;charset=utf-8") !== -1
                ? "text/plain;charset=utf-8"
                : (types.indexOf("text/plain") !== -1 ? "text/plain" : "");
            if (!plainMime)
                return;
            Proc.runCommand("clipPlainProbe-" + tok, ["wl-paste", "-t", plainMime], function(pOut, pCode) {
                if (tok !== root._clipProbeToken || !blankContextMenu.opened)
                    return;
                if (pCode !== 0 || !pOut)
                    return;
                const lines = [];
                for (const l of String(pOut).split(/\r?\n/)) {
                    const tl = l.trim();
                    if (tl)
                        lines.push(tl);
                }
                if (lines.length > 0 && lines.every(l => l.startsWith("file://")))
                    blankContextMenu._clipHasFiles = true;
            });
        });
    }

    function openCreateModal(isFolder) {
        if (root.currentFolderKey === "trash")
            return;
        const folderMode = !!isFolder;
        createModal.showWithOptions({
            title: folderMode ? i18n("New Folder") : i18n("New Document"),
            placeholder: folderMode ? i18n("Folder name...") : i18n("File name..."),
            initialText: "",
            confirmText: i18n("Create"),
            cancelText: i18n("Cancel"),
            onConfirm: function(rawName) {
                root._createEntryInCurrentFolder(rawName, folderMode);
            }
        });
    }

    function _createEntryInCurrentFolder(rawName, isFolder) {
        const name = String(rawName || "").trim();
        if (!name || name === "." || name === "..")
            return;
        if (name.indexOf("/") !== -1) {
            ToastService.showToast(i18n("Create failed"), ToastService.levelError);
            return;
        }
        const dirClean = decodeURIComponent(root._cleanPath(root.targetFolderUrl)).replace(/\/+$/, "") || "/";
        const targetPath = (dirClean === "/" ? "" : dirClean) + "/" + name;
        const safePath = root._shellQuote(targetPath);
        Proc.runCommand("createDedup-" + Math.random(), ["sh", "-c",
            "path=" + safePath + ";\n" +
            "isfolder=" + (isFolder ? "1" : "0") + ";\n" +
            'if [ -e "$path" ]; then\n' +
            '  dir="${path%/*}"; fn="${path##*/}";\n' +
            '  base="${fn%.*}"; ext="${fn##*.}";\n' +
            '  if [ "$ext" = "$fn" ] || [ -z "$base" ]; then\n' +
            '    c=1; while [ -e "${dir}/${fn} ("$c")" ]; do c=$((c+1)); done;\n' +
            '    path="${dir}/${fn} ("$c")";\n' +
            '  else\n' +
            '    c=1; while [ -e "${dir}/${base} ("$c").${ext}" ]; do c=$((c+1)); done;\n' +
            '    path="${dir}/${base} ("$c").${ext}";\n' +
            '  fi;\n' +
            'fi;\n' +
            'if [ "$isfolder" = "1" ]; then mkdir -p "$path"; else touch "$path"; fi'
        ], function(out, code) {
            if (code !== 0)
                ToastService.showToast(i18n("Create failed"), ToastService.levelError);
            else
                root.refreshCurrentFolder();
        });
    }

    // Quote an arbitrary string as a single-quoted POSIX shell word
    function _shellQuote(s) {
        return "'" + String(s).replace(/'/g, "'\\''") + "'";
    }

    function _findTrashEntry(cleanPath) {
        const list = root._trashEntries || [];
        for (let i = 0; i < list.length; i++) {
            if (list[i] && list[i].path === cleanPath)
                return list[i];
        }
        return null;
    }

    function _resolveTrashOriginalPath(entry, fallbackName) {
        if (!entry || !entry.originalPath)
            return fallbackName;
        if (entry.originalPath.startsWith("/"))
            return entry.originalPath;
        const tRoot = String(entry.root || "");
        const mount = tRoot.replace(/\/\.Trash(?:-\d+|\/\d+)$/, "");
        return (mount === "" ? "" : mount) + "/" + entry.originalPath;
    }

    // Restore a file from trash back to its original location using native `dms trash restore`.
    function restoreFromTrash(filePath) {
        const paths = root.selectedFilePaths.length > 0
            ? root.selectedFilePaths.slice()
            : [filePath];
        if (paths.indexOf(filePath) === -1)
            paths.push(filePath);
        for (let ri = 0; ri < paths.length; ri++) {
            const p = paths[ri];
            if (!p || p.startsWith("stack://")) continue;
            const clean = root._cleanPath(p);
            const entry = root._findTrashEntry(clean);
            const itemName = entry ? entry.name : clean.split("/").pop();
            const trashDir = entry ? entry.root : clean.replace(/\/files\/[^/]+$/, "");
            const restoredDest = root._resolveTrashOriginalPath(entry, itemName);
            Proc.runCommand("restoreTrash-" + Math.random(),
                ["dms", "trash", "restore", itemName, "--trash-dir", trashDir],
                function(out, code) {
                    if (code === 0) {
                        ToastService.showToast(i18n("Restored to %1").arg(restoredDest), ToastService.levelInfo);
                    } else if (/exist|conflict/i.test(String(out || ""))) {
                        ToastService.showToast(i18n("Cannot restore — file already exists at original location"), ToastService.levelError);
                    } else {
                        ToastService.showToast(i18n("Cannot restore — trash info not found"), ToastService.levelError);
                    }
                    root.refreshCurrentFolder();
                }, 0, Proc.noTimeout);
        }
    }

    // Permanently delete files from trash (item + matching .trashinfo)
    function deleteFromTrashPermanently(filePath) {
        const paths = root.selectedFilePaths.length > 0
            ? root.selectedFilePaths.slice()
            : [filePath];
        if (paths.indexOf(filePath) === -1)
            paths.push(filePath);
        for (let ri = 0; ri < paths.length; ri++) {
            const p = paths[ri];
            if (!p || p.startsWith("stack://")) continue;
            const clean = root._cleanPath(p);
            const entry = root._findTrashEntry(clean);
            const infoPath = (entry && entry.infoPath)
                ? entry.infoPath
                : clean.replace(/\/files\/([^/]+)$/, "/info/$1.trashinfo");
            const cmd = ["rm", "-rf", "--", clean];
            if (infoPath && infoPath !== clean)
                cmd.push(infoPath);
            Proc.runCommand("permDelete-" + Math.random(), cmd,
                function(out, code) {
                    if (code === 0) {
                        ToastService.showToast(i18n("Permanently deleted"), ToastService.levelInfo);
                    } else {
                        ToastService.showToast(i18n("Delete failed"), ToastService.levelError);
                    }
                    root.refreshCurrentFolder();
                }, 0, Proc.noTimeout);
        }
    }

    // Refresh the current folder view
    function refreshCurrentFolder() {
        if (root.currentFolderKey === "trash") {
            root.reloadTrash();
            return;
        }
        var url = root.targetFolderUrl;
        if (!url)
            return;
        // Assigning the same URL is a no-op for FolderListModel, so clear first
        // to force a real reload (e.g. after trashing/renaming files). On the
        // next tick, re-establish the declarative binding instead of assigning
        // a static URL, so targetFolderUrl changes (such as pluginData arriving
        // at startup or navigating away before the tick runs) always stay live.
        folderModel.folder = "";
        Qt.callLater(() => {
            folderModel.folder = Qt.binding(() => root.targetFolderUrl ? Qt.resolvedUrl(root.targetFolderUrl) : "");
        });
    }

    // Re-read the aggregated trash listing (home + per-volume trashes).
    function reloadTrash() {
        if (root.currentFolderKey !== "trash") return;
        if (trashListProc.running) {
            root._trashReloadQueued = true;
            return;
        }
        trashListProc.running = true;
    }

    function dragMimeData(filePath) {
        // Dragging an item that is part of the current selection drags the
        // whole selection; otherwise just the pressed item.
        let paths = (root.selectedFilePaths.length > 0 && root.selectedFilePaths.indexOf(filePath) !== -1)
            ? root.selectedFilePaths
            : [filePath];
        paths = paths.filter(p => !String(p).startsWith("stack://")).map(p => root._cleanPath(p));
        const uris = paths.map(p => "file://" + p.split("/").map(encodeURIComponent).join("/"));
        return {
            "text/uri-list": uris.join("\r\n") + "\r\n",
            "x-special/gnome-copied-files": "copy\n" + uris.join("\n") + "\n",
            "text/plain": paths.join("\n")
        };
    }

    property bool _externalDragPending: false

    function startExternalDrag(filePath, fileName, fileIsDir) {
        if (root._externalDragPending || dragLauncher.dragging)
            return;
        if (!filePath || String(filePath).startsWith("stack://") || root.currentFolderKey === "trash")
            return;

        const paths = (root.selectedFilePaths.length > 0 && root.selectedFilePaths.indexOf(filePath) !== -1)
            ? root.selectedFilePaths.filter(p => !String(p).startsWith("stack://"))
            : [filePath];
        if (paths.length === 0)
            return;

        const mimeData = root.dragMimeData(filePath);
        dragGhost.iconName = paths.length > 1 ? "file_copy" : (fileIsDir ? "folder" : "description");
        dragGhost.previewText = paths.length > 1
            ? (paths.length + " " + i18n("items"))
            : (fileName || root._cleanPath(filePath).split("/").pop());

        root._externalDragPending = true;
        const launched = dragLauncher.launch(
            null,
            dragGhost,
            mimeData,
            Qt.point(Math.round(dragGhost.width / 2), Math.round(dragGhost.height / 2)),
            function() {
                root._externalDragPending = false;
                return false;
            }
        );
        if (!launched)
            root._externalDragPending = false;
    }

    function launchDesktopFile(path) {
        let cleanPath = root._cleanPath(path);
        let shellCmd = 'cmd=$(grep -m 1 "^Exec=" "' + cleanPath + '" | cut -d= -f2- | sed "s/%[fFuUiIcDkKvV]//g"); exec sh -c "$cmd"';
        Quickshell.execDetached(["sh", "-c", shellCmd]);
    }

    // Folder navigation
    property var folderHistory: []
    property var forwardHistory: []
    function resolveStandardFolderPath(type) {
        switch (type) {
            case "root": return "/";
            case "home": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString();
            case "desktop": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DesktopLocation).toString();
            case "downloads": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DownloadLocation).toString();
            case "music": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.MusicLocation).toString();
            case "pictures": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.PicturesLocation).toString();
            case "videos": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.MoviesLocation).toString();
            case "documents": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.DocumentsLocation).toString();
            case "trash": return Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString() + "/.local/share/Trash/files";
            default: return "";
        }
    }

    function navigateToFolder(folderPath) {
        let cleanPath = root._cleanPath(String(folderPath));
        // Strip trailing slash for clean display name
        if (cleanPath.length > 1 && cleanPath.charAt(cleanPath.length - 1) === '/')
            cleanPath = cleanPath.substring(0, cleanPath.length - 1);
        let current = root.targetFolderUrl;
        let currentClean = root._cleanPath(String(current));
        if (currentClean !== cleanPath) {
            let hist = [];
            for (let i = 0; i < root.folderHistory.length; i++)
                hist.push(root.folderHistory[i]);
            if (hist.length === 0 || hist[hist.length - 1] !== currentClean)
                hist.push(currentClean);
            root.folderHistory = hist;
            root.forwardHistory = [];
        }
        if (pluginService) {
            pluginService.savePluginData(pluginId, "customFolderPath", cleanPath);
            pluginService.savePluginData(pluginId, "folderType", "custom");
            // Separate key so "restore last location" keeps working for any
            // path (a mounted drive, /mnt/..., a random directory), not only
            // for the standard folders the dropdown knows about.  Only persist
            // it while "remember last location" is on; otherwise the startup
            // folder must win on the next start.
            if (root.rememberLastFolder)
                pluginService.savePluginData(pluginId, "lastFolderPath", cleanPath);
        }
        root.customFolderPath = cleanPath;
        root.folderType = "custom";
        if (root.rememberLastFolder)
            root.lastFolderPath = cleanPath;
        root.sessionFolderPath = cleanPath;
        // State first, model second: refreshCurrentFolder() drives the view
        // through the binding instead of assigning folderModel.folder here.
        root.refreshCurrentFolder();
        buildFolderDropdownModel();
    }

    function goBackFolder() {
        let hist = [];
        for (let i = 0; i < root.folderHistory.length; i++)
            hist.push(root.folderHistory[i]);
        if (hist.length > 0) {
            let currentClean = root._cleanPath(String(root.targetFolderUrl));
            let fwd = [];
            for (let i = 0; i < root.forwardHistory.length; i++)
                fwd.push(root.forwardHistory[i]);
            fwd.push(currentClean);
            root.forwardHistory = fwd;
            let prev = hist.pop();
            root.folderHistory = hist;
            if (pluginService) {
                pluginService.savePluginData(pluginId, "customFolderPath", prev);
                pluginService.savePluginData(pluginId, "folderType", "custom");
                if (root.rememberLastFolder)
                    pluginService.savePluginData(pluginId, "lastFolderPath", prev);
            }
            root.customFolderPath = prev;
            root.folderType = "custom";
            if (root.rememberLastFolder)
                root.lastFolderPath = prev;
            root.sessionFolderPath = prev;
            root.refreshCurrentFolder();
            buildFolderDropdownModel();
        }
    }

    function goForwardFolder() {
        let fwd = [];
        for (let i = 0; i < root.forwardHistory.length; i++)
            fwd.push(root.forwardHistory[i]);
        if (fwd.length > 0) {
            let currentClean = root._cleanPath(String(root.targetFolderUrl));
            let hist = [];
            for (let i = 0; i < root.folderHistory.length; i++)
                hist.push(root.folderHistory[i]);
            hist.push(currentClean);
            root.folderHistory = hist;
            let next = fwd.pop();
            root.forwardHistory = fwd;
            if (pluginService) {
                pluginService.savePluginData(pluginId, "customFolderPath", next);
                pluginService.savePluginData(pluginId, "folderType", "custom");
                if (root.rememberLastFolder)
                    pluginService.savePluginData(pluginId, "lastFolderPath", next);
            }
            root.customFolderPath = next;
            root.folderType = "custom";
            if (root.rememberLastFolder)
                root.lastFolderPath = next;
            root.sessionFolderPath = next;
            root.refreshCurrentFolder();
            buildFolderDropdownModel();
        }
    }

    function togglePin(filePath) {
        if (!pluginService) return;
        let pins = [];
        for (let i = 0; i < root.pinnedPaths.length; i++) {
            pins.push(root.pinnedPaths[i]);
        }
        let index = pins.indexOf(filePath);
        if (index !== -1) {
            pins.splice(index, 1);
        } else {
            pins.push(filePath);
        }
        pluginService.savePluginData(pluginId, "pinnedPaths", pins);
    }

    function addToGtkBookmarks(filePath) {
        const cleanPath = root._cleanPath(String(filePath));
        const uri = "file://" + encodeURIComponent(cleanPath).replace(/%2F/g, "/");
        const name = cleanPath.split("/").pop();
        const entry = uri + " " + name;
        const lines = root._readGtkBookmarksLines();
        for (const line of lines) {
            if (line === entry || line.split(" ")[0] === uri) {
                root.buildFolderDropdownModel();
                return;
            }
        }
        lines.push(entry);
        gtkBookmarksFile.path = "";
        gtkBookmarksFile.path = root._gtkBookmarksPath();
        gtkBookmarksFile.setText(lines.join("\n") + "\n");
    }

    function _decodeFileUri(rawLine) {
        let s = String(rawLine || "").trim();
        if (!s)
            return "";
        if (s.startsWith("file://"))
            s = s.substring(7);
        if (s.startsWith("localhost/"))
            s = s.substring(9);
        try {
            s = decodeURIComponent(s);
        } catch (e) {}
        return s.startsWith("/") ? s : "";
    }

    function _buildTransferOps(paths, destDir, action) {
        const destClean = decodeURIComponent(root._cleanPath(destDir)).replace(/\/+$/, "") || "/";
        const act = action || "copy";
        const ops = [];
        for (let i = 0; i < paths.length; i++) {
            const raw = String(paths[i] || "");
            if (!raw || raw.startsWith("stack://"))
                continue;
            const src = decodeURIComponent(root._cleanPath(raw)).replace(/\/+$/, "");
            if (!src)
                continue;
            const name = src.split("/").pop();
            if (!name)
                continue;
            const srcDir = src.substring(0, src.lastIndexOf("/")) || "/";
            let destPath = (destClean === "/" ? "" : destClean) + "/" + name;
            if (srcDir === destClean) {
                if (act === "move")
                    continue;
                const dotIdx = name.lastIndexOf(".");
                const base = dotIdx > 0 ? name.substring(0, dotIdx) : name;
                const ext = dotIdx > 0 ? name.substring(dotIdx) : "";
                const suffix = act === "link" ? " (link)" : " (copy)";
                destPath = (destClean === "/" ? "" : destClean) + "/" + base + suffix + ext;
            }
            if (act !== "link" && (destPath === src || destPath.startsWith(src + "/")))
                continue;
            ops.push({
                src: src,
                dest: destPath,
                isCut: act === "move",
                action: act,
                conflict: false
            });
        }
        return ops;
    }

    function pasteFiles() {
        if (root.currentFolderKey === "trash")
            return;
        if (root.copiedFilePaths.length > 0) {
            const ops = root._buildTransferOps(
                root.copiedFilePaths,
                root.targetFolderUrl,
                root.cutMode ? "move" : "copy"
            );
            if (ops.length > 0)
                root._checkPasteConflicts(ops);
        } else {
            root.pasteFromClipboard(false);
        }
    }

    function pasteAsLink() {
        if (root.currentFolderKey === "trash")
            return;
        if (root.copiedFilePaths.length > 0) {
            const ops = root._buildTransferOps(
                root.copiedFilePaths,
                root.targetFolderUrl,
                "link"
            );
            if (ops.length > 0)
                root._checkPasteConflicts(ops);
        } else {
            root.pasteFromClipboard(true);
        }
    }

    function pasteFromClipboard(asLink) {
        if (root.pasteActive) {
            ToastService.showToast(i18n("Paste in progress"), ToastService.levelInfo);
            return;
        }
        const linkMode = !!asLink;
        const targetDir = decodeURIComponent(root._cleanPath(root.targetFolderUrl)).replace(/\/+$/, "") || "/";
        Proc.runCommand("clipTypes-" + Math.random(), ["wl-paste", "--list-types"], function(out, code) {
            if (code !== 0 || !out)
                return;
            const types = [];
            for (const line of String(out).split(/\r?\n/)) {
                const t = line.trim();
                if (t)
                    types.push(t);
            }
            if (types.length === 0)
                return;

            if (!linkMode) {
                let imgType = "";
                for (const t of types) {
                    if (t.startsWith("image/")) {
                        imgType = t;
                        break;
                    }
                }
                if (imgType !== "") {
                    const now = new Date();
                    const pad2 = n => (n < 10 ? "0" + n : "" + n);
                    const ts = now.getFullYear()
                        + pad2(now.getMonth() + 1)
                        + pad2(now.getDate())
                        + "_"
                        + pad2(now.getHours())
                        + pad2(now.getMinutes())
                        + pad2(now.getSeconds());
                    let ext = "png";
                    if (imgType.indexOf("jpeg") !== -1 || imgType.indexOf("jpg") !== -1)
                        ext = "jpg";
                    else if (imgType.indexOf("webp") !== -1)
                        ext = "webp";
                    const filename = "Clipboard_" + ts + "." + ext;
                    const destPath = (targetDir === "/" ? "" : targetDir) + "/" + filename;

                    root._pasteImageMode = true;
                    root._pasteAction = "copy";
                    root._pasteIsMove = false;
                    root._pasteQueue = [];
                    root._pasteIndex = 0;
                    root.pasteActive = true;
                    root.pastePhase = "running";
                    root.pasteCurrentName = filename;
                    root.pasteDone = 0;
                    root.pasteTotal = 1;
                    root.pasteOkCount = 0;
                    root.pasteFailCount = 0;
                    root._pasteHadJobs = true;
                    root._pasteLastError = "";
                    root._pasteStderr = "";
                    root._pasteErrors = [];
                    pasteProc.command = ["sh", "-c", 'wl-paste -t "$1" > "$2"', "_", imgType, destPath];
                    pasteProc.running = true;
                    return;
                }
            }

            let mime = "";
            if (types.indexOf("x-special/gnome-copied-files") !== -1)
                mime = "x-special/gnome-copied-files";
            else if (types.indexOf("text/uri-list") !== -1)
                mime = "text/uri-list";
            else if (types.indexOf("text/plain;charset=utf-8") !== -1)
                mime = "text/plain;charset=utf-8";
            else if (types.indexOf("text/plain") !== -1)
                mime = "text/plain";
            if (!mime)
                return;

            const isPlain = mime.startsWith("text/plain");
            Proc.runCommand("clipRead-" + Math.random(), ["wl-paste", "-t", mime], function(clipOut, clipCode) {
                if (clipCode !== 0 || !clipOut || !String(clipOut).trim())
                    return;
                const lines = [];
                for (const l of String(clipOut).split(/\r?\n/)) {
                    const tl = l.trim();
                    if (tl)
                        lines.push(tl);
                }
                if (lines.length === 0)
                    return;
                if (isPlain && !lines.every(l => l.startsWith("file://")))
                    return;

                let clipAction = "copy";
                if (lines[0] === "copy" || lines[0] === "cut") {
                    clipAction = lines[0] === "cut" ? "move" : "copy";
                    lines.shift();
                }
                const action = linkMode ? "link" : clipAction;
                const paths = [];
                for (const l of lines) {
                    const p = root._decodeFileUri(l);
                    if (p)
                        paths.push(p);
                }
                if (paths.length === 0)
                    return;
                const ops = root._buildTransferOps(paths, targetDir, action);
                if (ops.length > 0)
                    root._checkPasteConflicts(ops);
            });
        });
    }

    function dropFiles(urls) {
        if (root.currentFolderKey === "trash")
            return;
        const paths = [];
        for (const u of urls) {
            const str = String(u || "").trim();
            if (!str.startsWith("file://"))
                continue;
            const p = root._decodeFileUri(str);
            if (p)
                paths.push(p);
        }
        if (paths.length === 0)
            return;
        const ops = root._buildTransferOps(paths, root.targetFolderUrl, "copy");
        if (ops.length > 0)
            root._checkPasteConflicts(ops);
    }

    function _startTransferJobs(jobs) {
        if (root.pasteActive) {
            ToastService.showToast(i18n("Paste in progress"), ToastService.levelInfo);
            return;
        }
        if (!jobs || jobs.length === 0)
            return;
        root._pasteImageMode = false;
        root._pasteAction = jobs[0].action || "copy";
        root._pasteIsMove = root._pasteAction === "move";
        root.pasteActive = true;
        root.pastePhase = "running";
        root.pasteCurrentName = "";
        root.pasteDone = 0;
        root.pasteTotal = jobs.length;
        root.pasteOkCount = 0;
        root.pasteFailCount = 0;
        root._pasteHadJobs = true;
        root._pasteLastError = "";
        root._pasteStderr = "";
        root._pasteErrors = [];
        root._pasteQueue = jobs;
        root._pasteIndex = 0;
        root._runNextPasteJob();
    }

    function _runNextPasteJob() {
        if (root.pastePhase === "cancelled" || root._pasteIndex >= root._pasteQueue.length) {
            root._pasteQueue = [];
            root._finishPaste(0);
            return;
        }
        const job = root._pasteQueue[root._pasteIndex];
        root.pasteCurrentName = job.src.split("/").pop() || job.src;
        root._pasteStderr = "";
        if (job.action === "move")
            pasteProc.command = ["mv", "-T", "--", job.src, job.dest];
        else if (job.action === "link")
            pasteProc.command = ["ln", "-sfnT", "--", job.src, job.dest];
        else
            pasteProc.command = ["cp", "-aT", "--", job.src, job.dest];
        pasteProc.running = true;
    }

    function cancelPaste() {
        root._pasteQueue = [];
        if (pasteProc.running) {
            root.pastePhase = "cancelled";
            pasteProc.running = false;
        } else if (root.pasteActive) {
            root.pastePhase = "cancelled";
            root._finishPaste(0);
        }
    }

    function _executePaste(ops, overwrite) {
        const jobs = [];
        for (let i = 0; i < ops.length; i++) {
            const op = ops[i];
            if (!overwrite && op.conflict)
                continue;
            jobs.push({
                src: op.src,
                dest: op.dest,
                action: op.action || (op.isCut ? "move" : "copy")
            });
        }
        root.copiedFilePaths = [];
        root.cutMode = false;
        root._pastePendingOps = [];
        root._pasteOverwriteAll = false;
        if (jobs.length > 0)
            root._startTransferJobs(jobs);
    }

    function _finishPaste(exitCode) {
        // Called when transfer queue completes (or image paste exits).
        var crashed = typeof exitCode === "number" && exitCode !== 0 && root.pastePhase !== "cancelled";
        var phase = root.pastePhase === "cancelled" ? "cancelled"
            : (root.pasteFailCount > 0 || crashed ? "failed" : "done");
        root.pastePhase = phase;
        root.refreshCurrentFolder();
        if (phase === "failed") {
            var detail = root._pasteLastError || root._pasteStderr.trim().split("\n").pop();
            var name0 = root._pasteErrors.length > 0 ? root._pasteErrors[0].split("/").pop() : "";
            ToastService.showToast(i18n("Paste failed") + (name0 ? (": " + name0 + " — " + detail) : (": " + detail)), ToastService.levelError);
        } else if (phase === "done" && root._pasteHadJobs && root.pasteOkCount > 0) {
            ToastService.showToast(i18n("Pasted") + " " + root.pasteOkCount + " " + i18n("item(s)"), ToastService.levelInfo);
        }
        // A no-op run (empty clipboard) hides instantly; others linger briefly.
        if (phase === "done" && !root._pasteHadJobs) {
            root.pasteActive = false;
        } else {
            pasteDoneTimer.interval = phase === "cancelled" ? 600 : 1200;
            pasteDoneTimer.restart();
        }
    }

    function _checkPasteConflicts(ops) {
        var checks = ops.map(function(o) {
            return "(test -e " + _shellQuote(o.dest) + " || test -L " + _shellQuote(o.dest) + ") && echo 1 || echo 0";
        }).join("; ");
        Proc.runCommand("pasteCheck-" + Math.random(), ["sh", "-c", checks], function(out, code) {
            if (code !== 0 || !out) {
                // Can't check — proceed without overwrite prompt
                root._executePaste(ops, true);
                return;
            }
            var lines = String(out).trim().split("\n");
            var hasConflicts = false;
            for (var j = 0; j < lines.length && j < ops.length; j++) {
                if (lines[j].trim() === "1") {
                    ops[j].conflict = true;
                    hasConflicts = true;
                }
            }
            if (hasConflicts) {
                root._pastePendingOps = ops;
                overwriteDialog.conflictNames = ops.filter(function(o) { return o.conflict; }).map(function(o) { return o.dest.split("/").pop(); });
                overwriteDialog.open();
            } else {
                root._executePaste(ops, false);
            }
        });
    }

    onSelectedFilePathsChanged: {
        // A changed selection means any pending click-to-rename no longer
        // targets the clicked item.
        inlineRenameArmTimer.stop();

        // Update selected file info for header display
        if (selectedFilePaths.length === 1) {
            const selPath = selectedFilePaths[0];
            let info = "";
            const entry = root._modelEntryByPath(selPath);
            if (entry) {
                const item = entry.item;
                const name = String(item.fileName || "");
                const mtime = item.fileModified ? root.formatDate(item.fileModified) : "";
                const isDir = item.fileIsDir;
                const size = (!isDir && item.fileSize) ? root.formatFileSize(item.fileSize) : "";
                const parts = [name];
                if (root.favoritePaths.indexOf(selPath) !== -1) parts[0] = "★ " + name;
                if (mtime) parts.push(mtime);
                if (size) parts.push(size);
                info = parts.join("  ");
            }
            root.selectedFileInfo = info;
        } else {
            root.selectedFileInfo = "";
        }
    }

    // Delays click-to-rename so a double-click (open) cancels it first.
    Timer {
        id: inlineRenameArmTimer
        interval: 400 // ~ system double-click interval
        repeat: false
        onTriggered: root.beginInlineRename(root._inlineRenameArmPath)
    }

    // ── Plugin I18n: Load plugin translations & use them locally ────────────────
    FileView {
        id: pluginI18nLoader
        onLoaded: {
            try {
                root._pluginFlatTranslations = JSON.parse(text());
                root._pluginI18nReady = true;
                console.info(`FolderView I18n: loaded ${Object.keys(root._pluginFlatTranslations).length} translations for '${root.pluginLanguage}'`);
                // Rebuild model arrays now that translations are available
                root.buildFolderDropdownModel();
                root._rebuildI18nArrays();
                // Publish translation map to instance config so settings page
                // can resolve dynamic labels (e.g. header position "Top"/"Bottom").
                if (root.pluginService && root.pluginId) {
                    root.pluginService.savePluginData(root.pluginId, "i18nMap", root._pluginFlatTranslations);
                    root.pluginService.savePluginData(root.pluginId, "i18nToken", Date.now());
                }
            } catch (e) {
                console.warn("FolderView I18n: error parsing:", e);
            }
        }
        onLoadFailed: error => {
            console.warn("FolderView I18n: failed to load:", error);
            // Fall back to English (always present)
            if (root.pluginLanguage !== "en") {
                pluginI18nLoader.path = Qt.resolvedUrl("translations/i18n/en.json");
            }
        }
    }

    function _applyPluginLanguage(locale) {
        if (locale === "System Default" || locale === "") locale = "system";
        if (!locale) return;

        if (locale === "system") {
            var sys = _stripLocaleEnc(Qt.locale().name);
            // Try to load plugin file matching system locale;
            // onLoadFailed will fall back to en.json.
            pluginI18nLoader.path = Qt.resolvedUrl("translations/i18n/" + sys + ".json");
            console.info("FolderView I18n: switching to system locale", sys);
            return;
        }

        // en, zh_CN, de, fr, ... — load plugin's own translation file
        pluginI18nLoader.path = Qt.resolvedUrl("translations/i18n/" + locale + ".json");
        console.info("FolderView I18n: switching to", locale);
    }

    // Force-rebuild all i18n-dependent model arrays so every UI string picks up
    // the current translation regardless of how QML tracks binding dependencies.
    function _rebuildI18nArrays() {
        root._viewModeOptions = [
            { label: i18n("Grid View"), value: "grid", icon: "grid_view" },
            { label: i18n("Column Grid"), value: "grid_vertical", icon: "view_column" },
            { label: i18n("List View"), value: "list", icon: "view_list" },
            { label: i18n("Compact View"), value: "compact", icon: "view_module" }
        ];
        root._createNewOptions = [
            { label: i18n("New Folder"), value: "folder", icon: "create_new_folder" },
            { label: i18n("New Document"), value: "file", icon: "note_add" },
            { label: i18n("New App"), value: "app", icon: "add_to_home_screen" }
        ];
        root._sortOptions = [
            { label: i18n("Sort by Name"), value: "name", icon: "sort_by_alpha" },
            { label: i18n("Sort by Date"), value: "time", icon: "schedule" },
            { label: i18n("Sort by Size"), value: "size", icon: "bar_chart" },
            { label: i18n("Sort by Type"), value: "type", icon: "category" }
        ];
        root._fileTypeOptions = [
            { label: i18n("All Files"), value: "all", icon: "menu" },
            { label: i18n("Folders Only"), value: "folders", icon: "folder" },
            { label: i18n("Files Only"), value: "files", icon: "description" },
            { label: i18n("Images Only"), value: "images", icon: "image" },
            { label: i18n("Documents Only"), value: "documents", icon: "article" },
            { label: i18n("Audio & Video"), value: "audio_video", icon: "movie" }
        ];
        root._timeFilterOptions = [
            { label: i18n("Any Time"), value: "all", icon: "schedule" },
            { label: i18n("Last 24 Hours"), value: "today", icon: "today" },
            { label: i18n("Last 7 Days"), value: "week", icon: "date_range" },
            { label: i18n("Last 30 Days"), value: "month", icon: "calendar_month" },
            { label: i18n("Last 365 Days"), value: "year", icon: "history" }
        ];
        root._headerPositionOptions = [
            { label: i18n("Top"), val: "top" },
            { label: i18n("Bottom"), val: "bottom" }
        ];
        // Bump token after rebuilding arrays so inline i18n() bindings
        // (e.g. StyledText { text: i18n("...") }) re-evaluate too.
        root._i18nToken++;
    }

    // Local i18n() — checks plugin translations first, falls back to system I18n
    property int _i18nToken: 0
    function i18n(term, context) {
        // _i18nToken is read to create a QML binding dependency — when it changes
        // (after translations are reloaded) every binding that calls i18n()
        // re-evaluates and picks up the new translation.
        if (_i18nToken < 0) {}
        if (_pluginI18nReady && _pluginFlatTranslations[term]) {
            return _pluginFlatTranslations[term];
        }
        return I18n.tr(term, context);
    }

    // ── System Locale Change Detection ──────────────────────────────────────────
    // Qt.locale().name is frozen at process startup, so it can't detect system
    // locale changes.  Instead we poll /etc/locale.conf (the systemd locale
    // config that localectl writes to) via a shell command every 15 s.  When the
    // locale changes the new translation file is loaded into I18n.translations,
    // which triggers every I18n.tr() / i18n() binding to re-evaluate.
    property string _lastSystemLocale: Qt.locale().name
    property bool _checkingLocale: false

    // Strip encoding suffix (".UTF-8" → "") for translation file lookup
    function _stripLocaleEnc(loc) {
        var s = String(loc).trim();
        var dot = s.indexOf(".");
        return dot > 0 ? s.substring(0, dot) : s;
    }

    // ── Path Editor Autocomplete ──────────────────────────────────────────
    function _fetchPathCompletions() {
        if (!pathEditor || !pathEditor.visible) { _pathCompletions = []; return; }
        var text = pathEditor.text;
        if (!text || text.length === 0) { _pathCompletions = []; return; }

        var lastSlash = text.lastIndexOf("/");
        var basePath, prefix;
        if (lastSlash >= 0) {
            basePath = text.substring(0, lastSlash);
            prefix = text.substring(lastSlash + 1);
        } else {
            basePath = root._cleanPath(root.targetFolderUrl);
            prefix = text;
        }

        if (basePath.length === 0) basePath = "/";
        if (basePath.length > 1 && basePath.charAt(basePath.length - 1) === '/')
            basePath = basePath.substring(0, basePath.length - 1);

        // "$1" parameterization keeps arbitrary paths out of shell syntax
        var token = ++root._pathCompleteToken;
        Proc.runCommand("pathComplete-" + Math.random(),
            ["sh", "-c", "ls -1 -p -- \"$1\" 2>/dev/null", "sh", basePath],
            (out, code) => {
                if (token !== root._pathCompleteToken) return; // stale response
                if (code !== 0 || !out) { _pathCompletions = []; return; }

                var entries = String(out).trim().split("\n").filter(e => e.length > 0);
                var results = [];
                for (var i = 0; i < entries.length; i++) {
                    var entry = entries[i];
                    var isDir = entry.charAt(entry.length - 1) === "/";
                    var name = isDir ? entry.substring(0, entry.length - 1) : entry;
                    if (name.charAt(0) === "." && prefix.charAt(0) !== ".") continue;
                    if (name.toLowerCase().indexOf(prefix.toLowerCase()) !== 0) continue;
                    var fullPath = (basePath === "/" ? "" : basePath) + "/" + name;
                    if (isDir) fullPath += "/";
                    results.push({ display: name + (isDir ? "/" : ""), fullPath: fullPath, isDir: isDir });
                }
                results.sort((a, b) => {
                    if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
                    return a.display.toLowerCase().localeCompare(b.display.toLowerCase());
                });

                _pathCompletions = results;
                _pathCompletionIndex = -1;

                if (results.length > 0) {
                    var pos = pathEditor.mapToItem(root, 0, 0);
                    // Never extend rightward past the bottom-right icon
                    // cluster (headerControls) — cap width and x accordingly.
                    var maxRight = headerControls.x - Theme.spacingS;
                    var popupWidth = Math.min(Math.max(folderSelectorBtn.width, 180), Math.max(180, maxRight - 4));
                    // Follow the editor horizontally, clamped inside the widget
                    pathCompletionPopup.x = Math.max(4, Math.min(pos.x, maxRight - popupWidth));
                    // Show above editor since it's at bottom
                    pathCompletionPopup.y = pos.y - Math.min(results.length * 28 + 4, 284);
                    pathCompletionPopup.width = popupWidth;
                    pathCompletionPopup.open();
                } else {
                    pathCompletionPopup.close();
                }
            }, 2000);
    }

    function _selectPathCompletion(idx) {
        if (idx < 0 || idx >= _pathCompletions.length) return;
        var item = _pathCompletions[idx];
        pathEditor.text = item.fullPath;
        pathEditor.cursorPosition = pathEditor.text.length;
        if (item.isDir) {
            Qt.callLater(() => pathCompletionDebounce.restart());
        } else {
            pathCompletionPopup.close();
            _pathCompletions = [];
        }
    }

    function retranslate() {
        // Force-reload system translations for the current locale
        var loc = root._stripLocaleEnc(root._lastSystemLocale);
        if (!loc || loc === "en" || loc === "C" || loc === "POSIX") return;
        if (root.pluginLanguage === "system" || root.pluginLanguage === "") {
            var folder = String(I18n.translationsFolder);
            var sep = folder.charAt(folder.length - 1) === "/" ? "" : "/";
            systemLocaleLoader.path = folder + sep + loc + ".json";
        }
    }

    FileView {
        id: systemLocaleLoader
        onLoaded: {
            try {
                I18n.translations = JSON.parse(text());
                I18n.translationsLoaded = true;
                root._rebuildI18nArrays();
                console.info("FolderView I18n: reloaded system translations for", root._lastSystemLocale);
            } catch (e) {
                console.warn("FolderView I18n: error parsing system locale:", e);
                I18n.translations = ({});
                I18n.translationsLoaded = true;
            }
        }
        onLoadFailed: {
            I18n.translations = ({});
            I18n.translationsLoaded = true;
            console.warn("FolderView I18n: no translation file for", root._lastSystemLocale);
        }
    }

    Timer {
        id: localeCheckTimer
        interval: 15000
        repeat: true
        running: true
        onTriggered: {
            if (root._checkingLocale) return;
            root._checkingLocale = true;
            Proc.runCommand("locale-check", ["sh", "-c",
                "cat /etc/locale.conf 2>/dev/null | grep '^LANG=' | head -1 | cut -sd= -f2- | tr -d '\\\" '"],
                (out, code) => {
                    root._checkingLocale = false;
                    if (code !== 0 || !out) return;
                    var cur = String(out).trim();
                    if (cur && cur !== root._lastSystemLocale) {
                        root._lastSystemLocale = cur;
                        root.retranslate();
                    }
                }, 500);
        }
    }

    Component.onDestruction: {
        dragLauncher.cancel();
        inlineRenameArmTimer.stop();
        localeCheckTimer.stop();
    }
    Component.onCompleted: {
        buildFolderDropdownModel();
        _applyPluginLanguage(pluginLanguage);
        _restartIdleTimer();
        if (root.currentFolderKey === "trash")
            root.reloadTrash();
        // Kick off initial lsblk scan and gvfs mount scan
        Qt.callLater(function() {
            lsblkProc.running = true;
            if (!gvfsMountProc.running) gvfsMountProc.running = true;
        });
    }

    ListModel {
        id: filteredModel
    }

    // ── filteredModel lookup cache ─────────────────────────────────────────
    // filePath -> { index, item }; rebuilt lazily on first lookup and
    // invalidated by updateFilteredModel() — the only place the model is
    // cleared/repopulated (setProperty() calls keep existing entries valid).
    property var _modelEntryCache: null

    function _modelEntryByPath(p) {
        if (_modelEntryCache === null) {
            var map = {};
            for (var i = 0; i < filteredModel.count; i++) {
                var it = filteredModel.get(i);
                map[it.filePath] = { index: i, item: it };
            }
            _modelEntryCache = map;
        }
        return _modelEntryCache[p] || null;
    }

    function updateFilteredModel() {
        _modelEntryCache = null;
        filteredModel.clear();
        const trashView = root.currentFolderKey === "trash";
        if (!trashView && folderModel.status !== FolderListModel.Ready) return;
        
        const pattern = root.searchPattern.toLowerCase();
        let pinnedDirs = [];
        let pinnedFiles = [];
        let unpinnedDirs = [];
        let unpinnedFiles = [];
        let _pendingDirChecks = [];
        let _pendingDesktopPaths = [];

        // Load stacks in this folder and get list of files in collapsed stacks
        let currentFolderStacks = [];
        let collapsedFilePaths = new Set();
        let fileToExpandedStackMap = {}; // filePath -> stackId
        let expandedStackFilesMap = {}; // stackId -> array of item objects
        try {
            let sList = root.stacks || [];
            currentFolderStacks = sList.filter(s => s.folder === root.targetFolderUrl);
            
            // Sort stacks based on sortBy setting
            if (root.sortBy === "time") {
                currentFolderStacks.sort((a, b) => b.id.localeCompare(a.id));
            } else {
                currentFolderStacks.sort((a, b) => a.name.localeCompare(b.name, undefined, {numeric: true, sensitivity: 'base'}));
            }

            for (let s of currentFolderStacks) {
                let isExpanded = root.expandedStackIds.indexOf(s.id) !== -1;
                if (!isExpanded) {
                    for (let p of s.filePaths) {
                        collapsedFilePaths.add(p);
                    }
                } else {
                    for (let p of s.filePaths) {
                        fileToExpandedStackMap[p] = s.id;
                    }
                }
            }
        } catch (e) {
            console.error("Error loading stacks: " + e);
        }

        const sourceCount = trashView ? root._trashEntries.length : folderModel.count;
        for (let i = 0; i < sourceCount; i++) {
            try {
                let fName, fPath, fIsDir, fModified, fSize;
                if (trashView) {
                    // Aggregated listing: entries carry plain filesystem paths
                    // from any volume's trash directory.
                    const entry = root._trashEntries[i];
                    fName = entry.name;
                    fPath = entry.path;
                    fIsDir = entry.isDir;
                    fModified = new Date(entry.mtime * 1000);
                    fSize = entry.size || 0;
                } else {
                    fName = folderModel.get(i, "fileName");
                    fPath = folderModel.get(i, "filePath");
                    fIsDir = folderModel.get(i, "fileIsDir");
                    fModified = folderModel.get(i, "fileModified");
                    fSize = folderModel.get(i, "fileSize") || 0;
                }
                
                if (fName === undefined || fName === null || fPath === undefined || fPath === null) {
                    continue;
                }
                
                const nameStr = String(fName);
                let pathStr = String(fPath);

                // Skip file if it is in a collapsed stack
                if (collapsedFilePaths.has(pathStr)) {
                    continue;
                }
                
                // Extract extension once for all subsequent checks
                const ext = nameStr.includes(".") ? nameStr.split(".").pop().toLowerCase() : "";
                const isDir = !!fIsDir;

                // 1. Search Pattern filter check
        if (pattern !== "") {
            // Support * and ? wildcards → convert to regex
            var escaped = pattern.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.');
            var regex = new RegExp(escaped);
            if (!regex.test(nameStr.toLowerCase())) continue;
        }

                // 2. File Type filter check (inlined extension checks — avoids 3 function calls per item)
                if (root.filterType !== "all") {
                    if (root.filterType === "folders" && !isDir) continue;
                    if (root.filterType === "files" && isDir) continue;
                    if (root.filterType === "images" && (isDir || ["jpg","jpeg","png","gif","webp","svg","bmp"].indexOf(ext) === -1)) continue;
                    if (root.filterType === "documents" && (isDir || ["doc","docx","pdf","txt","odt","xls","xlsx","ppt","pptx","md","csv"].indexOf(ext) === -1)) continue;
                    if (root.filterType === "audio_video" && (isDir || ["mp3","wav","ogg","flac","m4a","mp4","mkv","avi","mov","webm","flv"].indexOf(ext) === -1)) continue;
                }

                // 3. Time filter check
                if (root.filterTime !== "all" && fModified !== undefined && fModified !== null) {
                    const elapsed = new Date() - fModified;
                    if (root.filterTime === "today" && elapsed > 24 * 60 * 60 * 1000) continue;
                    if (root.filterTime === "week" && elapsed > 7 * 24 * 60 * 60 * 1000) continue;
                    if (root.filterTime === "month" && elapsed > 30 * 24 * 60 * 60 * 1000) continue;
                    if (root.filterTime === "year" && elapsed > 365 * 24 * 60 * 60 * 1000) continue;
                }

                let isDesktop = nameStr.endsWith(".desktop") && !isDir;
                let displayBaseName = isDesktop ? nameStr.slice(0, -8) : nameStr;
                let itemType = root.getItemType(nameStr, !!fIsDir);
                let iconName = root.getIconName(nameStr, !!fIsDir);
                let iconColor = root.getIconColor(nameStr, !!fIsDir);
                let isEmpty = !fIsDir ? (fSize === 0) : false;
                let item = {
                    filePath: pathStr,
                    fileName: nameStr,
                    displayBaseName: displayBaseName,
                    fileIsDir: !!fIsDir,
                    itemType: itemType,
                    iconName: iconName,
                    iconColor: String(iconColor),
                    fileModified: fModified,
                    fileSize: fSize,
                    isEmpty: isEmpty,
                    isDesktop: isDesktop,
                    appName: "",
                    appIcon: "",
                    appExec: "",
                    isStack: false,
                    isExpanded: false,
                    belongingStackId: ""
                };

                // Collect dir paths for batch empty check
                if (fIsDir) {
                    let checkPath = root._cleanPath(pathStr);
                    _pendingDirChecks.push({ path: pathStr, safePath: checkPath });
                }
                
                let expandedStackId = fileToExpandedStackMap[pathStr];
                if (expandedStackId !== undefined) {
                    item.belongingStackId = expandedStackId;
                    if (!expandedStackFilesMap[expandedStackId]) {
                        expandedStackFilesMap[expandedStackId] = [];
                    }
                    expandedStackFilesMap[expandedStackId].push(item);
                    
                    if (isDesktop) {
                        _pendingDesktopPaths.push(pathStr);
                    }
                    continue; // Skip partitioning to general list
                }

                if (isDesktop) {
                    _pendingDesktopPaths.push(pathStr);
                }

                let isPinned = root.pinnedPaths.indexOf(pathStr) !== -1;
                if (isPinned) {
                    if (fIsDir) {
                        pinnedDirs.push(item);
                    } else {
                        pinnedFiles.push(item);
                    }
                } else {
                    if (fIsDir) {
                        unpinnedDirs.push(item);
                    } else {
                        unpinnedFiles.push(item);
                    }
                }
            } catch (e) {
                console.error("Error processing file at index " + i + ": " + e);
            }
        }
        
        let pinnedStacks = [];
        let unpinnedStacks = [];

        // Append virtual stack items to pinnedStacks or unpinnedStacks
        for (let s of currentFolderStacks) {
            let isExpanded = root.expandedStackIds.indexOf(s.id) !== -1;
            let stackItem = {
                filePath: "stack://" + s.id,
                fileName: s.name,
                fileIsDir: true,
                isDesktop: false,
                displayBaseName: s.name,
                itemType: "dir",
                iconName: "layers",
                iconColor: String(Theme.primary),
                isEmpty: false,
                appName: "",
                appIcon: "",
                appExec: "",
                isStack: true,
                isExpanded: isExpanded,
                belongingStackId: isExpanded ? s.id : ""
            };
            
            let isPinned = root.pinnedPaths.indexOf("stack://" + s.id) !== -1;
            if (isPinned) {
                pinnedStacks.push(stackItem);
            } else {
                unpinnedStacks.push(stackItem);
            }
        }

        // Sort each section ourselves instead of trusting FolderListModel's
        // order: its re-sort happens asynchronously and emits no signal, so the
        // filtered copy could be built from a half-sorted snapshot.
        pinnedDirs.sort(root.compareEntries);
        pinnedFiles.sort(root.compareEntries);
        unpinnedDirs.sort(root.compareEntries);
        unpinnedFiles.sort(root.compareEntries);


        // 1. Pinned Stacks
        pinnedStacks.forEach(function(item) {
            filteredModel.append(item);
            if (item.isStack && item.isExpanded) {
                let sFiles = expandedStackFilesMap[item.belongingStackId] || [];
                sFiles.forEach(function(f) {
                    filteredModel.append(f);
                });
            }
        });

        // 2. Pinned Directories
        pinnedDirs.forEach(function(item) { filteredModel.append(item); });

        // 3. Pinned Files
        pinnedFiles.forEach(function(item) { filteredModel.append(item); });
        
        // 4. Unpinned Stacks
        unpinnedStacks.forEach(function(item) {
            filteredModel.append(item);
            if (item.isStack && item.isExpanded) {
                let sFiles = expandedStackFilesMap[item.belongingStackId] || [];
                sFiles.forEach(function(f) {
                    filteredModel.append(f);
                });
            }
        });

        // 5. Unpinned Directories
        unpinnedDirs.forEach(function(item) { filteredModel.append(item); });
        
        // 6. Unpinned Files
        unpinnedFiles.forEach(function(item) { filteredModel.append(item); });

        // ── Batch empty-folder check (single Proc instead of one per dir) ──
        if (_pendingDirChecks.length > 0) {
            let cmds = _pendingDirChecks.map(d => "ls -A " + _shellQuote(d.safePath) + " 2>/dev/null | head -1 | wc -l").join("; ");
            Proc.runCommand("batchEmpty-" + Math.random(), ["sh", "-c", cmds], (out, code) => {
                if (code === 0 && out) {
                    let results = String(out).trim().split("\n");
                    for (let k = 0; k < results.length && k < _pendingDirChecks.length; k++) {
                        let hasContent = parseInt(results[k].trim()) > 0;
                        let dirPath = _pendingDirChecks[k].path;
                        let dirEntry = root._modelEntryByPath(dirPath);
                        if (dirEntry)
                            filteredModel.setProperty(dirEntry.index, "isEmpty", !hasContent);
                    }
                }
            });
        }

        // ── Batch .desktop parsing (single Proc instead of one per file) ──
        if (_pendingDesktopPaths.length > 0) {
            let cmds = [];
            for (let di = 0; di < _pendingDesktopPaths.length; di++) {
                cmds.push("echo '===DESKTOP" + di + "===' && cat " + _shellQuote(_pendingDesktopPaths[di]));
            }
            Proc.runCommand("batchDesktop-" + Math.random(), ["sh", "-c", cmds.join("; ")], (out, code) => {
                if (code === 0 && out && String(out).trim() !== "") {
                    let raw = String(out);
                    for (let di = 0; di < _pendingDesktopPaths.length; di++) {
                        let marker = "===DESKTOP" + di + "===";
                        let start = raw.indexOf(marker);
                        let end = raw.indexOf("===DESKTOP", start + 1);
                        let content = end > start ? raw.substring(start + marker.length, end) : raw.substring(start + marker.length);
                        let aName = "", aIcon = "", aExec = "";
                        for (let l of content.split("\n")) {
                            let t = l.trim();
                            if (t.startsWith("Name=") && !aName) aName = t.substring(5).trim();
                            else if (t.startsWith("Icon=") && !aIcon) aIcon = t.substring(5).trim();
                            else if (t.startsWith("Exec=") && !aExec) aExec = t.substring(5).trim();
                        }
                        if (aName) {
                            let p = _pendingDesktopPaths[di];
                            let de = root._modelEntryByPath(p);
                            if (de) {
                                filteredModel.setProperty(de.index, "appName", aName);
                                filteredModel.setProperty(de.index, "appIcon", aIcon);
                                filteredModel.setProperty(de.index, "appExec", aExec);
                                filteredModel.setProperty(de.index, "displayBaseName", aName);
                            }
                        }
                    }
                }
            });
        }

        // ── AppImage icon matching via ~/.config/DankMaterialShell/appicons/ ──
        if (root.extractAppIcons) {
        let _iconDir = root._appIconCacheDir;
        Proc.runCommand("scanAppIcon-" + Math.random(), ["sh", "-c", "ls -1 " + _shellQuote(_iconDir) + " 2>/dev/null | head -100"], (out, code) => {
            if (code !== 0) return;
            let iconFiles = String(out).trim().split('\n').filter(f => {
                let lower = f.toLowerCase();
                return lower.endsWith(".png") || lower.endsWith(".jpg") || lower.endsWith(".jpeg")
                    || lower.endsWith(".svg") || lower.endsWith(".webp");
            });
            // Build icon stem → file:// URI map (lowercased stems)
            let _iMap = {};
            for (let _f of iconFiles) {
                let _dot = _f.lastIndexOf('.');
                if (_dot > 0) _iMap[_f.substring(0, _dot).toLowerCase()] = "file://" + _iconDir + "/" + _f;
            }
            // Reconcile in-memory cache with disk: if the user deleted the
            // cache dir (or individual icons), stale file:// entries would
            // otherwise block re-extraction forever
            for (let _sk in _cachedAppIcons) {
                if (!_iMap[_sk]) delete _cachedAppIcons[_sk];
            }
            for (let _sk in _iMap) _cachedAppIcons[_sk] = _iMap[_sk];
            // Match each non-dir AppImage in the model; clear stale icon refs
            let _cleared = false;
            for (let _k = 0; _k < filteredModel.count; _k++) {
                let _name = filteredModel.get(_k).fileName;
                let _isDir = filteredModel.get(_k).fileIsDir;
                if (_isDir || (!_name.endsWith(".AppImage") && !_name.endsWith(".appimage"))) continue;
                let _matchBase = _name.substring(0, _name.length - 9).toLowerCase(); // strip .AppImage/.appimage
                let _found = "";
                for (let _stem in _iMap) {
                    if (_matchBase.includes(_stem)) { _found = _iMap[_stem]; break; }
                }
                if (_found !== "") {
                    filteredModel.setProperty(_k, "appIcon", _found);
                } else {
                    let _cur = filteredModel.get(_k).appIcon;
                    if (_cur && _cur !== "") { filteredModel.setProperty(_k, "appIcon", ""); _cleared = true; }
                }
            }
            // kick extraction again for items whose icons just got invalidated
            if (_cleared) root._extractMissingIcons();
        });
        // ── AppImage extraction for uncached ───────────────────────────────
        root._extractMissingIcons();
        }

        // Release the inline-rename lock if the edited item is no longer present
        // after this refresh (e.g. it was trashed/moved while being renamed),
        // otherwise renamingFilePath stays stuck.
        if (root.renamingFilePath !== "" && !isPathInFilteredModel(root.renamingFilePath)) {
            inlineRenameArmTimer.stop();
            root.renamingFilePath = "";
        }
    }

    function createStack(stackName, filePaths) {
        let newStack = {
            "id": "stack_" + Date.now() + "_" + Math.floor(Math.random() * 1000),
            "name": stackName,
            "folder": root.targetFolderUrl,
            "filePaths": filePaths
        };
        let newStacks = [...stacks, newStack];
        root.stacks = newStacks;
        if (pluginService) {
            pluginService.savePluginData(pluginId, "stacks", newStacks);
        }
        clearSelection();
        updateFilteredModel();
    }

    function renameStack(stackId, newName) {
        let newStacks = stacks.map(s => {
            if (s.id === stackId) {
                s.name = newName;
            }
            return s;
        });
        root.stacks = newStacks;
        if (pluginService) {
            pluginService.savePluginData(pluginId, "stacks", newStacks);
        }
        updateFilteredModel();
    }

    function ungroupStack(stackId) {
        let newStacks = stacks.filter(s => s.id !== stackId);
        root.stacks = newStacks;
        if (pluginService) {
            pluginService.savePluginData(pluginId, "stacks", newStacks);
        }
        expandedStackIds = expandedStackIds.filter(id => id !== stackId);
        clearSelection();
        updateFilteredModel();
    }

    function toggleStackExpanded(stackId) {
        let arr = [...expandedStackIds];
        let idx = arr.indexOf(stackId);
        if (idx === -1) {
            arr.push(stackId);
        } else {
            arr.splice(idx, 1);
        }
        expandedStackIds = arr;
        updateFilteredModel();
    }

    // ── Search debounce timer ──────────────────────────────────────────────
    property Timer _searchDebounceTimer: Timer {
        interval: 200
        repeat: false
        onTriggered: updateFilteredModel()
    }

    onSearchPatternChanged: { _searchDebounceTimer.restart(); }
 
    // Basic Filtering Properties
    property string filterType: "all"
    property string filterTime: "all"
    onFilterTypeChanged: updateFilteredModel()
    onFilterTimeChanged: updateFilteredModel()
    onFolderColorChanged: updateFilteredModel()

    function scrollToTop() {
        if ((viewMode === "grid" || viewMode === "grid_vertical") && typeof fileGrid !== "undefined" && fileGrid) {
            fileGrid.contentX = 0;
            fileGrid.contentY = 0;
        } else if (viewMode === "list" && typeof fileList !== "undefined" && fileList) {
            fileList.contentY = 0;
        } else if (viewMode === "compact" && typeof fileCompact !== "undefined" && fileCompact) {
            fileCompact.contentY = 0;
        }
    }

    function buildFolderDropdownModel() {
        var items = [
            { label: i18n("Home"), value: "home", icon: "home" },
            { label: i18n("Root"), value: "root", icon: "storage" },
            { label: i18n("Desktop"), value: "desktop", icon: "desktop_mac" },
            { label: i18n("Downloads"), value: "downloads", icon: "download" },
            { label: i18n("Music"), value: "music", icon: "music_note" },
            { label: i18n("Pictures"), value: "pictures", icon: "image" },
            { label: i18n("Videos"), value: "videos", icon: "movie" },
            { label: i18n("Documents"), value: "documents", icon: "description" },
            { label: i18n("Trash"), value: "trash", icon: "delete" }
        ];

        // Resolve home as clean filesystem path (strip file:// if present)
        var homeUrl = Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString();
        var homePath = homeUrl;
        if (homePath.indexOf("file://") === 0) homePath = homePath.substring(7);

        // Collect standard paths (clean paths, no file:// prefix) to skip duplicates
        var stdPaths = {};
        stdPaths[homePath] = true;
        stdPaths[homePath + "/Desktop"] = true;
        stdPaths[homePath + "/Downloads"] = true;
        stdPaths[homePath + "/Music"] = true;
        stdPaths[homePath + "/Pictures"] = true;
        stdPaths[homePath + "/Videos"] = true;
        stdPaths[homePath + "/Documents"] = true;

        // Read GTK bookmarks (system file manager favorites)
        var bookmarkItems = [];
        try {
            var bkUrl = homeUrl;
            if (bkUrl.charAt(bkUrl.length - 1) !== "/") bkUrl += "/";
            bkUrl += ".config/gtk-3.0/bookmarks";
            var xhr = new XMLHttpRequest();
            xhr.open("GET", bkUrl, false);
            xhr.send();
            if (xhr.status === 0 || xhr.status === 200) {
                var lines = xhr.responseText.split("\n");
                for (var bi = 0; bi < lines.length; bi++) {
                    var line = String(lines[bi]).trim();
                    if (line === "") continue;
                    // Format: "file:///path optional_label"
                    var spaceIdx = line.indexOf(" ");
                    var uri = spaceIdx >= 0 ? line.substring(0, spaceIdx) : line;
                    var label = spaceIdx >= 0 ? line.substring(spaceIdx + 1).trim() : "";
                    var filePath = decodeURIComponent(uri);
                    if (filePath.indexOf("file://") === 0) filePath = filePath.substring(7);

                    // Skip if matches a standard path
                    if (stdPaths[filePath] !== undefined) continue;
                    // Skip home root or empty
                    if (filePath === "" || filePath === homePath) continue;

                    var displayName = label || filePath.split("/").filter(function(s) { return s !== ""; }).pop() || filePath;
                    bookmarkItems.push({ label: displayName, value: "bookmark", icon: "bookmark", path: filePath });
                }
            }
        } catch (e) {}

        // Add bookmarks section
        if (bookmarkItems.length > 0) {
            items.push({ value: "separator", icon: "", label: "" });
            for (var bj = 0; bj < bookmarkItems.length; bj++) {
                items.push(bookmarkItems[bj]);
            }
        }

        // Favorites section
        var favs = root.favoritePaths || [];
        if (favs.length > 0) {
            items.push({ value: "separator", icon: "", label: "" });
            for (var fi = 0; fi < favs.length; fi++) {
                var favPath = String(favs[fi]);
                var favName = favPath.split("/").pop() || favPath;
                if (favName.length > 10) favName = favName.substring(0, 9) + "…";
                items.push({ label: favName, value: "favorite", icon: "star", path: favPath });
            }
        }

        // Drives section — opens a sub-popup with mountable partitions
        items.push({ value: "separator", icon: "", label: "" });
        items.push({ label: i18n("Drives"), value: "drives", icon: "hard_drive" });

        // Mounted drives — show all mounted partitions directly in the dropdown
        var _curPath = root.customFolderPath;
        root._isOnDrive = false;
        var _allDrives = root._mergedDriveEntries();
        for (var _di = 0; _di < _allDrives.length; _di++) {
            var _de = _allDrives[_di];
            if (_de.mounted && _de.path && _de.path !== "") {
                // Check if current folder is inside this drive (for highlighting)
                if (!root._isOnDrive && _curPath && (_curPath === _de.path || _curPath.startsWith(_de.path + "/")))
                    root._isOnDrive = true;
                items.push({
                    label: _de.label,
                    value: "drive",
                    path: _de.path,
                    icon: _de.icon || "hard_drive",
                    mounted: true,
                    device: _de.device || "",
                    // gvfs mounts (phones, cameras) have no udisks device to eject
                    isGvfs: _de.fstype === "gvfs"
                });
            }
        }
        // Fallback: if current path matches a drive but _driveEntries wasn't populated yet
        if (!root._isOnDrive && root._currentDriveInfo && root._currentDriveInfo.path) {
            if (_curPath && (_curPath === root._currentDriveInfo.path || _curPath.startsWith(root._currentDriveInfo.path + "/"))) {
                root._isOnDrive = true;
                items.push({
                    label: root._currentDriveInfo.label,
                    value: "drive",
                    path: root._currentDriveInfo.path,
                    icon: root._currentDriveInfo.icon || "hard_drive",
                    mounted: true,
                    device: ""
                });
            } else {
                root._currentDriveInfo = ({});
            }
        }

        root.folderDropdownModel = root._applyDropdownOrder(items);
    }

    // ── Dropdown drag-reorder helpers ──

    // Unique stable key for a dropdown item (survives model rebuilds)
    function _itemKey(item) {
        if (!item || item.value === "separator") return "";
        if (item.path) return item.value + "|" + item.path;
        return item.value;
    }

    // Apply saved custom order to items array
    function _applyDropdownOrder(items) {
        var saved = pluginService ? pluginService.loadPluginData(pluginId, _dropDragOrderKey, "") : "";
        if (!saved || saved === "") return items;
        try {
            var order = JSON.parse(saved);
            if (!Array.isArray(order) || order.length === 0) return items;

            var keyMap = {};
            for (var i = 0; i < items.length; i++) {
                var k = root._itemKey(items[i]);
                if (k !== "") keyMap[k] = items[i];
            }

            var reordered = [];
            var used = {};
            for (var i = 0; i < order.length; i++) {
                var k = order[i];
                if (k !== "" && keyMap[k] !== undefined && !used[k]) {
                    reordered.push(keyMap[k]);
                    used[k] = true;
                }
            }

            // Append any new items not in saved order (e.g. new bookmarks)
            for (var i = 0; i < items.length; i++) {
                var k = root._itemKey(items[i]);
                if (k !== "" && !used[k]) {
                    reordered.push(items[i]);
                    used[k] = true;
                }
            }

            return reordered;
        } catch (e) {
            return items;
        }
    }

    // Save current dropdown order to plugin data
    function _saveDropdownOrder() {
        var model = root.folderDropdownModel;
        var order = [];
        for (var i = 0; i < model.length; i++) {
            var k = root._itemKey(model[i]);
            if (k !== "") order.push(k);
        }
        if (pluginService && order.length > 0)
            pluginService.savePluginData(pluginId, _dropDragOrderKey, JSON.stringify(order));
    }

    // Clamp drag target index to respect section boundaries
    function _clampDragTarget(fromIdx, targetIdx) {
        var model = root.folderDropdownModel;
        var fromItem = fromIdx >= 0 && fromIdx < model.length ? model[fromIdx] : null;
        if (!fromItem) return targetIdx;

        // Find "Drives" entry index
        var drivesIdx = -1;
        for (var i = 0; i < model.length; i++) {
            if (model[i].value === "drives") {
                drivesIdx = i;
                break;
            }
        }
        if (drivesIdx < 0) return targetIdx;

        // Mounted drives cannot be dragged above "Drives" entry
        if (fromItem.value === "drive" && targetIdx <= drivesIdx)
            return drivesIdx + 1;

        // Bookmarks and Favorites cannot be dragged below "Drives" entry
        if ((fromItem.value === "bookmark" || fromItem.value === "favorite") && targetIdx > drivesIdx)
            return drivesIdx;

        return targetIdx;
    }

    // Finish a drag operation: swap item in model, save order
    function _finishDrag() {
        if (!root._dropDragActive) return;
        root._dropDragActive = false;
        folderDropdownFlick.interactive = true;

        var fromIdx = root._dropDragFromIdx;
        var toIdx = root._clampDragTarget(root._dropDragFromIdx, root._dropDragToIdx);

        if (fromIdx >= 0 && toIdx >= 0 && fromIdx !== toIdx) {
            var model = root.folderDropdownModel.slice();

            var item = model.splice(fromIdx, 1)[0];
            var insertIdx = toIdx > fromIdx ? toIdx - 1 : toIdx;
            if (insertIdx > model.length) insertIdx = model.length;
            model.splice(insertIdx, 0, item);
            root.folderDropdownModel = model;
            root._saveDropdownOrder();
        }

        root._dropDragFromIdx = -1;
        root._dropDragToIdx = -1;
    }

    // Calculate target index for drop at given Y in Column coords
    function _dragTargetIdx(yInColumn) {
        var model = root.folderDropdownModel;
        var gap = Theme.groupedListGap;
        var cumY = 28 + gap; // sidebar header height + Column.spacing
        for (var i = 0; i < model.length; i++) {
            var h = model[i].value === "separator" ? 10 : 32;
            var center = cumY + h / 2;
            if (yInColumn < center) return i;
            cumY += h + gap;
        }
        return model.length;
    }

    // Get Y position (in folderDropdownContent coords) for drop indicator at given item index
    function _dropIndicatorY(itemIdx) {
        var model = root.folderDropdownModel;
        var gap = Theme.groupedListGap;
        var cumY = 28 + gap; // sidebar header height + spacing
        for (var i = 0; i < itemIdx; i++) {
            cumY += (model[i].value === "separator" ? 10 : 32) + gap;
        }
        var pt = folderDropdownColumn.mapToItem(folderDropdownContent, 0, cumY);
        return pt.y;
    }

    Connections {
        target: folderModel
        function onStatusChanged() {
            if (folderModel.status === FolderListModel.Ready) {
                updateFilteredModel();
            }
        }
        function onCountChanged() {
            updateFilteredModel();
        }
    }

    function formatFileSize(bytes) {
        if (!bytes || bytes <= 0) return "";
        const units = ["B", "KB", "MB", "GB", "TB"];
        let i = 0;
        let size = bytes;
        while (size >= 1024 && i < units.length - 1) { size /= 1024; i++; }
        return size.toFixed(i === 0 ? 0 : 1) + " " + units[i];
    }

    // Compact size for the drive popup: "222G", "1.6T" (no space, no trailing .0)
    function formatSizeShort(bytes) {
        if (!bytes || bytes <= 0) return "";
        const units = ["B", "K", "M", "G", "T"];
        let i = 0;
        let size = bytes;
        while (size >= 1024 && i < units.length - 1) { size /= 1024; i++; }
        var s = i === 0 ? String(Math.round(size)) : size.toFixed(1);
        if (s.endsWith(".0")) s = s.slice(0, -2);
        return s + units[i];
    }

    // Parse an lsblk SIZE string like "223.57G" / "1.8T" / "512M" into bytes
    function parseLsblkSize(str) {
        if (!str) return 0;
        var m = String(str).trim().match(/^([\d.]+)\s*([KMGT])?$/i);
        if (!m) return 0;
        var mult = { k: 1024, m: 1024 * 1024, g: 1024 * 1024 * 1024, t: 1024 * 1024 * 1024 * 1024 };
        return Math.round(parseFloat(m[1]) * (mult[(m[2] || "").toLowerCase()] || 1));
    }

    function formatDate(date) {
        if (!date) return "";
        const d = new Date(date);
        const pad = n => String(n).padStart(2, "0");
        return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate())
            + " " + pad(d.getHours()) + ":" + pad(d.getMinutes());
    }

    function isImage(fileName) {
        const ext = fileName.split('.').pop().toLowerCase();
        return ["jpg", "jpeg", "png", "gif", "webp", "svg", "bmp"].indexOf(ext) !== -1;
    }

    // Semantic type grouping used by "Sort by Type". Qt only groups by raw
    // extension, which splits related files (e.g. .jpg vs .png). Group by the
    // category shown in the UI instead, then fall back to the name.
    function typeCategoryRank(fileName, isDir) {
        if (isDir) return 0;
        const name = String(fileName).toLowerCase();
        const dot = name.lastIndexOf(".");
        const ext = dot > 0 ? name.substring(dot + 1) : "";
        if (["jpg", "jpeg", "png", "gif", "webp", "svg", "bmp", "ico", "tif", "tiff", "avif", "heic"].indexOf(ext) !== -1) return 1;
        if (["mp4", "mkv", "avi", "mov", "webm", "flv", "m4v", "wmv", "mpg", "mpeg"].indexOf(ext) !== -1) return 2;
        if (["mp3", "wav", "ogg", "flac", "m4a", "aac", "wma", "opus"].indexOf(ext) !== -1) return 3;
        if (["pdf", "doc", "docx", "odt", "rtf", "txt", "md", "markdown", "xls", "xlsx", "ods", "csv", "ppt", "pptx", "odp", "epub"].indexOf(ext) !== -1) return 4;
        if (["zip", "tar", "gz", "bz2", "xz", "rar", "7z", "zst", "lz4", "iso"].indexOf(ext) !== -1) return 5;
        if (["sh", "bash", "zsh", "py", "js", "mjs", "ts", "tsx", "jsx", "rs", "go", "c", "h", "cpp", "hpp", "cc", "java", "kt", "swift", "rb", "php", "lua", "pl", "json", "xml", "yaml", "yml", "toml", "ini", "conf", "cfg", "html", "htm", "css", "scss", "sql", "vue", "svelte"].indexOf(ext) !== -1) return 6;
        if (["desktop", "appimage", "exe", "msi", "deb", "rpm", "pkg", "apk"].indexOf(ext) !== -1) return 7;
        return 8;
    }

    function compareByTypeThenName(a, b) {
        const ra = root.typeCategoryRank(a.fileName, a.fileIsDir);
        const rb = root.typeCategoryRank(b.fileName, b.fileIsDir);
        if (ra !== rb) return ra - rb;
        return root.compareByName(a, b);
    }

    function compareByName(a, b) {
        return String(a.fileName).localeCompare(String(b.fileName), undefined, { numeric: true, sensitivity: "base" });
    }

    function compareEntries(a, b) {
        switch (root.sortBy) {
            case "name":
                return root.compareByName(a, b);
            case "time": {
                const ta = a.fileModified ? new Date(a.fileModified).getTime() : 0;
                const tb = b.fileModified ? new Date(b.fileModified).getTime() : 0;
                if (ta !== tb) return tb - ta;
                return root.compareByName(a, b);
            }
            case "size": {
                const sa = a.fileSize || 0;
                const sb = b.fileSize || 0;
                if (sa !== sb) return sb - sa;
                return root.compareByName(a, b);
            }
            default:
                return root.compareByTypeThenName(a, b);
        }
    }

    function getItemType(fileName, isDir) {
        if (isDir) return "dir";
        const ext = fileName.split('.').pop().toLowerCase();
        if (["jpg","jpeg","png","gif","webp","svg","bmp"].indexOf(ext) !== -1) return "image";
        if (["mp3","wav","ogg","flac","m4a"].indexOf(ext) !== -1) return "audio";
        if (["pdf"].indexOf(ext) !== -1) return "pdf";
        if (["mp4","mkv","avi","mov","webm","flv"].indexOf(ext) !== -1) return "video";
        return "other";
    }

    // ── System icon theme resolution ──────────────────────────────────────────
    readonly property string _iconThemeKey: {
        if (typeof IconThemeService === "undefined")
            return "";
        const dir = (IconThemeService.folderIcons && IconThemeService.folderIcons.dir)
            ? IconThemeService.folderIcons.dir : "";
        return String(IconThemeService.revision) + "|" + String(IconThemeService.managedTheme || "") + "|" + String(dir);
    }
    property var _themeIconCache: ({})
    property string _themeIconCacheKey: ""

    readonly property var _specialDirIconMap: {
        const m = {};
        const add = (loc, icons) => {
            const raw = String(loc || "").trim();
            if (!raw) return;
            const clean = root._cleanPath(raw).replace(/\/+$/, "");
            if (clean) m[clean] = icons;
        };
        const home = root._cleanPath(Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation)).replace(/\/+$/, "");
        add(home, ["user-home", "folder-home", "folder"]);
        add(Platform.StandardPaths.writableLocation(Platform.StandardPaths.DesktopLocation), ["user-desktop", "folder-desktop", "folder"]);
        add(Platform.StandardPaths.writableLocation(Platform.StandardPaths.DownloadLocation), ["folder-download", "folder-downloads", "folder"]);
        add(Platform.StandardPaths.writableLocation(Platform.StandardPaths.DocumentsLocation), ["folder-documents", "folder-document", "folder"]);
        add(Platform.StandardPaths.writableLocation(Platform.StandardPaths.MusicLocation), ["folder-music", "folder-sound", "folder"]);
        add(Platform.StandardPaths.writableLocation(Platform.StandardPaths.PicturesLocation), ["folder-pictures", "folder-images", "folder"]);
        add(Platform.StandardPaths.writableLocation(Platform.StandardPaths.MoviesLocation), ["folder-videos", "folder-video", "folder"]);
        if (home) {
            add(home + "/.local/share/Trash", ["user-trash", "user-trash-full", "folder"]);
            add(home + "/.local/share/Trash/files", ["user-trash", "user-trash-full", "folder"]);
            add(home + "/Public", ["folder-publicshare", "folder-public", "folder"]);
            add(home + "/公共", ["folder-publicshare", "folder-public", "folder"]);
            add(home + "/Templates", ["folder-templates", "folder"]);
            add(home + "/模板", ["folder-templates", "folder"]);
            add(home + "/Projects", ["folder-projects", "folder-development", "folder"]);
            add(home + "/projects", ["folder-projects", "folder-development", "folder"]);
            add(home + "/项目", ["folder-projects", "folder-development", "folder"]);
        }
        m["/"] = ["drive-harddisk", "folder-root", "folder"];
        return m;
    }

    function _resolveSingleThemeIcon(name) {
        if (!name) return "";
        const key = root._iconThemeKey;
        if (root._themeIconCacheKey !== key) {
            root._themeIconCache = ({});
            root._themeIconCacheKey = key;
        }
        if (Object.prototype.hasOwnProperty.call(root._themeIconCache, name))
            return root._themeIconCache[name];
        let url = "";
        if (typeof Paths !== "undefined" && Paths.themedIconPath) {
            url = Paths.themedIconPath(name) || "";
        } else {
            url = Quickshell.iconPath(name, true) || "";
        }
        root._themeIconCache[name] = url;
        return url;
    }

    function resolveThemeIconFromList(candidates, themeKey) {
        if (themeKey === undefined) {}
        if (!candidates || !candidates.length) return "";
        for (let i = 0; i < candidates.length; i++) {
            const url = root._resolveSingleThemeIcon(candidates[i]);
            if (url !== "") return url;
        }
        return "";
    }

    function getThemeIconCandidates(fileName, isDir, filePath) {
        if (isDir) {
            if (filePath) {
                const rawClean = root._cleanPath(String(filePath)).replace(/\/+$/, "");
                const clean = rawClean === "" ? "/" : rawClean;
                const special = root._specialDirIconMap[clean];
                if (special) return special;
            }
            return ["folder", "inode-directory"];
        }
        const name = String(fileName || "");
        const dot = name.lastIndexOf(".");
        const ext = dot > 0 ? name.substring(dot + 1).toLowerCase() : "";
        switch (ext) {
            case "jpg": case "jpeg": return ["image-jpeg", "image-x-generic"];
            case "png": return ["image-png", "image-x-generic"];
            case "gif": return ["image-gif", "image-x-generic"];
            case "svg": case "svgz": return ["image-svg+xml", "image-x-generic"];
            case "webp": case "bmp": case "ico": case "tif": case "tiff": case "avif": case "heic":
                return ["image-x-generic"];
            case "mp3": return ["audio-mpeg", "audio-x-generic"];
            case "flac": return ["audio-flac", "audio-x-generic"];
            case "ogg": case "opus": return ["audio-x-vorbis+ogg", "audio-x-generic"];
            case "wav": return ["audio-x-wav", "audio-x-generic"];
            case "m4a": case "aac": case "wma":
                return ["audio-x-generic"];
            case "mp4": case "m4v": return ["video-mp4", "video-x-generic"];
            case "mkv": return ["video-x-matroska", "video-x-generic"];
            case "webm": return ["video-webm", "video-x-generic"];
            case "avi": case "mov": case "flv": case "wmv": case "mpg": case "mpeg":
                return ["video-x-generic"];
            case "pdf": return ["application-pdf", "x-office-document", "text-x-generic"];
            case "doc": return ["application-msword", "x-office-document", "text-x-generic"];
            case "docx": return ["application-vnd.openxmlformats-officedocument.wordprocessingml.document", "application-msword", "x-office-document", "text-x-generic"];
            case "odt": return ["application-vnd.oasis.opendocument.text", "x-office-document", "text-x-generic"];
            case "rtf": return ["application-rtf", "text-rtf", "x-office-document", "text-x-generic"];
            case "xls": return ["application-vnd.ms-excel", "x-office-spreadsheet", "text-x-generic"];
            case "xlsx": return ["application-vnd.openxmlformats-officedocument.spreadsheetml.sheet", "application-vnd.ms-excel", "x-office-spreadsheet", "text-x-generic"];
            case "ods": return ["application-vnd.oasis.opendocument.spreadsheet", "x-office-spreadsheet", "text-x-generic"];
            case "csv": return ["text-csv", "application-vnd.ms-excel", "x-office-spreadsheet", "text-x-generic"];
            case "tsv": return ["text-tab-separated-values", "text-csv", "text-x-generic"];
            case "ppt": return ["application-vnd.ms-powerpoint", "x-office-presentation", "text-x-generic"];
            case "pptx": return ["application-vnd.openxmlformats-officedocument.presentationml.presentation", "application-vnd.ms-powerpoint", "x-office-presentation", "text-x-generic"];
            case "odp": return ["application-vnd.oasis.opendocument.presentation", "x-office-presentation", "text-x-generic"];
            case "epub": return ["application-epub+zip", "x-office-document", "application-x-generic"];
            case "iso": return ["application-x-iso9660-image", "application-x-cd-image", "application-x-iso", "media-optical"];
            case "img": return ["application-vnd.efi.img", "application-x-raw-disk-image", "application-x-cd-image", "media-optical"];
            case "dmg": return ["application-x-apple-diskimage", "application-x-cd-image", "media-optical"];
            case "zip": return ["application-zip", "package-x-generic", "application-x-archive"];
            case "tar": case "gz": case "tgz": case "bz2": case "xz": case "zst": case "lz4":
                return ["application-x-compressed-tar", "application-x-tar", "package-x-generic"];
            case "7z": return ["application-x-7z-compressed", "package-x-generic"];
            case "rar": return ["application-vnd.rar", "application-x-rar", "package-x-generic"];
            case "deb": return ["application-vnd.debian.binary-package", "application-x-deb", "package-x-generic"];
            case "rpm": return ["application-x-rpm", "package-x-generic"];
            case "pkg": case "apk": return ["package-x-generic", "application-x-archive"];
            case "sh": case "bash": case "zsh": case "fish":
                return ["application-x-shellscript", "text-x-script", "text-x-generic"];
            case "py": return ["text-x-python", "text-x-script", "text-x-generic"];
            case "js": case "mjs": case "cjs": case "jsx":
                return ["application-javascript", "text-x-javascript", "text-x-script", "text-x-generic"];
            case "ts": case "tsx":
                return ["text-x-typescript", "application-javascript", "text-x-script", "text-x-generic"];
            case "rs": return ["text-rust", "text-x-rust", "text-x-script", "text-x-generic"];
            case "go": return ["text-x-go", "text-x-script", "text-x-generic"];
            case "c": return ["text-x-csrc", "text-x-c", "text-x-script", "text-x-generic"];
            case "h": case "hpp": return ["text-x-chdr", "text-x-c++hdr", "text-x-script", "text-x-generic"];
            case "cpp": case "cc": case "cxx": return ["text-x-c++src", "text-x-c++", "text-x-script", "text-x-generic"];
            case "java": return ["text-x-java", "text-x-script", "text-x-generic"];
            case "kt": case "swift": case "rb": case "php": case "lua": case "pl":
            case "nix": case "qml": case "vue": case "svelte":
                return ["text-x-script", "text-x-generic"];
            case "html": case "htm": return ["text-html", "text-x-generic"];
            case "css": case "scss": case "less": return ["text-css", "text-x-script", "text-x-generic"];
            case "json": return ["application-json", "text-x-script", "text-x-generic"];
            case "xml": return ["application-xml", "text-xml", "text-html", "text-x-generic"];
            case "yaml": case "yml": case "toml": case "ini": case "conf": case "cfg":
                return ["text-x-generic", "application-x-generic"];
            case "sql": return ["application-sql", "text-x-script", "text-x-generic"];
            case "md": case "markdown": return ["text-markdown", "text-x-generic"];
            case "txt": case "log": return ["text-plain", "text-x-generic"];
            case "ttf": case "otf": case "woff": case "woff2":
                return ["font-x-generic", "application-x-font-ttf"];
            case "appimage": return ["application-vnd.appimage", "application-x-executable", "application-x-generic"];
            case "exe": case "msi": return ["application-x-ms-dos-executable", "application-x-executable", "application-x-generic"];
            case "desktop": return ["application-x-desktop", "application-x-executable", "text-x-generic"];
            case "so": case "dll": return ["application-x-sharedlib", "application-x-generic"];
            default: return ["application-x-generic", "text-x-generic", "unknown"];
        }
    }

    function resolveFileThemeIcon(fileName, isDir, filePath, isStack, themeKey) {
        if (!root.useSystemIconTheme || isStack) return "";
        return root.resolveThemeIconFromList(root.getThemeIconCandidates(fileName, isDir, filePath), themeKey);
    }

    function resolveSidebarThemeIcon(modelData, themeKey) {
        if (!root.useSystemIconTheme || !modelData) return "";
        let candidates;
        switch (modelData.value) {
            case "home": candidates = ["user-home", "folder-home", "folder"]; break;
            case "root": candidates = ["drive-harddisk", "folder-root", "folder"]; break;
            case "desktop": candidates = ["user-desktop", "folder-desktop", "folder"]; break;
            case "downloads": candidates = ["folder-download", "folder-downloads", "folder"]; break;
            case "music": candidates = ["folder-music", "folder-sound", "folder"]; break;
            case "pictures": candidates = ["folder-pictures", "folder-images", "folder"]; break;
            case "videos": candidates = ["folder-videos", "folder-video", "folder"]; break;
            case "documents": candidates = ["folder-documents", "folder-document", "folder"]; break;
            case "trash": candidates = ["user-trash", "user-trash-full"]; break;
            case "drives": candidates = ["drive-harddisk", "computer", "drive-multidisk"]; break;
            case "drive":
                if (modelData.icon === "usb")
                    candidates = ["drive-removable-media-usb", "drive-removable-media", "media-removable", "drive-harddisk"];
                else if (modelData.icon === "smartphone")
                    candidates = ["phone", "smartphone", "multimedia-player", "drive-removable-media"];
                else
                    candidates = ["drive-harddisk", "drive-multidisk", "media-optical"];
                break;
            case "bookmark":
            case "favorite":
            case "pinned": {
                if (modelData.path) {
                    const rawClean = root._cleanPath(String(modelData.path)).replace(/\/+$/, "");
                    const clean = rawClean === "" ? "/" : rawClean;
                    const special = root._specialDirIconMap[clean];
                    if (special) { candidates = special; break; }
                }
                candidates = modelData.value === "favorite"
                    ? ["emblem-favorite", "user-bookmarks", "folder-favorites", "folder"]
                    : ["user-bookmarks", "folder-bookmark", "folder"];
                break;
            }
            default:
                candidates = ["folder", "inode-directory"];
        }
        return root.resolveThemeIconFromList(candidates, themeKey);
    }

    function getIconName(fileName, isDir) {
        if (isDir) return "folder";
        
        const ext = fileName.split('.').pop().toLowerCase();
        switch (ext) {
            case "jpg":
            case "jpeg":
            case "png":
            case "gif":
            case "webp":
            case "svg":
            case "bmp":
                return "image";
            case "mp3":
            case "wav":
            case "ogg":
            case "flac":
            case "m4a":
                return "audiotrack";
            case "mp4":
            case "mkv":
            case "avi":
            case "mov":
            case "webm":
                return "video_library";
            case "pdf":
                return "picture_as_pdf";
            case "zip":
            case "tar":
            case "gz":
            case "bz2":
            case "xz":
            case "rar":
            case "7z":
                return "archive";
            case "txt":
            case "md":
            case "json":
            case "xml":
            case "yaml":
            case "yml":
            case "conf":
            case "ini":
                return "description";
            case "sh":
            case "py":
            case "js":
            case "ts":
            case "rs":
            case "go":
            case "c":
            case "cpp":
            case "h":
            case "java":
            case "html":
            case "css":
                return "terminal";
            case "desktop":
                return "bookmark";
            default:
                return "insert_drive_file";
        }
    }

    function getIconColor(fileName, isDir) {
        if (isDir) return root.folderColor || Theme.primary;
        
        const ext = fileName.split('.').pop().toLowerCase();
        switch (ext) {
            case "jpg":
            case "jpeg":
            case "png":
            case "gif":
            case "webp":
            case "svg":
            case "bmp":
                return "#00BFA5"; // Teal
            case "mp3":
            case "wav":
            case "ogg":
            case "flac":
            case "m4a":
            case "mp4":
            case "mkv":
            case "avi":
            case "mov":
            case "webm":
                return "#7C4DFF"; // Indigo
            case "pdf":
                return "#FF1744"; // Red
            case "zip":
            case "tar":
            case "gz":
            case "bz2":
            case "xz":
            case "rar":
            case "7z":
                return "#FF9100"; // Amber
            case "txt":
            case "md":
            case "json":
            case "xml":
            case "yaml":
            case "yml":
            case "conf":
            case "ini":
                return "#2979FF"; // Blue
            case "sh":
            case "py":
            case "js":
            case "ts":
            case "rs":
            case "go":
            case "c":
            case "cpp":
            case "h":
            case "java":
            case "html":
            case "css":
                return "#FF5252"; // Coral Red
            default:
                return Theme.surfaceText;
        }
    }

    // Outer frosted glass background
    StyledRect {
        anchors.fill: parent
        anchors.margins: 15
        radius: Theme.cornerRadius
        clip: true
        color: root.followSystemBackgroundOpacity
            ? Theme.readableSurface
            : Theme.withAlpha(Theme.surfaceContainer, root.backgroundOpacity)
        border.color: root.editMode
            ? Theme.primary
            : (root.followSystemBorderOpacity ? root._dmsMenuBorder : Theme.withAlpha(Theme.outline, root.borderOpacity))
        border.width: root.editMode
            ? 2
            : (root.followSystemBorderOpacity ? root._dmsMenuBorderWidth : (root.borderOpacity > 0 ? 1 : 0))

        Item {
            anchors.fill: parent
            anchors.margins: Theme.spacingM

            // Sidebar toggle icon
            MouseArea {
                id: sidebarToggleBtn
                anchors.left: parent.left
                anchors.leftMargin: root._sidebarDocked ? folderDropdown.width : 0
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 0
                width: 20; height: 20
                z: 1
                visible: root.showHeader && root.showSidebar && !root.sidebarPinned
                cursorShape: Qt.PointingHandCursor
                onClicked: folderDropdown.visible ? folderDropdown.close() : folderDropdown.open()

                states: [
                    State {
                        name: "topHeader"
                        when: root.headerPosition === "top"
                        AnchorChanges {
                            target: sidebarToggleBtn
                            anchors.top: parent.top
                            anchors.bottom: undefined
                        }
                    }
                ]

                DankIcon {
                    anchors.centerIn: parent
                    name: "menu"
                    size: 16
                    color: Theme.surfaceText
                    opacity: sidebarToggleBtn.containsMouse ? 1.0 : 0.7
                }
            }

            // Home button — navigate to user home directory
            MouseArea {
                id: homeBtn
                anchors.left: root.headerPosition === "top"
                    ? (backBtn.visible ? backBtn.right : (sidebarToggleBtn.visible ? sidebarToggleBtn.right : parent.left))
                    : (sidebarToggleBtn.visible ? sidebarToggleBtn.right : parent.left)
                anchors.leftMargin: root.headerPosition === "top"
? (backBtn.visible ? 8 : (sidebarToggleBtn.visible ? 8 : (root._sidebarDocked ? folderDropdown.width - 15 - Theme.spacingM + 8 + 10 : 8)))
            : (sidebarToggleBtn.visible ? 8 : (root._sidebarDocked ? folderDropdown.width - 15 - Theme.spacingM + 8 + 10 : 8))
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 0
                width: 20; height: 20

                states: [
                    State {
                        name: "topHeader"
                        when: root.headerPosition === "top"
                        AnchorChanges {
                            target: homeBtn
                            anchors.top: parent.top
                            anchors.bottom: undefined
                        }
                    }
                ]
                z: 1
                visible: root.showHeader
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    var homeUrl = Platform.StandardPaths.writableLocation(Platform.StandardPaths.HomeLocation).toString();
                    root.navigateToFolder(homeUrl);
                }

                DankIcon {
                    anchors.centerIn: parent
                    name: "home"
                    size: 18
                    color: homeBtn.containsMouse ? Theme.primary : Theme.surfaceText
                    opacity: homeBtn.containsMouse ? 1.0 : 0.7
                }
            }
 
            // Folder selector — always visible at bottom-left
            MouseArea {
                id: folderSelectorBtn
                visible: root.showHeader
                anchors.left: homeBtn.right
                anchors.leftMargin: 8
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 0

                states: [
                    State {
                        name: "topHeader"
                        when: root.headerPosition === "top"
                        AnchorChanges {
                            target: folderSelectorBtn
                            anchors.top: parent.top
                            anchors.bottom: undefined
                        }
                    }
                ]

                // Edit mode: expand from the home icon rightward up to the
                // right-side control cluster, giving long paths room to edit
                width: root.folderPathEditMode
                    ? Math.max(200, headerControls.x - x - Theme.spacingS)
                    : folderRow.implicitWidth
                height: 20
                z: 1
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onDoubleClicked: root.folderPathEditMode = true

                Row {
                    id: folderRow
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Theme.spacingXS
                    visible: !root.folderPathEditMode
                    DankIcon { name: "folder_open"; size: 16; color: folderSelectorBtn.containsMouse ? Theme.primary : Theme.surfaceText; opacity: folderSelectorBtn.containsMouse ? 1.0 : 0.8; anchors.verticalCenter: parent.verticalCenter }
                    StyledText {
                        text: root.showFullPath ? root.targetFolderUrl.replace("file://", "") : root.folderDisplayName; font.pixelSize: Theme.fontSizeSmall; font.bold: true; color: folderSelectorBtn.containsMouse ? Theme.primary : Theme.surfaceText; opacity: folderSelectorBtn.containsMouse ? 1.0 : 0.8; anchors.verticalCenter: parent.verticalCenter; elide: Text.ElideMiddle
                        // Cap the label so the file status after it isn't pushed to the far right
                        width: Math.min(implicitWidth, Math.max(120, root.width * 0.4))
                    }
                    DankIcon { name: "arrow_drop_down"; size: 12; color: folderSelectorBtn.containsMouse ? Theme.primary : Theme.surfaceText; opacity: folderSelectorBtn.containsMouse ? 1.0 : 0.6; anchors.verticalCenter: parent.verticalCenter }
                }

                TextInput {
                    id: pathEditor
                    anchors.fill: parent
                    anchors.leftMargin: 2
                    visible: root.folderPathEditMode
                    text: root._cleanPath(root.targetFolderUrl)
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceText
                    verticalAlignment: TextInput.AlignVCenter
                    selectByMouse: true
                    activeFocusOnTab: false

                    onTextEdited: pathCompletionDebounce.restart()

                    onVisibleChanged: {
                        if (visible) {
                            forceActiveFocus();
                            selectAll();
                            pathCompletionDebounce.restart();
                        }
                    }

                    Keys.onPressed: function(event) {
                        if (event.key === Qt.Key_Down) {
                            if (_pathCompletions.length > 0 && pathCompletionPopup.visible) {
                                _pathCompletionIndex = Math.min(_pathCompletionIndex + 1, _pathCompletions.length - 1);
                                event.accepted = true;
                            }
                        } else if (event.key === Qt.Key_Up) {
                            if (_pathCompletions.length > 0 && pathCompletionPopup.visible) {
                                _pathCompletionIndex = Math.max(_pathCompletionIndex - 1, 0);
                                event.accepted = true;
                            }
                        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                            if (_pathCompletions.length > 0 && _pathCompletionIndex >= 0 && pathCompletionPopup.visible) {
                                // Navigate directly to the selected completion
                                var navPath = _pathCompletions[_pathCompletionIndex].fullPath;
                                pathCompletionPopup.close();
                                _pathCompletions = [];
                                root.navigateToFolder(navPath);
                                root.folderPathEditMode = false;
                                event.accepted = true;
                            }
                        } else if (event.key === Qt.Key_Tab) {
                            if (_pathCompletions.length > 0 && pathCompletionPopup.visible) {
                                // Navigate directly to the selected (or first) completion
                                var tabIdx = _pathCompletionIndex >= 0 ? _pathCompletionIndex : 0;
                                var tabPath = _pathCompletions[tabIdx].fullPath;
                                pathCompletionPopup.close();
                                _pathCompletions = [];
                                root.navigateToFolder(tabPath);
                                root.folderPathEditMode = false;
                                event.accepted = true;
                            }
                        } else if (event.key === Qt.Key_Escape) {
                            if (pathCompletionPopup.visible) {
                                pathCompletionPopup.close();
                                _pathCompletions = [];
                                event.accepted = true;
                            } else {
                                root.folderPathEditMode = false;
                                event.accepted = true;
                            }
                        }
                    }

                    onAccepted: {
                        pathCompletionPopup.close();
                        var path = text.trim();
                        if (path.length > 0) root.navigateToFolder(path);
                        root.folderPathEditMode = false;
                    }

                    onActiveFocusChanged: {
                        if (!activeFocus) {
                            pathCompletionPopup.close();
                            _pathCompletions = [];
                        }
                    }

                    Rectangle {
                        anchors.fill: parent
                        color: "transparent"
                        border.color: Theme.primary
                        border.width: 1
                        radius: 4
                        z: -1
                    }
                }
            }

            // Premium Header (left content: file status)
            Item {
                id: headerContainer
                anchors.left: folderSelectorBtn.right
                anchors.leftMargin: 0
                anchors.right: settingsBox.left
                height: 24
                anchors.top: parent.top
                visible: root.showHeader

                states: [
                    State {
                        name: "bottom"
                        when: root.headerPosition === "bottom"
                        AnchorChanges {
                            target: headerContainer
                            anchors.top: undefined
                            anchors.bottom: parent.bottom
                        }
                    }
                ]

                // Left: File Status only (folder selector moved to bottom-left)
                Row {
                    anchors.left: parent.left
                    anchors.leftMargin: 4
                    height: parent.height
                    spacing: Theme.spacingS

                    // File Status
                    // Hidden while the path editor is expanded — the editor
                    // pushes this row right, overlapping the corner icons.
                    MouseArea {
                        id: fileStatusBtn
                        height: parent.height; width: fileStatusRow.implicitWidth
                        hoverEnabled: true; cursorShape: Qt.PointingHandCursor; visible: folderModel.count > 0 && !root.folderPathEditMode
                        onClicked: mouse => {
                            if (quickMenu.opened) { quickMenu.hide(); return; }
                            if (root.selectedFilePaths.length === 0) return;
                            const globalPos = mapToItem(root, mouse.x, mouse.y);
                            if (root.selectedFilePaths.length === 1) {
                                const path = root.selectedFilePaths[0];
                                quickMenu.currentPath = path;
                                quickMenu.currentName = path.split('/').pop();
                                const me = root._modelEntryByPath(path);
                                if (me) quickMenu.currentIsDir = me.item.fileIsDir;
                            }
                            root._openOverlayMenu(quickMenu, globalPos.x, globalPos.y);
                        }
                        Row {
                            id: fileStatusRow; anchors.verticalCenter: parent.verticalCenter; spacing: 4
                            StyledText {
                                text: {
                                    let c = folderModel.count, s = root.selectedFilePaths.length;
                                    let str = "(" + c + ")";
                                    if (s > 0) str += " [" + s + " " + i18n("selected") + "]";
                                    return str;
                                }
                                font.pixelSize: Theme.fontSizeSmall
                                color: fileStatusBtn.containsMouse ? Theme.primary : Theme.surfaceVariantText
                                opacity: fileStatusBtn.containsMouse ? 1.0 : 0.6
                                anchors.verticalCenter: parent.verticalCenter
                            }
                            StyledText { text: root.selectedFileInfo; font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; opacity: 0.7; anchors.verticalCenter: parent.verticalCenter; visible: root.selectedFileInfo !== ""; elide: Text.ElideRight }
                        }
                    }
                }
            }

            // Back button (top-left, visible when in subfolder)
            MouseArea {
                id: backBtn
                anchors.left: sidebarToggleBtn.visible ? sidebarToggleBtn.right : parent.left
                anchors.leftMargin: sidebarToggleBtn.visible ? 8 : (root._sidebarDocked ? folderDropdown.width - 15 - Theme.spacingM + 8 + 10 : 8)
                anchors.top: parent.top
                width: 20
                height: 24
                visible: root.folderHistory.length > 0
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.goBackFolder()
                z: 5

                DankIcon {
                    anchors.centerIn: parent
                    name: "arrow_back"
                    size: 16
                    color: backBtn.containsMouse ? Theme.primary : Theme.surfaceText
                    opacity: backBtn.containsMouse ? 1.0 : 0.7
                }
            }

            // Right-side controls (hidden when showHeader is off)
            Item {
                id: headerControls
                anchors.right: settingsBox.left
                anchors.rightMargin: Theme.spacingS
                anchors.top: parent.top
                width: Math.max(childrenRect.width, 60)
                height: 24
                visible: root.showHeader
                z: 10

                states: [
                    State {
                        name: "bottom"
                        when: root.headerPosition === "bottom"
                        AnchorChanges {
                            target: headerControls
                            anchors.top: undefined
                            anchors.bottom: parent.bottom
                        }
                    }
                ]

                Row {
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Theme.spacingS

                    // Back to Top Button
                    MouseArea {
                        id: backToTopBtn
                        width: visible ? 20 : 0
                        height: 20
                        visible: root.isScrolledDown
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.scrollToTop()

                        Behavior on width { NumberAnimation { duration: 150; easing.type: Easing.OutQuad } }

                        DankIcon {
                            anchors.centerIn: parent
                            name: "arrow_upward"
                            size: 16
                            color: backToTopBtn.containsMouse ? Theme.primary : Theme.surfaceText
                            opacity: backToTopBtn.containsMouse ? 1.0 : 0.7
                        }
                    }

                    // Premium Dynamic Expanding Search Input
                    Rectangle {
                        id: headerSearchContainer
                        
                        // Explicitly expanded state matching App Launcher design
                        property bool expanded: false
                        
                        width: expanded ? 120 : 20
                        height: 20
                        radius: 10
                        color: expanded 
                            ? Theme.withAlpha(Theme.surfaceText, headerSearchField.activeFocus ? 0.12 : 0.08) 
                            : "transparent"
                        border.color: expanded 
                            ? (headerSearchField.activeFocus ? Theme.primary : Theme.withAlpha(Theme.surfaceText, 0.3)) 
                            : "transparent"
                        border.width: expanded ? 1 : 0
                        
                        anchors.verticalCenter: parent.verticalCenter
                        clip: true

                        Behavior on width { NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                        Behavior on color { ColorAnimation { duration: 150 } }
                        Behavior on border.color { ColorAnimation { duration: 150 } }

                        // Clicking on the container focuses the text input (which triggers expansion)
                        MouseArea {
                            anchors.fill: parent
                            visible: !headerSearchContainer.expanded
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                headerSearchContainer.expanded = true;
                                headerSearchField.forceActiveFocus();
                            }
                        }

                        DankIcon {
                            id: headerSearchIcon
                            anchors.verticalCenter: parent.verticalCenter
                            anchors.left: parent.left
                            anchors.leftMargin: headerSearchContainer.expanded ? 4 : (headerSearchContainer.width - size) / 2
                            name: "search"
                            size: 14
                            color: Theme.surfaceText
                            opacity: headerSearchField.activeFocus ? 1.0 : (headerSearchContainer.expanded ? 0.6 : 0.7)
                            Behavior on opacity { NumberAnimation { duration: 150 } }
                        }

                        TextInput {
                            id: headerSearchField
                            anchors.left: headerSearchIcon.right
                    anchors.leftMargin: 8
                            anchors.right: headerClearBtn.visible ? headerClearBtn.left : parent.right
                            anchors.rightMargin: 4
                            anchors.verticalCenter: parent.verticalCenter
                            font.pixelSize: Theme.fontSizeSmall - 1
                            color: Theme.surfaceText
                            selectByMouse: true
                            visible: headerSearchContainer.expanded
                            opacity: headerSearchContainer.expanded ? 1.0 : 0.0
                            Behavior on opacity { NumberAnimation { duration: 150 } }

                            // Placeholder Text
                            Text {
                                text: i18n("Search...")
                                font.pixelSize: Theme.fontSizeSmall - 1
                                color: Theme.surfaceText
                                opacity: 0.35
                                visible: headerSearchField.text === "" && !headerSearchField.activeFocus
                            }

                            onTextChanged: root.searchPattern = text.trim()

                            // Escape collapses search and restores focus to main handler
                            Keys.onPressed: event => {
                                if (event.key === Qt.Key_Escape) {
                                    headerSearchField.text = "";
                                    root.searchPattern = "";
                                    headerSearchContainer.expanded = false;
                                    keyHandler.forceActiveFocus();
                                    event.accepted = true;
                                }
                            }
                        }

                        // Clear and Collapse button
                        MouseArea {
                            id: headerClearBtn
                            width: 12
                            height: 12
                            anchors.right: parent.right
                            anchors.rightMargin: 4
                            anchors.verticalCenter: parent.verticalCenter
                            visible: headerSearchContainer.expanded
                            cursorShape: Qt.PointingHandCursor
                            hoverEnabled: true
                            
                            DankIcon {
                                anchors.centerIn: parent
                                name: "close"
                                size: 10
                                color: Theme.surfaceText
                                opacity: headerClearBtn.containsMouse ? 0.9 : 0.5
                            }

                            onClicked: {
                                headerSearchField.text = "";
                                root.searchPattern = "";
                                headerSearchField.focus = false;
                                headerSearchContainer.expanded = false;
                            }
                        }
                    }

                    // Open terminal in current directory
                    MouseArea {
                        id: terminalBtn
                        width: 20
                        height: 20
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            var dir = String(root.targetFolderUrl);
                            if (dir.startsWith("file://"))
                                dir = dir.substring(7);
                            if (dir.startsWith("localhost/"))
                                dir = dir.substring(9);
                            Quickshell.execDetached(["xdg-terminal-exec", "--dir=" + dir]);
                        }

                        DankIcon {
                            anchors.centerIn: parent
                            name: "terminal"
                            size: 16
                            color: terminalBtn.containsMouse ? Theme.primary : Theme.surfaceText
                            opacity: terminalBtn.containsMouse ? 1.0 : 0.7
                        }
                    }

                    // View Mode Switcher
                    MouseArea {
                        id: viewModeBtn
                        width: 20
                        height: 20
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: viewModeDropdown.visible ? viewModeDropdown.close() : viewModeDropdown.open()

                        DankIcon {
                            anchors.centerIn: parent
                            name: root.viewMode === "grid" ? "grid_view"
                                : root.viewMode === "grid_vertical" ? "view_column"
                                : root.viewMode === "list" ? "view_list"
                                : "view_module"
                            size: 16
                            color: viewModeBtn.containsMouse ? Theme.primary : Theme.surfaceText
                            opacity: viewModeBtn.containsMouse ? 1.0 : 0.7
                        }
                    }

                    // View Mode Dropdown
                    Popup {
                        id: viewModeDropdown
                        parent: viewModeBtn
                        width: 155
                        height: viewModeColumn.implicitHeight + Theme.spacingS * 2
                        padding: 0
        modal: false
        dim: false
                        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
                        x: viewModeBtn.width - viewModeDropdown.width
                        y: root.headerPosition === "bottom" ? -height - 4 : viewModeBtn.height + 4

                        background: Rectangle { color: "transparent" }

        contentItem: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.15)
            border.width: 1
            clip: true
            focus: true
            Keys.onEscapePressed: { if (root._sidebarDocked) folderDropdown.close(); }

                            Column {
                                id: viewModeColumn
                                anchors.fill: parent
                                anchors.margins: Theme.spacingS
                                spacing: 2

                                Repeater {
                                    model: root._viewModeOptions

                                    delegate: Rectangle {
                                        width: parent.width
                                        height: 28
                                        radius: Theme.cornerRadius - 2
                                        color: vmArea.containsMouse ? Theme.withAlpha(Theme.primary, 0.15) : "transparent"

                                        Row {
                                            anchors.left: parent.left
                                            anchors.leftMargin: Theme.spacingS
                                            anchors.right: parent.right
                                            anchors.rightMargin: Theme.spacingS
                                            anchors.verticalCenter: parent.verticalCenter
                                            spacing: Theme.spacingS

                                            DankIcon {
                                                name: modelData.icon
                                                size: 14
                                                color: root.viewMode === modelData.value ? Theme.primary : Theme.surfaceText
                                                anchors.verticalCenter: parent.verticalCenter
                                            }

                                            StyledText {
                                                text: modelData.label
                                                font.pixelSize: Theme.fontSizeSmall
                                                font.bold: root.viewMode === modelData.value
                                                color: root.viewMode === modelData.value ? Theme.primary : Theme.surfaceText
                                                anchors.verticalCenter: parent.verticalCenter
                                            }
                                        }

                                        MouseArea {
                                            id: vmArea
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: {
                                                viewModeDropdown.close();
                                                if (pluginService) {
                                                    pluginService.savePluginData(pluginId, "viewMode", modelData.value);
                                                }
                                            }
                                        }
                                    }
                }
            }
        }
    }

                    // Create Button (New Folder / New File)
                    MouseArea {
                        id: createBtn
                        width: 20
                        height: 20
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: mouse => {
                            if (createDropdown.opened) { createDropdown.hide(); return; }
                            quickMenu.hide();
                            trashActionPopup.hide();
                            blankContextMenu.hide();
                            const gp = mapToItem(root, mouse.x, mouse.y);
                            root._openOverlayMenu(createDropdown, gp.x, gp.y);
                        }

                        DankIcon {
                            anchors.centerIn: parent
                            name: "add"
                            size: 16
                            color: createBtn.containsMouse ? Theme.primary : Theme.surfaceText
                            opacity: createBtn.containsMouse ? 1.0 : 0.7
                        }
                    }

                    // Filter Button
                    MouseArea {
                        id: filterBtn
                        width: 20
                        height: 20
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: filterDropdown.open()

                        DankIcon {
                            anchors.centerIn: parent
                            name: "filter_list"
                            size: 16
                            color: (root.filterType !== "all" || root.filterTime !== "all") ? Theme.primary : (filterBtn.containsMouse ? Theme.primary : Theme.surfaceText)
                            opacity: (root.filterType !== "all" || root.filterTime !== "all" || filterBtn.containsMouse) ? 1.0 : 0.7
                        }
                    }

                    // Sort By Button
                    MouseArea {
                        id: sortByBtn
                        width: 20
                        height: 20
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: sortByDropdown.open()
 
                        DankIcon {
                            anchors.centerIn: parent
                            name: {
                                switch (root.sortBy) {
                                    case "time": return "schedule";
                                    case "size": return "bar_chart";
                                    case "type": return "category";
                                    default: return "sort_by_alpha";
                                }
                            }
                            size: 16
                            color: sortByBtn.containsMouse ? Theme.primary : Theme.surfaceText
                            opacity: sortByBtn.containsMouse ? 1.0 : 0.7
                        }
                    }
 
                }
            }

            // Settings button (always visible at bottom-right)
            Item {
                id: settingsBox
                anchors.right: parent.right; anchors.rightMargin: 4
                anchors.bottom: parent.bottom
                width: 20
                height: 24
                z: 10
                opacity: root.showHeader ? 1.0 : (settingsBtn.containsMouse ? 1.0 : 0.05)
                Behavior on opacity { NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }

                MouseArea {
                    id: settingsBtn
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: settingsDropdown.visible ? settingsDropdown.close() : settingsDropdown.open()

                    DankIcon {
                        anchors.centerIn: parent
                        name: "settings"
                        size: 16
                        color: settingsBtn.containsMouse ? Theme.primary : Theme.surfaceText
                        opacity: settingsBtn.containsMouse ? 1.0 : 0.7
                    }
                }

                // Settings Popup
                Popup {
                    id: settingsDropdown
                    parent: settingsBtn
                    width: 240
                    padding: 0
                    modal: true
                    dim: false
                    closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
                    x: settingsBtn.width - settingsDropdown.width
                    y: -height - 4

                    // The panel opens *upwards* from the gear button. The widget
                    // window is a layer-shell surface, so Qt draws this popup
                    // inside it: whatever sticks out above the window top is
                    // clipped (that is what cut the panel's rounded corners once
                    // the list grew taller). Cap the height to the free space
                    // above the button; longer lists scroll (settingsFlick).
                    function spaceAboveButton() {
                        return Math.min(640, Math.max(200, settingsBtn.mapToGlobal(0, 0).y - 12));
                    }
                    // mapToGlobal() is a method, so this binding cannot track the
                    // button moving — refresh it when the panel opens, when the
                    // layout is final.
                    property real panelMaxHeight: spaceAboveButton()
                    onAboutToShow: panelMaxHeight = spaceAboveButton()
                    height: Math.min(panelMaxHeight, settingsColumn.implicitHeight + Theme.spacingM * 2)

                    background: Rectangle { color: "transparent" }

                    contentItem: Rectangle {
                color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
                        radius: Theme.cornerRadius
                        border.color: Theme.withAlpha(Theme.outline, 0.15)
                        border.width: 1

                        // Scrollable settings list — the panel height is capped,
                        // so anything beyond it (e.g. the language list opened)
                        // stays reachable with the wheel. No scrollbar: its track
                        // read as an unwanted line on the panel's right edge.
                        Flickable {
                            id: settingsFlick
                            anchors.fill: parent
                            anchors.margins: Theme.spacingM
                            contentWidth: width
                            contentHeight: settingsColumn.implicitHeight
                            clip: true
                            boundsBehavior: Flickable.StopAtBounds
                            interactive: contentHeight > height

                            // One wheel notch scrolls a fixed distance — the native
                            // step is small and device dependent.
                            readonly property real wheelStep: 60

                            WheelHandler {
                                orientation: Qt.Vertical
                                acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                                onWheel: ev => {
                                    // 120 == one wheel detent; touchpads report pixels.
                                    let notches = ev.angleDelta.y !== 0
                                        ? ev.angleDelta.y / 120.0
                                        : ev.pixelDelta.y / 40.0;
                                    ev.accepted = true;
                                    if (notches === 0)
                                        return;
                                    let max = Math.max(0, settingsFlick.contentHeight - settingsFlick.height);
                                    settingsFlick.contentY = Math.max(0, Math.min(max, settingsFlick.contentY - notches * settingsFlick.wheelStep));
                                }
                            }

                        Column {
                            id: settingsColumn
                            width: settingsFlick.width
                            spacing: Theme.spacingS

                            // Top row: Desktop Widgets shortcut (left) + centered title
                            Item {
                                width: parent.width
                                height: 16

                                Item {
                                    width: 16
                                    height: 16
                                    anchors.left: parent.left
                                    anchors.verticalCenter: parent.verticalCenter

                                    MouseArea {
                                        id: dwPopupShortcut
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            settingsDropdown.close();
                                            PopoutService.openSettingsWithTab("desktop_widgets");
                                        }

                                        DankIcon {
                                            anchors.centerIn: parent
                                            name: "widgets"
                                            size: 13
                                            color: dwPopupShortcut.containsMouse ? Theme.primary : Theme.surfaceText
                                            opacity: dwPopupShortcut.containsMouse ? 1.0 : 0.7
                                        }
                                    }
                                }

                                StyledText {
                                    text: i18n("Settings")
                                    font.pixelSize: Theme.fontSizeSmall
                                    font.bold: true
                                    color: Theme.surfaceText
                                    anchors.centerIn: parent
                                }
                            }

                            // Header: show toggle + position buttons (single row)
                            Row { width: parent.width; height: 24; spacing: Theme.spacingS
                                StyledText { text: i18n("Header"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; width: 50; anchors.verticalCenter: parent.verticalCenter }
                                Item { width: 40; height: parent.height; anchors.verticalCenter: parent.verticalCenter
                                    DankIcon {
                                        anchors.centerIn: parent; name: root.showHeader ? "toggle_on" : "toggle_off"; size: 24
                                        color: root.showHeader ? Theme.primary : Theme.surfaceVariantText
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: { root.showHeader = !root.showHeader; if (pluginService) pluginService.savePluginData(pluginId, "showHeader", root.showHeader); settingsDropdown.close() } } }
                                }
                                Row { spacing: Theme.spacingXS; anchors.verticalCenter: parent.verticalCenter
                                    Repeater {
                                        model: root._headerPositionOptions
                                        delegate: Rectangle {
                                            width: 50; height: 22; radius: 4
                                            color: (root.headerPosition === modelData.val) ? Theme.primary : (hpArea.containsMouse ? Theme.withAlpha(Theme.surfaceText, 0.1) : "transparent")
                                            border.color: (root.headerPosition === modelData.val) ? Theme.primary : Theme.withAlpha(Theme.outline, 0.2)
                                            border.width: 1
                                            StyledText { anchors.centerIn: parent; text: modelData.label; font.pixelSize: Theme.fontSizeSmall - 1; color: (root.headerPosition === modelData.val) ? Theme.onPrimary : Theme.surfaceText }
                                            MouseArea { id: hpArea; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor
                                                onClicked: { if (pluginService) pluginService.savePluginData(pluginId, "headerPosition", modelData.val); settingsDropdown.close() } } } }
                                }
                            }

                            // SideBar show/hide toggle
                            Row { width: parent.width; height: 24; spacing: Theme.spacingS
                                StyledText { text: i18n("SideBar"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; width: 85; anchors.verticalCenter: parent.verticalCenter }
                                Item { width: 40; height: parent.height; anchors.verticalCenter: parent.verticalCenter
                                    DankIcon {
                                        anchors.centerIn: parent; name: root.showSidebar ? "toggle_on" : "toggle_off"; size: 24
                                        color: root.showSidebar ? Theme.primary : Theme.surfaceVariantText
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: { if (pluginService) pluginService.savePluginData(pluginId, "showSidebar", !root.showSidebar) } } }
                                }
                            }

                            // System Icon Theme toggle
                            Row { width: parent.width; height: 24; spacing: Theme.spacingS
                                StyledText { text: i18n("System Icons"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; width: 85; anchors.verticalCenter: parent.verticalCenter }
                                Item { width: 40; height: parent.height; anchors.verticalCenter: parent.verticalCenter
                                    DankIcon {
                                        anchors.centerIn: parent; name: root.useSystemIconTheme ? "toggle_on" : "toggle_off"; size: 24
                                        color: root.useSystemIconTheme ? Theme.primary : Theme.surfaceVariantText
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: { if (pluginService) pluginService.savePluginData(pluginId, "useSystemIconTheme", !root.useSystemIconTheme) } } }
                                }
                            }

                            // Background Opacity
                            Column { width: parent.width; spacing: 2
                                Item { width: parent.width; height: 20
                                    StyledText { text: i18n("Bg Opacity"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter }
                                    Rectangle {
                                        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                                        width: bgSysTxt.implicitWidth + 12; height: 18; radius: Theme.cornerRadiusS
                                        color: root.followSystemBackgroundOpacity ? Theme.withAlpha(Theme.primary, 0.18) : "transparent"
                                        border.width: 1
                                        border.color: root.followSystemBackgroundOpacity ? Theme.primary : Theme.withAlpha(Theme.outline, 0.35)
                                        StyledText { id: bgSysTxt; anchors.centerIn: parent; text: i18n("System"); font.pixelSize: Theme.fontSizeSmall - 2; font.weight: root.followSystemBackgroundOpacity ? Font.Medium : Font.Normal; color: root.followSystemBackgroundOpacity ? Theme.primary : Theme.surfaceVariantText }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: { if (pluginService) pluginService.savePluginData(pluginId, "followSystemBackgroundOpacity", !root.followSystemBackgroundOpacity) } }
                                    }
                                }
                                Row { width: parent.width; height: 22; spacing: Theme.spacingS; opacity: root.followSystemBackgroundOpacity ? 0.45 : 1.0
                                    Item { width: parent.width - 42 - Theme.spacingS; height: parent.height; anchors.verticalCenter: parent.verticalCenter
                                        Slider {
                                            id: bgSlider; enabled: !root.followSystemBackgroundOpacity; anchors.verticalCenter: parent.verticalCenter; width: parent.width
                                            from: 0; to: 100; value: pluginData.backgroundOpacity ?? 0
                                            onMoved: { if (pluginService) pluginService.savePluginData(pluginId, "backgroundOpacity", Math.round(value)) }
                                        }
                                    }
                                    StyledText { text: root.followSystemBackgroundOpacity ? i18n("System") : Math.round(bgSlider.value) + "%"; font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceText; width: 42; horizontalAlignment: Text.AlignRight; elide: Text.ElideRight; anchors.verticalCenter: parent.verticalCenter }
                                }
                            }

                            // Border Opacity
                            Column { width: parent.width; spacing: 2
                                Item { width: parent.width; height: 20
                                    StyledText { text: i18n("Border Opacity"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter }
                                    Rectangle {
                                        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                                        width: borderSysTxt.implicitWidth + 12; height: 18; radius: Theme.cornerRadiusS
                                        color: root.followSystemBorderOpacity ? Theme.withAlpha(Theme.primary, 0.18) : "transparent"
                                        border.width: 1
                                        border.color: root.followSystemBorderOpacity ? Theme.primary : Theme.withAlpha(Theme.outline, 0.35)
                                        StyledText { id: borderSysTxt; anchors.centerIn: parent; text: i18n("System"); font.pixelSize: Theme.fontSizeSmall - 2; font.weight: root.followSystemBorderOpacity ? Font.Medium : Font.Normal; color: root.followSystemBorderOpacity ? Theme.primary : Theme.surfaceVariantText }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: { if (pluginService) pluginService.savePluginData(pluginId, "followSystemBorderOpacity", !root.followSystemBorderOpacity) } }
                                    }
                                }
                                Row { width: parent.width; height: 22; spacing: Theme.spacingS; opacity: root.followSystemBorderOpacity ? 0.45 : 1.0
                                    Item { width: parent.width - 42 - Theme.spacingS; height: parent.height; anchors.verticalCenter: parent.verticalCenter
                                        Slider {
                                            id: borderSlider; enabled: !root.followSystemBorderOpacity; anchors.verticalCenter: parent.verticalCenter; width: parent.width
                                            from: 0; to: 100; value: pluginData.borderOpacity ?? 100
                                            onMoved: { if (pluginService) pluginService.savePluginData(pluginId, "borderOpacity", Math.round(value)) }
                                        }
                                    }
                                    StyledText { text: root.followSystemBorderOpacity ? i18n("System") : Math.round(borderSlider.value) + "%"; font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceText; width: 42; horizontalAlignment: Text.AlignRight; elide: Text.ElideRight; anchors.verticalCenter: parent.verticalCenter }
                                }
                            }

                            // SideBar Opacity
                            Column { width: parent.width; spacing: 2
                                Item { width: parent.width; height: 20
                                    StyledText { text: i18n("SideBar Opacity"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText; anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter }
                                    Rectangle {
                                        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                                        width: sbSysTxt.implicitWidth + 12; height: 18; radius: Theme.cornerRadiusS
                                        color: root.followSystemSidebarOpacity ? Theme.withAlpha(Theme.primary, 0.18) : "transparent"
                                        border.width: 1
                                        border.color: root.followSystemSidebarOpacity ? Theme.primary : Theme.withAlpha(Theme.outline, 0.35)
                                        StyledText { id: sbSysTxt; anchors.centerIn: parent; text: i18n("System"); font.pixelSize: Theme.fontSizeSmall - 2; font.weight: root.followSystemSidebarOpacity ? Font.Medium : Font.Normal; color: root.followSystemSidebarOpacity ? Theme.primary : Theme.surfaceVariantText }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: { if (pluginService) pluginService.savePluginData(pluginId, "followSystemSidebarOpacity", !root.followSystemSidebarOpacity) } }
                                    }
                                }
                                Row { width: parent.width; height: 22; spacing: Theme.spacingS; opacity: root.followSystemSidebarOpacity ? 0.45 : 1.0
                                    Item { width: parent.width - 42 - Theme.spacingS; height: parent.height; anchors.verticalCenter: parent.verticalCenter
                                        Slider {
                                            id: sbSlider; enabled: !root.followSystemSidebarOpacity; anchors.verticalCenter: parent.verticalCenter; width: parent.width
                                            from: 0; to: 100; value: pluginData.folderDropdownOpacity ?? 95
                                            onMoved: { if (pluginService) pluginService.savePluginData(pluginId, "folderDropdownOpacity", Math.round(value)) }
                                        }
                                    }
                                    StyledText { text: root.followSystemSidebarOpacity ? i18n("System") : Math.round(sbSlider.value) + "%"; font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceText; width: 42; horizontalAlignment: Text.AlignRight; elide: Text.ElideRight; anchors.verticalCenter: parent.verticalCenter }
                                }
                            }

                            // Empty indicator color
                            Column { width: parent.width; spacing: 6
                                StyledText { text: i18n("Empty Color"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText }
                                Row { spacing: 5
                                    Repeater {
                                        model: ["", "#FF1744", "#00E676", "#FFEA00", "#448AFF", "#D500F9", "#00BFA5", "#FF9100", "#E91E63", "#00BCD4"]
                                        delegate: Rectangle {
                                            width: 14; height: 14; radius: modelData === "" ? 7 : 2
                                            color: modelData === "" ? Theme.primary : modelData
                                            border.width: root.emptyColor === modelData ? 2 : 1
                                            border.color: root.emptyColor === modelData ? Theme.surfaceText : Theme.withAlpha(Theme.outline, 0.3)
                                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: { root.emptyColor = modelData; if (pluginService) pluginService.savePluginData(pluginId, "emptyColor", modelData) } }
                                        }
                                    }
                                    // Custom color picker
                                    Rectangle {
                                        width: 18; height: 18; radius: 4
                                        color: "white"
                                        border.width: 1
                                        border.color: Theme.withAlpha(Theme.outline, 0.3)
                                        StyledText { anchors.centerIn: parent; text: "+"; font.pixelSize: 16; color: "red"; font.bold: true }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: gearEmptyColorDialog.open() }
                                    }
                                    ColorDialog {
                                        id: gearEmptyColorDialog
                                        title: i18n("Empty Color")
                                        selectedColor: root.emptyColor !== "" ? root.emptyColor : Theme.primary
                                        onAccepted: { root.emptyColor = selectedColor.toString(); if (pluginService) pluginService.savePluginData(pluginId, "emptyColor", selectedColor.toString()) }
                                    }
                                }
                            }

                            // Folder icon color
                            Column { width: parent.width; spacing: 6
                                StyledText { text: i18n("Folder Color"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText }
                                Row { spacing: 5
                                    Repeater {
                                        model: ["", "#FF1744", "#00E676", "#FFEA00", "#448AFF", "#D500F9", "#00BFA5", "#FF9100", "#E91E63", "#00BCD4"]
                                        delegate: Rectangle {
                                            width: 14; height: 14; radius: modelData === "" ? 7 : 2
                                            color: modelData || Theme.primary
                                            border.width: root.folderColor === modelData ? 2 : 1
                                            border.color: root.folderColor === modelData ? Theme.surfaceText : Theme.withAlpha(Theme.outline, 0.3)
                                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: { root.folderColor = modelData; if (pluginService) pluginService.savePluginData(pluginId, "folderColor", modelData) } }
                                        }
                                    }
                                    // Custom color picker
                                    Rectangle {
                                        width: 18; height: 18; radius: 4
                                        color: "white"
                                        border.width: 1
                                        border.color: Theme.withAlpha(Theme.outline, 0.3)
                                        StyledText { anchors.centerIn: parent; text: "+"; font.pixelSize: 16; color: "red"; font.bold: true }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: gearFolderColorDialog.open() }
                                    }
                                    ColorDialog {
                                        id: gearFolderColorDialog
                                        title: i18n("Folder Color")
                                        selectedColor: root.folderColor !== "" ? root.folderColor : Theme.primary
                                        onAccepted: { root.folderColor = selectedColor.toString(); if (pluginService) pluginService.savePluginData(pluginId, "folderColor", selectedColor.toString()) }
                                    }
                                }
                            }

                            // Folder / file name (label) color
                            Column { width: parent.width; spacing: 6
                                StyledText { text: i18n("File Name Color"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText }
                                Row { spacing: 5
                                    Repeater {
                                        model: ["", "#FF1744", "#00E676", "#FFEA00", "#448AFF", "#D500F9", "#00BFA5", "#FF9100", "#E91E63", "#00BCD4"]
                                        delegate: Rectangle {
                                            width: 14; height: 14; radius: modelData === "" ? 7 : 2
                                            color: modelData === "" ? Theme.surfaceText : modelData
                                            border.width: root.nameColor === modelData ? 2 : 1
                                            border.color: root.nameColor === modelData ? Theme.surfaceText : Theme.withAlpha(Theme.outline, 0.3)
                                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: {
                                                    root.nameColor = modelData;
                                                    if (pluginService) pluginService.savePluginData(pluginId, "nameColor", modelData);
                                                } }
                                        }
                                    }
                                    // Custom color picker
                                    Rectangle {
                                        width: 18; height: 18; radius: 4
                                        color: "white"
                                        border.width: 1
                                        border.color: Theme.withAlpha(Theme.outline, 0.3)
                                        StyledText { anchors.centerIn: parent; text: "+"; font.pixelSize: 16; color: "red"; font.bold: true }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: gearNameColorDialog.open() }
                                    }
                                    ColorDialog {
                                        id: gearNameColorDialog
                                        title: i18n("File Name Color")
                                        selectedColor: root.nameColor !== "" ? root.nameColor : Theme.surfaceText
                                        onAccepted: {
                                            root.nameColor = selectedColor.toString();
                                            if (pluginService) pluginService.savePluginData(pluginId, "nameColor", selectedColor.toString());
                                        }
                                    }
                                }
                            }

                            // SideBar background color (stays open for live preview)
                            Column { width: parent.width; spacing: 6
                                StyledText { text: i18n("SideBar Color"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText }
                                Row { spacing: 5
                                    Repeater {
                                        model: ["", "#FF1744", "#00E676", "#FFEA00", "#448AFF", "#D500F9", "#00BFA5", "#FF9100", "#E91E63", "#00BCD4"]
                                        delegate: Rectangle {
                                            width: 14; height: 14; radius: modelData === "" ? 7 : 2
                                            color: modelData === "" ? Theme.surfaceContainer : modelData
                                            border.width: root.sidebarColor === modelData ? 2 : 1
                                            border.color: root.sidebarColor === modelData ? Theme.surfaceText : Theme.withAlpha(Theme.outline, 0.3)
                                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: { root.sidebarColor = modelData; if (pluginService) pluginService.savePluginData(pluginId, "sidebarColor", modelData) } }
                                        }
                                    }
                                    // Custom color picker
                                    Rectangle {
                                        width: 18; height: 18; radius: 4
                                        color: "white"
                                        border.width: 1
                                        border.color: Theme.withAlpha(Theme.outline, 0.3)
                                        StyledText { anchors.centerIn: parent; text: "+"; font.pixelSize: 16; color: "red"; font.bold: true }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: gearSidebarColorDialog.open() }
                                    }
                                    ColorDialog {
                                        id: gearSidebarColorDialog
                                        title: i18n("SideBar Color")
                                        selectedColor: root.sidebarColor !== "" ? root.sidebarColor : Theme.surfaceContainer
                                        onAccepted: { root.sidebarColor = selectedColor.toString(); if (pluginService) pluginService.savePluginData(pluginId, "sidebarColor", selectedColor.toString()) }
                                    }
                                }
                            }

                            // Popup background color (stays open for live preview)
                            Column { width: parent.width; spacing: 6
                                StyledText { text: i18n("Popup Color"); font.pixelSize: Theme.fontSizeSmall - 1; color: Theme.surfaceVariantText }
                                Row { spacing: 5
                                    Repeater {
                                        model: ["", "#455A64", "#5D4037", "#37474F", "#2E3A4D", "#3E2A4D", "#263238", "#1E1E2E", "#14141B", "#000000"]
                                        delegate: Rectangle {
                                            width: 14; height: 14
                                            radius: modelData === "" ? 7 : 2
                                            color: modelData === "" ? Theme.surfaceContainer : modelData
                                            border.width: root.popupColor === modelData ? 2 : 1
                                            border.color: root.popupColor === modelData ? Theme.surfaceText : Theme.withAlpha(Theme.outline, 0.3)
                                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: {
                                                    root.popupColor = modelData;
                                                    if (pluginService) pluginService.savePluginData(pluginId, "popupColor", modelData)
                                                }
                                            }
                                        }
                                    }
                                    // Custom color picker
                                    Rectangle {
                                        width: 18; height: 18; radius: 4
                                        color: "white"
                                        border.width: 1
                                        border.color: Theme.withAlpha(Theme.outline, 0.3)
                                        StyledText { anchors.centerIn: parent; text: "+"; font.pixelSize: 16; color: "red"; font.bold: true }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: gearPopupColorDialog.open() }
                                    }
                                    ColorDialog {
                                        id: gearPopupColorDialog
                                        title: i18n("Popup Color")
                                        selectedColor: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
                                        onAccepted: { root.popupColor = selectedColor.toString(); if (pluginService) pluginService.savePluginData(pluginId, "popupColor", selectedColor.toString()) }
                                    }
                                }
                            }

                            // Idle slideshow (screensaver)
                            Column {
                                width: parent.width
                                spacing: 6

                                Item {
                                    width: parent.width
                                    height: 18
                                    StyledText {
                                        text: i18n("Idle Slideshow")
                                        font.pixelSize: Theme.fontSizeSmall - 1
                                        color: Theme.surfaceVariantText
                                        anchors.left: parent.left
                                        anchors.verticalCenter: parent.verticalCenter
                                    }
                                    Rectangle {
                                        width: 30; height: 16; radius: 8
                                        anchors.right: parent.right
                                        anchors.verticalCenter: parent.verticalCenter
                                        color: root.slideshowEnabled ? Theme.primary : Theme.withAlpha(Theme.outline, 0.35)
                                        Rectangle {
                                            width: 12; height: 12; radius: 6; y: 2
                                            x: root.slideshowEnabled ? 16 : 2
                                            color: root.slideshowEnabled ? Theme.onPrimary : Theme.surfaceText
                                            Behavior on x { NumberAnimation { duration: 120 } }
                                        }
                                        MouseArea {
                                            anchors.fill: parent
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: {
                                                root.slideshowEnabled = !root.slideshowEnabled;
                                                if (pluginService) pluginService.savePluginData(pluginId, "slideshowEnabled", root.slideshowEnabled);
                                            }
                                        }
                                    }
                                }

                                Row {
                                    spacing: 4
                                    StyledText {
                                        text: i18n("Idle Time")
                                        font.pixelSize: Theme.fontSizeSmall - 1
                                        color: Theme.surfaceText
                                        anchors.verticalCenter: parent.verticalCenter
                                    }
                                    Repeater {
                                        model: [0.5, 1, 3, 5, 10, 30]
                                        delegate: Rectangle {
                                            width: 22; height: 16; radius: 3
                                            color: root.slideshowIdleMinutes === modelData ? Theme.primary : "transparent"
                                            border.width: 1
                                            border.color: root.slideshowIdleMinutes === modelData ? Theme.primary : Theme.withAlpha(Theme.outline, 0.3)
                                            StyledText {
                                                anchors.centerIn: parent
                                                text: modelData < 1 ? "30s" : modelData + "m"
                                                font.pixelSize: Theme.fontSizeSmall - 3
                                                color: root.slideshowIdleMinutes === modelData ? Theme.onPrimary : Theme.surfaceText
                                            }
                                            MouseArea {
                                                anchors.fill: parent
                                                cursorShape: Qt.PointingHandCursor
                                                onClicked: {
                                                    root.slideshowIdleMinutes = modelData;
                                                    if (pluginService) pluginService.savePluginData(pluginId, "slideshowIdleMinutes", modelData);
                                                }
                                            }
                                        }
                                    }
                                }

                                Rectangle {
                                    width: parent.width; height: 24; radius: 4
                                    color: folderPickArea.containsMouse ? Theme.withAlpha(Theme.primary, 0.1) : Theme.withAlpha(Theme.outline, 0.08)
                                    border.width: 1
                                    border.color: Theme.withAlpha(Theme.outline, 0.25)
                                    Row {
                                        anchors.fill: parent
                                        anchors.leftMargin: 6
                                        anchors.rightMargin: 6
                                        spacing: 4
                                        DankIcon {
                                            name: "folder"; size: 13
                                            color: Theme.surfaceVariantText
                                            anchors.verticalCenter: parent.verticalCenter
                                        }
                                        StyledText {
                                            width: parent.width - 20
                                            anchors.verticalCenter: parent.verticalCenter
                                            text: root.slideshowPath !== "" ? root.slideshowPath : i18n("Choose Folder")
                                            font.pixelSize: Theme.fontSizeSmall - 2
                                            color: root.slideshowPath !== "" ? Theme.surfaceText : Theme.surfaceVariantText
                                            elide: Text.ElideMiddle
                                        }
                                    }
                                    MouseArea {
                                        id: folderPickArea
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: slideshowFolderDialog.open()
                                    }
                                }
                            }

                            // Language switcher — dropdown style
                            Item {
                                id: langSection
                                width: parent.width
                                height: langSectionCol.implicitHeight + 4

                                readonly property var _langModel: [
                                    { label: i18n("System Default"), code: "system" },
                                    { label: "中文", code: "zh_CN" },
                                    { label: "English", code: "en" },
                                    { label: "Deutsch", code: "de" },
                                    { label: "Español", code: "es" },
                                    { label: "Français", code: "fr" },
                                    { label: "日本語", code: "ja" },
                                    { label: "한국어", code: "ko" },
                                    { label: "Русский", code: "ru" },
                                    { label: "Tiếng Việt", code: "vi" }
                                ]
                                property bool langListOpen: false
                                readonly property real langListHeight: Math.min(208, langListView.implicitHeight + 4)
                                readonly property string _currentLangLabel: {
                                    for (var i = 0; i < _langModel.length; i++) {
                                        if (_langModel[i].code === root.pluginLanguage)
                                            return _langModel[i].label;
                                    }
                                    return root.pluginLanguage;
                                }

                                Column {
                                    id: langSectionCol
                                    width: parent.width
                                    spacing: 2

                                    StyledText {
                                        text: i18n("Language")
                                        font.pixelSize: Theme.fontSizeSmall - 1
                                        font.bold: true
                                        color: Theme.surfaceText
                                    }

                                    // Dropdown button
                                    Rectangle {
                                        width: parent.width
                                        height: 28
                                        radius: 4
                                        color: langDropArea.containsMouse ? Theme.withAlpha(Theme.primary, 0.1) : Theme.withAlpha(Theme.outline, 0.08)
                                        border.color: Theme.withAlpha(Theme.outline, 0.2)
                                        border.width: 1

                                        Row {
                                            anchors.fill: parent
                                            anchors.leftMargin: 8
                                            anchors.rightMargin: 8
                                            spacing: 4

                                            StyledText {
                                                text: langSection._currentLangLabel
                                                font.pixelSize: Theme.fontSizeSmall - 1
                                                color: Theme.surfaceText
                                                anchors.verticalCenter: parent.verticalCenter
                                                width: parent.width - 24
                                                elide: Text.ElideRight
                                            }

                                            DankIcon {
                                                name: langSection.langListOpen ? "expand_less" : "expand_more"
                                                size: 16
                                                color: Theme.surfaceVariantText
                                                anchors.verticalCenter: parent.verticalCenter
                                            }
                                        }

                                        MouseArea {
                                            id: langDropArea
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: {
                                                langSection.langListOpen = !langSection.langListOpen;
                                                if (langSection.langListOpen) {
                                                    // Once the list has laid out, scroll
                                                    // the panel just enough to reveal
                                                    // its full height.
                                                    Qt.callLater(function() {
                                                        if (!langListBox.visible)
                                                            return;
                                                        var bottom = langListBox.mapToItem(settingsFlick.contentItem,
                                                                                           0, langListBox.height).y;
                                                        var maxY = Math.max(0, settingsFlick.contentHeight - settingsFlick.height);
                                                        var target = Math.min(maxY, Math.max(0, bottom + 6 - settingsFlick.height));
                                                        if (settingsFlick.contentY < target)
                                                            settingsFlick.contentY = target;
                                                    });
                                                }
                                            }
                                        }
                                    }

                                    // Dropdown list — kept in the normal layout
                                    // flow; right after opening the settings
                                    // panel auto-scrolls so the whole list is
                                    // visible without manual wheel scrolling.
                                    Rectangle {
                                        id: langListBox
                                        width: parent.width
                                        height: langSection.langListOpen ? langSection.langListHeight : 0
                                        radius: 4
                                        color: Theme.withAlpha(Theme.surfaceContainer, 0.98)
                                        border.color: Theme.withAlpha(Theme.outline, 0.15)
                                        border.width: 1
                                        clip: true
                                        visible: height > 0

                                        Flickable {
                                            anchors.fill: parent
                                            anchors.margins: 2
                                            contentHeight: langListView.implicitHeight
                                            boundsBehavior: Flickable.StopAtBounds

                                            Column {
                                                id: langListView
                                                width: parent.width

                                                Repeater {
                                                    model: langSection._langModel

                                                    delegate: Rectangle {
                                                        width: parent.width
                                                        height: 20
                                                        radius: 2
                                                        color: {
                                                            if (root.pluginLanguage === modelData.code)
                                                                return Theme.withAlpha(Theme.primary, 0.15);
                                                            if (langItemArea.containsMouse)
                                                                return Theme.withAlpha(Theme.surfaceText, 0.06);
                                                            return "transparent";
                                                        }

                                                        StyledText {
                                                            text: modelData.label
                                                            font.pixelSize: Theme.fontSizeSmall - 1
                                                            color: root.pluginLanguage === modelData.code ? Theme.primary : Theme.surfaceText
                                                            font.weight: root.pluginLanguage === modelData.code ? Font.Medium : Font.Normal
                                                            anchors.verticalCenter: parent.verticalCenter
                                                            anchors.left: parent.left
                                                            anchors.leftMargin: 8
                                                        }

                                                        MouseArea {
                                                            id: langItemArea
                                                            anchors.fill: parent
                                                            hoverEnabled: true
                                                            cursorShape: Qt.PointingHandCursor
                                                            onClicked: {
                                                                root.pluginLanguage = modelData.code;
                                                                if (pluginService)
                                                                    pluginService.savePluginData(pluginId, "pluginLanguage", modelData.code);
                                                                langSection.langListOpen = false;
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        } // settingsFlick

                    }
                }
            }
            // Grid View container
            Item {
                id: filesContainer
                anchors.left: parent.left
                anchors.leftMargin: root._sidebarDocked ? folderDropdown.width : 0
                anchors.right: parent.right
                clip: true

                // Default anchors: header at top
                anchors.top: (root.showHeader && root.headerPosition === "top") ? headerContainer.bottom : parent.top
                anchors.topMargin: !root.showHeader ? Theme.spacingS : (root.headerPosition === "top" ? Theme.spacingS : 0)
                anchors.bottom: parent.bottom

                states: [
                    State {
                        name: "headerBottom"
                        when: root.showHeader && root.headerPosition === "bottom"
                        AnchorChanges {
                            target: filesContainer
                            anchors.top: parent.top
                            anchors.bottom: headerContainer.top
                        }
                        PropertyChanges {
                            target: filesContainer
                            anchors.topMargin: 0
                            anchors.bottomMargin: Theme.spacingS
                        }
                    }
                ]

                FolderListModel {
                    id: folderModel
                    folder: root.targetFolderUrl
                    showDirsFirst: true
                    showHidden: root.showHidden
                    sortField: root.folderSortField
                    // Ignore case so "Daily" and "dsh-desktop" sort as "d-a" < "d-s"
                    sortCaseSensitive: false
                }

                GridView {
                    id: fileGrid
                    interactive: root.renamingFilePath === ""
                    readonly property bool isColumnFlow: root.viewMode === "grid_vertical"
                    // Row-first grid centers horizontally; column-first fills top-to-bottom
                    // from the left edge and scrolls horizontally.
                    readonly property int _cols: Math.max(1, Math.floor((parent ? parent.width : root.cellSize) / root.cellSize))
                    anchors.top: parent.top
                    anchors.bottom: parent.bottom
                    x: isColumnFlow ? 0 : Math.floor(((parent ? parent.width : width) - width) / 2)
                    width: isColumnFlow ? (parent ? parent.width : 0) : (_cols * root.cellSize)
                    flow: isColumnFlow ? GridView.FlowTopToBottom : GridView.FlowLeftToRight
                    layoutDirection: Qt.LeftToRight
                    clip: true
                    cellWidth: root.cellSize
                    cellHeight: root.cellSize + 16
                    model: filteredModel
                    visible: root.viewMode === "grid" || root.viewMode === "grid_vertical"
                    boundsBehavior: Flickable.StopAtBounds
                    cacheBuffer: isColumnFlow ? cellWidth * 3 : cellHeight * 3

                    // Smooth add/remove transitions
                    add: Transition {
                        NumberAnimation { properties: "opacity,scale"; from: 0; to: 1.0; duration: 100; easing.type: Easing.OutQuad }
                    }
                    remove: Transition {
                        NumberAnimation { property: "opacity"; to: 0; duration: 80 }
                    }

                    delegate: FileItemDelegate {
                        width: fileGrid.cellWidth
                        height: fileGrid.cellHeight
                        dmsFileManager: root
                        primaryColor: Theme.primary
                        surfaceTextColor: Theme.surfaceText
                        viewMode: root.viewMode === "grid_vertical" ? "grid_vertical" : "grid"
                        layoutMode: false
                        thumbnailSize: 20
                        launchScale: 0.92
                        pinIconSize: 16
                        labelPixelSize: Theme.fontSizeSmall + 1
                        labelMaxLines: 2
                        labelWrap: true
                        bgMargin: Theme.spacingXS
                        bgRadius: Theme.cornerRadius
                    }
                }

                // List View of files
                ListView {
                    id: fileList
                    interactive: root.renamingFilePath === ""
                    anchors.fill: parent
                    model: filteredModel
                    visible: root.viewMode === "list"
                    boundsBehavior: Flickable.StopAtBounds
                    spacing: 2
                    clip: true
                    cacheBuffer: 100

                    // Smooth add/remove transitions
                    add: Transition {
                        NumberAnimation { property: "opacity"; from: 0; to: 1.0; duration: 80 }
                    }
                    remove: Transition {
                        NumberAnimation { property: "opacity"; to: 0; duration: 60 }
                    }

                    delegate: FileItemDelegate {
                        width: fileList.width
                        height: Math.round(36 * root.sizeScale)
                        dmsFileManager: root
                        primaryColor: Theme.primary
                        surfaceTextColor: Theme.surfaceText
                        viewMode: "list"
                        layoutMode: true
                        thumbnailSize: Math.round(20 * root.sizeScale)
                        launchScale: 0.98
                        pinIconSize: 14
                        labelPixelSize: Theme.fontSizeSmall + 2
                        bgMargin: Theme.spacingXS
                        bgRadius: Theme.cornerRadius - 2
                    }
                }

                // Compact View of files (1 or 2 columns list layout)
                GridView {
                    id: fileCompact
                    interactive: root.renamingFilePath === ""
                    anchors.fill: parent
                    cellWidth: parent.width / 3
                    cellHeight: Math.round(30 * root.sizeScale)
                    model: filteredModel
                    visible: root.viewMode === "compact"
                    boundsBehavior: Flickable.StopAtBounds
                    clip: true
                    cacheBuffer: 100

                    // Smooth add/remove transitions
                    add: Transition {
                        NumberAnimation { properties: "opacity,scale"; from: 0; to: 1.0; duration: 80 }
                    }
                    remove: Transition {
                        NumberAnimation { property: "opacity"; to: 0; duration: 60 }
                    }

                    delegate: FileItemDelegate {
                        width: fileCompact.cellWidth
                        height: Math.round(30 * root.sizeScale)
                        dmsFileManager: root
                        primaryColor: Theme.primary
                        surfaceTextColor: Theme.surfaceText
                        viewMode: "compact"
                        layoutMode: true
                        thumbnailSize: Math.round(16 * root.sizeScale)
                        launchScale: 0.98
                        pinIconSize: 12
                        labelPixelSize: Theme.fontSizeSmall + 1
                        bgMargin: Theme.spacingXS
                        bgRadius: Theme.cornerRadius - 2
                    }
                }

                // Icon-mode rubber-band drag multi-selection ("grid" and "grid_vertical").
                // Intercepts empty-space left presses while letting item clicks and
                // external drag-out pass straight through to FileItemDelegate.
                MouseArea {
                    id: marqueeArea
                    anchors.fill: parent
                    z: 10
                    hoverEnabled: false
                    acceptedButtons: Qt.LeftButton
                    preventStealing: true
                    enabled: fileGrid.visible && !root.folderPathEditMode && root.renamingFilePath === ""

                    property bool banding: false
                    property bool pastThreshold: false
                    property real originContentX: 0
                    property real originContentY: 0
                    property real currentContentX: 0
                    property real currentContentY: 0
                    property real pointerViewX: 0
                    property real pointerViewY: 0
                    property var keptSelection: []

                    onEnabledChanged: {
                        if (!enabled) {
                            banding = false;
                            pastThreshold = false;
                        }
                    }

                    function updateMarquee() {
                        var vx = Math.max(0, Math.min(filesContainer.width, pointerViewX));
                        var vy = Math.max(0, Math.min(filesContainer.height, pointerViewY));
                        var pt = marqueeArea.mapToItem(fileGrid.contentItem, vx, vy);
                        currentContentX = pt.x;
                        currentContentY = pt.y;
                        if (!pastThreshold && (Math.abs(currentContentX - originContentX) > 6 || Math.abs(currentContentY - originContentY) > 6))
                            pastThreshold = true;
                        if (!pastThreshold)
                            return;

                        var rx1 = Math.min(originContentX, currentContentX);
                        var ry1 = Math.min(originContentY, currentContentY);
                        var rx2 = Math.max(originContentX, currentContentX);
                        var ry2 = Math.max(originContentY, currentContentY);

                        var arr = keptSelection.slice();
                        var set = {};
                        for (var ki = 0; ki < arr.length; ki++)
                            set[arr[ki]] = true;

                        if (filteredModel.count > 0 && fileGrid.cellWidth > 0 && fileGrid.cellHeight > 0) {
                            var pad = Theme.spacingXS;
                            if (fileGrid.isColumnFlow) {
                                var rows = Math.max(1, Math.floor(fileGrid.height / fileGrid.cellHeight));
                                var totalCols = Math.ceil(filteredModel.count / rows);
                                var c0 = Math.max(0, Math.floor(rx1 / fileGrid.cellWidth));
                                var c1 = Math.min(totalCols - 1, Math.floor(rx2 / fileGrid.cellWidth));
                                var r0 = Math.max(0, Math.floor(ry1 / fileGrid.cellHeight));
                                var r1 = Math.min(rows - 1, Math.floor(ry2 / fileGrid.cellHeight));
                                for (var c = c0; c <= c1; c++) {
                                    for (var r = r0; r <= r1; r++) {
                                        var idx = c * rows + r;
                                        if (idx < 0 || idx >= filteredModel.count) continue;
                                        var cx1 = c * fileGrid.cellWidth + pad;
                                        var cy1 = r * fileGrid.cellHeight + pad;
                                        var cx2 = (c + 1) * fileGrid.cellWidth - pad;
                                        var cy2 = (r + 1) * fileGrid.cellHeight - pad;
                                        if (cx2 < rx1 || cx1 > rx2 || cy2 < ry1 || cy1 > ry2) continue;
                                        var fp = filteredModel.get(idx).filePath;
                                        if (fp && !fp.startsWith("stack://") && !set[fp]) {
                                            set[fp] = true;
                                            arr.push(fp);
                                        }
                                    }
                                }
                            } else {
                                var cols = Math.max(1, Math.floor(fileGrid.width / fileGrid.cellWidth));
                                var totalRows = Math.ceil(filteredModel.count / cols);
                                var rr0 = Math.max(0, Math.floor(ry1 / fileGrid.cellHeight));
                                var rr1 = Math.min(totalRows - 1, Math.floor(ry2 / fileGrid.cellHeight));
                                var cc0 = Math.max(0, Math.floor(rx1 / fileGrid.cellWidth));
                                var cc1 = Math.min(cols - 1, Math.floor(rx2 / fileGrid.cellWidth));
                                for (var rr = rr0; rr <= rr1; rr++) {
                                    for (var cc = cc0; cc <= cc1; cc++) {
                                        var rIdx = rr * cols + cc;
                                        if (rIdx < 0 || rIdx >= filteredModel.count) continue;
                                        var rcx1 = cc * fileGrid.cellWidth + pad;
                                        var rcy1 = rr * fileGrid.cellHeight + pad;
                                        var rcx2 = (cc + 1) * fileGrid.cellWidth - pad;
                                        var rcy2 = (rr + 1) * fileGrid.cellHeight - pad;
                                        if (rcx2 < rx1 || rcx1 > rx2 || rcy2 < ry1 || rcy1 > ry2) continue;
                                        var rfp = filteredModel.get(rIdx).filePath;
                                        if (rfp && !rfp.startsWith("stack://") && !set[rfp]) {
                                            set[rfp] = true;
                                            arr.push(rfp);
                                        }
                                    }
                                }
                            }
                        }

                        root.selectedPathsSet = set;
                        root.selectedFilePaths = arr;
                        root.lastSelectedFilePath = arr.length > 0 ? arr[arr.length - 1] : "";
                    }

                    onPressed: mouse => {
                        var pt = marqueeArea.mapToItem(fileGrid.contentItem, mouse.x, mouse.y);
                        var idx = fileGrid.indexAt(pt.x, pt.y);
                        if (idx >= 0) {
                            var item = fileGrid.itemAtIndex(idx);
                            if (item) {
                                var local = fileGrid.contentItem.mapToItem(item, pt.x, pt.y);
                                var pad = Theme.spacingXS;
                                if (local.x >= pad && local.x <= item.width - pad && local.y >= pad && local.y <= item.height - pad) {
                                    mouse.accepted = false;
                                    return;
                                }
                            }
                        }
                        originContentX = pt.x;
                        originContentY = pt.y;
                        currentContentX = pt.x;
                        currentContentY = pt.y;
                        pointerViewX = mouse.x;
                        pointerViewY = mouse.y;
                        keptSelection = (mouse.modifiers & (Qt.ControlModifier | Qt.ShiftModifier)) ? root.selectedFilePaths.slice() : [];
                        pastThreshold = false;
                        banding = true;
                    }

                    onPositionChanged: mouse => {
                        if (!banding)
                            return;
                        pointerViewX = mouse.x;
                        pointerViewY = mouse.y;
                        updateMarquee();
                    }

                    onReleased: mouse => {
                        var wasDrag = pastThreshold;
                        var hadKept = keptSelection.length > 0;
                        banding = false;
                        pastThreshold = false;
                        if (!wasDrag) {
                            if (previewPopup.opened)
                                previewPopup.close();
                            else if (root.renamingFilePath !== "")
                                root.endInlineRename();
                            if (!hadKept)
                                root.clearSelection();
                        }
                    }

                    onCanceled: {
                        banding = false;
                        pastThreshold = false;
                    }
                }

                Timer {
                    id: marqueeScrollTimer
                    interval: 16
                    repeat: true
                    running: marqueeArea.banding && marqueeArea.pastThreshold
                    onTriggered: {
                        const edge = 36;
                        let scrolled = false;
                        if (fileGrid.isColumnFlow && fileGrid.contentWidth > fileGrid.width) {
                            const maxX = fileGrid.contentWidth - fileGrid.width;
                            if (marqueeArea.pointerViewX < edge && fileGrid.contentX > 0) {
                                const speedL = Math.max(6, Math.round(18 * (edge - Math.max(0, marqueeArea.pointerViewX)) / edge));
                                fileGrid.contentX = Math.max(0, fileGrid.contentX - speedL);
                                scrolled = true;
                            } else if (marqueeArea.pointerViewX > filesContainer.width - edge && fileGrid.contentX < maxX) {
                                const overR = Math.min(edge, marqueeArea.pointerViewX - (filesContainer.width - edge));
                                const speedR = Math.max(6, Math.round(18 * overR / edge));
                                fileGrid.contentX = Math.min(maxX, fileGrid.contentX + speedR);
                                scrolled = true;
                            }
                        } else if (!fileGrid.isColumnFlow && fileGrid.contentHeight > fileGrid.height) {
                            const maxY = fileGrid.contentHeight - fileGrid.height;
                            if (marqueeArea.pointerViewY < edge && fileGrid.contentY > 0) {
                                const speedU = Math.max(6, Math.round(18 * (edge - Math.max(0, marqueeArea.pointerViewY)) / edge));
                                fileGrid.contentY = Math.max(0, fileGrid.contentY - speedU);
                                scrolled = true;
                            } else if (marqueeArea.pointerViewY > filesContainer.height - edge && fileGrid.contentY < maxY) {
                                const overD = Math.min(edge, marqueeArea.pointerViewY - (filesContainer.height - edge));
                                const speedD = Math.max(6, Math.round(18 * overD / edge));
                                fileGrid.contentY = Math.min(maxY, fileGrid.contentY + speedD);
                                scrolled = true;
                            }
                        }
                        if (scrolled)
                            marqueeArea.updateMarquee();
                    }
                }

                Rectangle {
                    id: rubberBandRect
                    z: 15
                    visible: marqueeArea.banding && marqueeArea.pastThreshold
                    readonly property real _ox: fileGrid.x + marqueeArea.originContentX - fileGrid.contentX
                    readonly property real _oy: marqueeArea.originContentY - fileGrid.contentY
                    readonly property real _cx: fileGrid.x + marqueeArea.currentContentX - fileGrid.contentX
                    readonly property real _cy: marqueeArea.currentContentY - fileGrid.contentY
                    x: Math.min(_ox, _cx)
                    y: Math.min(_oy, _cy)
                    width: Math.abs(_cx - _ox)
                    height: Math.abs(_cy - _oy)
                    radius: Theme.cornerRadiusXS
                    color: Theme.withAlpha(Theme.primary, 0.14)
                    border.width: 1
                    border.color: Theme.primary
                }

                // While path editing: any click in the file area exits edit mode.
                // This overlay sits above the views (which are Flickables that
                // consume left-button presses, so background handlers never fire).
                MouseArea {
                    anchors.fill: parent
                    z: 100
                    visible: root.folderPathEditMode
                    enabled: root.folderPathEditMode
                    onClicked: {
                        pathCompletionPopup.close();
                        _pathCompletions = [];
                        root.folderPathEditMode = false;
                    }
                }

                // Background area for middle-click on empty space → blank context menu
                MouseArea {
                    anchors.fill: parent
                    acceptedButtons: Qt.LeftButton | Qt.MiddleButton
                    z: -1
                    onClicked: mouse => {
                        if (previewPopup.opened) {
                            previewPopup.close();
                        } else if (root.renamingFilePath !== "") {
                            root.endInlineRename();
                        } else if (mouse.button === Qt.MiddleButton) {
                            if (root.currentFolderKey !== "trash") {
                                const gp = mapToItem(root, mouse.x, mouse.y);
                                root.showBlankContextMenu(gp.x, gp.y);
                            }
                        } else if (mouse.button === Qt.LeftButton && root.selectedFilePaths.length > 0) {
                            root.clearSelection();
                        }
                    }
                }

                // Wheel overlay — scroll, Ctrl+Wheel zooms, mouse side buttons for back/forward
                MouseArea {
                    anchors.fill: parent
                    hoverEnabled: false
                    acceptedButtons: Qt.ExtraButton1 | Qt.ExtraButton2
                    onWheel: wheel => {
                        if (wheel.modifiers & Qt.ControlModifier) {
                            let delta = wheel.angleDelta.y > 0 ? 2 : -2;
                            let newSize = Math.max(64, Math.min(128, root.cellSize + delta));
                            if (newSize !== root.cellSize) {
                                root.cellSize = newSize;
                                if (pluginService)
                                    pluginService.savePluginData(pluginId, "cellSize", newSize);
                            }
                            wheel.accepted = true;
                        } else {
                            var target = fileGrid.visible ? fileGrid :
                                         (fileList.visible ? fileList : fileCompact)
                            if (target && root.viewMode === "grid_vertical") {
                                if (target.contentWidth > target.width) {
                                    wheel.accepted = true
                                    var delta = wheel.angleDelta.x !== 0 ? wheel.angleDelta.x : wheel.angleDelta.y
                                    target.contentX = Math.max(0, Math.min(
                                        target.contentX - delta,
                                        target.contentWidth - target.width))
                                }
                            } else if (target && target.contentHeight > target.height) {
                                wheel.accepted = true
                                target.contentY = Math.max(0, Math.min(
                                    target.contentY - wheel.angleDelta.y,
                                    target.contentHeight - target.height))
                            }
                        }
                    }
                    onClicked: mouse => {
                        if (mouse.button === Qt.ExtraButton2 && root.folderHistory.length > 0)
                            root.goBackFolder();
                        else if (mouse.button === Qt.ExtraButton1 && root.forwardHistory.length > 0)
                            root.goForwardFolder();
                    }
                }

                // Placeholder when folder is empty or search returns no results
                Column {
                    anchors.centerIn: parent
                    spacing: Theme.spacingM
                    visible: filteredModel.count === 0
                        && (root.currentFolderKey === "trash" || folderModel.status === FolderListModel.Ready)
                    width: parent.width * 0.8

                    DankIcon {
                        name: root._folderIsEmpty ? "folder_open" : "search_off"
                        size: 48
                        color: Theme.surfaceText
                        opacity: 0.25
                        anchors.horizontalCenter: parent.horizontalCenter
                    }

                    StyledText {
                        text: root._folderIsEmpty
                            ? root.folderDisplayName + " " + i18n("is empty") 
                            : i18n("No search results found")
                        font.pixelSize: Theme.fontSizeSmall
                        color: Theme.surfaceText
                        opacity: 0.4
                        horizontalAlignment: Text.AlignHCenter
                        anchors.horizontalCenter: parent.horizontalCenter
                    }
                }

                // Copy files dragged in from external windows into the current
                // folder (Drag & Drop In). Disabled for the read-only Trash view.
                DropArea {
                    id: dropArea
                    anchors.fill: parent
                    z: 100
                    enabled: root.currentFolderKey !== "trash" && !root._externalDragPending && !dragLauncher.dragging
                    keys: ["text/uri-list"]

                    onEntered: drag => {
                        if (drag.hasUrls)
                            drag.accept(Qt.CopyAction);
                        else
                            drag.accepted = false;
                    }
                    onDropped: drop => {
                        if (!drop.hasUrls)
                            return;
                        root.dropFiles(drop.urls);
                        drop.accept(Qt.CopyAction);
                    }

                    // Drop hint shown while dragging files over the widget
                    Rectangle {
                        anchors.fill: parent
                        visible: dropArea.containsDrag
                        radius: Theme.cornerRadius
                        // Darkened background overlay for focus
                        color: Qt.rgba(0, 0, 0, 0.5)
                        
                        Rectangle {
                            anchors.fill: parent
                            radius: parent.radius
                            color: Theme.withAlpha(Theme.primary, 0.15)
                            border.color: Theme.primary
                            border.width: 2
                        }

                        Column {
                            anchors.centerIn: parent
                            spacing: Theme.spacingS

                            DankIcon {
                                name: "download"
                                size: 48
                                color: Theme.primary
                                anchors.horizontalCenter: parent.horizontalCenter
                            }

                            StyledText {
                                text: i18n("Drop to copy here")
                                font.pixelSize: Theme.fontSizeMedium
                                font.bold: true
                                color: Theme.primary
                                anchors.horizontalCenter: parent.horizontalCenter
                            }
                        }
                    }
                }

                // In-plugin notification pill — centered in the file browsing
                // area so short-lived feedback (e.g. emptied trash) appears in
                // the same place as the confirmation dialog.
                Rectangle {
                    id: inlineToastPill
                    visible: root._inlineToastVisible
                    z: 201
                    anchors.centerIn: parent
                    width: Math.min(parent.width - 24, inlineToastRow.implicitWidth + Theme.spacingL)
                    height: 36
                    radius: 18
                    color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
                    border.color: root._inlineToastError ? Theme.error : Theme.withAlpha(Theme.outline, 0.25)
                    border.width: 1
                    enabled: false

                    Row {
                        id: inlineToastRow
                        anchors.centerIn: parent
                        spacing: Theme.spacingS

                        DankIcon {
                            anchors.verticalCenter: parent.verticalCenter
                            name: root._inlineToastError ? "error" : "check_circle"
                            size: 16
                            color: root._inlineToastError ? Theme.error : "#66BB6A"
                        }

                        StyledText {
                            anchors.verticalCenter: parent.verticalCenter
                            width: Math.min(implicitWidth, 360)
                            elide: Text.ElideMiddle
                            font.pixelSize: Theme.fontSizeSmall
                            color: Theme.surfaceText
                            text: root._inlineToastText
                        }
                    }
                }

            }
        }
    }

    // Keyboard handler — inside StyledRect, as last child for highest z-order
    Item {
        id: keyHandler
        anchors.fill: parent
        focus: true

            Keys.onPressed: event => {
                if (event.key === Qt.Key_Escape) {
                    if (overwriteDialog.opened) { overwriteDialog.close(); root._pastePendingOps = []; root._pasteOverwriteAll = false; }
                    else if (renameDialog.opened) renameDialog.close();
                else if (infoDialog.opened) infoDialog.close();
                else if (createModal.opened) createModal.close();
                else if (createAppDialog.opened) createAppDialog.close();
                else if (createStackDialog.opened) createStackDialog.close();
                else if (quickMenu.opened) quickMenu.close();
                else if (trashActionPopup.opened) trashActionPopup.close();
                else if (blankContextMenu.opened) blankContextMenu.close();
                else if (createDropdown.opened) createDropdown.close();
                else if (sortByDropdown.opened) sortByDropdown.close();
                else if (filterDropdown.opened) filterDropdown.close();
                else if (viewModeDropdown.opened) viewModeDropdown.close();
                else if (settingsDropdown.opened) settingsDropdown.close();
                else if (root.selectedFilePaths.length > 0) root.clearSelection();
                else if (root.folderHistory.length > 0) root.goBackFolder();
                event.accepted = true;
            }
        }

        Component.onCompleted: forceActiveFocus()
    }

    // Persist dimensions when resized
    onWidgetWidthChanged: {
        if (pluginService && widgetWidth !== pluginData.widgetWidth) {
            pluginService.savePluginData(pluginId, "widgetWidth", widgetWidth);
        }
    }

    onWidgetHeightChanged: {
        if (pluginService && widgetHeight !== pluginData.widgetHeight) {
            pluginService.savePluginData(pluginId, "widgetHeight", widgetHeight);
        }
    }

    DDragLauncher {
        id: dragLauncher
        width: 1
        height: 1
        visible: true
        opacity: 0
        supportedActions: Qt.CopyAction | Qt.MoveAction
    }

    Rectangle {
        id: dragGhost
        property string previewText: ""
        property string iconName: "description"

        x: -9999
        y: -9999
        visible: true
        opacity: 1
        width: Math.min(240, Math.max(96, dragGhostRow.implicitWidth + Theme.spacingM * 2))
        height: 36
        radius: Theme.cornerRadiusL
        color: Theme.chipSurface
        border.width: 1
        border.color: Theme.primary
        clip: true

        Row {
            id: dragGhostRow
            anchors.centerIn: parent
            spacing: Theme.spacingS

            DankIcon {
                name: dragGhost.iconName
                size: 16
                color: Theme.primary
                anchors.verticalCenter: parent.verticalCenter
            }

            StyledText {
                text: dragGhost.previewText
                color: Theme.surfaceText
                font.pixelSize: Theme.fontSizeSmall
                font.weight: Theme.fontWeightMedium
                elide: Text.ElideRight
                maximumLineCount: 1
                width: Math.min(192, implicitWidth)
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }

    // Quick Action Menu on Middle Click (DMS Wayland overlay)
    DContextMenu {
        id: quickMenu

        property string currentPath: ""
        property string currentName: ""
        property bool currentIsDir: false
        // key of the menu item ("filepath"/"dirpath") currently showing its green check
        property string _checkItem: ""
        readonly property bool opened: openState

        function close() { hide(); }

        layerNamespace: "dms:filemanager-context-menu"
        keyboardNavigable: true
        minMenuWidth: 208

        Timer {
            id: quickMenuCheckTimer
            interval: 900
            onTriggered: quickMenu.hide()
        }

        onOpenStateChanged: {
            if (openState)
                _checkItem = "";
            else
                quickMenuCheckTimer.stop();
        }

        menuItems: {
            void root._i18nToken;
            const selCount = root.selectedFilePaths.length;
            const curPath = quickMenu.currentPath;
            const curName = quickMenu.currentName;
            const curIsDir = quickMenu.currentIsDir;
            const isStack = curPath.startsWith("stack://");
            const allNonStack = root.selectedFilePaths.every(p => !p.startsWith("stack://"));
            const isFav = root.favoritePaths.indexOf(curPath) !== -1;
            const isPinned = root.pinnedPaths.indexOf(curPath) !== -1;
            const checkKey = quickMenu._checkItem;
            return [
                {
                    type: "item",
                    text: i18n("Open"),
                    icon: "open_in_new",
                    action: function() {
                        for (let path of root.selectedFilePaths) {
                            const clean = root._cleanPath(path);
                            if (clean.endsWith(".desktop"))
                                root.launchDesktopFile(path);
                            else
                                root.execFile(clean);
                        }
                        root.clearSelection();
                    }
                },
                {
                    type: "item",
                    text: i18n("Open with..."),
                    icon: "app_registration",
                    hidden: !(selCount === 1 && !isStack && !curIsDir),
                    action: function() {
                        const clean = root._cleanPath(quickMenu.currentPath);
                        Quickshell.execDetached(["dms", "open", clean]);
                        root.clearSelection();
                    }
                },
                {
                    type: "item",
                    text: i18n("Float File"),
                    icon: "picture_in_picture",
                    hidden: !(selCount === 1 && (root.isImage(curName) || curName.toLowerCase().endsWith(".pdf"))),
                    action: function() {
                        const path = root.selectedFilePaths[0];
                        Quickshell.execDetached(["dms", "ipc", "call", "floaty", "floatFromUrl", "file://" + path]);
                    }
                },
                {
                    type: "item",
                    text: i18n("Copy File Path"),
                    icon: "content_copy",
                    trailingIcon: checkKey === "filepath" ? "check_circle" : "",
                    keepOpen: true,
                    action: function() {
                        const joinedPaths = root.selectedFilePaths.join("\n");
                        Quickshell.execDetached(["dms", "cl", "copy", joinedPaths]);
                        // Stay open and show feedback check, then auto-close
                        quickMenu._checkItem = "filepath";
                        quickMenuCheckTimer.restart();
                    }
                },
                {
                    type: "item",
                    text: i18n("Copy Dir Path"),
                    icon: "folder_copy",
                    trailingIcon: checkKey === "dirpath" ? "check_circle" : "",
                    keepOpen: true,
                    action: function() {
                        const dirPath = root._cleanPath(String(root.targetFolderUrl));
                        Quickshell.execDetached(["dms", "cl", "copy", dirPath]);
                        quickMenu._checkItem = "dirpath";
                        quickMenuCheckTimer.restart();
                    }
                },
                {
                    type: "item",
                    text: isFav ? i18n("Remove from Favorites") : i18n("Add to Favorites"),
                    icon: isFav ? "star" : "star_outline",
                    action: function() {
                        root.toggleFavorite(quickMenu.currentPath);
                    }
                },
                {
                    type: "item",
                    text: i18n("Add to Bookmarks"),
                    icon: "bookmark",
                    hidden: !(selCount === 1 && curIsDir && !isStack),
                    action: function() {
                        root.addToGtkBookmarks(quickMenu.currentPath);
                    }
                },
                {
                    type: "item",
                    text: isPinned ? i18n("Unpin from Top") : i18n("Pin to Top"),
                    icon: "push_pin",
                    action: function() {
                        root.togglePin(quickMenu.currentPath);
                    }
                },
                {
                    type: "item",
                    text: i18n("Rename"),
                    icon: "edit",
                    hidden: !(selCount <= 1),
                    action: function() {
                        renameDialog.showFor(quickMenu.currentPath, quickMenu.currentName, quickMenu.currentIsDir);
                    }
                },
                {
                    type: "item",
                    text: i18n("Information"),
                    icon: "info",
                    hidden: !(selCount <= 1 && !isStack),
                    action: function() {
                        infoDialog.showFor(quickMenu.currentPath, quickMenu.currentName, quickMenu.currentIsDir);
                    }
                },
                {
                    type: "item",
                    text: i18n("Group into Stack"),
                    icon: "layers",
                    hidden: !(selCount > 1 && allNonStack),
                    action: function() {
                        createStackDialog.showFor(root.selectedFilePaths);
                    }
                },
                {
                    type: "item",
                    text: i18n("Ungroup Stack"),
                    icon: "layers_clear",
                    hidden: !(selCount === 1 && isStack),
                    action: function() {
                        const stackId = quickMenu.currentPath.substring(8);
                        root.ungroupStack(stackId);
                    }
                },
                {
                    type: "separator",
                    hidden: !allNonStack
                },
                {
                    type: "item",
                    text: i18n("Move to Trash"),
                    icon: "delete",
                    isDestructive: true,
                    hidden: !allNonStack,
                    action: function() {
                        root.trashPaths(root.selectedFilePaths);
                        root.clearSelection();
                    }
                }
            ];
        }
    }

    // Trash Action Popup — middle-click in trash (DMS Wayland overlay)
    DContextMenu {
        id: trashActionPopup

        property string currentPath: ""
        property string currentName: ""
        readonly property bool opened: openState

        function close() { hide(); }

        layerNamespace: "dms:filemanager-context-menu"
        keyboardNavigable: true
        minMenuWidth: 204

        menuItems: {
            void root._i18nToken;
            return [
                {
                    type: "item",
                    text: i18n("Restore"),
                    icon: "restore_from_trash",
                    action: function() {
                        root.restoreFromTrash(trashActionPopup.currentPath);
                    }
                },
                {
                    type: "item",
                    text: i18n("Delete Permanently"),
                    icon: "delete_forever",
                    isDestructive: true,
                    action: function() {
                        root.deleteFromTrashPermanently(trashActionPopup.currentPath);
                    }
                }
            ];
        }
    }

    // Blank-Space Context Menu on Middle Click (DMS Wayland overlay, aligned with dux-files top 4 actions)
    DContextMenu {
        id: blankContextMenu

        property bool _clipHasFiles: false
        property bool _clipHasImage: false
        readonly property bool canPaste: root.currentFolderKey !== "trash"
            && (root.copiedFilePaths.length > 0 || _clipHasFiles || _clipHasImage)
        readonly property bool canPasteLink: root.currentFolderKey !== "trash"
            && (root.copiedFilePaths.length > 0 || _clipHasFiles)
        readonly property bool opened: openState

        function close() { hide(); }

        layerNamespace: "dms:filemanager-context-menu"
        keyboardNavigable: true
        minMenuWidth: 204

        menuItems: {
            void root._i18nToken;
            return [
                {
                    type: "item",
                    icon: "create_new_folder",
                    text: i18n("New Folder"),
                    action: function() { root.openCreateModal(true); }
                },
                {
                    type: "item",
                    icon: "note_add",
                    text: i18n("New Document"),
                    action: function() { root.openCreateModal(false); }
                },
                {
                    type: "item",
                    icon: "content_paste",
                    text: i18n("Paste"),
                    enabled: blankContextMenu.canPaste,
                    action: function() { root.pasteFiles(); }
                },
                {
                    type: "item",
                    icon: "add_link",
                    text: i18n("Paste as Link"),
                    enabled: blankContextMenu.canPasteLink,
                    action: function() { root.pasteAsLink(); }
                }
            ];
        }
    }

    // Rename Dialog
    DmsFileManagerRenameDialog {
        id: renameDialog
        pluginLanguage: root.pluginLanguage
        popupColor: root.popupColor
    }

    // Create Stack Dialog
    DmsFileManagerCreateStackDialog {
        id: createStackDialog
        pluginLanguage: root.pluginLanguage
    }

    // Info Dialog
    DmsFileManagerInfoDialog {
        id: infoDialog
        pluginLanguage: root.pluginLanguage
        popupColor: root.popupColor
        themeIconSource: root.useSystemIconTheme
            ? root.resolveFileThemeIcon(infoDialog.fileName, infoDialog.isDir, infoDialog.filePath, false, root._iconThemeKey)
            : ""
    }

    // Overwrite Confirmation Dialog
    Popup {
        id: overwriteDialog
        width: 320
        height: 200
        padding: 0
        modal: false
        focus: true
        closePolicy: Popup.CloseOnEscape

        property var conflictNames: []

        x: parent ? Math.round((parent.width - width) / 2) : 0
        y: parent ? Math.round((parent.height - height) / 2) : 0

        background: Rectangle {
            color: "transparent"
        }

        contentItem: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.15)
            border.width: 1

            Column {
                anchors.fill: parent
                anchors.margins: Theme.spacingM
                spacing: Theme.spacingS

                StyledText {
                    text: i18n("Overwrite existing files?")
                    font.bold: true
                    font.pixelSize: Theme.fontSizeMedium
                    color: Theme.surfaceText
                }

                StyledText {
                    width: parent.width
                    text: {
                        var names = overwriteDialog.conflictNames;
                        if (names.length <= 2) {
                            return names.join(", ");
                        }
                        return names.slice(0, 2).join(", ") + " +" + (names.length - 2);
                    }
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceText
                    opacity: 0.7
                    wrapMode: Text.WrapAnywhere
                    elide: Text.ElideRight
                    maximumLineCount: 2
                }

                Item { width: 1; height: 8 }

                Row {
                    width: parent.width
                    spacing: Theme.spacingS
                    layoutDirection: Qt.RightToLeft

                    DankButton {
                        text: i18n("Overwrite All")
                        backgroundColor: Theme.primary
                        textColor: Theme.primaryText
                        onClicked: {
                            overwriteDialog.close();
                            root._executePaste(root._pastePendingOps, true);
                        }
                    }

                    DankButton {
                        text: i18n("Skip")
                        backgroundColor: Theme.surfaceContainerHigh
                        textColor: Theme.surfaceText
                        onClicked: {
                            overwriteDialog.close();
                            root._executePaste(root._pastePendingOps, false);
                        }
                    }

                    DankButton {
                        text: i18n("Cancel")
                        backgroundColor: Theme.surfaceContainerHigh
                        textColor: Theme.surfaceText
                        onClicked: {
                            overwriteDialog.close();
                            root._pastePendingOps = [];
                            root._pasteOverwriteAll = false;
                        }
                    }
                }

                StyledText {
                    width: parent.width
                    text: i18n("Files with the same name already exist in this folder.")
                    font.pixelSize: 10
                    color: Theme.surfaceText
                    opacity: 0.5
                    wrapMode: Text.WrapAnywhere
                }
            }
        }
    }

    // Create Folder / Document Modal (DMS native InputModal)
    InputModal {
        id: createModal
        targetScreen: root.screen
        readonly property bool opened: shouldBeVisible
    }

    // Create App Dialog
    DmsFileManagerCreateAppDialog {
        id: createAppDialog
        targetFolderUrl: root.targetFolderUrl
        pluginLanguage: root.pluginLanguage
        popupColor: root.popupColor
    }

    property bool showFullPath: false
    property bool folderPathEditMode: false
    property var _pathCompletions: []
    property int _pathCompletionIndex: -1
    // Bumped on every completion request; stale async responses are dropped
    property int _pathCompleteToken: 0

    // Folder Switcher Dropdown Popup
    property bool sidebarPinned: pluginData.sidebarPinned ?? true
    onSidebarPinnedChanged: { if (pluginService) pluginService.savePluginData(pluginId, "sidebarPinned", sidebarPinned); }
    Popup {
        id: folderDropdown
        parent: root
        width: Math.min(root.width * 0.15, 240)
        height: root.height - 28
        padding: 0
        modal: !root._sidebarDocked
        dim: false
        closePolicy: root._sidebarDocked ? Popup.NoAutoClose : Popup.CloseOnPressOutside
        x: 15
        visible: root.showSidebar && (sidebarPinned || opened)
        y: 15

        enter: Transition {
            enabled: !root._sidebarDocked && !Theme.reduceMotion
            NumberAnimation {
                property: "opacity"
                from: 0
                to: 1
                duration: Theme.expressiveDurations.expressiveFastEffects
                easing.type: Easing.BezierSpline
                easing.bezierCurve: Theme.expressiveCurves.expressiveFastEffects
            }
        }

        exit: Transition {
            enabled: !root._sidebarDocked && !Theme.reduceMotion
            NumberAnimation {
                property: "opacity"
                from: 1
                to: 0
                duration: Theme.expressiveDurations.expressiveFastEffects
                easing.type: Easing.BezierSpline
                easing.bezierCurve: Theme.expressiveCurves.expressiveFastEffects
            }
        }

        background: Rectangle {
            color: "transparent"
        }

        contentItem: Rectangle {
            id: folderDropdownContent
            // Aligned with DMS FileBrowserSidebar surface; respects SideBar Color & Opacity
            color: root._dmsSidebarSurface
            radius: Theme.windowRadius
            border.color: root._dmsMenuBorder
            border.width: root._dmsMenuBorderWidth

            DmsCommon.ElevationShadow {
                anchors.fill: parent
                z: -1
                level: Theme.elevationLevel2
                targetRadius: parent.radius
                targetColor: "transparent"
                shadowEnabled: Theme.elevationEnabled && !root._sidebarDocked
            }

            Flickable {
                    id: folderDropdownFlick
                    anchors.fill: parent
                    contentHeight: folderDropdownColumn.implicitHeight
                    clip: true
                    boundsBehavior: Flickable.StopAtBounds
                    onMovementStarted: { sidebarWheelAnim.stop(); wheelTarget = contentY; }

                    // Pending scroll position while a wheel animation is running.
                    // Kept apart from contentY: every notch adds onto the pending
                    // target, so quick successive notches accumulate instead of
                    // being swallowed by the animation that is still in flight.
                    property real wheelTarget: 0
                    // Distance covered by one wheel notch (one detent = 120 in
                    // angleDelta). Scaled to the visible height so a notch always
                    // moves several rows no matter how long the list is.
                    readonly property real wheelStep: Math.max(120, height * 0.40)

                    // Smooth wheel scrolling: the native Flickable wheel step is
                    // small and device dependent, so intercept the wheel and
                    // animate contentY with a fixed per-notch distance instead.
                    NumberAnimation {
                        id: sidebarWheelAnim
                        target: folderDropdownFlick
                        property: "contentY"
                        duration: 140
                        easing.type: Easing.OutCubic
                    }
                    WheelHandler {
                        orientation: Qt.Vertical
                        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                        onWheel: ev => {
                            // 120 == one wheel detent. High-resolution wheels and
                            // touchpads report fractions; continuous touchpad
                            // scrolls only carry pixelDelta.
                            let notches = ev.angleDelta.y !== 0
                                ? ev.angleDelta.y / 120.0
                                : ev.pixelDelta.y / 40.0;
                            ev.accepted = true;
                            if (notches === 0)
                                return;
                            let max = Math.max(0, folderDropdownFlick.contentHeight - folderDropdownFlick.height);
                            let base = sidebarWheelAnim.running
                                ? folderDropdownFlick.wheelTarget
                                : folderDropdownFlick.contentY;
                            let target = Math.max(0, Math.min(max, base - notches * folderDropdownFlick.wheelStep));
                            folderDropdownFlick.wheelTarget = target;
                            sidebarWheelAnim.to = target;
                            sidebarWheelAnim.restart();
                        }
                    }

                ScrollBar.vertical: ScrollBar {
                    // Track hidden: an always-on track read as a dark line at
                    // the sidebar/content boundary. Show thumb only when needed.
                    policy: ScrollBar.AsNeeded
                    width: 4
                    topPadding: 8
                    bottomPadding: 8
                    background: Rectangle { color: "transparent" }
                    contentItem: Rectangle {
                        implicitWidth: 4
                        radius: 2
                        color: Theme.withAlpha(Theme.outline, 0.35)
                    }
                }

                Column {
                id: folderDropdownColumn
                anchors.fill: parent
                anchors.margins: Theme.spacingS
                spacing: Theme.groupedListGap

                // DMS-aligned sidebar section header + pin/unpin toggle
                Item {
                    width: parent.width
                    height: 28

                    StyledText {
                        text: i18n("Quick Access")
                        font.pixelSize: Theme.fontSizeSmall - 1
                        font.weight: Theme.fontWeightMedium
                        color: Theme.onSurfaceVariant
                        anchors.left: parent.left
                        anchors.leftMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    Rectangle {
                        width: 24
                        height: 24
                        radius: Theme.cornerRadiusS
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        color: pinToggleArea.containsMouse ? Theme.surfaceHover : "transparent"

                        DankIcon {
                            anchors.centerIn: parent
                            name: root.sidebarPinned ? "keep" : "push_pin"
                            size: 14
                            color: root.sidebarPinned ? Theme.primary : Theme.onSurfaceVariant
                        }

                        MouseArea {
                            id: pinToggleArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: { root.sidebarPinned = !root.sidebarPinned; }
                        }
                    }
                }

                Repeater {
                    model: root.folderDropdownModel

                    delegate: Rectangle {
                        id: dropdownEntryRow
                        width: parent.width
                        height: modelData.value === "separator" ? 10 : 32
                        radius: isSeparator ? 0 : Theme.cornerRadiusM
                        color: {
                            if (isSeparator) return "transparent";
                            if (root._dropDragActive && index === root._dropDragFromIdx)
                                return Theme.withAlpha(Theme.primary, 0.24);
                            if (dropdownEntryRow.isActive)
                                return Theme.selectedContainer;
                            if (dropdownItemArea.pressed)
                                return Theme.surfacePressed;
                            if (dropdownItemArea.containsMouse)
                                return Theme.surfaceHover;
                            return "transparent";
                        }
                        Behavior on color { ColorAnimation { duration: 100 } }

                        readonly property bool isSeparator: modelData.value === "separator"
                        readonly property bool isPinned: modelData.value === "pinned" || modelData.value === "bookmark"
                        readonly property bool isCustom: modelData.value === "custom"
                        readonly property bool isActiveDrive: modelData.value === "drive" && modelData.path && (function() {
                            const cur = root._cleanPath(String(root.targetFolderUrl));
                            return cur === modelData.path || cur.startsWith(modelData.path + "/");
                        })()
                        readonly property bool isActive: (!isCustom && root.currentFolderKey === modelData.value)
                            || isActiveDrive
                            || (modelData.value === "drives" && root._isOnDrive)

                        // Separator line
                        DDivider {
                            visible: isSeparator
                            anchors.centerIn: parent
                            inset: Theme.spacingS
                            color: Theme.outlineHeavy
                        }

                        // Normal item row (hidden for separator)
                        Row {
                            visible: !isSeparator
                            anchors.left: parent.left
                            anchors.leftMargin: Theme.spacingS
                            anchors.right: parent.right
                            anchors.rightMargin: Theme.spacingS
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: Theme.spacingS

                            Item {
                                width: 16
                                height: 16
                                anchors.verticalCenter: parent.verticalCenter

                                Image {
                                    id: sbThemeIcon
                                    anchors.fill: parent
                                    source: root.useSystemIconTheme ? root.resolveSidebarThemeIcon(modelData, root._iconThemeKey) : ""
                                    fillMode: Image.PreserveAspectFit
                                    asynchronous: true
                                    cache: true
                                    smooth: true
                                    mipmap: true
                                    sourceSize.width: 24
                                    sourceSize.height: 24
                                    visible: String(source) !== "" && status === Image.Ready
                                }

                                DankIcon {
                                    anchors.centerIn: parent
                                    name: modelData.icon || "folder"
                                    size: 14
                                    color: dropdownEntryRow.isActive
                                        ? Theme.accentOnSelectedContainer
                                        : (isPinned ? Theme.primary : Theme.onSurfaceVariant)
                                    visible: !sbThemeIcon.visible
                                }
                            }

                            StyledText {
                                text: modelData.label
                                font.pixelSize: Theme.fontSizeSmall
                                font.weight: dropdownEntryRow.isActive || isPinned ? Theme.fontWeightMedium : Theme.fontWeight
                                // "File Name Color" overrides every sidebar label; when
                                // unset DMS selectedContainer / onSurface tokens apply.
                                color: root.nameColor !== ""
                                    ? root.nameColor
                                    : (dropdownEntryRow.isActive ? Theme.onSelectedContainer : Theme.onSurface)
                                anchors.verticalCenter: parent.verticalCenter
                                elide: Text.ElideRight
                                width: parent.width - 16 - Theme.spacingS - ((modelData.value === "favorite" || modelData.value === "bookmark" || (modelData.value === "drive" && modelData.mounted && !modelData.isGvfs)) ? 24 : (root.currentFolderKey === "trash" && modelData.value === "trash") ? 44 : 0)
                            }
                        }

                        // Delete button (favorites + bookmarks)
                        Rectangle {
                            width: 22
                            height: 22
                            radius: Theme.cornerRadiusS
                            anchors.right: parent.right
                            anchors.rightMargin: Theme.spacingXS
                            anchors.verticalCenter: parent.verticalCenter
                            color: Theme.errorHover
                            visible: !isSeparator && dropdownItemArea.containsMouse && (modelData.value === "favorite" || modelData.value === "bookmark")

                            DankIcon {
                                anchors.centerIn: parent
                                name: "close"
                                size: 13
                                color: Theme.error
                            }
                        }

                        // Eject button (mounted drives)
                        Rectangle {
                            width: 22
                            height: 22
                            radius: Theme.cornerRadiusS
                            anchors.right: parent.right
                            anchors.rightMargin: Theme.spacingXS
                            anchors.verticalCenter: parent.verticalCenter
                            color: Theme.surfaceHover
                            visible: !isSeparator && dropdownItemArea.containsMouse && modelData.value === "drive" && modelData.mounted && !modelData.isGvfs

                            DankIcon {
                                anchors.centerIn: parent
                                name: "eject"
                                size: 13
                                color: Theme.onSurfaceVariant
                            }
                        }

                        MouseArea {
                            id: dropdownItemArea
                            anchors.fill: parent
                            hoverEnabled: !isSeparator
                            cursorShape: isSeparator ? Qt.ArrowCursor : Qt.PointingHandCursor
                            visible: !isSeparator

                            onClicked: mouse => {
                                // Eject button on mounted drives
                                if (modelData.value === "drive" && modelData.mounted && !modelData.isGvfs && mouse.x > parent.width - 25) {
                                    unmountProc.command = ["udisksctl", "unmount", "-b", modelData.device];
                                    unmountProc.pendingDevice = modelData.device;
                                    unmountProc.running = true;
                                    return;
                                }
                                // X button on favorites/bookmarks
                                if ((modelData.value === "favorite" || modelData.value === "bookmark") && mouse.x > parent.width - 25) {
                                    if (modelData.value === "favorite") {
                                        root.toggleFavorite(modelData.path);
                                    } else {
                                        root.removeBookmark(modelData.path);
                                    }
                                    return;
                                }
                                if (modelData.value !== "drives" && !root.sidebarPinned)
                                    folderDropdown.close();
                                if (isPinned) {
                                    root.navigateToFolder(modelData.path);
                                } else if (modelData.value === "favorite") {
                                    root.navigateToFolder(modelData.path);
                                } else if (modelData.value === "drive") {
                                    if (modelData.path && modelData.path !== "") {
                                        root.navigateToFolder(modelData.path);
                                    } else if (modelData.device) {
                                        mountProc.command = ["udisksctl", "mount", "-b", modelData.device];
                                        mountProc.pendingDevice = modelData.device;
                                        mountProc.running = true;
                                        folderDropdown.close();
                                    }
                                } else if (modelData.value === "drives") {
                                    // Refresh immediately on open so a device
                                    // plugged in a second ago shows up.
                                    lsblkProc.running = true;
                                    if (!gvfsMountProc.running) gvfsMountProc.running = true;
                                    root._rebuildDriveList();
                                    // Anchor the popup beside the "Drives" row instead of the top
                                    var mapped = dropdownEntryRow.mapToItem(folderDropdownContent, 0, 0);
                                    driveListPopup.anchorY = mapped.y;
                                    driveListPopup.open();
                                } else {
                                    // Default standard folder type
                                    var stdPath = root.resolveStandardFolderPath(modelData.value);
                                    if (stdPath !== "") {
                                        root.navigateToFolder(stdPath);
                                        // Restore correct folderType (navigateToFolder overrides to "custom")
                                        root.folderType = modelData.value;
                                        if (pluginService) {
                                            pluginService.savePluginData(pluginId, "folderType", modelData.value);
                                        }
                                    }
                                }
                            }
                        }

                        // Drag-to-reorder grip handle (separate MouseArea overlaying left 16px)
                        MouseArea {
                            id: gripDragArea
                            anchors.left: parent.left
                            anchors.top: parent.top
                            anchors.bottom: parent.bottom
                            width: 16
                            visible: !isSeparator && !isCustom
                            cursorShape: Qt.SizeAllCursor
                            preventStealing: true

                            onPressed: mouse => {
                                root._dropDragActive = true;
                                root._dropDragFromIdx = index;
                                root._dropDragToIdx = index;
                                folderDropdownFlick.interactive = false;
                            }

                            onPositionChanged: mouse => {
                                if (!root._dropDragActive) return;
                                var pt = mapToItem(folderDropdownColumn, mouse.x, mouse.y);
                                var targetIdx = root._dragTargetIdx(pt.y);
                                targetIdx = root._clampDragTarget(root._dropDragFromIdx, targetIdx);
                                if (targetIdx !== root._dropDragToIdx) {
                                    root._dropDragToIdx = targetIdx;
                                    dropIndicator.y = root._dropIndicatorY(targetIdx);
                                }
                            }

                            onReleased: {
                                root._finishDrag();
                                dropIndicator.y = 0;
                            }
                        }

                        // Empty trash button (on top of all MouseAreas)
                        Rectangle {
                            id: emptyBtnWrap
                            anchors.verticalCenter: parent.verticalCenter
                            anchors.right: parent.right
                            anchors.rightMargin: Theme.spacingXS
                            width: emptyLbl.implicitWidth + Theme.spacingS * 1.5
                            height: 22
                            radius: Theme.cornerRadiusS
                            color: emptyBtn.containsMouse ? Theme.errorHover : "transparent"
                            visible: !isSeparator && root.currentFolderKey === "trash" && modelData.value === "trash"

                            StyledText {
                                id: emptyLbl
                                anchors.centerIn: parent
                                text: i18n("Empty")
                                font.pixelSize: Theme.fontSizeSmall - 1
                                font.weight: Theme.fontWeightMedium
                                color: Theme.error
                            }

                            MouseArea {
                                id: emptyBtn
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    emptyTrashConfirm.open();
                                }
                            }
                        }
                    }
                }
            }
        }

        // Drop indicator overlay for drag-to-reorder
        Rectangle {
            id: dropIndicator
            visible: root._dropDragActive
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.leftMargin: Theme.spacingS
            anchors.rightMargin: Theme.spacingS
            height: 2
            y: 0
            color: Theme.primary
            radius: 1
            z: 10
        }

        // Empty trash confirmation dialog
        Popup {
            id: emptyTrashConfirm
            // Center inside the file browsing area (right side), not the
            // whole plugin: filesContainer starts after the sidebar.
            parent: filesContainer
            width: 240
            height: dialogColumn.implicitHeight + Theme.spacingM * 2
            x: Math.round((filesContainer.width - width) / 2)
            y: Math.round((filesContainer.height - height) / 2)
            padding: 0
            modal: true
            // No dim: the plugin is a layer-shell surface, so the overlay
            // would darken the whole file manager behind the confirmation.
            dim: false
            closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

            background: Rectangle {
                color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
                radius: Theme.cornerRadius
                border.color: Theme.withAlpha(Theme.outline, 0.15)
                border.width: 1
            }

            contentItem: Column {
                id: dialogColumn
                anchors.fill: parent
                anchors.margins: Theme.spacingM
                spacing: Theme.spacingM

                StyledText {
                    width: parent.width
                    text: i18n("Empty Trash")
                    font.pixelSize: Theme.fontSizeSmall
                    font.bold: true
                    color: Theme.surfaceText
                }

                Row {
                    width: parent.width
                    spacing: Theme.spacingS
                    layoutDirection: Qt.RightToLeft

                    DankButton {
                        text: i18n("Empty")
                        buttonHeight: 28
                        backgroundColor: Theme.error
                        textColor: "white"
                        onClicked: {
                            root.showInlineToast(i18n("Emptying trash…"), false);
                            Proc.runCommand("emptyTrash-" + Math.random(),
                                ["dms", "trash", "empty"],
                                (out, code) => {
                                if (code !== 0)
                                    root.showInlineToast(i18n("Failed to empty trash") + (out && out.trim() ? ": " + out.trim() : ""), true);
                                else
                                    root.showInlineToast(i18n("Trash emptied"), false);
                                root.refreshCurrentFolder();
                            }, 0, Proc.noTimeout);
                            emptyTrashConfirm.close();
                        }
                    }

                    DankButton {
                        text: i18n("Cancel")
                        buttonHeight: 28
                        backgroundColor: Theme.surfaceContainerHigh
                        textColor: Theme.surfaceText
                        onClicked: emptyTrashConfirm.close()
                    }
                }
            }
        }
    }
}


    // In-plugin folder picker for the idle slideshow.
    // Qt's native FolderDialog needs a real toplevel window and never opens from
    // this layer-shell surface, so browsing happens inside the plugin itself.
    Popup {
        id: slideshowFolderDialog
        parent: root
        width: Math.min(360, root.width - 16)
        height: Math.min(420, root.height - 16)
        anchors.centerIn: parent
        padding: 0
        modal: true
        dim: false
        closePolicy: Popup.CloseOnEscape

        property string currentPath: ""

        onOpened: {
            currentPath = root.slideshowPath !== ""
                ? root.slideshowPath
                : Platform.StandardPaths.writableLocation(Platform.StandardPaths.PicturesLocation).toString().replace(/^file:\/\//, "");
        }

        background: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.15)
            border.width: 1
        }

        contentItem: Column {
            anchors.fill: parent
            anchors.margins: Theme.spacingS
            spacing: Theme.spacingXS

            Row {
                width: parent.width
                spacing: 4
                DankIcon {
                    name: "drive_file_move"; size: 16
                    anchors.verticalCenter: parent.verticalCenter
                    color: Theme.surfaceText
                }
                StyledText {
                    // Leave room for the icon, both 26px buttons and the spacing.
                    width: parent.width - 84
                    anchors.verticalCenter: parent.verticalCenter
                    text: i18n("Image Folder")
                    font.pixelSize: Theme.fontSizeSmall
                    font.bold: true
                    color: Theme.surfaceText
                }
                Item {
                    width: 26; height: 26
                    anchors.verticalCenter: parent.verticalCenter
                    DankIcon { anchors.centerIn: parent; name: "arrow_upward"; size: 16; color: Theme.surfaceVariantText }
                    MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            var base = slideshowFolderDialog.currentPath.replace(/\/+$/, "");
                            var idx = base.lastIndexOf("/");
                            if (idx > 0) slideshowFolderDialog.currentPath = base.substring(0, idx);
                        }
                    }
                }
                Item {
                    width: 26; height: 26
                    anchors.verticalCenter: parent.verticalCenter
                    DankIcon { anchors.centerIn: parent; name: "close"; size: 16; color: Theme.surfaceVariantText }
                    MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: slideshowFolderDialog.close()
                    }
                }
            }

            StyledText {
                width: parent.width
                text: slideshowFolderDialog.currentPath
                font.pixelSize: Theme.fontSizeSmall - 2
                color: Theme.surfaceVariantText
                elide: Text.ElideMiddle
            }

            Rectangle {
                width: parent.width
                height: 1
                color: Theme.withAlpha(Theme.outline, 0.2)
            }

            ListView {
                id: slideshowPickView
                width: parent.width
                height: parent.height - y - 34
                clip: true
                model: FolderListModel {
                    id: slideshowPickModel
                    folder: "file://" + slideshowFolderDialog.currentPath
                    showDirs: true
                    showFiles: false
                    showDotAndDotDot: false
                    showHidden: false
                    showDirsFirst: true
                    sortField: FolderListModel.Name
                    sortCaseSensitive: false
                }
                delegate: Rectangle {
                    width: slideshowPickView.width
                    height: 26
                    radius: 4
                    color: pickMouse.containsMouse ? Theme.withAlpha(Theme.primary, 0.1) : "transparent"
                    Row {
                        anchors.fill: parent
                        anchors.leftMargin: 6
                        spacing: 6
                        DankIcon {
                            name: "folder"; size: 14
                            anchors.verticalCenter: parent.verticalCenter
                            color: Theme.primary
                        }
                        StyledText {
                            width: parent.width - 24
                            anchors.verticalCenter: parent.verticalCenter
                            text: fileName
                            font.pixelSize: Theme.fontSizeSmall - 2
                            color: Theme.surfaceText
                            elide: Text.ElideRight
                        }
                    }
                    MouseArea {
                        id: pickMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: slideshowFolderDialog.currentPath = decodeURIComponent(String(filePath).replace(/^file:\/\//, ""))
                    }
                }
            }

            DankButton {
                width: parent.width
                text: i18n("Use This Folder")
                buttonHeight: 28
                backgroundColor: Theme.primary
                textColor: Theme.onPrimary
                onClicked: {
                    root.slideshowPath = slideshowFolderDialog.currentPath;
                    if (pluginService)
                        pluginService.savePluginData(pluginId, "slideshowPath", root.slideshowPath);
                    slideshowFolderDialog.close();
                }
            }
        }
    }

    // Drive list popup (opened from folderDropdown "Drives" entry)
    Popup {
        id: driveListPopup
        parent: folderDropdownContent
        property real anchorY: 0
        width: 320
        height: Math.min(driveListColumn.implicitHeight + Theme.spacingS * 2, 400)
        padding: 0
        x: folderDropdown.width + 4
        y: Math.max(4, Math.min(anchorY, folderDropdownContent.height - height - 8))
        modal: false
        dim: false
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

        // Keep the list live while it is open: a phone or USB stick plugged in
        // (or unplugged) updates within one poll interval.
        onOpened: {
            lsblkProc.running = true;
            if (!gvfsMountProc.running) gvfsMountProc.running = true;
        }
        Timer {
            interval: 2000
            repeat: true
            running: driveListPopup.opened
            onTriggered: {
                lsblkProc.running = true;
                if (!gvfsMountProc.running) gvfsMountProc.running = true;
            }
        }

        enter: Transition {
            enabled: !Theme.reduceMotion
            NumberAnimation {
                property: "opacity"
                from: 0
                to: 1
                duration: Theme.expressiveDurations.expressiveFastEffects
                easing.type: Easing.BezierSpline
                easing.bezierCurve: Theme.expressiveCurves.expressiveFastEffects
            }
        }

        exit: Transition {
            enabled: !Theme.reduceMotion
            NumberAnimation {
                property: "opacity"
                from: 1
                to: 0
                duration: Theme.expressiveDurations.expressiveFastEffects
                easing.type: Easing.BezierSpline
                easing.bezierCurve: Theme.expressiveCurves.expressiveFastEffects
            }
        }

        background: Rectangle {
            // Color follows the Popup Color setting (empty = DMS surface)
            color: root._dmsMenuSurface
            radius: Theme.windowRadius
            border.color: root._dmsMenuBorder
            border.width: root._dmsMenuBorderWidth

            DmsCommon.ElevationShadow {
                anchors.fill: parent
                z: -1
                level: Theme.elevationLevel2
                targetRadius: parent.radius
                targetColor: "transparent"
                shadowEnabled: Theme.elevationEnabled
            }
        }

        contentItem: Column {
            id: driveListColumn
            anchors.fill: parent
            anchors.margins: Theme.spacingS
            spacing: Theme.groupedListGap

            StyledText {
                text: i18n("Drives")
                font.pixelSize: Theme.fontSizeSmall - 1
                font.weight: Theme.fontWeightMedium
                color: Theme.onSurfaceVariant
                height: 24
                leftPadding: Theme.spacingS
                verticalAlignment: Text.AlignVCenter
            }

            DDivider {
                inset: Theme.spacingS
                color: Theme.outlineHeavy
            }

            Repeater {
                model: root.driveListModel

                delegate: Rectangle {
                    id: driveDelegateRoot
                    width: parent.width
                    height: 36
                    radius: Theme.cornerRadiusM
                    color: driveItemArea.pressed
                        ? Theme.surfacePressed
                        : (driveItemArea.containsMouse ? Theme.surfaceHover : "transparent")
                    Behavior on color { ColorAnimation { duration: 100 } }

                    readonly property var _d: modelData
                    // "222G / 1.6T" when free space is known, otherwise raw size
                    readonly property string sizeText:
                        modelData.avail > 0 && modelData.sizeBytes > 0
                            ? root.formatSizeShort(modelData.avail) + " / " + root.formatSizeShort(modelData.sizeBytes)
                            : modelData.size

                    // Icon — left side
                    Item {
                        id: driveDelIcon
                        width: 16
                        height: 16
                        x: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter

                        Image {
                            id: driveThemeIcon
                            anchors.fill: parent
                            source: root.useSystemIconTheme
                                ? root.resolveSidebarThemeIcon({ value: "drive", icon: modelData.icon || "hard_drive" }, root._iconThemeKey)
                                : ""
                            fillMode: Image.PreserveAspectFit
                            asynchronous: true
                            cache: true
                            smooth: true
                            mipmap: true
                            sourceSize.width: 24
                            sourceSize.height: 24
                            visible: String(source) !== "" && status === Image.Ready
                        }

                        DankIcon {
                            anchors.centerIn: parent
                            name: modelData.icon || "hard_drive"
                            size: 14
                            color: modelData.mounted ? Theme.primary : Theme.surfaceVariantText
                            visible: !driveThemeIcon.visible
                        }
                    }

                    // Free / total size — right side (red when less than 1 GB free)
                    StyledText {
                        id: driveDelSize
                        anchors.right: parent.right
                        anchors.rightMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        text: driveDelegateRoot.sizeText
                        font.pixelSize: Theme.fontSizeSmall - 2
                        color: modelData.avail > 0 && modelData.avail < 1073741824 ? Theme.error : Theme.surfaceVariantText
                        visible: driveDelegateRoot.sizeText !== ""
                    }

                    // Label + subtitle — middle, filling remaining space
                    Column {
                        anchors.left: driveDelIcon.right
                        anchors.leftMargin: Theme.spacingS
                        anchors.right: driveDelSize.visible ? driveDelSize.left : parent.right
                        anchors.rightMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 1
                        clip: true

                        StyledText {
                            text: modelData.label
                            font.pixelSize: Theme.fontSizeSmall
                            font.bold: true
                            color: modelData.mounted ? Theme.surfaceText : Theme.surfaceVariantText
                            elide: Text.ElideRight
                            width: parent.width
                        }

                        StyledText {
                            text: modelData.mounted ? modelData.path : (modelData.device + " · " + i18n("unmounted"))
                            font.pixelSize: Theme.fontSizeSmall - 2
                            color: Theme.surfaceVariantText
                            opacity: 0.7
                            elide: Text.ElideRight
                            width: parent.width
                        }
                    }

                    MouseArea {
                        id: driveItemArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (modelData.mounted && modelData.path && modelData.path !== "") {
                                driveListPopup.close();
                                if (!root.sidebarPinned) folderDropdown.close();
                                root._currentDriveInfo = { label: modelData.label, path: modelData.path, icon: modelData.icon || "hard_drive" };
                                root.navigateToFolder(modelData.path);
                                root._isOnDrive = true;
                                buildFolderDropdownModel();
                            } else if (modelData.device) {
                                driveListPopup.close();
                                mountProc.command = ["udisksctl", "mount", "-b", modelData.device];
                                mountProc.pendingDevice = modelData.device;
                                mountProc.running = true;
                            }
                        }
                    }
                }
            }

            Item { height: 4; width: 1 }
        }
    }

    // Create Dropdown Menu (DMS Wayland overlay)
    DContextMenu {
        id: createDropdown

        readonly property bool opened: openState
        function close() { hide(); }

        layerNamespace: "dms:filemanager-context-menu"
        keyboardNavigable: true
        minMenuWidth: 180

        menuItems: {
            void root._i18nToken;
            return [
                {
                    type: "item",
                    icon: "create_new_folder",
                    text: i18n("New Folder"),
                    action: function() { root.openCreateModal(true); }
                },
                {
                    type: "item",
                    icon: "note_add",
                    text: i18n("New Document"),
                    action: function() { root.openCreateModal(false); }
                },
                {
                    type: "item",
                    icon: "add_to_home_screen",
                    text: i18n("New App"),
                    action: function() { createAppDialog.show(); }
                }
            ];
        }
    }



    // Sort By Dropdown Popup
    Popup {
        id: sortByDropdown
        parent: sortByBtn
        width: 140
        height: sortByDropdownColumn.implicitHeight + Theme.spacingS * 2
        padding: 0
        modal: true
        dim: false
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        x: sortByBtn.width - sortByDropdown.width
        y: root.headerPosition === "bottom" ? -height - 4 : sortByBtn.height + 4

        background: Rectangle {
            color: "transparent"
        }

        contentItem: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.15)
            border.width: 1

            Column {
                id: sortByDropdownColumn
                anchors.fill: parent
                anchors.margins: Theme.spacingS
                spacing: 2

                        Repeater {
                            model: root._sortOptions

                    delegate: Rectangle {
                        width: parent.width
                        height: 28
                        radius: Theme.cornerRadius - 2
                        color: sortByArea.containsMouse 
                            ? Theme.withAlpha(Theme.primary, 0.15) 
                            : "transparent"

                        Row {
                            anchors.left: parent.left
                            anchors.leftMargin: Theme.spacingS
                            anchors.right: parent.right
                            anchors.rightMargin: Theme.spacingS
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: Theme.spacingS

                            DankIcon {
                                name: modelData.icon
                                size: 14
                                color: root.sortBy === modelData.value ? Theme.primary : Theme.surfaceText
                                anchors.verticalCenter: parent.verticalCenter
                            }

                            StyledText {
                                text: modelData.label
                                font.pixelSize: Theme.fontSizeSmall
                                font.bold: root.sortBy === modelData.value
                                color: root.sortBy === modelData.value ? Theme.primary : Theme.surfaceText
                                anchors.verticalCenter: parent.verticalCenter
                                elide: Text.ElideRight
                            }
                        }

                        MouseArea {
                            id: sortByArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                sortByDropdown.close();
                                if (pluginService) {
                                    pluginService.savePluginData(pluginId, "sortBy", modelData.value);
                                }
                            }
                        }
                    }
                }
            }
        }
    }



    // Filter Dropdown Popup
    Popup {
        id: filterDropdown
        parent: filterBtn
        width: 160
        height: filterDropdownColumn.implicitHeight + Theme.spacingS * 2
        padding: 0
        modal: true
        dim: false
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        x: filterBtn.width - filterDropdown.width
        y: root.headerPosition === "bottom" ? -height - 4 : filterBtn.height + 4
 
        background: Rectangle {
            color: "transparent"
        }
 
        contentItem: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.15)
            border.width: 1

            Column {
                id: filterDropdownColumn
                anchors.fill: parent
                anchors.margins: Theme.spacingS
                spacing: 4
 
                // Section 1: File Type
                StyledText {
                    text: i18n("File Type")
                    font.pixelSize: Theme.fontSizeSmall - 1
                    font.bold: true
                    color: Theme.surfaceVariantText
                    anchors.left: parent.left
                    anchors.leftMargin: Theme.spacingS
                }
 
                        Repeater {
                            model: root._fileTypeOptions
 
                    delegate: Rectangle {
                        width: parent.width
                        height: 24
                        radius: Theme.cornerRadius - 2
                        color: typeArea.containsMouse ? Theme.withAlpha(Theme.primary, 0.15) : "transparent"
 
                        Row {
                            anchors.left: parent.left
                            anchors.leftMargin: Theme.spacingS
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: Theme.spacingS
 
                            DankIcon {
                                name: modelData.icon
                                size: 12
                                color: root.filterType === modelData.value ? Theme.primary : Theme.surfaceText
                                anchors.verticalCenter: parent.verticalCenter
                            }
 
                            StyledText {
                                text: modelData.label
                                font.pixelSize: Theme.fontSizeSmall - 1
                                font.bold: root.filterType === modelData.value
                                color: root.filterType === modelData.value ? Theme.primary : Theme.surfaceText
                                anchors.verticalCenter: parent.verticalCenter
                            }
                        }
 
                        MouseArea {
                            id: typeArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                root.filterType = modelData.value;
                                filterDropdown.close();
                            }
                        }
                    }
                }
 
                Rectangle {
                    width: parent.width
                    height: 1
                    color: Theme.withAlpha(Theme.outline, 0.1)
                }
 
                // Section 2: Time
                StyledText {
                    text: i18n("Time Modified")
                    font.pixelSize: Theme.fontSizeSmall - 1
                    font.bold: true
                    color: Theme.surfaceVariantText
                    anchors.left: parent.left
                    anchors.leftMargin: Theme.spacingS
                }
 
                        Repeater {
                            model: root._timeFilterOptions

                    delegate: Rectangle {
                        width: parent.width
                        height: 24
                        radius: Theme.cornerRadius - 2
                        color: timeArea.containsMouse ? Theme.withAlpha(Theme.primary, 0.15) : "transparent"

                        Row {
                            anchors.left: parent.left
                            anchors.leftMargin: Theme.spacingS
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: Theme.spacingS

                            DankIcon {
                                name: modelData.icon
                                size: 12
                                color: root.filterTime === modelData.value ? Theme.primary : Theme.surfaceText
                                anchors.verticalCenter: parent.verticalCenter
                            }
 
                            StyledText {
                                text: modelData.label
                                font.pixelSize: Theme.fontSizeSmall - 1
                                font.bold: root.filterTime === modelData.value
                                color: root.filterTime === modelData.value ? Theme.primary : Theme.surfaceText
                                anchors.verticalCenter: parent.verticalCenter
                            }
                        }
 
                        MouseArea {
                            id: timeArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                root.filterTime = modelData.value;
                                filterDropdown.close();
                            }
                        }
                    }
                }

                Rectangle {
                    width: parent.width
                    height: 1
                    color: Theme.withAlpha(Theme.outline, 0.1)
                }

                // Show Hidden Files toggle
                Rectangle {
                    width: parent.width
                    height: 28
                    radius: Theme.cornerRadius - 2
                    color: hiddenArea.containsMouse ? Theme.withAlpha(Theme.primary, 0.15) : "transparent"

                    Row {
                        anchors.left: parent.left
                        anchors.leftMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: Theme.spacingS

                        DankIcon {
                            name: root.showHidden ? "visibility" : "visibility_off"
                            size: 14
                            color: root.showHidden ? Theme.primary : Theme.surfaceText
                            anchors.verticalCenter: parent.verticalCenter
                        }

                        StyledText {
                            text: i18n("Show Hidden Files")
                            font.pixelSize: Theme.fontSizeSmall - 1
                            font.bold: root.showHidden
                            color: root.showHidden ? Theme.primary : Theme.surfaceText
                            anchors.verticalCenter: parent.verticalCenter
                        }
                    }

                    MouseArea {
                        id: hiddenArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            root.showHidden = !root.showHidden;
                            if (pluginService)
                                pluginService.savePluginData(pluginId, "showHidden", root.showHidden);
                            filterDropdown.close();
                        }
                    }
                }
            }
        }
    }

    // Drive list for picker Mounts popup
    property var _driveEntries: []
    // Non-block-device mounts (MTP phones, cameras, network shares) live under
    // gvfs and are invisible to lsblk — collected separately by gvfsMountProc.
    property var _gvfsEntries: []
    property var driveListModel: []

    function _mergedDriveEntries() {
        return root._driveEntries.concat(root._gvfsEntries);
    }

    function _rebuildDriveList() {
        var list = [];
        var merged = root._mergedDriveEntries();
        for (var i = 0; i < merged.length; i++) {
            var de = merged[i];
            if (de.label === "Windows") continue;
            list.push({
                label: de.label,
                path: de.path,
                device: de.device,
                mounted: de.mounted,
                icon: de.icon,
                size: de.size || "",
                sizeBytes: root.parseLsblkSize(de.size || ""),
                fstype: de.fstype || "",
                avail: (de.mounted && de.path && root._driveAvail[de.path]) ? root._driveAvail[de.path] : 0
            });
        }
        root.driveListModel = list;
    }

    Process {
        id: lsblkProc
        command: ["lsblk", "-o", "NAME,FSTYPE,MOUNTPOINT,LABEL,SIZE,TYPE", "-J"]
        stdout: StdioCollector { id: lsblkOut }
        onExited: function(exitCode, exitStatus) {
            if (exitCode !== 0 || lsblkOut.text.trim() === "") return;
            var json, result = [];
            try { json = JSON.parse(lsblkOut.text); } catch (e) { return; }
            var devices = json.blockdevices || [];
            for (var di = 0; di < devices.length; di++)
                root._scanDevice(devices[di], result);
            root._driveEntries = result;
            // Rebuild dropdown model with latest drive data (mounted + unmounted)
            buildFolderDropdownModel();
            root._rebuildDriveList();
            // Fetch available (free) space for mounted mountpoints
            dfProc.running = true;
        }
    }

    // gvfs mounts (MTP phones / cameras / network) — queried through native `gio` CLI
    // so we get the real FUSE mount point and friendly name without lsblk or python3.
    property var _gvfsAutoMountAttempted: ({})
    property var _gvfsPendingMounts: []

    Process {
        id: gvfsMountProc
        command: ["env", "LC_ALL=C", "gio", "mount", "-li"]
        stdout: StdioCollector { id: gvfsOut }
        onExited: function(exitCode) {
            if (exitCode !== 0) return;
            const vols = [];
            const mounts = [];
            let curVol = null;
            let curMnt = null;
            const lines = String(gvfsOut.text || "").split("\n");
            for (const line of lines) {
                const indent = line.search(/\S/);
                if (indent < 0) continue;
                if (/^\s*Drive\(\d+\):/.test(line)) {
                    curVol = null;
                    curMnt = null;
                    continue;
                }
                const vm = line.match(/^\s*Volume\(\d+\):\s*(.+)$/);
                if (vm) {
                    curVol = { indent: indent, name: vm[1].trim(), uri: "", canMount: false, hasMount: false };
                    vols.push(curVol);
                    curMnt = null;
                    continue;
                }
                const mm = line.match(/^\s*Mount\(\d+\):\s*(.+?)\s*->\s*(\S+)\s*$/);
                if (mm) {
                    if (curVol && indent > curVol.indent)
                        curVol.hasMount = true;
                    else
                        curVol = null;
                    curMnt = { indent: indent, name: mm[1].trim(), uri: mm[2].trim() };
                    mounts.push(curMnt);
                    continue;
                }
                if (curMnt && indent > curMnt.indent) {
                    const dl = line.match(/^\s*default_location=(\S+)/);
                    if (dl) curMnt.uri = dl[1].trim();
                } else if (curVol && indent > curVol.indent) {
                    curMnt = null;
                    const ar = line.match(/^\s*activation_root=(\S+)/);
                    if (ar) curVol.uri = ar[1].trim();
                    if (/^\s*can_mount=1\b/.test(line)) curVol.canMount = true;
                }
            }

            const vnames = ({});
            for (const vol of vols) {
                if (!vol.uri) continue;
                vnames[vol.uri] = vol.name || "";
                const vScheme = vol.uri.split(":")[0];
                if (!vol.hasMount && vol.canMount && (vScheme === "mtp" || vScheme === "afc" || vScheme === "gphoto2")) {
                    if (!root._gvfsAutoMountAttempted[vol.uri]) {
                        root._gvfsAutoMountAttempted[vol.uri] = true;
                        Proc.runCommand("gvfsMount-" + Math.random(), ["gio", "mount", vol.uri], function() {
                            if (!gvfsMountProc.running) gvfsMountProc.running = true;
                        });
                    }
                }
            }

            const pending = [];
            for (const m of mounts) {
                if (!m.uri || m.uri.startsWith("file://")) continue;
                let nm = m.name || "";
                if ((nm.toLowerCase() === "mtp" || nm.toLowerCase() === "afc" || nm.toLowerCase() === "gphoto2") && vnames[m.uri])
                    nm = vnames[m.uri];
                pending.push({ name: nm, uri: m.uri });
            }

            if (pending.length === 0) {
                root._gvfsPendingMounts = [];
                root._gvfsEntries = [];
                root._rebuildDriveList();
                buildFolderDropdownModel();
                return;
            }

            root._gvfsPendingMounts = pending;
            if (!gvfsInfoProc.running) {
                gvfsInfoProc.command = ["env", "LC_ALL=C", "gio", "info", "-a", "standard::name"].concat(pending.map(p => p.uri));
                gvfsInfoProc.running = true;
            }
        }
    }

    Process {
        id: gvfsInfoProc
        stdout: StdioCollector { id: gvfsInfoOut }
        onExited: function() {
            const uriToPath = ({});
            let curUri = "";
            for (const line of String(gvfsInfoOut.text || "").split("\n")) {
                const um = line.match(/^uri:\s*(\S+)/);
                if (um) {
                    curUri = um[1].trim();
                    continue;
                }
                const lm = line.match(/^local path:\s*(.+)$/);
                if (lm && curUri) {
                    const lp = lm[1].trim();
                    uriToPath[curUri] = lp;
                    uriToPath[curUri.replace(/\/+$/, "")] = lp;
                }
            }

            const seen = ({});
            const orderedPaths = [];
            for (const item of root._gvfsPendingMounts) {
                const uri = item.uri;
                const p = uriToPath[uri] || uriToPath[uri.replace(/\/+$/, "")] || "";
                if (!p) continue;
                const scheme = String(uri).split(":")[0];
                let icon = "drive";
                if (scheme === "mtp" || scheme === "afc" || scheme === "gphoto2")
                    icon = "smartphone";
                else if (scheme === "smb" || scheme === "sftp" || scheme === "nfs")
                    icon = "folder_shared";
                const nm = item.name || p.split("/").pop() || "Drive";
                const entry = {
                    label: nm,
                    path: p,
                    device: uri,
                    mounted: true,
                    icon: icon,
                    size: "",
                    fstype: "gvfs"
                };
                if (!seen[p]) {
                    seen[p] = entry;
                    orderedPaths.push(p);
                } else {
                    const prevLow = String(seen[p].label || "").toLowerCase();
                    const curLow = nm.toLowerCase();
                    if ((prevLow === "mtp" || prevLow === "afc" || prevLow === "gphoto2")
                            && curLow !== "mtp" && curLow !== "afc" && curLow !== "gphoto2") {
                        seen[p] = entry;
                    }
                }
            }
            const list = [];
            for (const p of orderedPaths)
                list.push(seen[p]);
            root._gvfsEntries = list;
            root._rebuildDriveList();
            buildFolderDropdownModel();
        }
    }

    // AppImage icon extraction — dedicated declarative Process (dmsconky
    // launcher mechanism; immune to Proc.runCommand callback quirks)
    Process {
        id: appIconExtractProc
        command: []
        stdout: StdioCollector {
            id: appIconExtractCollector
            onStreamFinished: root._handleAppIconExtracted(appIconExtractCollector.text)
        }
    }

    // Available-space lookup: mountpoint -> free bytes (populated by dfProc)
    property var _driveAvail: ({})

    Process {
        id: dfProc
        command: ["df", "-B1", "--output=target,avail"]
        stdout: StdioCollector { id: dfOut }
        onExited: function(exitCode, exitStatus) {
            if (exitCode !== 0 || dfOut.text.trim() === "") return;
            var map = {};
            var lines = dfOut.text.split("\n");
            for (var i = 1; i < lines.length; i++) { // skip header line
                var m = lines[i].match(/^(.+)\s+(\d+)\s*$/);
                if (m) map[m[1].replace(/\s+$/, "")] = parseInt(m[2]); // trim df column padding
            }
            root._driveAvail = map;
            root._rebuildDriveList();
        }
    }

    // ── Idle slideshow ───────────────────────────────────────────────────────
    // After the configured idle period, play images from the chosen folder
    // inside the plugin's file area via native Wayland IdleMonitor + Qt FolderListModel.
    IdleMonitor {
        id: slideshowIdleMonitor
        enabled: root.slideshowEnabled && root.slideshowPath !== ""
        timeout: Math.max(5, root.slideshowIdleMinutes * 60)
        respectInhibitors: false
        onIsIdleChanged: {
            if (isIdle && enabled)
                root._startSlideshow();
            else if (!isIdle)
                root._stopSlideshow();
        }
    }

    FolderListModel {
        id: slideshowFolderModel
        folder: (root.slideshowEnabled && root.slideshowPath !== "")
            ? Qt.resolvedUrl("file://" + root._cleanPath(root.slideshowPath))
            : ""
        showDirs: false
        showFiles: true
        showDotAndDotDot: false
        sortField: FolderListModel.Name
        sortCaseSensitive: false
        nameFilters: [
            "*.jpg", "*.jpeg", "*.png", "*.gif", "*.webp", "*.bmp", "*.svg", "*.avif",
            "*.JPG", "*.JPEG", "*.PNG", "*.GIF", "*.WEBP", "*.BMP", "*.SVG", "*.AVIF"
        ]
        onStatusChanged: {
            if (status === FolderListModel.Ready && root._slideshowPending)
                root._launchSlideshowFromModel();
        }
    }

    function _launchSlideshowFromModel() {
        root._slideshowPending = false;
        const list = [];
        for (let i = 0; i < slideshowFolderModel.count; i++) {
            const fp = slideshowFolderModel.get(i, "filePath");
            if (fp !== undefined && fp !== null)
                list.push(root._cleanPath(String(fp)));
        }
        if (list.length === 0)
            return;
        root._idlePreviewActive = true;
        previewPopup._startIdlePlayback(list);
    }

    function _restartIdleTimer() {}

    function _notifyUserActivity() {
        if (root._idlePreviewActive)
            _stopSlideshow();
    }

    function _startSlideshow() {
        if (!slideshowEnabled || slideshowPath === "" || previewPopup.visible)
            return;
        root._slideshowPending = true;
        if (slideshowFolderModel.status === FolderListModel.Ready)
            root._launchSlideshowFromModel();
    }

    function _stopSlideshow() {
        _slideshowPending = false;
        if (!root._idlePreviewActive)
            return;
        root._idlePreviewActive = false;
        previewPopup._stopIdlePlayback();
    }

    onSlideshowEnabledChanged: {
        if (!slideshowEnabled)
            _stopSlideshow();
    }
    onSlideshowPathChanged: {
        _stopSlideshow();
    }
    onSlideshowIdleMinutesChanged: {}

    // Do not keep showing images over the lock screen.
    Connections {
        target: typeof IdleService !== "undefined" ? IdleService : null
        function onIsShellLockedChanged() {
            if (target.isShellLocked)
                root._stopSlideshow();
        }
    }

    Process {
        id: mountProc
        property string pendingDevice: ""
        stdout: StdioCollector {}
        stderr: StdioCollector { id: mountErrCollector }
        onExited: function(exitCode, exitStatus) {
            if (exitCode === 0 && mountProc.pendingDevice)
                rescanTimer.start();
            else if (exitCode !== 0) {
                var msg = mountErrCollector.text.trim();
                if (msg.length > 140) msg = msg.substring(0, 140) + "…";
                ToastService.showToast(i18n("Mount failed") + (msg ? ": " + msg : ""), ToastService.levelError);
            }
            mountProc.pendingDevice = "";
        }
    }

    Process {
        id: unmountProc
        property string pendingDevice: ""
        stdout: StdioCollector {}
        stderr: StdioCollector { id: unmountErrCollector }
        onExited: function(exitCode, exitStatus) {
            if (exitCode === 0 && unmountProc.pendingDevice)
                rescanTimer.start();
            else if (exitCode !== 0) {
                var msg = unmountErrCollector.text.trim();
                if (msg.length > 140) msg = msg.substring(0, 140) + "…";
                ToastService.showToast(i18n("Unmount failed") + (msg ? ": " + msg : ""), ToastService.levelError);
            }
            unmountProc.pendingDevice = "";
        }
    }

    // Aggregated trash listing via native DMS Go CLI (home trash + volume trashes).
    // Runs only while the Trash view is open.
    Process {
        id: trashListProc
        command: ["dms", "trash", "list", "--json"]
        stdout: StdioCollector { id: trashListOut }
        stderr: StdioCollector { id: trashListErr }
        onExited: function(exitCode, exitStatus) {
            if (exitCode === 0) {
                try {
                    const arr = JSON.parse(trashListOut.text || "[]");
                    const mapped = [];
                    if (Array.isArray(arr)) {
                        for (const e of arr) {
                            if (!e || !e.filesPath) continue;
                            mapped.push({
                                path: e.filesPath,
                                name: e.name || "",
                                isDir: !!e.isDir,
                                size: Number(e.size) || 0,
                                mtime: e.deletionDate ? Math.floor(new Date(e.deletionDate).getTime() / 1000) : 0,
                                root: e.trashDir || "",
                                infoPath: e.infoPath || "",
                                originalPath: e.originalPath || ""
                            });
                        }
                    }
                    root._trashEntries = mapped;
                } catch (e) {
                    root._trashEntries = [];
                }
            } else {
                root._trashEntries = [];
            }
            if (root.currentFolderKey === "trash")
                root.updateFilteredModel();
            if (root._trashReloadQueued) {
                root._trashReloadQueued = false;
                root.reloadTrash();
            }
        }
    }

    // gio trash runner — reports failures as toast, escalates permission
    // errors to a polkit-elevated permanent delete
    Process {
        id: trashProc
        stdout: StdioCollector {}
        stderr: StdioCollector { id: trashErrCollector }
        onExited: function(exitCode, exitStatus) {
            const paths = root._pendingTrashPaths;
            root._pendingTrashPaths = [];
            if (exitCode === 0 || paths.length === 0) {
                if (exitCode === 0) {
                    if (paths.length >= 10)
                        ToastService.showToast(i18n("Deleted %1 items").arg(paths.length), ToastService.levelInfo);
                    // Drop the trashed entries from the current view.
                    root.refreshCurrentFolder();
                }
                return;
            }
            var err = trashErrCollector.text.trim();
            if (/Permission denied|Operation not permitted|Access denied/i.test(err)) {
                root._elevatedDeletePaths = paths;
                // NoNewPrivs sessions (niri --session hardening) break setuid
                // pkexec. Ask the root systemd manager to run the delete —
                // polkit still gates it, no setuid involved anywhere.
                pkexecDelProc.command = ["systemd-run", "--system", "--collect",
                    "--unit=dms-elevdel-" + Math.random().toString(36).slice(2, 8),
                    "rm", "-rf", "--"].concat(paths);
                pkexecDelProc.running = true;
            } else {
                if (err.length > 140) err = err.substring(0, 140) + "…";
                ToastService.showToast(i18n("Move to Trash failed") + (err ? ": " + err : ""), ToastService.levelError);
            }
        }
    }

    // Elevated permanent delete fallback (password prompt via polkit)
    Process {
        id: pkexecDelProc
        stdout: StdioCollector {}
        stderr: StdioCollector { id: pkDelErrCollector }
        onExited: function(exitCode, exitStatus) {
            root._elevatedDeletePaths = [];
            if (exitCode === 0) {
                ToastService.showToast(i18n("Deleted with administrator privileges"), ToastService.levelInfo);
                return;
            }
            var err = pkDelErrCollector.text.trim();
            if (/not authorized|access denied|authentication required/i.test(err)) {
                ToastService.showToast(i18n("Authentication failed or cancelled"), ToastService.levelInfo);
            } else if (/agent/i.test(err)) {
                ToastService.showToast(i18n("No polkit authentication agent, use sudo in a terminal"), ToastService.levelError);
            } else {
                if (err.length > 140) err = err.substring(0, 140) + "…";
                ToastService.showToast(i18n("Delete failed") + (err ? ": " + err : ""), ToastService.levelError);
            }
        }
    }

    // Paste / transfer worker: runs cp/mv/ln/wl-paste queue sequentially
    Process {
        id: pasteProc
        stderr: SplitParser {
            onRead: data => {
                root._pasteStderr = (root._pasteStderr + data).slice(-400);
            }
        }
        onExited: function(exitCode, exitStatus) {
            if (root._pasteImageMode) {
                root._pasteImageMode = false;
                if (exitCode === 0) {
                    root.pasteOkCount++;
                } else {
                    root.pasteFailCount++;
                    root._pasteErrors.push(root.pasteCurrentName);
                    root._pasteLastError = root._pasteStderr.trim().split("\n").pop() || ("exit " + exitCode);
                }
                root.pasteDone = 1;
                root._finishPaste(exitCode);
                return;
            }
            if (root.pastePhase === "cancelled") {
                root._pasteQueue = [];
                root._finishPaste(0);
                return;
            }
            const job = root._pasteQueue[root._pasteIndex];
            if (exitCode === 0) {
                root.pasteOkCount++;
            } else {
                root.pasteFailCount++;
                if (job)
                    root._pasteErrors.push(job.src);
                root._pasteLastError = root._pasteStderr.trim().split("\n").pop() || ("exit " + exitCode);
            }
            root._pasteIndex++;
            root.pasteDone = root._pasteIndex;
            root._runNextPasteJob();
        }
    }

    // Keeps the finished-state pill visible for a moment before hiding it
    Timer {
        id: pasteDoneTimer
        interval: 1200
        repeat: false
        onTriggered: { root.pasteActive = false; }
    }

    Timer {
        id: rescanTimer
        interval: 400
        repeat: false
        onTriggered: { lsblkProc.running = true; }
    }

    function _scanDevice(dev, result) {
        if (dev.type === "disk" && dev.children) {
            for (var ci = 0; ci < dev.children.length; ci++)
                root._scanDevice(dev.children[ci], result);
            return;
        }
        if (dev.type !== "part" && dev.type !== "crypt") return;
        if (!dev.fstype || dev.fstype === "") return;
        if (dev.fstype === "swap") return;
        if (dev.fstype === "vfat" && dev.mountpoint === "/boot/efi") return;
        // Skip mounted system partitions not under user-accessible mount points
        if (dev.mountpoint && dev.mountpoint.indexOf("/media/") !== 0 && dev.mountpoint.indexOf("/run/media/") !== 0 && dev.mountpoint.indexOf("/mnt/") !== 0) return;

        var dispName = dev.label;
        if (!dispName && dev.mountpoint)
            dispName = dev.mountpoint.split("/").filter(function(s) { return s !== ""; }).pop() || dev.name;
        if (!dispName)
            dispName = dev.name;
        var mounted = !!dev.mountpoint;
        var fs = dev.fstype || "";
        var icon = "hard_drive";
        result.push({ label: dispName, path: dev.mountpoint || "", device: "/dev/" + dev.name, mounted: mounted, icon: icon, size: dev.size || "" });
    }

    // _scanDrives removed — lsblk runs on driveScanTimer

    // ── File Preview Popup (Space key) ────────────────────────────────────────
    Shortcut {
        sequence: "Ctrl+S"
        enabled: previewPopup.opened && previewPopup.isText
                 && (!previewPopup.isMarkdown || previewPopup._mdEditMode)
        onActivated: previewPopup._saveTextFile()
    }
    Popup {
        id: previewPopup
        width: root.width
        height: root.height
        modal: true
        dim: false
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        onClosed: {
            root._previewBusy = false;
            keyHandler.forceActiveFocus();
            crossFadeAnim.stop();
            _effectActive = false;
            _effectiveTransition = "";
            _transitionProgress = 0;
            nextImg.source = "";
            mediaPlayer.stop();
            _slideshowRunning = false;
            slideshowTimer.stop();
            if (_idleMode) {
                _idleMode = false;
                _idlePlaylist = [];
                slideshowTimer.interval = 30000;
                root._idlePreviewActive = false;
                root._restartIdleTimer();
            }
            // Reset text state. Do NOT clear textFileLoader.path — that
            // starts an async load from "" whose onLoadFailed can race with
            // the next onFilePathChanged, corrupting _textContent.
            _textContent = "";
            _textLoading = false;
            textLoadTimer.stop();
            currentImg.source = "";
        }
        onAboutToShow: {
            // Preload image just before the popup becomes visible — at this
            // point the Image is in the active scene graph and loading will
            // actually begin (setting source while the popup is closed is
            // deferred by Qt).  This gives the image a head start on decoding
            // while the popup transition completes.
            root._previewBusy = false; // Safety: unstick if previous open failed
            if (isImage)
                currentImg.source = "file://" + filePath;
        }
        onOpened: {
            root._previewBusy = false;
            contentItem.forceActiveFocus();
            if (isVideo) {
                mediaPlayer.source = "";
                reloadVideo.start();
            }
            if (isImage) {
                // Load the image for initial popup open. Once loaded, the
                // crossfade system handles subsequent transitions (wheel,
                // slideshow) by loading into nextImg and swapping on finish.
                // There is no source binding on currentImg — the binding
                // would race with _crossFadeTo, loading the new path into
                // BOTH currentImg and nextImg simultaneously.
                crossFadeAnim.stop();
                previewPopup._effectActive = false;
                previewPopup._effectiveTransition = "";
                previewPopup._transitionProgress = 0;
                nextImg.source = "";
                currentImg.source = "file://" + filePath;
                _imageNameVisible = true;
                hideImageNameTimer.restart();
            }
            if (isText) {
                // Ensure text loads even when onFilePathChanged didn't fire
                // because filePath was set to the same value (close+reopen
                // of the same file without navigating elsewhere).
                if (!_textLoading)
                    _beginTextLoad();
            }
        }

        Timer {
            id: reloadVideo
            interval: 50
            repeat: false
            onTriggered: {
                mediaPlayer.source = "file://" + previewPopup.filePath;
                mediaPlayer.play();
            }
        }
        anchors.centerIn: parent
        padding: 0

        property string filePath: ""
        property string fileName: filePath.split("/").pop() || ""
        property string fileExt: fileName.split(".").pop().toLowerCase() || ""
        property string _textContent: ""
        property bool _textLoading: false
        property var _fileMeta: null
        property int _currentIndex: -1
        property bool _wheelLocked: false
        property int _selectedSubTrack: -1
        property bool _imageNameVisible: true
        // Markdown: false = rendered reading view, true = source editing
        // (line numbers + Ctrl+S), toggled from the header button.
        property bool _mdEditMode: false
        property bool _slideshowRunning: false
        // Idle slideshow mode: the popup is opened by the inactivity timer and
        // plays images from the configured folder instead of the current one.
        property bool _idleMode: false
        property var _idlePlaylist: []
        property int _idleIndex: 0
        property real _transitionProgress: 0
        property bool _effectActive: false
        property string _transitionEffect: "random"
        property string _effectiveTransition: ""
        readonly property var _availableEffects: ["none", "fade", "wipe", "disc", "stripes", "iris bloom", "pixelate", "portal", "wave", "mosaic", "diamond", "glitch", "random"]

        function _startIdlePlayback(list) {
            if (!list || list.length === 0)
                return;
            _idleMode = true;
            _idlePlaylist = list;
            _idleIndex = 0;
            _currentIndex = -1;
            _transitionEffect = "random";
            _slideshowRunning = true;
            slideshowTimer.interval = 5000;
            filePath = list[0];
            open();
            slideshowTimer.start();
        }

        function _stopIdlePlayback() {
            if (!_idleMode)
                return;
            _idleMode = false;
            _idlePlaylist = [];
            _slideshowRunning = false;
            slideshowTimer.stop();
            slideshowTimer.interval = 30000;
            close();
        }

        FileView {
            id: previewSaveFileView
            preload: false
            atomicWrites: true
            onSaveFailed: ToastService.showToast(i18n("Failed to save file"), ToastService.levelError)
        }

        function _saveTextFile() {
            if (!isText) return;
            const content = _textContent || "";
            const fpath = root._cleanPath(filePath);
            previewSaveFileView.path = "";
            previewSaveFileView.path = fpath;
            previewSaveFileView.setText(content);
        }

        Timer {
            id: slideshowTimer
            interval: 30000
            repeat: true
            onTriggered: {
                if (!previewPopup._slideshowRunning) return;
                if (previewPopup._idleMode) {
                    if (!previewPopup._idlePlaylist || previewPopup._idlePlaylist.length === 0)
                        return;
                    previewPopup._idleIndex = (previewPopup._idleIndex + 1) % previewPopup._idlePlaylist.length;
                    previewPopup._currentIndex = -1;
                    previewPopup.filePath = previewPopup._idlePlaylist[previewPopup._idleIndex];
                    return;
                }
                var step = 1;
                for (var i = previewPopup._currentIndex + step; i < filteredModel.count; i++) {
                    var item = filteredModel.get(i);
                    if (!item.fileIsDir) {
                        previewPopup._currentIndex = i;
                        previewPopup.filePath = item.filePath;
                        return;
                    }
                }
                for (var j = 0; j < previewPopup._currentIndex; j++) {
                    var item2 = filteredModel.get(j);
                    if (!item2.fileIsDir) {
                        previewPopup._currentIndex = j;
                        previewPopup.filePath = item2.filePath;
                        return;
                    }
                }
            }
        }

        Timer {
            id: hideImageNameTimer
            interval: 3000
            repeat: false
            onTriggered: previewPopup._imageNameVisible = false
        }

        function _resetImageNameTimer() {
            _imageNameVisible = true;
            hideImageNameTimer.restart();
        }
        onFilePathChanged: {
            _textContent = "";
            _textLoading = false;
            _mdEditMode = false;
            // Size comes from the model item; mtime is fetched via stat —
            // FolderListModel's fileModified is UTC-shifted and displays a
            // wrong local time (same reason InfoDialog shells out to stat).
            var openedPath = filePath;
            _fileMeta = null;
            if (_currentIndex >= 0 && _currentIndex < filteredModel.count) {
                var metaItem = filteredModel.get(_currentIndex);
                if (metaItem && metaItem.filePath === filePath)
                    _fileMeta = { size: metaItem.fileSize || 0, modified: null };
            }
            if (filePath) {
                Proc.runCommand("preview-mtime-" + Math.random(),
                                ["stat", "-c", "%Y", filePath],
                                function(output, exitCode) {
                                    if (exitCode !== 0 || previewPopup.filePath !== openedPath)
                                        return;
                                    var secs = parseInt(String(output).trim());
                                    if (isNaN(secs))
                                        return;
                                    var fm = previewPopup._fileMeta;
                                    previewPopup._fileMeta = {
                                        size: fm ? fm.size : 0,
                                        modified: new Date(secs * 1000)
                                    };
                                });
            }
            if (isText)
                _beginTextLoad();
            // In-popup wheel/slideshow transitions: use crossfade system.
            if (isImage && filePath && previewPopup.opened)
                imagePreviewContainer._crossFadeTo(filePath);
        }

        Timer {
            id: textLoadTimer
            interval: 15000
            repeat: false
            onTriggered: {
                if (previewPopup._textLoading) {
                    previewPopup._textContent = "(error: timeout)";
                    previewPopup._textLoading = false;
                }
            }
        }

        Timer {
            id: wheelUnlockTimer
            interval: 100
            repeat: false
            onTriggered: previewPopup._wheelLocked = false
        }

        function _wheelSwitch(delta) {
            if (previewPopup._wheelLocked) return;
            previewPopup._wheelLocked = true;
            wheelUnlockTimer.restart();
            var step = delta > 0 ? -1 : 1;
            for (var i = _currentIndex + step; i >= 0 && i < filteredModel.count; i += step) {
                var item = filteredModel.get(i);
                if (!item.fileIsDir) {
                    _currentIndex = i;
                    filePath = item.filePath;
                    return;
                }
            }
        }

        function _formatTime(ms) {
            if (!ms || ms <= 0) return "0:00";
            var totalSec = Math.floor(ms / 1000);
            var min = Math.floor(totalSec / 60);
            var sec = totalSec % 60;
            return min + ":" + (sec < 10 ? "0" : "") + sec;
        }
        readonly property var imageExts: ["png", "jpg", "jpeg", "gif", "bmp", "webp", "svg"]
        readonly property var textExts: ["txt", "md", "markdown", "py", "js", "qml", "json", "xml", "html", "css", "cpp", "h", "c", "sh", "yml", "yaml", "ini", "cfg", "conf", "log", "toml", "rs", "go", "ts"]
        readonly property var videoExts: ["mkv", "mp4", "avi", "mov", "webm", "flv", "wmv", "m4v", "mpg", "mpeg"]
        readonly property bool isImage: imageExts.indexOf(fileExt) !== -1
        readonly property bool isText: textExts.indexOf(fileExt) !== -1
        readonly property bool isMarkdown: fileExt === "md" || fileExt === "markdown"

        // ── Minimal Markdown → Qt rich text renderer ────────────────────────
        // Renders headings, lists, task lists, code fences, inline code,
        // emphasis, links, blockquotes, tables, rules and images (as labels)
        // with the current theme colors. Raw HTML is escaped, never executed.
        function _mdEscape(s) {
            return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
                             .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
        }

        function _mdInline(src) {
            var t = _mdEscape(src);
            var codes = [];
            // Inline code is extracted first so emphasis inside it is kept raw.
            t = t.replace(/`([^`]+)`/g, function(m, c) {
                codes.push(c);
                return "\u0000" + (codes.length - 1) + "\u0000";
            });
            // Images render as a themed label (QML rich text cannot load <img>).
            t = t.replace(/!\[([^\]]*)\]\(([^)\s]+)[^)]*\)/g, function(m, alt) {
                return "<span style='color:" + Theme.surfaceVariantText + "'>🖼 " + alt + "</span>";
            });
            t = t.replace(/\[([^\]]+)\]\(([^)\s]+)[^)]*\)/g, function(m, txt, url) {
                return "<a href='" + url + "' style='color:" + Theme.primary + "'>" + txt + "</a>";
            });
            t = t.replace(/\*\*\*([^*]+)\*\*\*/g, "<b><i>$1</i></b>");
            t = t.replace(/\*\*([^*]+)\*\*/g, "<b>$1</b>");
            t = t.replace(/(^|[^*])\*([^*\s][^*]*?)\*/g, "$1<i>$2</i>");
            t = t.replace(/__([^_]+)__/g, "<b>$1</b>");
            t = t.replace(/(^|[^_])_([^_\s][^_]*?)_/g, "$1<i>$2</i>");
            t = t.replace(/~~([^~]+)~~/g, "<s>$1</s>");
            t = t.replace(/\u0000(\d+)\u0000/g, function(m, i) {
                return "<code style='font-family:monospace; background-color:" +
                       Theme.surfaceContainerHigh + "; color:" + Theme.primary + "'>" + codes[i] + "</code>";
            });
            return t;
        }

        function _mdSplitRow(line) {
            var s = String(line).trim();
            if (s.charAt(0) === "|") s = s.substring(1);
            if (s.charAt(s.length - 1) === "|") s = s.substring(0, s.length - 1);
            return s.split("|").map(function(x) { return x.trim(); });
        }

        function _mdToHtml(md) {
            var lines = String(md || "").replace(/\r\n?/g, "\n").split("\n");
            var html = [];
            var i = 0;
            var para = [];

            function flushPara() {
                if (para.length > 0) {
                    html.push("<p style='margin-top:2px; margin-bottom:2px'>" + _mdInline(para.join(" ")) + "</p>");
                    para = [];
                }
            }

            while (i < lines.length) {
                var line = lines[i];

                // Fenced code block (```lang … ```)
                if (/^\s*```/.test(line)) {
                    flushPara();
                    var buf = [];
                    i++;
                    while (i < lines.length && !/^\s*```\s*$/.test(lines[i])) {
                        buf.push(lines[i]);
                        i++;
                    }
                    if (i < lines.length) i++;
                    html.push("<pre style='font-family:monospace; font-size:" + Theme.fontSizeSmall +
                              "px; color:" + Theme.surfaceText + "; background-color:" +
                              Theme.surfaceContainerHigh + "'>" + _mdEscape(buf.join("\n")) + "</pre>");
                    continue;
                }

                if (/^\s*$/.test(line)) { flushPara(); i++; continue; }

                // Horizontal rule
                if (/^\s*([-*_])\s*(\1\s*){2,}$/.test(line)) {
                    flushPara();
                    html.push("<hr/>");
                    i++;
                    continue;
                }

                // Heading (# … ######)
                var h = line.match(/^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/);
                if (h) {
                    flushPara();
                    var sizes = [24, 21, 18, 16, 15, 14];
                    var size = sizes[h[1].length - 1];
                    html.push("<p style='font-size:" + size + "px; font-weight:600; margin-top:10px; margin-bottom:4px'>" +
                              _mdInline(h[2]) + "</p>");
                    i++;
                    continue;
                }

                // GFM table: row with pipes followed by a separator row
                if (line.indexOf("|") !== -1 && i + 1 < lines.length &&
                    /^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?\s*$/.test(lines[i + 1])) {
                    flushPara();
                    var header = _mdSplitRow(line);
                    i += 2;
                    var rows = [];
                    while (i < lines.length && lines[i].indexOf("|") !== -1 && !/^\s*$/.test(lines[i])) {
                        rows.push(_mdSplitRow(lines[i]));
                        i++;
                    }
                    var tb = "<table border='1' cellspacing='0' cellpadding='4' style='border-color:" + Theme.outline + "'>";
                    tb += "<tr>";
                    for (var c = 0; c < header.length; c++)
                        tb += "<th style='color:" + Theme.surfaceText + "; font-weight:600'>" + _mdInline(header[c]) + "</th>";
                    tb += "</tr>";
                    for (var r = 0; r < rows.length; r++) {
                        tb += "<tr>";
                        for (var c2 = 0; c2 < header.length; c2++)
                            tb += "<td style='color:" + Theme.surfaceText + "'>" +
                                  _mdInline(rows[r][c2] !== undefined ? rows[r][c2] : "") + "</td>";
                        tb += "</tr>";
                    }
                    tb += "</table>";
                    html.push(tb);
                    continue;
                }

                // Blockquote
                var q = line.match(/^\s*>\s?(.*)$/);
                if (q) {
                    flushPara();
                    var qbuf = [q[1]];
                    i++;
                    while (i < lines.length && /^\s*>\s?/.test(lines[i])) {
                        qbuf.push(lines[i].replace(/^\s*>\s?/, ""));
                        i++;
                    }
                    html.push("<p style='color:" + Theme.surfaceVariantText + "; font-style:italic'>│ " +
                              _mdInline(qbuf.join(" ")) + "</p>");
                    continue;
                }

                // Lists (nesting by leading spaces) — bullets are plain text
                // so Qt always renders them regardless of CSS support.
                var li = line.match(/^(\s*)([-*+]|\d+[.)])\s+(.*)$/);
                if (li) {
                    flushPara();
                    var level = Math.min(6, Math.floor(li[1].length / 2));
                    var ordered = /\d/.test(li[2]);
                    var body = li[3];
                    var marker = ordered ? li[2].replace(/[.)]$/, "") + "." : (level > 0 ? "◦" : "•");
                    var task = body.match(/^\[([ xX])\]\s+(.*)$/);
                    if (task) {
                        marker = task[1].toLowerCase() === "x" ? "☑" : "☐";
                        body = task[2];
                    }
                    var pad = "";
                    for (var p = 0; p < level; p++) pad += "&nbsp;&nbsp;&nbsp;&nbsp;";
                    html.push("<p style='margin-top:1px; margin-bottom:1px'>" + pad + marker +
                              "&nbsp;" + _mdInline(body) + "</p>");
                    i++;
                    continue;
                }

                // Paragraph text (consecutive lines are joined with a space)
                para.push(line.trim());
                i++;
            }
            flushPara();
            return html.join("\n");
        }

        // Refuse to slurp huge files into memory — show a hint instead.
        readonly property int _textPreviewMaxBytes: 10 * 1024 * 1024

        function _beginTextLoad() {
            if (_fileMeta && _fileMeta.size > _textPreviewMaxBytes) {
                _textLoading = false;
                _textContent = i18n("File too large to preview (over 10 MB), open it in an external editor");
                return;
            }
            _textLoading = true;
            var p = "file://" + filePath;
            if (textFileLoader.path === p)
                textFileLoader.reload();
            else
                textFileLoader.path = p;
            textLoadTimer.restart();
        }
        readonly property bool isVideo: videoExts.indexOf(fileExt) !== -1

        background: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.2)
            border.width: 1
        }

        contentItem: Item {
            focus: true
            Keys.priority: Keys.BeforeItem
            Keys.onPressed: event => {
                if (event.key === Qt.Key_Space || event.key === Qt.Key_Escape) {
                    event.accepted = true;
                    previewPopup.close();
                } else if (event.key === Qt.Key_S && event.modifiers & Qt.ControlModifier) {
                    event.accepted = true;
                    previewPopup._saveTextFile();
                }
            }

            MouseArea {
                anchors.fill: parent
                acceptedButtons: Qt.NoButton
                onWheel: wheel => {
                    if (previewPopup.isImage) {
                        previewPopup._wheelSwitch(wheel.angleDelta.y);
                    }
                }
            }

            // FileView — non-visual data loader, sibling of preview pages
            FileView {
                id: textFileLoader
                onLoaded: { previewPopup._textContent = text(); previewPopup._textLoading = false; }
                onLoadFailed: { previewPopup._textContent = "(error)"; previewPopup._textLoading = false; }
            }

            // ====== Image preview page ======
            // Independent overlapping pages — no Column! Each fills the full
            // content area with its own layout. Only one page is visible at
            // a time. This completely decouples the three preview types.
            Item {
                id: imagePreviewContainer
                visible: previewPopup.isImage
                anchors.fill: parent
                anchors.margins: Theme.spacingM

                Image {
                    id: currentImg
                    anchors.fill: parent
                    source: ""
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    sourceSize.width: parent.width
                    sourceSize.height: parent.height
                    onStatusChanged: {
                        if (status === Image.Error && source !== "")
                            console.debug("previewPopup: Image load error for", source);
                    }
                }

                Image {
                    id: nextImg
                    anchors.fill: parent
                    source: ""
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    sourceSize.width: parent.width
                    sourceSize.height: parent.height
                }

                ShaderEffectSource {
                    id: srcA
                    sourceItem: previewPopup._effectActive ? currentImg : null
                    hideSource: previewPopup._effectActive
                    live: previewPopup._effectActive
                    anchors.fill: parent
                }

                ShaderEffectSource {
                    id: srcB
                    sourceItem: previewPopup._effectActive ? nextImg : null
                    hideSource: previewPopup._effectActive
                    live: previewPopup._effectActive
                    anchors.fill: parent
                }

                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "fade"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_fade.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "wipe"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    property real smoothness: 0.05; property real direction: 0
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_wipe.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "disc"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    property real smoothness: 0.05
                    property real aspectRatio: width / height
                    property real centerX: 0.5; property real centerY: 0.5
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_disc.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "stripes"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    property real smoothness: 0.05
                    property real count: 8; property real angle: 0
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_stripes.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "iris bloom"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_iris_bloom.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "pixelate"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_pixelate.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "portal"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/wp_portal.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "wave"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/custom_wave.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "mosaic"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/custom_mosaic.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "diamond"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/custom_diamond.frag.qsb")
                }
                ShaderEffect {
                    visible: previewPopup._effectiveTransition === "glitch"
                    anchors.fill: parent
                    property variant source1: srcA; property variant source2: srcB
                    property real progress: previewPopup._transitionProgress
                    fragmentShader: Qt.resolvedUrl("Shaders/qsb/custom_glitch.frag.qsb")
                }

                NumberAnimation {
                    id: crossFadeAnim
                    target: previewPopup
                    property: "_transitionProgress"
                    from: 0.0; to: 1.0
                    duration: 800
                    easing.type: Easing.InOutCubic
                    onFinished: {
                        currentImg.source = nextImg.source;
                        nextImg.source = "";
                        previewPopup._transitionProgress = 0.0;
                        previewPopup._effectActive = false;
                        previewPopup._effectiveTransition = "";
                    }
                }

                function _crossFadeTo(newPath) {
                    if (!newPath) return;
                    crossFadeAnim.stop();
                    previewPopup._effectActive = false;
                    previewPopup._effectiveTransition = "";
                    previewPopup._transitionProgress = 0;
                    nextImg.source = "";

                    var effect = previewPopup._transitionEffect;
                    if (effect === "random") {
                        var avail = previewPopup._availableEffects.filter(function(e) { return e !== "none" && e !== "random"; });
                        effect = avail[Math.floor(Math.random() * avail.length)];
                    }
                    if (effect === "none") {
                        currentImg.source = "file://" + newPath;
                        return;
                    }
                    previewPopup._effectiveTransition = effect;
                    nextImg.source = "file://" + newPath;
                    previewPopup._effectActive = true;
                    crossFadeAnim.from = 0;
                    crossFadeAnim.to = 1;
                    crossFadeAnim.restart();
                }

                MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.ArrowCursor
                    onPositionChanged: previewPopup._resetImageNameTimer()
                    onEntered: previewPopup._resetImageNameTimer()
                    onWheel: {
                        previewPopup._resetImageNameTimer();
                        previewPopup._wheelSwitch(wheel.angleDelta.y);
                    }
                }
            }

            // ====== Text preview page ======
            // Use Loader to destroy the TextArea when not viewing text.
            // This frees all text-layout memory so image decoding has no
            // competition for main-thread / heap resources.
            Loader {
                id: textPreviewLoader
                active: previewPopup.isText
                        && (!previewPopup.isMarkdown || previewPopup._mdEditMode)
                visible: active
                anchors.fill: parent
                anchors.margins: Theme.spacingM
                anchors.topMargin: previewPopup.isMarkdown ? 32 : 18
                sourceComponent: Flickable {
                    id: textFlick
                    anchors.fill: parent
                    clip: true
                    contentWidth: width
                    contentHeight: textPreviewArea.height
                    boundsBehavior: Flickable.StopAtBounds
                    onMovementStarted: { textWheelAnim.stop(); wheelTarget = contentY; }

                    // Pending scroll position while a wheel animation is in
                    // flight: quick successive notches accumulate onto it
                    // instead of being recomputed from the mid-animation
                    // contentY (which made fast wheel spins feel slow).
                    property real wheelTarget: 0
                    // Distance covered by one wheel notch, scaled to the
                    // viewport so a notch always moves several lines.
                    readonly property real wheelStep: Math.max(480, height * 0.8)

                    property var gutterModel: []
                    property real gutterWidth: 0

                    // Recompute gutter positions: one y per logical line from
                    // positionToRectangle, so wrapped lines stay aligned. The
                    // gutter width adapts to the line-count digit count.
                    function _updateGutter() {
                        var t = textPreviewArea.text;
                        if (!t) { gutterModel = []; gutterWidth = 0; return; }
                        var lines = t.split("\n");
                        if (lines.length > 8000) { gutterModel = []; gutterWidth = 0; return; }
                        var digits = String(lines.length).length;
                        gutterWidth = Math.max(12, digits * 7 + 2);
                        var ys = new Array(lines.length);
                        var pos = 0;
                        for (var i = 0; i < lines.length; i++) {
                            ys[i] = textPreviewArea.positionToRectangle(pos).y;
                            pos += lines[i].length + 1;
                        }
                        gutterModel = ys;
                    }

                    // Line-number gutter — scrolls with the content.
                    Item {
                        id: gutter
                        width: textFlick.gutterWidth
                        visible: textFlick.gutterWidth > 0

                        Repeater {
                            model: textFlick.gutterModel

                            delegate: Text {
                                required property var modelData
                                required property int index
                                x: 0
                                y: modelData
                                width: parent.width
                                text: index + 1
                                font.pixelSize: Theme.fontSizeSmall
                                color: Theme.withAlpha(Theme.surfaceText, 0.45)
                                horizontalAlignment: Text.AlignRight
                            }
                        }
                    }

                    // Focus border at viewport level (TextArea is now full
                    // content height, so its own background would stretch).
                    Rectangle {
                        anchors.fill: parent
                        z: 2
                        color: "transparent"
                        border.color: textPreviewArea.activeFocus ? Theme.withAlpha(Theme.surfaceText, 0.3) : "transparent"
                        border.width: 1
                        radius: 4
                    }

                    TextArea {
                        id: textPreviewArea
                        width: textFlick.width
                        height: Math.max(implicitHeight, textFlick.height)
                        leftPadding: textFlick.gutterWidth > 0 ? textFlick.gutterWidth + 4 : 6
                        font.pixelSize: Theme.fontSizeSmall + 1
                        color: Theme.surfaceText
                        selectionColor: Qt.rgba(0, 0.7, 0, 0.35)
                        selectedTextColor: Theme.surfaceText
                        background: null
                        text: previewPopup._textContent || ""
                        placeholderText: previewPopup._textLoading ? i18n("Loading\u2026") : ""
                        placeholderTextColor: Theme.surfaceVariantText
                        wrapMode: TextEdit.Wrap
                        onTextChanged: {
                            previewPopup._textContent = text;
                            textFlick._updateGutter();
                        }

                        // Fast wheel scrolling: TextArea scrolls internally with
                        // no exposed contentY, so size it to its full content and
                        // let the Flickable scroll instead — intercepted here with
                        // an animated contentY (sidebar pattern).
                        NumberAnimation {
                            id: textWheelAnim
                            target: textFlick
                            property: "contentY"
                            duration: 140
                            easing.type: Easing.OutCubic
                        }
                        WheelHandler {
                            orientation: Qt.Vertical
                            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                            onWheel: ev => {
                                // 120 == one wheel detent. High-resolution wheels
                                // and touchpads report fractions; continuous
                                // touchpad scrolls only carry pixelDelta.
                                let notches = ev.angleDelta.y !== 0
                                    ? ev.angleDelta.y / 120.0
                                    : ev.pixelDelta.y / 40.0;
                                ev.accepted = true;
                                if (notches === 0)
                                    return;
                                let max = Math.max(0, textFlick.contentHeight - textFlick.height);
                                let base = textWheelAnim.running
                                    ? textFlick.wheelTarget
                                    : textFlick.contentY;
                                let target = Math.max(0, Math.min(max, base - notches * textFlick.wheelStep));
                                textFlick.wheelTarget = target;
                                textWheelAnim.to = target;
                                textWheelAnim.restart();
                            }
                        }
                    }

                    ScrollBar.vertical: ScrollBar {
                        // Always visible while content overflows; hidden when
                        // the text fits (AsNeeded only shows on interaction).
                        policy: textFlick.contentHeight > textFlick.height ? ScrollBar.AlwaysOn : ScrollBar.AsNeeded
                        width: 8
                        topPadding: 8
                        bottomPadding: 8
                        background: Rectangle { color: "transparent" }
                        contentItem: Rectangle {
                            implicitWidth: 8
                            radius: 4
                            color: Theme.withAlpha(Theme.outline, 0.35)
                        }
                    }
                }
            }

            // ====== Markdown preview page ======
            // Rendered with Qt rich text so headings, lists, code blocks,
            // quotes and tables read like a real markdown viewer.
            Loader {
                id: markdownPreviewLoader
                active: previewPopup.isMarkdown && !previewPopup._mdEditMode
                visible: active
                anchors.fill: parent
                anchors.margins: Theme.spacingM
                anchors.topMargin: previewPopup.isMarkdown ? 32 : 18
                sourceComponent: Flickable {
                    id: mdFlick
                    anchors.fill: parent
                    clip: true
                    contentWidth: width
                    contentHeight: mdArea.height
                    boundsBehavior: Flickable.StopAtBounds
                    onMovementStarted: { mdWheelAnim.stop(); wheelTarget = contentY; }

                    property real wheelTarget: 0
                    readonly property real wheelStep: Math.max(480, height * 0.8)

                    TextArea {
                        id: mdArea
                        width: mdFlick.width
                        height: Math.max(implicitHeight, mdFlick.height)
                        leftPadding: Theme.spacingS + 4
                        rightPadding: Theme.spacingS + 4
                        topPadding: 4
                        readOnly: true
                        textFormat: TextEdit.RichText
                        wrapMode: TextEdit.Wrap
                        font.pixelSize: Theme.fontSizeSmall + 1
                        color: Theme.surfaceText
                        selectionColor: Qt.rgba(0, 0.7, 0, 0.35)
                        selectedTextColor: Theme.surfaceText
                        background: null
                        text: previewPopup._mdToHtml(previewPopup._textContent)
                        placeholderText: previewPopup._textLoading ? i18n("Loading\u2026") : ""
                        placeholderTextColor: Theme.surfaceVariantText
                        onLinkActivated: link => {
                            if (/^(https?:|mailto:)/.test(link))
                                Qt.openUrlExternally(link);
                        }

                        NumberAnimation {
                            id: mdWheelAnim
                            target: mdFlick
                            property: "contentY"
                            duration: 140
                            easing.type: Easing.OutCubic
                        }
                        WheelHandler {
                            orientation: Qt.Vertical
                            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                            onWheel: ev => {
                                let notches = ev.angleDelta.y !== 0
                                    ? ev.angleDelta.y / 120.0
                                    : ev.pixelDelta.y / 40.0;
                                ev.accepted = true;
                                if (notches === 0)
                                    return;
                                let max = Math.max(0, mdFlick.contentHeight - mdFlick.height);
                                let base = mdWheelAnim.running
                                    ? mdFlick.wheelTarget
                                    : mdFlick.contentY;
                                let target = Math.max(0, Math.min(max, base - notches * mdFlick.wheelStep));
                                mdFlick.wheelTarget = target;
                                mdWheelAnim.to = target;
                                mdWheelAnim.restart();
                            }
                        }
                    }

                    ScrollBar.vertical: ScrollBar {
                        policy: mdFlick.contentHeight > mdFlick.height ? ScrollBar.AlwaysOn : ScrollBar.AsNeeded
                        width: 8
                        topPadding: 8
                        bottomPadding: 8
                        background: Rectangle { color: "transparent" }
                        contentItem: Rectangle {
                            implicitWidth: 8
                            radius: 4
                            color: Theme.withAlpha(Theme.outline, 0.35)
                        }
                    }
                }
            }

            // ====== Video preview page ======
            Item {
                visible: previewPopup.isVideo
                anchors.fill: parent
                anchors.margins: Theme.spacingM

                MediaPlayer {
                    id: mediaPlayer
                    source: "file://" + previewPopup.filePath
                    videoOutput: videoOutput
                    audioOutput: AudioOutput { }
                    autoPlay: true
                    activeSubtitleTrack: -1
                }

                VideoOutput {
                    id: videoOutput
                    anchors.fill: parent
                    fillMode: VideoOutput.Stretch
                }

                MouseArea {
                    id: videoMA
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.NoButton
                    z: 2
                }

                Column {
                    z: 1
                    anchors.left: parent.left; anchors.leftMargin: 8
                    anchors.right: parent.right; anchors.rightMargin: 8
                    anchors.bottom: parent.bottom; anchors.bottomMargin: 4
                    spacing: 2
                    opacity: videoMA.containsMouse ? 1.0 : 0.0
                    Behavior on opacity { NumberAnimation { duration: 200 } }

                    Row {
                        visible: mediaPlayer.subtitleTracks.length > 0
                        anchors.right: parent.right
                        spacing: 4
                        Repeater {
                            model: mediaPlayer.subtitleTracks
                             delegate: StyledText {
                                text: modelData.label || modelData.language || ("Track " + model.index)
                            font.pixelSize: Theme.fontSizeSmall - 1
                                color: previewPopup._selectedSubTrack === model.index ? "yellow" : "white"
                                font.bold: previewPopup._selectedSubTrack === model.index
                                MouseArea {
                                    anchors.fill: parent
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: {
                                        mediaPlayer.activeSubtitleTrack = model.index;
                                        previewPopup._selectedSubTrack = model.index;
                                    }
                                }
                            }
                        }
                        StyledText {
                            text: i18n("Off")
                            font.pixelSize: Theme.fontSizeSmall - 2
                            color: previewPopup._selectedSubTrack === -1 ? "yellow" : "white"
                            font.bold: previewPopup._selectedSubTrack === -1
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    mediaPlayer.activeSubtitleTrack = -1;
                                    previewPopup._selectedSubTrack = -1;
                                }
                            }
                        }
                    }

                    Slider {
                        id: videoSlider
                        width: parent.width
                        from: 0
                        to: mediaPlayer.duration || 1
                        value: videoSlider.pressed ? videoSlider.value : mediaPlayer.position
                        live: true
                        onMoved: mediaPlayer.setPosition(videoSlider.value)
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    onClicked: mediaPlayer.playbackState === MediaPlayer.PlayingState ? mediaPlayer.pause() : mediaPlayer.play()
                }
            }

            // ====== Unsupported file type ======
            StyledText {
                visible: !previewPopup.isImage && !previewPopup.isText && !previewPopup.isVideo
                text: i18n("Preview not available for this file type")
                color: Theme.surfaceVariantText
                font.pixelSize: Theme.fontSizeSmall
                anchors.centerIn: parent
            }

            // Markdown view toggle (top-left): rendered reading view ⇄ source
            // editing with line numbers.
            Rectangle {
                visible: previewPopup.isMarkdown
                z: 10
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.topMargin: 2
                anchors.leftMargin: Theme.spacingM
                width: 26
                height: 26
                radius: 13
                color: mdToggleMA.containsMouse
                       ? Theme.withAlpha(Theme.primary, 0.25)
                       : Theme.withAlpha(Theme.surfaceContainerHigh, 0.7)
                Behavior on color { ColorAnimation { duration: 120 } }

                DankIcon {
                    anchors.centerIn: parent
                    name: previewPopup._mdEditMode ? "visibility" : "edit"
                    size: 15
                    color: previewPopup._mdEditMode ? Theme.primary : Theme.surfaceText
                }

                MouseArea {
                    id: mdToggleMA
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: previewPopup._mdEditMode = !previewPopup._mdEditMode
                }
            }

            // Top-center filename label
            StyledText {
                anchors.top: parent.top
                anchors.topMargin: 2
                anchors.horizontalCenter: parent.horizontalCenter
                width: Math.min(implicitWidth, parent.width - (previewPopup.isMarkdown ? 170 : 120))
                text: previewPopup.fileName
                font.pixelSize: Theme.fontSizeSmall
                font.bold: true
                color: Theme.primary
                elide: Text.ElideRight
                maximumLineCount: 1
                horizontalAlignment: Text.AlignHCenter
                opacity: previewPopup.isVideo ? (videoMA.containsMouse ? 1.0 : 0.0)
                       : (previewPopup.isImage ? (previewPopup._imageNameVisible ? 1.0 : 0.0) : 1.0)
                Behavior on opacity { NumberAnimation { duration: 300 } }
            }

            // Bottom bar: right-side controls (save hint / slideshow / time)
            Item {
                anchors.left: parent.left
                anchors.leftMargin: Theme.spacingM
                anchors.right: parent.right
                anchors.rightMargin: Theme.spacingM
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 0
                height: 20
                opacity: previewPopup.isVideo ? (videoMA.containsMouse ? 1.0 : 0.0)
                       : (previewPopup.isImage ? (previewPopup._imageNameVisible ? 1.0 : 0.0) : 1.0)
                Behavior on opacity { NumberAnimation { duration: 300 } }

                // Text status row (bottom-right): line count, size, mtime
                StyledText {
                    id: textStatusRow
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: previewPopup.isText
                    text: {
                        var lines = previewPopup._textContent
                                    ? previewPopup._textContent.split("\n").length : 0;
                        var parts = [];
                        var m = previewPopup._fileMeta;
                        if (m && m.modified)
                            parts.push(Qt.formatDateTime(new Date(m.modified), "yyyy-MM-dd HH:mm"));
                        parts.push(lines + " " + i18n("lines"));
                        if (m && m.size > 0)
                            parts.push(root.formatFileSize(m.size));
                        return parts.join("  ·  ");
                    }
                    font.pixelSize: Theme.fontSizeSmall - 1
                    color: Theme.surfaceVariantText
                    elide: Text.ElideRight
                    maximumLineCount: 1
                }

                // Slideshow controls (bottom-right, for images)
                Row {
                    id: slideshowControls
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: previewPopup.isImage
                    spacing: 2

                    // Effect selector
                    Repeater {
                        model: previewPopup._availableEffects
                        delegate: StyledText {
                            text: modelData
                            font.pixelSize: Theme.fontSizeSmall - 1
                            color: previewPopup._transitionEffect === modelData ? "yellow" : "white"
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: previewPopup._transitionEffect = modelData
                            }
                        }
                    }

                    StyledText { text: "|"; color: Theme.surfaceVariantText; font.pixelSize: Theme.fontSizeSmall - 3 }

                    // Delay time selector
                    Repeater {
                        model: [3, 5, 10, 30, 60, 120]
                        delegate: StyledText {
                            text: modelData + "s"
                            font.pixelSize: Theme.fontSizeSmall - 2
                            color: slideshowTimer.interval === modelData * 1000 ? "yellow" : "white"
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: slideshowTimer.interval = modelData * 1000
                            }
                        }
                    }

                    // Play/Stop button
                    StyledText {
                        text: previewPopup._slideshowRunning ? "⏸" : "▶"
                        font.pixelSize: Theme.fontSizeSmall - 1
                        color: previewPopup._slideshowRunning ? "yellow" : "white"
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                previewPopup._slideshowRunning = !previewPopup._slideshowRunning;
                                if (previewPopup._slideshowRunning)
                                    slideshowTimer.start();
                                else
                                    slideshowTimer.stop();
                            }
                        }
                    }
                }

                // Video time: right side
                Row {
                    id: timeRow
                    anchors.right: parent.right
                    visible: previewPopup.isVideo
                    spacing: 2
                    StyledText { text: previewPopup._formatTime(mediaPlayer.position); font.pixelSize: Theme.fontSizeSmall-1; color: Theme.primary }
                    StyledText { text: "/"; font.pixelSize: Theme.fontSizeSmall-1; color: Theme.surfaceVariantText }
                    StyledText { text: previewPopup._formatTime(mediaPlayer.duration); font.pixelSize: Theme.fontSizeSmall-1; color: Theme.primary }
                }
            }
        }
    }

    // ── Path Editor Autocomplete ──────────────────────────────────────────
    Timer {
        id: pathCompletionDebounce
        interval: 150
        onTriggered: root._fetchPathCompletions()
    }

    Popup {
        id: pathCompletionPopup
        parent: root
        padding: 0
        margins: 0
        closePolicy: Popup.CloseOnPressOutside

        background: Rectangle {
            color: root.popupColor !== "" ? root.popupColor : Theme.surfaceContainer
            radius: Theme.cornerRadius
            border.color: Theme.withAlpha(Theme.outline, 0.15)
            border.width: 1
        }

        contentItem: ListView {
            id: pathCompletionList
            implicitHeight: Math.min(contentHeight, 280)
            clip: true
            model: _pathCompletions
            currentIndex: _pathCompletionIndex

            delegate: Rectangle {
                anchors.left: parent.left
                anchors.leftMargin: 4
                anchors.right: parent.right
                anchors.rightMargin: 4
                height: 28
                radius: 4
                color: pathCompletionList.currentIndex === index
                    ? Theme.withAlpha(Theme.primary, 0.15)
                    : (delegateMouse.containsMouse ? Theme.withAlpha(Theme.primary, 0.08) : "transparent")

                Row {
                    anchors.left: parent.left
                    anchors.leftMargin: 8
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 6
                    DankIcon {
                        name: modelData.isDir ? "folder" : "description"
                        size: 14
                        anchors.verticalCenter: parent.verticalCenter
                        color: modelData.isDir ? Theme.primary : Theme.surfaceText
                    }
                    StyledText {
                        text: modelData.display
                        font.pixelSize: Theme.fontSizeSmall
                        color: pathCompletionList.currentIndex === index ? Theme.primary : Theme.surfaceText
                        font.bold: pathCompletionList.currentIndex === index
                    }
                }

                MouseArea {
                    id: delegateMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    onClicked: root._selectPathCompletion(index)
                }
            }

            highlightMoveDuration: 0
            highlightResizeDuration: 0
        }
    }

    // ── AppImage extraction ────────────────────────────────────────────────────
    function _reapplyAppIcons() {
        for (let _k = 0; _k < filteredModel.count; _k++) {
            let _name = filteredModel.get(_k).fileName;
            if (filteredModel.get(_k).fileIsDir || !/\.AppImage$/i.test(_name)) continue;
            let _matchBase = _name.replace(/\.AppImage$/i, "").toLowerCase();
            for (let _stem in _cachedAppIcons) {
                if (_matchBase.includes(_stem)) {
                    filteredModel.setProperty(_k, "appIcon", _cachedAppIcons[_stem]);
                    break;
                }
            }
        }
    }

    function _extractMissingIcons() {
        if (root._iconExtractBusy) return;
        let next = null;
        for (let _k = 0; _k < filteredModel.count; _k++) {
            let item = filteredModel.get(_k);
            if (item.fileIsDir || !/\.AppImage$/i.test(item.fileName)) continue;
            if (item.appIcon && item.appIcon !== "") continue;
            if (root._extractFailedApps[item.fileName]) continue;
            let _matchBase = item.fileName.replace(/\.AppImage$/i, "").toLowerCase();
            // check global cache
            if (_cachedAppIcons[_matchBase]) continue;
            let clean = _matchBase.replace(/[-_]\d+([-_.]\d+)*[-_](x86_64|amd64|aarch64|arm64|i686)$/, "")
                .replace(/[-_](x86_64|amd64|aarch64|arm64|i686)$/, "")
                .replace(/[-_]\d+([-_.]\d+)*[-_]linux[-_](amd64|x86_64)$/, "")
                .replace(/[-_]linux[-_](amd64|x86_64)$/, "")
                .replace(/[-_]linux-(amd64|x86_64)$/, "")
                .replace(/[-_]\d+([-_.]\d+)*([-_][a-z]*\d*)?$/i, "")
                .replace(/(\.v?\d+([-_.]\d+)*([-_.][a-z]+\d*)?)$/i, "")
                .replace(/[-_](fixed|stable|beta|alpha|rc|patch|debug|release|final|portable|setup|linux)$/i, "");
            if (clean && _cachedAppIcons[clean]) continue;
            next = { name: item.fileName, appName: clean || _matchBase, path: item.filePath };
            break;
        }
        if (!next) return;
        root._iconExtractBusy = true;
        root._extractOne(next);
    }

    function _extractOne(app) {
        let appPath = root._cleanPath(app.path);
        // extract using simplified name (no version/arch)
        let rawName = app.appName;
        let cleanName = rawName.replace(/[-_]\d+([-_.]\d+)*[-_](x86_64|amd64|aarch64|arm64|i686)$/, "")
            .replace(/[-_](x86_64|amd64|aarch64|arm64|i686)$/, "")
            .replace(/[-_]\d+([-_.]\d+)*[-_]linux[-_](amd64|x86_64)$/, "")
            .replace(/[-_]linux[-_](amd64|x86_64)$/, "")
            .replace(/[-_]linux-(amd64|x86_64)$/, "")
            .replace(/[-_]\d+([-_.]\d+)*([-_][a-z]*\d*)?$/i, "")
            .replace(/(\.v?\d+([-_.]\d+)*([-_.][a-z]+\d*)?)$/i, "")
            .replace(/[-_](fixed|stable|beta|alpha|rc|patch|debug|release|final|portable|setup|linux)$/i, "");
        let qPath = _shellQuote(appPath);
        let qDir = _shellQuote(root._appIconCacheDir);
        let qTmp = _shellQuote(root._appIconCacheDir + "/tmp-" + cleanName);
        let qOut = _shellQuote(root._appIconCacheDir + "/" + cleanName);

        // Staged pattern extraction (same strategy as dmsconky launcher):
        // each stage pulls only icon-sized KBs instead of unpacking the whole
        // squashfs. png → svg → .DirIcon → usr/share/{icons,pixmaps} → full.
        let script = "mkdir -p " + qDir + " && " +
            "rm -rf " + qTmp + " && mkdir -p " + qTmp + " && " +
            "cd " + qTmp + " && " +
            // NB: hardcode "timeout 45" (no $T indirection) — IFS is narrowed
            // to newline below, which would stop $T from word-splitting
            "FOUND_ICON=0; IFS='\n'; " +
            // stage 1: root-level pngs (new runtimes symlink them here), largest first
            "timeout 45 " + qPath + " --appimage-extract '*.png' >/dev/null 2>&1; " +
            "for icon in $(find squashfs-root -xtype f -name '*.png' -printf '%s\\t%p\\n' 2>/dev/null | sort -rn | head -3 | cut -f2-); do " +
            "REAL_FILE=$(readlink -f \"$icon\" 2>/dev/null || echo \"$icon\"); " +
            "if [ -f \"$REAL_FILE\" ]; then cp \"$REAL_FILE\" " + qOut + ".png 2>/dev/null && FOUND_ICON=1 && break; fi; done; " +
            // stage 2: svg
            "if [ \"$FOUND_ICON\" = 0 ]; then rm -rf squashfs-root; " +
            "timeout 45 " + qPath + " --appimage-extract '*.svg' >/dev/null 2>&1; " +
            "for icon in $(find squashfs-root -xtype f -name '*.svg' -printf '%s\\t%p\\n' 2>/dev/null | sort -rn | head -3 | cut -f2-); do " +
            "REAL_FILE=$(readlink -f \"$icon\" 2>/dev/null || echo \"$icon\"); " +
            "if [ -f \"$REAL_FILE\" ]; then cp \"$REAL_FILE\" " + qOut + ".svg 2>/dev/null && FOUND_ICON=1 && break; fi; done; fi; " +
            // stage 3: .DirIcon (follows to the real icon; keep its own extension)
            "if [ \"$FOUND_ICON\" = 0 ]; then rm -rf squashfs-root; " +
            "timeout 45 " + qPath + " --appimage-extract '.DirIcon' >/dev/null 2>&1; " +
            "if [ -e squashfs-root/.DirIcon ]; then " +
            "REAL_FILE=$(readlink -f squashfs-root/.DirIcon 2>/dev/null || echo squashfs-root/.DirIcon); " +
            "if case \"$REAL_FILE\" in squashfs-root/*) [ -f \"$REAL_FILE\" ] ;; *) false ;; esac; then " +
            "EXT=\"${REAL_FILE##*.}\"; case \"$EXT\" in png|svg|jpg|jpeg|ico|xpm) ;; *) EXT=png ;; esac; " +
            "cp \"$REAL_FILE\" " + qOut + ".$EXT 2>/dev/null && FOUND_ICON=1; fi; fi; fi; " +
            // stage 4: standard icon dirs (accumulate into same squashfs-root)
            "if [ \"$FOUND_ICON\" = 0 ]; then " +
            "timeout 45 " + qPath + " --appimage-extract 'usr/share/icons/*' >/dev/null 2>&1; " +
            "timeout 45 " + qPath + " --appimage-extract 'usr/share/pixmaps/*' >/dev/null 2>&1; " +
            "for icon in $(find squashfs-root -xtype f \\( -name '*.png' -o -name '*.svg' -o -name '*.jpg' -o -name '*.jpeg' -o -name '*.ico' -o -name '*.xpm' \\) -printf '%s\\t%p\\n' 2>/dev/null | sort -rn | head -3 | cut -f2-); do " +
            "REAL_FILE=$(readlink -f \"$icon\" 2>/dev/null || echo \"$icon\"); " +
            "if [ -f \"$REAL_FILE\" ]; then EXT=\"${REAL_FILE##*.}\"; case \"$EXT\" in png|svg|jpg|jpeg|ico|xpm) ;; *) EXT=png ;; esac; " +
            "cp \"$REAL_FILE\" " + qOut + ".$EXT 2>/dev/null && FOUND_ICON=1 && break; fi; done; fi; " +
            // stage 5: full extract — exotic layouts, last resort
            "if [ \"$FOUND_ICON\" = 0 ]; then rm -rf squashfs-root; " +
            "timeout 45 " + qPath + " --appimage-extract >/dev/null 2>&1; " +
            "for icon in $(find squashfs-root -xtype f \\( -name '.DirIcon' -o -name '*.png' -o -name '*.svg' -o -name '*.jpg' -o -name '*.jpeg' -o -name '*.ico' -o -name '*.xpm' \\) -printf '%s\\t%p\\n' 2>/dev/null | sort -rn | head -3 | cut -f2-); do " +
            "REAL_FILE=$(readlink -f \"$icon\" 2>/dev/null || echo \"$icon\"); " +
            "if [ -f \"$REAL_FILE\" ]; then EXT=\"${REAL_FILE##*.}\"; case \"$EXT\" in png|svg|jpg|jpeg|ico|xpm) ;; *) EXT=png ;; esac; " +
            "cp \"$REAL_FILE\" " + qOut + ".$EXT 2>/dev/null && FOUND_ICON=1 && break; fi; done; fi; " +
            "rm -rf " + qTmp + "; " +
            // glob must stay unquoted to expand; RESULT echo for the callback
            "R=$(ls -1 " + qOut + ".* 2>/dev/null | head -1); " +
            "if [ -n \"$R\" ]; then echo \"$R\"; else echo '0'; fi";
        root._iconPendingApp = app;
        appIconExtractProc.command = ["sh", "-c", script];
        appIconExtractProc.running = true;
    }

    function _handleAppIconExtracted(outText) {
        root._iconExtractBusy = false;
        let app = root._iconPendingApp;
        root._iconPendingApp = null;
        let r = String(outText).trim();
        if (app && r && r !== "0" && r.indexOf(root._appIconCacheDir) === 0) {
            // derive stem from the written file so cache key always matches it
            let base = r.substring(r.lastIndexOf("/") + 1);
            let dot = base.lastIndexOf(".");
            let stem = (dot > 0 ? base.substring(0, dot) : base).toLowerCase();
            _cachedAppIcons[stem] = "file://" + r;
            root._reapplyAppIcons();
        } else if (app) {
            root._extractFailedApps[app.name] = true;
        }
        root._extractMissingIcons();
    }

    // Paste progress pill — floats above the toolbar during copy/move/link
    Rectangle {
        id: pasteProgressPill
        visible: root.pasteActive
        z: 200
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 15 + Theme.spacingM + ((root.showHeader && root.headerPosition === "bottom") ? 26 : 8)
        width: pillRow.implicitWidth + Theme.spacingL
        height: 40
        radius: 20
        color: root._dmsMenuSurface
        border.color: root._dmsMenuBorder
        border.width: root._dmsMenuBorderWidth

        Row {
            id: pillRow
            anchors.centerIn: parent
            spacing: Theme.spacingS

            DankIcon {
                anchors.verticalCenter: parent.verticalCenter
                name: root.pastePhase === "running" ? "sync"
                    : root.pastePhase === "failed" ? "error"
                    : root.pastePhase === "cancelled" ? "cancel" : "check_circle"
                size: 16
                color: root.pastePhase === "running" ? Theme.primary
                    : root.pastePhase === "failed" ? "#EF5350"
                    : root.pastePhase === "cancelled" ? Theme.surfaceText : "#66BB6A"

                RotationAnimation on rotation {
                    running: root.pasteActive && root.pastePhase === "running"
                    loops: Animation.Infinite
                    from: 0
                    to: 360
                    duration: 1500
                }
            }

            StyledText {
                anchors.verticalCenter: parent.verticalCenter
                width: Math.min(implicitWidth, 220)
                elide: Text.ElideMiddle
                font.pixelSize: Theme.fontSizeSmall
                color: Theme.surfaceText
                text: {
                    if (root.pastePhase === "done")
                        return i18n("Pasted") + " " + root.pasteOkCount + " " + i18n("item(s)");
                    if (root.pastePhase === "failed")
                        return i18n("Paste failed") + " (" + root.pasteFailCount + ")";
                    if (root.pastePhase === "cancelled")
                        return i18n("Cancelled");
                    if (root.pasteTotal === 0)
                        return i18n("Preparing paste...");
                    const verb = root._pasteAction === "link"
                        ? i18n("Linking")
                        : (root._pasteIsMove ? i18n("Moving") : i18n("Copying"));
                    return verb + " " + root.pasteCurrentName;
                }
            }

            // Progress bar + percent (only while running with a known total)
            Item {
                visible: root.pastePhase === "running" && root.pasteTotal > 0
                width: 160
                height: 16
                anchors.verticalCenter: parent.verticalCenter

                Rectangle {
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    width: 120
                    height: 4
                    radius: 2
                    color: Theme.withAlpha(Theme.outline, 0.3)

                    Rectangle {
                        anchors.left: parent.left
                        anchors.top: parent.top
                        anchors.bottom: parent.bottom
                        radius: 2
                        width: Math.max(2, parent.width * root.pasteDone / Math.max(1, root.pasteTotal))
                        color: Theme.primary
                        Behavior on width { NumberAnimation { duration: 120 } }
                    }
                }

                StyledText {
                    anchors.left: parent.left
                    anchors.leftMargin: 128
                    anchors.verticalCenter: parent.verticalCenter
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceText
                    text: Math.floor(root.pasteDone / Math.max(1, root.pasteTotal) * 100) + "%"
                }
            }

            // Cancel button
            MouseArea {
                id: pasteCancelBtn
                visible: root.pastePhase === "running"
                width: 22
                height: 22
                anchors.verticalCenter: parent.verticalCenter
                cursorShape: Qt.PointingHandCursor
                hoverEnabled: true
                onClicked: root.cancelPaste()

                DankIcon {
                    anchors.centerIn: parent
                    name: "close"
                    size: 14
                    color: pasteCancelBtn.containsMouse ? Theme.primary : Theme.surfaceText
                }
            }
        }
    }
}
