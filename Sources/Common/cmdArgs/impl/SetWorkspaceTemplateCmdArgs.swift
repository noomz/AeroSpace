public struct SetWorkspaceTemplateCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    public init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .setWorkspaceTemplate,
        help: set_workspace_template_help_generated,
        flags: [
            "--workspace": workspaceSubArgParser(),
            "--stdin": ArgParser(\.commonState.explicitStdinFlag, constSubArgParserFun(true)),
            "--apply": trueBoolFlag(\.apply),
        ],
        posArgs: [],
    )

    public var apply: Bool = false
}

func parseSetWorkspaceTemplateCmdArgs(_ args: StrArrSlice) -> ParsedCmd<SetWorkspaceTemplateCmdArgs> {
    parseSpecificCmdArgs(SetWorkspaceTemplateCmdArgs(rawArgs: args), args)
        .filter("--workspace is mandatory") { $0.workspaceName != nil }
        .filter("Specify --stdin or --apply") { $0.commonState.explicitStdinFlag == true || $0.apply }
}
