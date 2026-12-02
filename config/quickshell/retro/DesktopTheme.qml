import QtQuick
import Quickshell
import Quickshell.Io

Scope {
    id: theme
    readonly property string stateHome: Quickshell.env("XDG_STATE_HOME")
        || Quickshell.env("HOME") + "/.local/state"
    readonly property bool christmas: selection.text().trim() === "christmas"

    // Keep the Retro colors as the fallback for every component.
    readonly property var christmasColors: ({
        "#111827": "#101F1A",
        "#151F31": "#162A22",
        "#182337": "#182E25",
        "#1C2639": "#213E31",
        "#293655": "#324A36",
        "#2C3B59": "#623136",
        "#30405E": "#345746",
        "#34415A": "#385343",
        "#3D4C68": "#4D6B55",
        "#4B5C7D": "#5D7666",
        "#53678C": "#597961",
        "#71809A": "#859685",
        "#7C8BA6": "#9AAA96",
        "#879BCB": "#A7C4AF",
        "#A4BBD8": "#B5D9C1",
        "#A5B2C9": "#B3C5B7",
        "#A5B4FC": "#F1BE80",
        "#A6CECA": "#A9DDB8",
        "#A7C0DB": "#BCD6A6",
        "#ACD2B5": "#ABD9B6",
        "#B8B8DE": "#E6AEAA",
        "#CDD6FF": "#F7D6AD",
        "#CFBF91": "#D88982",
        "#D8C7A6": "#E6CAA6",
        "#D8D6EE": "#E5D6BF",
        "#E7D39B": "#F1D58F",
        "#E8EDF7": "#F3E9D7",
        "#EF8F9C": "#F3A09D",
        "#F2F4FF": "#FFF0D7",
        "#F5F7FF": "#FFF4E4"
    })

    function colorFor(retroColor: string): string {
        return christmas ? christmasColors[retroColor] ?? retroColor : retroColor
    }

    FileView {
        id: selection
        path: theme.stateHome + "/desktop-theme/current"
        printErrors: false
        watchChanges: true
        onFileChanged: reload()
    }

    onChristmasChanged: console.info("Retro desktop theme:", christmas ? "christmas" : "default")
}
