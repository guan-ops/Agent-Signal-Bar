import QtQuick
import QtQuick.Layouts

// ASBRow: title, optional explanation, trailing control.
RowLayout {
    id: root
    property string title
    property string subtitle
    default property alias trailing: trailingSlot.data

    Layout.fillWidth: true
    Layout.minimumHeight: 24
    spacing: Theme.m

    ColumnLayout {
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        spacing: 2
        AsbText {
            text: root.title
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            Layout.minimumWidth: 0
            Layout.fillWidth: true
        }
        AsbText {
            visible: root.subtitle.length > 0
            text: root.subtitle
            caption: true
            secondary: true
            // State paths and account names can have no word boundaries.
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            Layout.minimumWidth: 0
            Layout.fillWidth: true
        }
    }
    // A Row, so several trailing controls (Show + Export…) sit side by side instead of on top of each other.
    Row {
        id: trailingSlot
        Layout.alignment: Qt.AlignVCenter | Qt.AlignRight
        Layout.minimumWidth: implicitWidth
        spacing: Theme.s
    }
}
