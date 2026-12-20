import Foundation

/// The scripts TTYrant puts around the shell in each pane, and the
/// environment that makes the shell load them.
///
/// Three things come out of it. The shell reports its directory (OSC 7) and
/// when a command starts and ends (OSC 133). A `claude` typed by hand runs
/// our stand-in first, which adds TTYrant's settings to the real one. And
/// those settings have Claude note, per pane, which session is running.
public struct ShellIntegration: Sendable {
    /// The directory the scripts are written to.
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Where the running app keeps them. No spaces in the path: it goes on `PATH`.
    ///
    /// The installed app and a development build (`swift run`, a test run)
    /// get a directory each. The saved windows and the panes' Claude session
    /// files live here too, and two apps sharing them would open each
    /// other's windows and wipe each other's sessions.
    public static let standard = ShellIntegration(
        root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            Bundle.main.bundleIdentifier == "com.ttyrant.TTYrant" ? ".local/share/ttyrant" : ".local/share/ttyrant-dev"))

    /// Holds the `claude` stand-in; first on each pane's `PATH`.
    public var shimDirectory: URL { root.appendingPathComponent("bin") }
    /// What zsh is given as `ZDOTDIR` so that it reads our `.zshenv` first.
    public var zshDirectory: URL { root.appendingPathComponent("zsh") }
    /// The settings the stand-in adds to every `claude` it starts.
    public var claudeSettings: URL { root.appendingPathComponent("claude-settings.json") }
    /// One file per pane with a Claude session running in it, named after
    /// the pane, holding what Claude's `SessionStart` hook was given.
    public var sessionsDirectory: URL { root.appendingPathComponent("sessions") }
    private var sessionHook: URL { shimDirectory.appendingPathComponent("ttyrant-session") }
    /// The script that passes every hook call on to the app.
    private var agentHook: URL { shimDirectory.appendingPathComponent("ttyrant-hook") }
    /// The socket the app listens on for those calls (see `AgentListener`).
    public var agentSocket: URL { root.appendingPathComponent("agent.sock") }
    /// The hooks that tell the app what a session is doing.
    static let agentEvents = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
        "PermissionRequest", "PermissionDenied", "Notification", "Stop", "StopFailure", "Interrupt",
        "SubagentStart", "SubagentStop",
    ]
    /// What the session hooks, each quit and each launch did, a line each:
    /// the place to look when a session did not come back.
    public var restoreLog: URL { root.appendingPathComponent("restore.log") }

    /// Adds a line to the restore log.
    public func log(_ line: String) {
        // Test runs open and close windows of their own; keep them out of it.
        let process = ProcessInfo.processInfo.processName.lowercased()
        guard !process.contains("xctest"), !process.contains("testing") else { return }
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon))
        let data = Data("\(stamp) app \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: restoreLog) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: restoreLog)
        }
    }

    /// The settings every `claude` in a pane gets: hooks that keep the
    /// pane's session file, and hooks that report to the app.
    var claudeSettingsContents: String {
        func hook(_ script: URL, _ argument: String = "") -> [String: Any] {
            let command = "'\(script.path.replacingOccurrences(of: "'", with: "'\\''"))' \(argument)"
            return ["type": "command", "command": command.trimmingCharacters(in: .whitespaces), "timeout": 10]
        }
        var hooks: [String: [[String: Any]]] = [:]
        for event in Self.agentEvents {
            hooks[event] = [["hooks": [hook(agentHook)]]]
        }
        // This one waits for the user's answer, for as long as Claude's own
        // prompt may stand.
        var ask = hook(agentHook, "ask")
        ask["timeout"] = 86400
        hooks["PermissionRequest"] = [["hooks": [ask]]]
        hooks["SessionStart"]?.insert(["hooks": [hook(sessionHook, "start")]], at: 0)
        hooks["SessionEnd"]?.insert(["hooks": [hook(sessionHook, "end")]], at: 0)
        let settings: [String: Any] = ["hooks": hooks]
        let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data ?? Data("{}".utf8), as: UTF8.self) + "\n"
    }

    /// The Claude session running in a pane, if one is.
    public func claudeSession(inPane paneID: String) -> ClaudeSession? {
        let file = sessionsDirectory.appendingPathComponent("\(paneID).json")
        return (try? Data(contentsOf: file)).flatMap(ClaudeSession.init(hookPayload:))
    }

    /// Drops every pane's session file: they name panes of an earlier run.
    public func forgetClaudeSessions() {
        try? FileManager.default.removeItem(at: sessionsDirectory)
    }

    private var files: [(url: URL, contents: String, executable: Bool)] {
        [
            (shimDirectory.appendingPathComponent("claude"), Self.claudeShim, true),
            (sessionHook, Self.sessionHookScript, true),
            (agentHook, Self.agentHookScript, true),
            (claudeSettings, claudeSettingsContents, false),
            (zshDirectory.appendingPathComponent(".zshenv"), Self.zshenv, false),
            (zshDirectory.appendingPathComponent("integration.zsh"), Self.zshIntegration, false),
        ]
    }

    /// Writes the scripts, replacing any that differ from this build's.
    public func install() throws {
        let manager = FileManager.default
        for file in files {
            try manager.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? String(contentsOf: file.url, encoding: .utf8)) != file.contents {
                try file.contents.write(to: file.url, atomically: true, encoding: .utf8)
            }
            try manager.setAttributes([.posixPermissions: file.executable ? 0o755 : 0o644], ofItemAtPath: file.url.path)
        }
    }

    public var isInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) }
    }

    /// `base` with what a pane's shell needs added. Without the scripts on
    /// disk only the pane id is added: pointing zsh at a directory that is
    /// not there would cost the user their own startup files.
    public func environment(_ base: [String: String], shell: String, paneID: String) -> [String: String] {
        var environment = base
        environment["TTYRANT_PANE_ID"] = paneID
        // Left over when the app itself was started from one of its panes.
        environment["TTYRANT_SHELL_DIR"] = nil
        guard isInstalled else { return environment }

        environment["TTYRANT_SHELL_DIR"] = root.path
        let shims = shimDirectory.path
        let rest = (base["PATH"] ?? "/usr/bin:/bin").split(separator: ":").filter { $0 != shims }
        environment["PATH"] = ([shims] + rest.map(String.init)).joined(separator: ":")

        if URL(fileURLWithPath: shell).lastPathComponent == "zsh" {
            environment["TTYRANT_ORIG_ZDOTDIR"] = base["ZDOTDIR"]
            environment["ZDOTDIR"] = zshDirectory.path
        }
        return environment
    }

    // MARK: The scripts

    static let claudeShim = #"""
        #!/bin/sh
        # TTYrant's stand-in for `claude`. It runs the real one, the next on PATH,
        # with TTYrant's settings added. Claude takes one --settings value, so a
        # value given by the user is merged into ours and the flag is passed once.
        # An app started from the Dock gets launchd's PATH, and startup files
        # often leave out where Claude installs itself, so those folders are
        # searched after PATH.

        self_dir=$(cd "$(dirname "$0")" && pwd -P)

        real=
        old_ifs=$IFS
        IFS=:
        set -f
        for dir in $PATH:$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin; do
            [ -n "$dir" ] || continue
            [ -x "$dir/claude" ] && [ ! -d "$dir/claude" ] || continue
            [ "$(cd "$dir" 2>/dev/null && pwd -P)" = "$self_dir" ] && continue
            # Another TTYrant's stand-in (a dev build started from a pane of the
            # installed app has both on PATH): each would run the other forever.
            head -c 64 "$dir/claude" 2>/dev/null | LC_ALL=C grep -q "TTYrant's stand-in" && continue
            real=$dir/claude
            break
        done
        set +f
        IFS=$old_ifs

        if [ -z "$real" ]; then
            echo "ttyrant: there is no claude on PATH" >&2
            exit 127
        fi

        ours=$self_dir/../claude-settings.json
        [ -r "$ours" ] || exec "$real" "$@"

        # Take the user's --settings out of the arguments.
        theirs=
        found=
        take=
        literal=
        for arg do
            shift
            if [ -n "$take" ]; then
                theirs=$arg
                found=1
                take=
                continue
            fi
            if [ -z "$literal" ]; then
                case $arg in
                    --) literal=1 ;;
                    --settings) take=1; continue ;;
                    --settings=*) theirs=${arg#--settings=}; found=1; continue ;;
                esac
            fi
            set -- "$@" "$arg"
        done
        # A --settings with nothing after it: Claude's error to report, not ours.
        [ -z "$take" ] || exec "$real" "$@" --settings

        [ -n "$found" ] || exec "$real" --settings "$ours" "$@"

        # Objects merge key by key, lists are joined (so both sets of hooks run),
        # and for anything else the user's value wins.
        merge='
        def merge($a; $b):
            if ($a | type) == "object" and ($b | type) == "object" then
                reduce ($b | keys_unsorted[]) as $k ($a;
                    .[$k] = (if has($k) then merge(.[$k]; $b[$k]) else $b[$k] end))
            elif ($a | type) == "array" and ($b | type) == "array" then $a + $b
            else $b end;
        if length == 2 and all(.[]; type == "object") then merge(.[0]; .[1])
        else error("settings must be two objects") end'

        # The value is JSON itself or the path of a file that holds it.
        trimmed=${theirs#"${theirs%%[![:space:]]*}"}
        if [ "${trimmed#\{}" != "$trimmed" ]; then
            merged=$(printf '%s' "$theirs" | jq -c -s "$merge" "$ours" - 2>/dev/null) || merged=
        else
            merged=$(jq -c -s "$merge" "$ours" "$theirs" 2>/dev/null) || merged=
        fi

        # No jq, or a value that did not parse: pass theirs alone and let Claude
        # say what is wrong with it.
        [ -n "$merged" ] || exec "$real" --settings "$theirs" "$@"

        exec "$real" --settings "$merged" "$@"

        """#

    static let agentHookScript = #"""
        #!/bin/sh
        # Run by Claude's hooks, with the hook's JSON on standard input. Sends the
        # pane's id and that JSON to the TTYrant that owns the pane, and prints
        # nothing: what some hooks print goes into Claude's context. With no app
        # listening it does nothing, and it never holds Claude up for long.
        #
        # With "ask" (a permission request) it stays on the line and prints what
        # the app answers, which is Claude's decision JSON, or nothing when the
        # app hangs up. Claude asks in the pane all the while.

        [ -n "$TTYRANT_PANE_ID" ] || exit 0
        socket=$(cd "$(dirname "$0")/.." && pwd -P)/agent.sock
        [ -S "$socket" ] || exit 0
        if [ "$1" = ask ]; then
            { printf '%s\n' "$TTYRANT_PANE_ID"; cat; } | /usr/bin/nc -U "$socket" 2>/dev/null
            exit 0
        fi
        { printf '%s\n' "$TTYRANT_PANE_ID"; cat; } | /usr/bin/nc -U -w 2 "$socket" >/dev/null 2>&1
        exit 0

        """#

    static let sessionHookScript = #"""
        #!/bin/sh
        # Run by Claude's SessionStart and SessionEnd hooks, with the hook's JSON
        # on standard input. Keeps one file per pane that says which session is
        # running there, so TTYrant can resume it after a restart. It prints
        # nothing: what a SessionStart hook prints goes into Claude's context.

        root=$(cd "$(dirname "$0")/.." && pwd -P)
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) hook $1 pane=${TTYRANT_PANE_ID:-none}" >>"$root/restore.log"
        [ -n "$TTYRANT_PANE_ID" ] || exit 0
        dir=$root/sessions
        file=$dir/$TTYRANT_PANE_ID.json

        case $1 in
            start)
                mkdir -p "$dir" && cat >"$file.$$" && mv -f "$file.$$" "$file"
                ;;
            end)
                cat >/dev/null
                rm -f "$file"
                ;;
        esac
        exit 0

        """#

    static let zshenv = #"""
        # TTYrant starts zsh with ZDOTDIR set to this directory, so this file
        # runs first. It gives ZDOTDIR back, runs the user's own .zshenv, and
        # loads the integration. zsh then finds every later startup file in the
        # user's directory as usual.

        if [[ -n ${TTYRANT_ORIG_ZDOTDIR+set} ]]; then
            export ZDOTDIR=$TTYRANT_ORIG_ZDOTDIR
            unset TTYRANT_ORIG_ZDOTDIR
        else
            unset ZDOTDIR
        fi

        [[ ! -r ${ZDOTDIR:-$HOME}/.zshenv ]] || builtin source "${ZDOTDIR:-$HOME}/.zshenv"

        if [[ -o interactive && -r $TTYRANT_SHELL_DIR/zsh/integration.zsh ]]; then
            builtin source "$TTYRANT_SHELL_DIR/zsh/integration.zsh"
        fi

        """#

    static let zshIntegration = #"""
        # TTYrant shell integration for zsh, loaded in interactive shells.

        [[ -n $TTYRANT_SHELL_DIR ]] || return 0
        (( ! ${+functions[_ttyrant_precmd]} )) || return 0

        builtin autoload -Uz add-zsh-hook
        builtin typeset -g _ttyrant_command_running=

        # Before each prompt.
        _ttyrant_precmd() {
            builtin local ret=$?
            builtin emulate -L zsh
            builtin setopt extended_glob no_multibyte

            # Startup files, and path_helper on a Mac, reorder PATH. Put the
            # stand-ins back in front.
            if [[ $path[1] != $TTYRANT_SHELL_DIR/bin ]]; then
                path=($TTYRANT_SHELL_DIR/bin ${path:#$TTYRANT_SHELL_DIR/bin})
            fi

            # OSC 133 D: the command ended, with its exit status.
            if [[ -n $_ttyrant_command_running ]]; then
                builtin printf '\e]133;D;%d\a' $ret
                _ttyrant_command_running=
            fi

            # OSC 7: the directory, as a file URL.
            builtin printf '\e]7;file://%s%s\a' "$HOST" \
                "${PWD//(#m)[^A-Za-z0-9\/._~-]/%${(l:2::0:)$(( [##16] #MATCH ))}}"

            # OSC 133 A: a prompt starts.
            builtin printf '\e]133;A\a'
        }

        # After a command line is accepted, before it runs. OSC 133 C.
        _ttyrant_preexec() {
            _ttyrant_command_running=1
            builtin printf '\e]133;C\a'
        }

        add-zsh-hook precmd _ttyrant_precmd
        add-zsh-hook preexec _ttyrant_preexec

        """#
}
