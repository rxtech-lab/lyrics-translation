import RxAgentSDK

extension LocalToolServerHandle {
    /// ACP clients that only accept stdio MCP still need the director's per-session tools.
    var withACPStdioBridge: Self {
        let forward = #"""
        while IFS= read -r request; do
            reply=$(printf '%s' "$request" | /usr/bin/curl --disable --noproxy '*' --silent --show-error --fail --header 'Content-Type: application/json' --data-binary @- "$1") || exit 1
            if [ -n "$reply" ]; then
                printf '%s\n' "$reply"
            fi
        done
        """#
        return Self(name: name, httpURL: httpURL,
                    stdioBridge: .init(command: "/bin/sh", args: ["-c", forward, "lyric-studio-mcp", httpURL.absoluteString]))
    }
}
