import QtQuick
import Quickshell
import Quickshell.Io
import qs.Common
import qs.DCommon.Widgets
import qs.Modules.Plugins
import qs.Widgets

PluginComponent {
    id: root

    readonly property string helperPath: Paths.strip(Qt.resolvedUrl("twitch_follows.py"))
    readonly property int refreshSeconds: parseInt(pluginData.refreshSeconds ?? "120") || 120
    readonly property string quality: pluginData.quality || "best"
    readonly property bool chatInPlayer: pluginData.chatInPlayer ?? false
    readonly property bool followRaids: pluginData.followRaids ?? true
    readonly property string volume: String(pluginData.volume ?? "30")

    // Shared by every bar instance (one per screen), so only one fetch runs per interval.
    readonly property var follows: followsVar.value
    readonly property var liveChannels: follows.live ?? []
    readonly property bool hasError: follows.ok === false
    readonly property bool loaded: follows.ok !== undefined
    // After a failed fetch, as when the network is not up yet after boot, fetch
    // again in 10 s, doubling each time up to the normal interval.
    readonly property int nextFetchSeconds: {
        const failures = follows.failures ?? 0;
        return failures ? Math.min(10 * Math.pow(2, failures - 1), refreshSeconds) : refreshSeconds;
    }
    property bool fetching: false
    readonly property string fetchId: "twitchFollows.list." + Math.random().toString(36).slice(2)
    // Viewing groups (streams sharing one chat window), numbered in order.
    property var groups: []
    // Every row has the same columns on the right, one per group it can join, so
    // the numbers beside them line up. Groups that can't be joined share the
    // last one (-1), which only marks the streams being watched.
    readonly property var groupColumns: {
        const columns = groups.map((group, index) => group.shared ? index : -1).filter(index => index >= 0);
        return columns.length < groups.length ? columns.concat(-1) : columns;
    }
    // Keeps the uptimes in the open list counting between fetches.
    property real now: Date.now()
    // Live channels found by the search field, followed or not. Each screen's
    // widget searches on its own; closing the list clears the search.
    property string searchText: ""
    readonly property string searchQuery: searchText.trim()
    property var searchResult: ({})
    property bool searching: false
    readonly property string searchId: "twitchFollows.search." + Math.random().toString(36).slice(2)
    readonly property var shownChannels: searchQuery ? (searchResult.live ?? []) : liveChannels
    // The bar shows everyone live as avatars, biggest stream first, nearly as
    // tall as the pill (the bar's icon sizes come out much smaller).
    readonly property real barAvatarSize: Math.max(root.iconSize, root.widgetThickness - 4)

    function groupOf(login) {
        return groups.findIndex(group => group.streams.some(stream => stream.login === login));
    }

    // 950, 1.2K, 34K, 1.5M; rounded down, so 999,999 stays 999K.
    function formatViewers(count) {
        if (count < 1000)
            return String(count);
        const [unit, suffix] = count < 1000000 ? [1000, "K"] : [1000000, "M"];
        const value = count / unit;
        return (value < 10 ? Math.floor(value * 10) / 10 : Math.floor(value)) + suffix;
    }

    // 45m, 2h 13m, 1d 4h; empty when Twitch gave no start time.
    function formatUptime(startedAt) {
        const started = Date.parse(startedAt ?? "");
        if (isNaN(started))
            return "";
        const minutes = Math.max(0, Math.floor((now - started) / 60000));
        const hours = Math.floor(minutes / 60);
        if (hours < 1)
            return minutes + "m";
        if (hours < 24)
            return hours + "h " + minutes % 60 + "m";
        return Math.floor(hours / 24) + "d " + hours % 24 + "h";
    }

    function refresh(force) {
        const now = Date.now();
        const age = now - (follows.fetchedAt ?? 0);
        // A fetch can outlast the 10 s retry, so at most one runs across all
        // screens; a little longer than the 30 s after which the helper is stopped.
        const running = now - (follows.fetchStartedAt ?? 0) < 35000;
        if (fetching || running || (!force && age < nextFetchSeconds * 800))
            return;
        fetching = true;
        // Stamp the shared state first so the other screens' widgets skip this round.
        followsVar.set(Object.assign({}, follows, {
            "fetchedAt": now,
            "fetchStartedAt": now
        }));
        Proc.runCommand(fetchId, ["python3", helperPath, "--list"], (output, exitCode) => {
            root.fetching = false;
            let result = null;
            try {
                result = JSON.parse(output.trim());
            } catch (error) {
                result = null;
            }
            if (exitCode !== 0 || !result)
                result = {
                    "ok": false,
                    "message": "The Twitch helper failed."
                };
            // Keep the last good list visible when a refresh fails.
            if (!result.ok && root.follows.ok)
                result = Object.assign({}, root.follows, {
                    "message": result.message
                });
            if (!result.ok || result.message)
                result.failures = (root.follows.failures ?? 0) + 1;
            result.fetchedAt = Date.now();
            result.fetchStartedAt = 0;
            followsVar.set(result);
        }, 0, 30000, root);
    }

    // Waits until typing pauses. A helper that finishes after a newer search
    // started reports an old query, which is dropped.
    function search() {
        const query = searchQuery;
        if (!query) {
            Proc.release(searchId);
            searching = false;
            searchResult = {};
            return;
        }
        // Old results go at once, so Enter can't watch a match for an old query.
        searchResult = {};
        searching = true;
        Proc.runCommand(searchId, ["python3", helperPath, "--search", query], (output, exitCode) => {
            let result = null;
            try {
                result = JSON.parse(output.trim());
            } catch (error) {
                result = null;
            }
            if (exitCode !== 0 || !result)
                result = {
                    "ok": false,
                    "query": root.searchQuery,
                    "message": "The Twitch helper failed."
                };
            if (result.query !== root.searchQuery)
                return;
            root.searching = false;
            root.searchResult = result;
        }, 400, 15000, root);
    }

    onSearchQueryChanged: search()
    onInteractionActiveChanged: {
        if (!interactionActive)
            searchText = "";
    }

    // dms.service stops its whole cgroup on restart, which would close open
    // streams; a separate scope keeps players and chat running across restarts.
    function launch(args) {
        Quickshell.execDetached(["systemd-run", "--user", "--scope", "--quiet", "--collect", "python3", helperPath].concat(args));
    }

    // Without a groupId the stream starts a new group.
    function watch(channel, muted, groupId) {
        const title = channel.title ? channel.name + " - " + channel.title : channel.name;
        const args = ["--watch", channel.login, "--quality", quality, "--volume", volume, "--media-title", title];
        if (muted)
            args.push("--muted");
        if (chatInPlayer)
            args.push("--chat-in-player");
        if (followRaids)
            args.push("--follow-raids");
        if (groupId)
            args.push("--group", groupId);
        launch(args);
    }

    popoutWidth: 440
    popoutHeight: 520
    Component.onDestruction: {
        Proc.release(fetchId);
        Proc.release(searchId);
    }

    PluginGlobalVar {
        id: followsVar

        varName: "follows"
        defaultValue: ({})
    }

    // pluginId is injected after creation; the shared state can't be written before it.
    Timer {
        // Changing the interval restarts the timer, so a failure retries soon.
        interval: root.nextFetchSeconds * 1000
        repeat: true
        running: root.pluginId !== ""
        triggeredOnStart: true
        onTriggered: root.refresh(false)
    }

    // The helper rewrites this file whenever a stream joins or leaves a group.
    FileView {
        id: groupsFile

        path: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/twitch-follows-groups.json"
        printErrors: false
        onLoaded: {
            try {
                root.groups = JSON.parse(text()).groups ?? [];
            } catch (error) {}
        }
        onLoadFailed: root.groups = []
    }

    // Groups and uptimes only show in the open list, so only update them while
    // it is open.
    Timer {
        interval: 1000
        repeat: true
        running: root.interactionActive
        triggeredOnStart: true
        onTriggered: {
            root.now = Date.now();
            groupsFile.reload();
        }
    }

    // Until someone is live (or while loading, or after an error) the bar keeps
    // the icon and a count, so the widget never vanishes.
    horizontalBarPill: Component {
        Row {
            spacing: Theme.spacingXS

            DIcon {
                visible: root.liveChannels.length === 0
                name: "live_tv"
                size: root.iconSize
                color: Theme.surfaceVariantText
                anchors.verticalCenter: parent.verticalCenter
            }

            StyledText {
                visible: root.liveChannels.length === 0
                text: root.loaded ? "0" : "–"
                font.pixelSize: root.textSize
                color: root.hasError ? Theme.error : Theme.surfaceText
                anchors.verticalCenter: parent.verticalCenter
            }

            Repeater {
                model: root.liveChannels

                delegate: DCircularImage {
                    required property var modelData

                    width: root.barAvatarSize
                    height: root.barAvatarSize
                    anchors.verticalCenter: parent.verticalCenter
                    imageSource: modelData.avatar ?? ""
                    fallbackText: (modelData.name ?? "?").charAt(0).toUpperCase()
                    ringWidth: 0
                }
            }
        }
    }

    verticalBarPill: Component {
        Column {
            spacing: Theme.spacingXS

            DIcon {
                visible: root.liveChannels.length === 0
                name: "live_tv"
                size: root.iconSize
                color: Theme.surfaceVariantText
                anchors.horizontalCenter: parent.horizontalCenter
            }

            StyledText {
                visible: root.liveChannels.length === 0
                text: root.loaded ? "0" : "–"
                font.pixelSize: root.textSize
                color: root.hasError ? Theme.error : Theme.surfaceText
                anchors.horizontalCenter: parent.horizontalCenter
            }

            Repeater {
                model: root.liveChannels

                delegate: DCircularImage {
                    required property var modelData

                    width: root.barAvatarSize
                    height: root.barAvatarSize
                    anchors.horizontalCenter: parent.horizontalCenter
                    imageSource: modelData.avatar ?? ""
                    fallbackText: (modelData.name ?? "?").charAt(0).toUpperCase()
                    ringWidth: 0
                }
            }
        }
    }

    popoutContent: Component {
        PopoutComponent {
            id: popout

            headerText: "Twitch"
            detailsText: {
                if (root.searchQuery) {
                    if (root.searchResult.message)
                        return root.searchResult.message;
                    if (root.searching)
                        return "Searching live channels…";
                    const found = root.searchResult.live?.length ?? 0;
                    if (found === 0)
                        return "Nobody matching “" + root.searchQuery + "” is live.";
                    return found + " live " + (found === 1 ? "channel" : "channels") + " found";
                }
                if (root.follows.message)
                    return root.follows.message;
                if (!root.loaded)
                    return "Loading followed channels…";
                if (root.liveChannels.length === 0)
                    return "Nobody you follow is live right now.";
                return root.liveChannels.length + " live · logged in as " + root.follows.user;
            }

            headerActions: Component {
                DIconButton {
                    iconName: "refresh"
                    tooltipText: "Refresh"
                    enabled: !root.fetching
                    onClicked: root.refresh(true)
                }
            }

            // Opening the list focuses the popout around it (for Escape), so typing
            // would go nowhere; hand that focus on to the search field.
            Connections {
                function onActiveFocusItemChanged() {
                    const focused = popout.Window.window.activeFocusItem;
                    for (let item = popout.parent; item && root.interactionActive; item = item.parent) {
                        if (item === focused) {
                            searchField.forceActiveFocus();
                            return;
                        }
                    }
                }

                target: popout.Window.window
            }

            // The field with a gap below it, between the details and the list.
            Item {
                id: searchBar

                width: parent.width
                height: searchField.height + Theme.spacingS

                DSearchField {
                    id: searchField

                    width: parent.width
                    height: Theme.buttonHeightS
                    placeholderText: "Search live channels…"
                    maximumLength: 100
                    busy: root.searching
                    text: root.searchText
                    onTextChanged: root.searchText = text
                    // Enter watches the first channel found.
                    onAccepted: {
                        if (root.searchQuery && root.shownChannels.length > 0)
                            root.watch(root.shownChannels[0], false, "");
                    }
                    Component.onCompleted: Qt.callLater(() => searchField.forceActiveFocus())
                }
            }

            DListView {
                id: channelList

                // As tall as its rows, up to the room the screen leaves below the bar:
                // only then does it scroll (and show a scrollbar).
                readonly property real room: {
                    const screenRoom = popout.parentPopout?.maxBodyHeight ?? 0;
                    const total = screenRoom > 0 ? screenRoom : root.popoutHeight;
                    return total - popout.headerHeight - popout.detailsHeight - searchBar.height - PopoutMetrics.contentPadding * 2;
                }

                width: parent.width
                height: Math.min(contentHeight, room)
                interactive: contentHeight > room
                clip: true
                spacing: 2
                model: root.shownChannels

                delegate: Rectangle {
                    id: row

                    required property var modelData
                    readonly property int groupIndex: root.groupOf(modelData.login)

                    width: channelList.width
                    height: 58
                    radius: Theme.cornerRadius
                    color: rowHover.hovered ? Theme.surfaceTextHover : "transparent"

                    HoverHandler {
                        id: rowHover
                    }

                    // Below the group buttons, so they keep their own clicks.
                    MouseArea {
                        anchors.fill: parent
                        enabled: row.groupIndex < 0
                        acceptedButtons: Qt.LeftButton | Qt.RightButton
                        cursorShape: Qt.PointingHandCursor
                        onClicked: mouse => root.watch(row.modelData, mouse.button === Qt.RightButton, "")
                    }

                    DCircularImage {
                        id: avatar

                        width: 48
                        height: 48
                        anchors.left: parent.left
                        anchors.leftMargin: Theme.spacingXS
                        anchors.verticalCenter: parent.verticalCenter
                        imageSource: row.modelData.avatar ?? ""
                        fallbackText: (row.modelData.name ?? "?").charAt(0).toUpperCase()
                        ringWidth: 0
                    }

                    Column {
                        anchors.left: avatar.right
                        anchors.leftMargin: Theme.spacingM
                        anchors.right: actions.left
                        anchors.rightMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 2

                        Item {
                            width: parent.width
                            height: nameText.height

                            StyledText {
                                id: nameText

                                anchors.left: parent.left
                                anchors.right: viewers.visible ? viewers.left : parent.right
                                anchors.rightMargin: viewers.visible ? Theme.spacingS : 0
                                wrapMode: Text.NoWrap
                                text: row.modelData.name ?? ""
                                font.pixelSize: Theme.fontSizeLarge
                                font.weight: Font.Medium
                                color: Theme.surfaceText
                            }

                            // Hidden when Twitch gave no count.
                            Row {
                                id: viewers

                                visible: typeof row.modelData.viewers === "number"
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 2

                                DIcon {
                                    name: "person"
                                    size: Theme.fontSizeMedium
                                    color: Theme.surfaceVariantText
                                    anchors.verticalCenter: parent.verticalCenter
                                }

                                StyledText {
                                    text: viewers.visible ? root.formatViewers(row.modelData.viewers) : ""
                                    font.pixelSize: Theme.fontSizeMedium - 1
                                    color: Theme.surfaceVariantText
                                    anchors.verticalCenter: parent.verticalCenter
                                }
                            }
                        }

                        // Fixed height and visibility, so swapping game and title on
                        // hover never moves the name: titles often hold taller glyphs.
                        Item {
                            visible: !!(row.modelData.game || row.modelData.title || uptime.label)
                            width: parent.width
                            height: Math.ceil(detailText.font.pixelSize * 1.4)

                            StyledText {
                                id: detailText

                                anchors.left: parent.left
                                anchors.right: uptime.visible ? uptime.left : parent.right
                                anchors.rightMargin: uptime.visible ? Theme.spacingS : 0
                                height: parent.height
                                verticalAlignment: Text.AlignVCenter
                                wrapMode: Text.NoWrap
                                // The game by default; hovering reveals the stream title.
                                text: (rowHover.hovered ? row.modelData.title : row.modelData.game) ?? ""
                                font.pixelSize: Theme.fontSizeMedium - 1
                                color: Theme.surfaceVariantText
                            }

                            // How long the stream has been live.
                            Row {
                                id: uptime

                                readonly property string label: root.formatUptime(row.modelData.startedAt)

                                visible: label !== ""
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 2

                                DIcon {
                                    name: "schedule"
                                    size: Theme.fontSizeMedium
                                    color: Theme.surfaceVariantText
                                    anchors.verticalCenter: parent.verticalCenter
                                }

                                StyledText {
                                    text: uptime.label
                                    font.pixelSize: Theme.fontSizeMedium - 1
                                    color: Theme.surfaceVariantText
                                    anchors.verticalCenter: parent.verticalCenter
                                }
                            }
                        }
                    }

                    Row {
                        id: actions

                        anchors.right: parent.right
                        anchors.rightMargin: Theme.spacingXS
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: Theme.spacingXS

                        Repeater {
                            model: root.groupColumns

                            delegate: Item {
                                id: column

                                required property int modelData
                                readonly property var group: root.groups[modelData]
                                readonly property bool watching: row.groupIndex >= 0 && modelData === (root.groups[row.groupIndex]?.shared ? row.groupIndex : -1)

                                width: Theme.iconSize + Theme.spacingS * 2
                                height: width
                                anchors.verticalCenter: parent.verticalCenter

                                // A circle with an even size: the badge's own width
                                // follows its digit, which left it oval and off-center.
                                DBadge {
                                    visible: column.watching
                                    anchors.centerIn: parent
                                    width: 24
                                    height: 24
                                    text: String(row.groupIndex + 1)
                                    tooltipText: "Watching in group " + (row.groupIndex + 1)
                                }

                                DButton {
                                    visible: row.groupIndex < 0 && !!column.group
                                    anchors.fill: parent
                                    text: String(column.modelData + 1)
                                    buttonHeight: column.height
                                    minimumWidth: column.width
                                    tooltipText: "Add to group " + (column.modelData + 1) + " with " + (column.group?.streams ?? []).map(stream => stream.login).join(", ") + " (right-click: muted)"
                                    onClicked: root.watch(row.modelData, false, column.group.id)

                                    TapHandler {
                                        acceptedButtons: Qt.RightButton
                                        onTapped: root.watch(row.modelData, true, column.group.id)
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
