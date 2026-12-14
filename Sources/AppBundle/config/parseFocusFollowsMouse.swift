private let focusFollowsMouseParserTable: [String: any ParserProtocol<FocusFollowsMouse>] = [
    "enabled": Parser(\.enabled, parseBool),
    "delay-ms": Parser(\.delayMs, parseNonNegativeInt),
    "edge-inset": Parser(\.edgeInset, parseNonNegativeInt),
    "floating-cover-percent": Parser(\.floatingCoverPercent, parsePercent),
    "ignore-enclosing-window": Parser(\.ignoreEnclosingWindow, parseBool),
    "pinned-apps": Parser(\.pinnedApps, parseSetOfStrings),
]

private func parseNonNegativeInt(_ raw: OrderedJson, _ backtrace: ConfigBacktrace) -> ResOrConfigParseDiagnostic<Int> {
    parseInt(raw, backtrace)
        .flatMap { $0.takeIf { $0 >= 0 }.toResult(.init(backtrace, "Must be non-negative")) }
}

private func parsePercent(_ raw: OrderedJson, _ backtrace: ConfigBacktrace) -> ResOrConfigParseDiagnostic<Int> {
    parseInt(raw, backtrace)
        .flatMap { $0.takeIf { (0 ... 100).contains($0) }.toResult(.init(backtrace, "Must be in [0, 100] range")) }
}

func parseFocusFollowsMouse(_ rawConfig: OrderedJson, _ backtrace: ConfigBacktrace, _ c: inout ConfigParserContext) -> FocusFollowsMouse {
    parseNonEmptyTable(rawConfig, FocusFollowsMouse(), focusFollowsMouseParserTable, backtrace, &c)
}
