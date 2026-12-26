import QtQuick
import QtQuick.Layouts

// The count can be the last word in a translation. Move the expiry list
// below the count when either label would be cut off by the tray width.
GridLayout {
    id: root
    required property string title
    required property string detail
    property bool compact: false

    Layout.fillWidth: true
    columnSpacing: 5
    rowSpacing: 3
    columns: countText.implicitWidth + columnSpacing + clock.implicitWidth
             + expiryRow.spacing + expiry.implicitWidth + 2 <= width ? 2 : 1

    AsbText {
        id: countText
        text: root.title
        caption: root.compact
        secondary: root.compact
        strong: !root.compact
        elide: Text.ElideNone
        wrapMode: Text.Wrap
        Layout.minimumWidth: 0
        Layout.fillWidth: true
    }
    RowLayout {
        id: expiryRow
        visible: root.detail.length > 0
        spacing: 5
        Layout.fillWidth: root.columns === 1
        Icon { id: clock; name: "clock"; size: root.compact ? 11 : 12; color: Theme.secondary }
        AsbText {
            id: expiry
            text: root.detail
            caption: true
            secondary: true
            elide: Text.ElideNone
            wrapMode: Text.Wrap
            Layout.minimumWidth: 0
            Layout.fillWidth: true
        }
    }
}
