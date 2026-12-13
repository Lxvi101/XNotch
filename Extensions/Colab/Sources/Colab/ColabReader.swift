import Foundation
import UsageCommand

struct Balance: Identifiable, Equatable {
    let id: String
    var units: Double?
    var hourly: Double?
    var assignments: Int?
}

enum ColabReader {
    static func validHost(_ name: String) -> Bool {
        name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}/#) != nil
    }

    static func fetch(host: String) async throws -> [Balance] {
        guard validHost(host) else { throw UsageCommand.Failure.unavailable }
        let data = try await UsageCommand.run("/usr/bin/ssh", [
            "-T", "-oBatchMode=yes", "-oConnectTimeout=6", "-oStrictHostKeyChecking=yes",
            "-oClearAllForwardings=yes", "-oForwardAgent=no", host, "/bin/zsh", "-s"
        ], input: Data(script.utf8), timeout: 42)
        let readings = parse(String(decoding: data, as: UTF8.self))
        guard !readings.isEmpty else { throw UsageCommand.Failure.unavailable }
        return readings
    }

    static func parse(_ output: String) -> [Balance] {
        var result = [Balance]()
        for line in output.split(separator: "\n") {
            if line.hasPrefix("profile ") {
                let name = String(line.dropFirst(8))
                guard validHost(name), !result.contains(where: { $0.id == name }) else { return [] }
                result.append(Balance(id: name))
                continue
            }
            guard let index = result.indices.last, let delimiter = line.firstIndex(of: ":") else { continue }
            let number = line[line.index(after: delimiter)...].drop(while: { $0 == " " }).prefix(while: { $0.isNumber || $0 == "." })
            guard let value = Double(number), value.isFinite else { continue }
            switch line[..<delimiter] {
            case "Current balance": result[index].units = value
            case "Usage rate": result[index].hourly = value
            case "Active assignments": result[index].assignments = Int(number)
            default: break
            }
        }
        return result
    }

    // SSH sessions cannot access the login Keychain. Run the existing CLI shims inside
    // the logged-in user's GUI session. No installed daemon, persistent job or token export.
    static let script = #"""
    set -eu
    umask 077
    dir=$(mktemp -d /tmp/xnotch-colab.XXXXXXXX)
    job=dev.levi.XNotch.colab.$$
    domain=gui/$(id -u)
    trap 'launchctl bootout "$domain/$job" 2>/dev/null || true; rm -rf "$dir"' EXIT
    cat >"$dir/read.zsh" <<'SCRIPT'
    export PATH=$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin
    for folder in "$HOME"/.config/colab-cli/profiles/*(N/); do
        profile=${folder:t}
        [[ "$profile" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$ ]] || continue
        cli="$HOME/.local/bin/colab-$profile"
        [[ -x "$cli" ]] || continue
        echo "profile $profile"
        "$cli" usage </dev/null 2>&1 | grep -E '^(Current balance|Usage rate|Active assignments): [0-9.]+( compute units|/hr)?$' || true
    done
    echo finished
    SCRIPT
    cat >"$dir/read.plist" <<PLIST
    <plist version="1.0"><dict>
    <key>Label</key><string>$job</string>
    <key>ProgramArguments</key><array><string>/bin/zsh</string><string>$dir/read.zsh</string></array>
    <key>StandardOutPath</key><string>$dir/result</string><key>RunAtLoad</key><true/>
    </dict></plist>
    PLIST
    launchctl bootstrap "$domain" "$dir/read.plist"
    for i in {1..30}; do
        if grep -q '^finished$' "$dir/result" 2>/dev/null; then cat "$dir/result"; exit 0; fi
        sleep 1
    done
    exit 1
    """#
}
