# SP-3 · Command-line access to the store

The sandboxed tool opened and wrote the Mac app's SQLite store directly in a development-signed build and in an internal TestFlight build. The development run also observed the app refresh on the tool's notification. The [spike brief](../plan/SP-3.md) defines the checks, and the [code-half note](../notes/SP-3.md) records the development runs. The spike code stays on `spike/agent-access`.

## Development-signed checks

The 2026-11-20 runs used macOS 27.3 (26C5047e), Xcode 27.2 (27B52) and the MacOSX 27.2 SDK. The spike at `a9c95718` used the development app and CLI identifiers, a synthetic GRDB store in WAL mode, and two app-group forms. These runs used neither iCloud nor push.

| Check | Result |
|---|---|
| Bare tool in `Contents/MacOS`, team-signed for development, without a profile | `--version` started. With the Team-ID group the tool opened the WAL store, committed a write and posted the Darwin notification. The group was approved without a group consent prompt. |
| Same tool with the `group.` group | The system denied access without prompting. A write failed with `NSCocoaErrorDomain` 513. The system log named platform binaries, Mac App Store, profile-validated entitlements, iPad apps and TestFlight as the accepted signature categories. |
| Helper bundle and app | The helper behaved like the bare tool, both without a profile and with Xcode's wildcard development profile. The app with that wildcard profile also failed to write to the `group.` container with 513. Xcode 27.2 chose a wildcard profile that authorised neither group even with `REGISTER_APP_GROUPS=YES` and the project capability enabled. |
| Tool with only `inherit`, launched from Terminal | Trapped before `main` with “Process is not in an inherited sandbox.” |
| Tool without embedded Info.plist, launched from Terminal | Trapped before `main`. The sandbox setup reported that the Info.plist from the code signature lacked `kCFBundleIdentifierKey`. |
| Sandboxed app as parent | The bare tool, helper and no-Info.plist tool trapped in `_libsecinit_appsandbox`. The `inherit` tool ran inside the parent's container and used the parent's groups after its identity was allowed into the parent's data container. |
| Tool writes while the app has the Team-ID store open | The app read the new counter on receipt of the Darwin notification. Two tools also shared the WAL store in a separate run. The app and both tool processes were never run together. |
| Unsandboxed shell as an MCP client stand-in | Over standard input and output the open session read counter 1, read 2 after another process wrote, then wrote 3. End of input made the tool exit 0. The spike used a shell stand-in for the client and protocol I/O. |
| PATH and executable identity | A symbolic link, called by name or by its absolute path, preserved the sandbox and store access. `Bundle.main` lost the embedded Info.plist, bundle ID and version. A shim that used `exec` on the real path preserved the plist. A copy of the binary outside the bundle also kept its identity and plist. |
| Export destinations | Named folders under the temporary directory and home directory both failed with `NSCocoaErrorDomain` 513. Redirecting a synthetic Markdown export from stdout to a file worked. Writing inside the group container worked too. |

### Both packaging rules in architecture §15

1. A tool launched from Terminal needs its own `com.apple.security.app-sandbox` and `com.apple.security.application-groups` entitlements and an embedded Info.plist, produced with `CREATE_INFOPLIST_SECTION_IN_BINARY`. The plist's `CFBundleIdentifier` matches the tool's signing identifier. The executable sits beside the app executable in `Contents/MacOS` and runs with its own sandbox. The two launch counter-examples above show the consequences of using `inherit` alone or omitting the plist.
2. A bare executable has no place for a provisioning profile. Development signing without a profile passed with the Team-ID form and failed with the `group.` form. The distribution-signed check below passed with both forms using the bare executable. An explicitly group-authorising development profile and a distribution-signed helper bundle remain untested. See [architecture §15](../architecture.md#15-mac-specifics).

### Two signers on the build Mac

The locally signed gate build had already created app and tool data containers under the development identifiers. When the team-signed tool first started, `secinitd` reported “not in ACL for container” and prompted. Every start of that tool identifier waited in sandbox setup, including the ad hoc signed gate's `knot-dev --version`. Other sandboxed processes continued. The owner approved that prompt and two later ones, for the team-signed app in its own container and for the spawned tool's identity in the app's container. The local and team-signed builds then both started.

These were data-container ACL dialogs, distinct from group-container access. Allow one owner-approved dialog per new signer of each existing container and bound sandboxed verification starts so a pending dialog cannot hold the gate indefinitely.

## Distribution-signed TestFlight sitting

The 2026-11-28/29 UTC sitting used Knot Dev `0.3.0 (1)`, `com.p3ob7o.knot.dev`, installed from internal TestFlight on macOS 27.3 in a fresh user account where Knot Dev had never run. The archive came from `spike/agent-access` at `1363f7648`, using the `SP3Upload` Release scheme, Xcode 27.2 (27B52) and the macOS 27.2 SDK. The upload was internal-only. The spike used synthetic data and development identifiers throughout, leaving the retired app, the default store and the real iCloud container untouched. The M1 install over the retired app and the M7 install over M6 remain separate checks. The owner creates the production App Store Connect record for `com.p3ob7o.knot` at G5.

Before upload, `codesign --verify --strict --deep` passed. `Contents/MacOS` held exactly `Knot Dev` and `knot-dev`. The distribution bundle omitted the helper and the two launch counter-examples. Both shipped binaries carried the sandbox entitlement and both development app groups. The bare tool had its own signature and signing identifier, `com.p3ob7o.knot.dev.cli`, and an embedded Info.plist with 18 entries.

The window's first read opened both stores at counter 0. From Terminal, the owner invoked `/Applications/Knot Dev.app/Contents/MacOS/knot-dev`.

| Check | `group.com.p3ob7o.knot.dev` | `<team>.com.p3ob7o.knot.dev` |
|---|---|---|
| Store container | `~/Library/Group Containers/group.com.p3ob7o.knot.dev/` | `~/Library/Group Containers/<team>.com.p3ob7o.knot.dev/` |
| `probe` (Team-ID form adds `--team-group`) | `sandboxed: true`, `bundleID: "com.p3ob7o.knot.dev.cli"`, `sandboxContainerID: "com.p3ob7o.knot.dev.cli"`, store opened, WAL, counter 0, zero notes, origin `none` | `sandboxed: true`, `bundleID: "com.p3ob7o.knot.dev.cli"`, same sandbox container ID by launch configuration, store opened, WAL, counter 0, zero notes, origin `none` |
| `add synthetic` (Team-ID form adds `--team-group`) | Store opened, `wrote: true`, `posted: true`, counter 0 → 1, one note, origin `cli` | Store opened, `wrote: true`, `posted: true`, counter 0 → 1, one note, origin `cli` |
| `cleanup` (Team-ID form adds `--team-group`) | Removed `spike.sqlite`, its WAL and SHM files, and `SP3-spike/`. Nothing left. | Removed the same files and folder from the Team-ID container. Nothing left. |
| System consent dialogs | Zero on app launch and all CLI calls | Zero on app launch and all CLI calls |

Both probes returned the tool's bundle ID from its embedded Info.plist at runtime after TestFlight signing and launch. The sitting record quotes the sandbox container ID for the `group.` probe. Both invocations launched the same signed executable in its own sandbox. The `--team-group` flag selects the shared store after sandbox setup.

Both TestFlight forms passed direct reads and writes (`store: opened`, `wrote: true`, counter 0 → 1), Darwin notification posting (`posted: true`), and cleanup (`left: []`), with zero consent dialogs. The app was running during both writes. The owner did not inspect the post-`add` `(moved)` window text required by the [code-half sitting procedure](../notes/SP-3.md#the-distribution-signed-check-prepared). The development-signed run supplied the live cross-process refresh evidence. The owner confirmed the Gate G3 decision on the combined evidence.

### Privacy manifests

The development app and its helper carried the app manifest and GRDB's manifest. In the distribution archive, the app manifest sat at `Contents/Resources/PrivacyInfo.xcprivacy` and GRDB's at `Contents/Resources/GRDB_GRDB.bundle/Contents/Resources/PrivacyInfo.xcprivacy`. The bare tool links GRDB statically and carried no separate manifest or resources bundle. Upload and export succeeded with zero warnings. App Store Connect accepted and processed this exact arrangement for internal TestFlight with zero privacy-manifest warnings, rejections or emails from Apple.

## PATH and MCP

A sandboxed Settings process needs user involvement to install a command into an external PATH directory. Use a shell shim named `knot` for shipping builds or `knot-dev` for development. The shim uses `exec` on the real bundle path and forwards its arguments. For example, with the development app installed in `/Applications`:

```sh
#!/bin/sh
exec "/Applications/Knot Dev.app/Contents/MacOS/knot-dev" "$@"
```

Settings can present the command that writes the shim or use a user-selected folder from an open panel. The shell shim was tested. The open-panel installation remains for WP-34 to choose and verify with the owner. A symbolic link loses the plist that WP-01 reads for flavour and version. Its fallback to `dev` could let an agent run the milestone tool, so the installed command must preserve the executable's flavour.

For an unsandboxed MCP client, give the executable's absolute path and the `mcp` argument. With the default installation that is `/Applications/Knot.app/Contents/MacOS/knot-cli` or `/Applications/Knot Dev.app/Contents/MacOS/knot-dev`. `knot` is the command name. The milestone bundle filename is `knot-cli` to avoid a case-insensitive collision with the app executable `Knot`. The client uses standard input and output and needs no PATH entry. A sandboxed MCP app cannot spawn the tool with its independent sandbox. The spawn and pipe evidence comes from the development app and shell stand-ins. The TestFlight sitting used Terminal. See [the identifier configuration](../../Apps/Config/Identifiers.xcconfig).

### Shipping Mac App Store examples

The code half inspected the installed bundles and public delivery instructions. Neither app was launched for the check.

| App | Bundle and signing | How the user invokes it |
|---|---|---|
| Day One 2026.23 | `Contents/MacOS/dayone`, a bare, Apple-signed executable with its own sandbox, embedded Info.plist, Team-ID groups and no provisioning profile | Its guide has the user run an installer with `sudo` that writes `/usr/local/bin/dayone`. The CLI finds the app through `DAYONE_APP_PATH`. Day One is the direct-access example. |
| DetailsPro 6.20.0 | `Contents/MacOS/detailspro-mcp`, a bare, Apple-signed executable with its own sandbox, embedded Info.plist, a `group.` entitlement, `network.client` and no provisioning profile | Settings gives an absolute path and `claude mcp add` and `codex mcp add` commands. Its server needs the app running and bridges over loopback port 13777. This shows shipping bare-tool packaging with a `group.` entitlement. |

## Store location and export

The shipping Mac store lives at `~/Library/Group Containers/group.com.p3ob7o.knot/KnotStore/knot.sqlite`. Team-signed local development uses `~/Library/Group Containers/<team>.com.p3ob7o.knot.dev/KnotStore/knot.sqlite`, subject to the development worktree isolation rules. Ad hoc builds without an app group keep the app's store in its own container, where the tool cannot open it. The spike used a synthetic SQLite store under `SP3-spike/`. WP-10 still verifies second-process operation with the real `KnotStore/` layout and `fullfsync`. Copying a store between group forms was outside the verified checks. See [architecture §7](../architecture.md#7-storage).

`knot export` writes its payload to stdout, where the caller can redirect it or pipe it to an unpacker. The spike streamed one Markdown file. The production archive or stream format remains an implementation detail. The product spec's missing-asset rules and stderr diagnostics still apply. See [product spec §10](../product-spec.md#10-command-line-and-mcp-mac).

## SDK declarations

The spike uses no API introduced in OS 26 or OS 27. The following declarations were re-read in the pinned `MacOSX27.2.sdk`, selected with [`scripts/sdk-path.sh macos Security`](../../scripts/sdk-path.sh). Paths are relative to the SDK root.

| Header | Declarations checked |
|---|---|
| `System/Library/Frameworks/Security.framework/Headers/SecTask.h` | `SecTaskCreateFromSelf` and `SecTaskCopyValueForEntitlement`, used to read the tool's own app-group entitlement |
| `usr/include/notify.h` | `notify_post`, `notify_register_dispatch` and `notify_cancel`, used to post, subscribe and cancel. `usr/include/module.modulemap` references `usr/include/notify.modulemap`, which exports the header as module `notify`. |

## Follow-up document changes

1. **Architecture §§7 and 15, route and identifiers.** Replace the pending decision with direct shared-store access and the two store paths above. Cite the internal TestFlight result for both development group forms and the G3 choice of the shipping `group.` form. Direct access works without the app running. Record the separate WP-01 configuration follow-up in `Apps/Config/Identifiers.xcconfig` for `KNOT_MAC_APP_GROUP_dev`; the milestone setting already points at the `group.` form. Preserve the development-signed two-process gate and use the Team-ID form for it.
2. **Architecture §15, packaging.** Keep the independent sandbox, matching embedded Info.plist and `Contents/MacOS` layout. Qualify the provisioning-profile rule by signing type. Record both Terminal traps, the TestFlight result for the bare tool, and the requirement to preserve flavour and version by executing the real path or compiling the values into the tool.
3. **Architecture §15 and product spec §10, MCP.** Keep the sandboxed-parent limit and give the actual absolute bundle path in Settings and [the CLI guide](../cli.md). Record that the shell stand-in verified stdio, reads across a write, and exit on EOF. Keep separate the evidence for Terminal on TestFlight and for the development stand-ins.
4. **Product spec §§10 and 11, PATH.** State that Command-line access installs an `exec` shim under the public command name, with `knot-dev` in development. Keep the decision on a user-selected folder or a command shown in Settings with WP-34 and the owner.
5. **Architecture §15 and product spec §10, export.** Resolve the open destination choice to standard output. Make the command table say that `knot export` streams the export to stdout. Retain the no-download and `--skip-missing` rules and keep the export payload separate from diagnostics on stderr.
6. **Architecture §§7 and 18, signer ACLs and time limits.** Keep the owner-only approval rule for a new signer in each existing data container. Add the zero-dialog result from the fresh TestFlight account and distinguish the two kinds of container consent. The packaging check already bounds `knot-dev --version` at 30 seconds via `KNOT_TOOL_START_LIMIT`. Keep that limit and apply bounded waits to the remaining starts as §18 assigns.
7. **Architecture §19, privacy manifests.** For the bare executable, put its required reasons in the containing app's manifest and keep the GRDB resource bundle's manifest in the app. Record the clean processing of the app plus GRDB layout for internal TestFlight, with no separate bare-tool manifest, and retain the requirement to review the reason for every covered API.
8. **Architecture §20, platform facts.** Update the existing rows with the following evidence.
   - Keep the 2026-11-20 development denial of `group.` without a prompt, the wildcard or absent profile results for the helper and app, the accepted signature categories named by the system log, and the Team-ID success without a profile.
   - Add the 2026-11-28/29 TestFlight success on macOS 27.3 for both development group forms, including zero dialogs and both WAL writes. Record the live app refresh as development evidence and the TestFlight window observation as unrecorded.
   - Keep the 513 results for named temporary and home folders and the observed success of stdout redirection and group-folder output. Record stdout as the chosen product behavior.
   - Keep the sandboxed-parent trap and `inherit` behavior, the symbolic-link plist loss and `exec` shim result, the two-signer ACL wait, and Xcode 27.2's wildcard-profile selection. Those rows are build Mac observations from the development half.

## Decision

The owner confirmed at Gate G3 on 2026-11-29 UTC:

- Use direct SQLite access from the independently sandboxed bare executable in `Contents/MacOS`. Both group forms passed direct reads and writes in the distribution-signed build. The development-signed run verified the window refresh. No XPC route is needed.
- Use `group.com.p3ob7o.knot` for milestone, shipping TestFlight and Mac App Store builds, matching iOS and watchOS under D34. Use `$(TeamIdentifierPrefix)com.p3ob7o.knot.dev` for local development builds with an app group. The spike's internal TestFlight upload used the development identifier and proved both group forms.
- Write `knot export` to standard output.
