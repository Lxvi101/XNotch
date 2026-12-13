# Colab

Enable Colab in XNotch’s extension settings and connect a trusted SSH alias for a Mac with a logged-in desktop session. The alias must already work with noninteractive SSH and a verified host key. Disconnecting stops polling and clears the displayed readings.

The remote Mac needs the [official Google Colab CLI](https://github.com/googlecolab/google-colab-cli) and a separate signed-in wrapper for each account. For each directory under `~/.config/colab-cli/profiles/<name>`, the extension looks for an executable `~/.local/bin/colab-<name>` and calls it with the single argument `usage`. These wrappers are a local convention. They must isolate the CLI’s Keychain entry and session file per account.

A temporary launchd job runs the wrappers in the logged-in user’s GUI session. This lets the CLI use the login Keychain. The check returns profile names, compute-unit balances, hourly consumption and active assignment counts. The job and temporary files are removed after the check. It never starts a runtime. If a profile shows Unavailable, check its usage command in Terminal on the remote Mac.

The extension refreshes every ten minutes and supports manual refresh. Run the tests from this directory with `swift test`. For a live check, run `XNOTCH_TEST_SSH_ALIAS=macmini swift test` with your own alias.
