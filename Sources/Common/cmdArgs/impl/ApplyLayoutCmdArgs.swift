public struct ApplyLayoutCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    public init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .applyLayout,
        help: apply_layout_help_generated,
        flags: [
            "--workspace": workspaceSubArgParser(),
            "--stdin": ArgParser(\.commonState.explicitStdinFlag, constSubArgParserFun(true)),
        ],
        posArgs: [],
    )
}

func parseApplyLayoutCmdArgs(_ args: StrArrSlice) -> ParsedCmd<ApplyLayoutCmdArgs> {
    parseSpecificCmdArgs(ApplyLayoutCmdArgs(rawArgs: args), args)
        .filter("--stdin is mandatory. apply-layout reads the layout JSON from stdin") { $0.commonState.explicitStdinFlag == true }
}
