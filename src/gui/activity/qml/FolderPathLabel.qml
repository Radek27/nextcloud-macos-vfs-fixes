/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

import "../../tray"

// A folder path such as "Documents/Projects/2026/December", shortened folder by folder to fit
// availableWidth: "Documents › … › 2026 › December", then "Documents › … › December", then "… › December".
// Folder names are never cut, except a last folder that does not fit on its own.
EnforcedPlainTextLabel {
    id: root

    /// Path with "/" between the folders, without a leading "/"
    property string folder: ""
    /// Width the path may take; give the label at most this width
    property real availableWidth: 0

    /// True when folders were left out or a folder name is cut
    readonly property bool shortened: text !== fullText

    readonly property string separator: " › "
    readonly property string ellipsis: "…"
    readonly property var parts: folder.split("/").filter(part => part !== "")
    readonly property string fullText: parts.join(separator)

    // From longest to shortest: the full path, then the first folder with fewer and fewer of the last ones
    readonly property var candidates: {
        const count = parts.length
        const result = [fullText]
        for (let kept = count - 2; kept >= 1; --kept) {
            result.push([parts[0], ellipsis].concat(parts.slice(count - kept)).join(separator))
        }
        if (count >= 2) {
            result.push([ellipsis, parts[count - 1]].join(separator))
        }
        return result
    }

    function textWidth(candidate) {
        return Math.ceil(metrics.advanceWidth(candidate))
    }

    text: {
        for (const candidate of candidates) {
            if (textWidth(candidate) <= availableWidth) {
                return candidate
            }
        }
        return candidates[candidates.length - 1]
    }

    /// Width of the shortest form, "… › December"; below this the last folder name gets cut ("… › Dece…")
    readonly property real compactWidth: textWidth(candidates[candidates.length - 1])

    elide: Text.ElideRight
    maximumLineCount: 1

    FontMetrics {
        id: metrics
        font: root.font
    }
}
