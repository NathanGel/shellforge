# Changes to iTerm2's own files

Every change Shellforge makes outside `Shellforge/`, so an upstream merge knows where to look. Keep
this list short; new behaviour belongs in the Shellforge package.

| File | Change | Why |
| --- | --- | --- |
| `plists/dev-iTerm2.plist` | Bundle id `io.github.nathangel.shellforge`, name Shellforge, no `SUFeedURL*` keys, automatic update checks off | Installs beside stock iTerm2; never updates from iterm2.com |
| `iTerm2.xcodeproj/project.pbxproj` | `PRODUCT_BUNDLE_IDENTIFIER` (4 configurations); the Shellforge package linked into `iTermSwiftPackages` like `WebExtensionsFramework`; `iTermShellforgeSidebar.swift` in `iTerm2SharedARC` | Identity; the sidebar's code |
| `iTerm2.xcodeproj/project.pbxproj`, `plists/*-iTerm2.plist`, `Makefile`-made `plists/iTerm2.plist` | The app's `EXECUTABLE_NAME` is `Shellforge` (Development, Deployment, Beta, Nightly) and every test bundle's `TEST_HOST` names it; `CFBundleExecutable` is `$(EXECUTABLE_NAME)`; `make-app.sh` copies the plist fresh. `PRODUCT_NAME` and the Swift module stay `iTerm2` | Activity Monitor, `ps` and crash logs say Shellforge; the module name is in archived window state and iTerm2's xibs |
| `sources/AppKit/main.m` | Without `-suite`, the suite is `Shellforge` | Own preferences, Application Support folder and sockets |
| `sources/AppKit/iTermInstanceLock.swift` (`resolveConflictIfNeeded`) | The already-running warning says Shellforge, under `Shellforge.InstanceLock.*` keys, and names no suite when it is the default `Shellforge` | `main.m` always sets a suite, so upstream's wording would show iTerm2 and the suite to every user |
| `sources/Settings/iTermUserDefaults.{h,m}` | `userVisibleSuiteName`: the custom suite, or nil when it is the default `Shellforge` | One place that knows the default suite is not worth showing |
| `sources/AppKit/iTermSuiteDockTileView.swift`, `sources/Settings/PreferencePanel.m`, `sources/AppKit/iTermInstanceLock.swift` | Use `userVisibleSuiteName` instead of `customSuiteName` | Upstream draws the suite in green over the Dock icon and titles Settings “Settings: <suite>”, which every Shellforge user would see |
| Bug-report links: `iTermAboutWindowController.m`, `WorkgroupUsageToolbarItem.swift`, `iTermAPIServer.m`, `iTermDependencyEditorWindowController.m`, `iTermPythonRuntimeDownloader.m`, `ImportExport.swift`, `AppSignatureValidator.swift`, `iTermCorruptApplicationAlert.m`, `iTermPosixTTYReplacements.c`, `onboarding-features.html`, `xcstrings/Localizable.xcstrings` | `https://iterm2.com/bugs` and iTerm2's GitLab form become Shellforge's GitHub forms (`iTermShellforgeBugReport`, `BugReportLink`) | A Shellforge build's bugs are reported to Shellforge |
| `ThirdParty/UKCrashReporter/UKCrashReporter.m`, its xib and `mul.lproj/UKCrashReporter.xcstrings` | Send becomes Copy and Report…: the report goes on the clipboard and Shellforge's bug form opens; nothing is posted to iterm2.com. Three strings reworded; their old translations removed so they fall back to English | A crash report holds the person's name, email and settings; they choose what to paste into a public issue |
| `sources/TerminalView/iTermLayoutCalculator.{h,m}` | `leftPanelWidth` in, `leftPanelFrame` out; `calculateLayoutWithInputs:` lays out the rest as in a narrower window, then shifts it right | One place makes room for the sidebar in every tab-bar position |
| `sources/TerminalView/iTermRootTerminalView.m` | Creates the sidebar, feeds its width to the calculator, sets its frame in `layoutSubviews` | The sidebar in every terminal window |
| `sources/TerminalView/iTermShellforgeSidebar.swift` (new) | `@objc` bridge to `ShellforgeUI` | Objective-C cannot import the Swift package |
| `sources/TerminalView/iTermRootTerminalView.m` (`tabBarShouldBeVisibleWithAdditionalTabs:`) | No tab bar in a window with the sidebar | The sidebar lists the tabs; the tab bar would show other tasks' |
| `iTerm2.xcodeproj/project.pbxproj` | `ShellforgeCore` linked into `iTermSwiftPackages` | The host builds `TabSnapshot`s and the model |
| `sources/TerminalView/iTermRootTerminalView.{h,m}` | `hasShellforgeSidebar`; no tab bar even while flashing; `#import "PseudoTerminal.h"` before the Swift header | Full screen and the sidebar's window controller |
| `sources/TerminalView/PseudoTerminal.m` (`tabBarShouldBeVisible`, `tabBarShouldBeVisibleEvenWhenOnLoan`, `tabBarShouldBeAccessory`; `windowDecorationSize`) | NO for a window with the sidebar; the sidebar's width counted as a decoration | Native full screen and macOS 26 put the tab bar in the titlebar without asking the root view; fitting the window to its tabs dropped the sidebar's width and shrank the window on every new or closed tab |
| `ModernTests/ShellforgeSidebarLayoutTest.swift` (new) | Calculator tests for the sidebar column | Synchronized test folder: no project entry needed |
| `iTerm2.xcodeproj/project.pbxproj` | Folder reference `Shellforge/daemon/shellforged`, copied by a "Copy shellforged" phase to `Contents/Resources/daemon/` | The app ships its helper; alone in its folder, the folder the helper runs in and imports it from, away from iTerm2's own scripts at the top of Resources |
| `sources/AppKit/iTermApplicationDelegate.m` (`applicationWillFinishLaunching:`) | `[iTermShellforgeSidebar scrubInheritedEnvironment]` | Before any tab starts: drops the agent-session markers and any `SHELLFORGE_SUPPORT` the app inherited and, in a dev build, sets `SHELLFORGE_SUPPORT` to its support folder, which every tab inherits, so its agents report to its own helper |
| `sources/AppKit/iTermApplicationDelegate.m` (`applicationDidFinishLaunching:`) | `[iTermShellforgeSidebar startHelper]` | Starts shellforged and the one-second report tick; both stop at `iTermApplicationWillTerminate` |
| `sources/TerminalView/iTermShellforgeSidebar.swift` | The app's `DaemonLink` and Agent hooks model; every session reported; the sidebar fed its statuses; a tab change sends at once | Status dots from the agents' hooks |
| `ModernTests/ShellforgeReportsTest.swift` (new) | iTerm2's names for the session variables Shellforge reads | ModernTests cannot link ShellforgeCore, so the reading itself is tested in the package |
| `iTerm2.xcodeproj/project.pbxproj` | Folder reference `Shellforge/hooks`, copied by a "Copy hooks" phase to `Contents/Resources/hooks` | The status-line shims and the PI extension the Agent hooks sheet installs from |
| `plists/dev-iTerm2.plist` | `ShellforgeUpdateFeed` = `github:NathanGel/shellforge`; `ShellforgeDevBuild` = `$(SHELLFORGE_DEV_BUILD)` | Check for Updates… reads Shellforge's releases; a Development build knows it is one |
| `iTerm2.xcodeproj/project.pbxproj` | `SHELLFORGE_DEV_BUILD = YES` in the iTerm2 target's Development configuration only; `iTermShellforgeUpdates.swift` in `iTerm2SharedARC` | Every other configuration expands the marker to nothing |
| `sources/AppKit/iTermApplicationDelegate.m` | `checkForUpdatesFromMenu:` and the old-nightly prompt run `iTermShellforgeUpdates`; the menu item is disabled while busy; `finishPreviousUpdate` at launch | Sparkle never checks or offers iTerm2's builds |
| `sources/AppLaunch/iTermSoftwareUpdater.swift` (`start`), `sources/AppLaunch/iTermBackupUpdateChecker.swift` (`start`) | Return at once while `iTermShellforgeUpdates.replacesSparkle` | Upstream's Sparkle 2 wrapper and its backup appcast would check iterm2.com and offer iTerm2's builds |
| `sources/TerminalView/iTermShellforgeUpdates.swift` (new) | `@objc` bridge to `ShellforgeUI`'s `UpdateController` | Objective-C cannot import the Swift package |
| `README.md` | Shellforge's readme; iTerm2's moved to `README-iTerm2.md` | The repository's front page says what it is |
| `AGENTS.md` | A Shellforge section at the top: where its code, tests and hook points are | Agents working here start from Shellforge's package, not iTerm2's sources |
| `images/AppIcon/iTerm2 App Icon for {Release,Nightly,Beta}.icon` | Shellforge's forge icon: a graphite fill and the amber anvil as one layer (`forge.png`), cut from `images/AppIcon/shellforge-icon-source.png` | Shellforge's own identity, not iTerm2's mark; the bundle names stay so no build setting changes |
| `sources/TerminalView/PseudoTerminal.m` (`biggerFont:`, `smallerFont:`, `returnToDefaultSize:`) | Asks `iTermShellforgeSidebar zoomSidebarIn:by:` first and stops when it says YES | ⌘+ / ⌘− / ⌘0 size the sidebar's text while the window's last click was in the sidebar |
| `sources/PTYSession/PTYSession.{h,m}` (`loadColorsFromProfile:`) | Declared in the header; first line asks `iTermShellforgeTerminalMatch profileForColors:keeping:` for the profile it reads | The terminal match lays Shellforge's colours over each session's profile copy without writing the profile |
| `sources/Settings/iTermPreferences.m` (`computedTabStyle`) | Minimal while `iTermShellforgeTerminalMatch overridesTheme` | The match's window theme, leaving the saved theme alone |
| `sources/Settings/AppearancePreferencesViewController.m` (`_tabStyle`) | Disabled, with a tooltip, while the match is on; declares the bridge's two members itself, as the whole Swift header makes `[sender state]` ambiguous there | The control would have no effect |
| `sources/TerminalView/iTermShellforgeTerminalMatch.swift` (new), `iTerm2.xcodeproj/project.pbxproj` | The match's `@objc` bridge to ShellforgeDesign and ShellforgeUI, in `iTerm2SharedARC` | Objective-C cannot import the Swift package |
| `sources/PTYSession/PTYSession.{h,m}` (`themeDidChange`, `reloadColorsFromProfile:`) | `themeDidChange` declared in the header; COLORFGBG worked out from `profileForColors:keeping:` | The match applies Minimal to every session; vim and others see the match's dark background |
| `sources/Language/iTermGlobalScopeController.m` (`init`) | Also runs `themeDidChange` on `iTermPreferenceDidChangeNotification` for the theme key | The match changes the theme without writing it; `effectiveTheme` must follow |
| `sources/iTerm2SharedARC-Bridging-Header.h` | Imports `iTermPreferenceDidChangeNotification.h` and `iTermVariableScope+Global.h` | The match posts the theme-change notification from Swift; its host tests read `effectiveTheme` |
| `sources/TerminalView/iTermLayoutCalculator.{h,m}` | `leftPanelInset` in; `leftPanelFrame` inset from the top, left and bottom | The floating sidebar's panel (macOS 26) |
| `sources/TerminalView/iTermRootTerminalView.{h,m}` | `leftPanelInset` fed from `iTermShellforgeSidebar.floats`; `shellforgeSidebarFrame`; the fake title and its background start at the sidebar's column; iTerm2's compact window buttons move in by the inset | The panel, the title strip beside it, the buttons inside it |
| `sources/TerminalView/PseudoTerminal+WindowStyle.m` (`styleMaskForWindowType:…`, `shouldHideWindowTitleForWindowType:`) | NORMAL (and Lion full screen from NORMAL), MAXIMIZED and CENTERED get full-size content and a hidden system title on macOS 26 | The window buttons sit inside the panel; the title is drawn in the strip |
| `sources/TerminalView/PseudoTerminal.m` (`titleBarShouldAppearTransparentForWindowType:`, `rootTerminalViewShouldDrawWindowTitleInPlaceOfTabBar`) | Transparent title bar and the title strip for those windows on macOS 26 | As above |
| `ModernTests/ShellforgeFloatingSidebarTest.swift`, `ModernTests/ShellforgeSnapshotTest.swift` (new) | The floating sidebar's window; PNG snapshots with `TEST_RUNNER_SHELLFORGE_SNAPSHOT_DIR` | Synchronized test folder: no project entry needed |
| `sources/Infrastructure/Views/iTermDragHandleView.m` | `mouseDownCanMoveWindow` is NO | In the floating sidebar's window, which moves by its background, dragging the handle resizes instead of moving the window |
| `sources/TerminalView/iTermLayoutCalculator.m` (M12g) | Everything right of a floating panel starts past it by its inset | The panel stands off the terminal as it does off the window's edges |
| `sources/TerminalView/iTermRootTerminalView.{h,m}` (M12g) | `shellforgeColumnWidth`; a solid view of the terminal's colour behind the panel (`shellforgeColumnBackgroundIdentifier`); the strip's colour from `rootTerminalViewShellforgeSurfaceColorForStrip:`; after layout, the window buttons' place and the measured corner radius passed to the sidebar; `shellforgeSidebarView` | One surface behind the panel; the header on the buttons' row; concentric corners |
| `sources/TerminalView/PseudoTerminal.m` (M12g: `rootTerminalViewShellforgeSurfaceColorForStrip:`, `tabSessionDidChangeBackgroundColor:`, `classicTabBarHeight`) | The terminal's background as the surface (the window's own colour behind the panel when their lightness differs); a background change refreshes it; the strip is the toolbar's 52 pt band | As above |
| `sources/TerminalView/PseudoTerminal+WindowStyle.m` (M12g: `shellforgeUpdateTitlebarBand`) | An empty unified `NSToolbar` on floating windows, outside full screen | macOS sets the window buttons evenly inside the panel's corner; placing them by hand is undone by a resize |
| `sources/Settings/Profiles/ITAddressBookMgr.m` (M12g: `iTermThemedWindowType`) | While the sidebar floats, the window type follows the user's own theme, not the terminal match's Minimal | Minimal made windows compact — no title bar of their own — so the floating window's buttons and strip never applied with the match on |
| `sources/FixBrokenAppleCrap/iTermWindowCornerRadiusDetector.swift` (M12g: `cacheKey(for:)`) | The key carries whether the window has a toolbar | A toolbar rounds a macOS 26 window's corners further |
| `sources/TerminalView/iTermRootTerminalView.{h,m}` (M12i) | The window's sidebar toggle (`updateShellforgeToggle`, `shellforgeToggleFrame`): a button of the root view, shown only while the sidebar is hidden, after the window buttons or, in full screen, at the top of the rail a closed sidebar leaves (`shellforgeRailWidth`); the title-bar Show Sidebar accessory only before macOS 26 | While the sidebar shows, Hide Sidebar is its activity bar's; hidden, the way back is in one place |
| `sources/TerminalView/iTermRootTerminalView.m` (M12j) | Full screen: a closed sidebar's slim bar (`shellforgeRailWidth`) and its edge reveal (`updateShellforgeRevealTracker`, `shellforgeRevealedPanelFrame`); reopening widens a window left too narrow (`shellforgeWidenWindowForSidebarIfNeeded`) | The toggle has a place in full screen; no jump on reopening |
| `sources/PTYSession/PTYSession.m` (0.9.0 any agent: `terminate`) | First line tells `iTermShellforgeSignals ended:` the session's guid | Its output and attention counters, and a typed prompt still waiting, go with the session |
| `sources/PTYSession/PTYSession.m` (0.9.0: `screenActivateBellAudibly:visibly:showIndicator:quell:`) | First line counts `iTermShellforgeSignals attention:` | A bell asks a custom agent's user for input: its guessed dot goes needs input |
| `sources/PTYSession/PTYSession.m` (0.9.0: `screenExecutorDidUpdate:`) | `haveResizedRecently` hoisted into `resizedRecently`; past the jiggle check and when not resized recently, the bytes executed go to `iTermShellforgeSignals output:bytes:sinceInput:` | A custom agent's guessed working state; one dictionary update per batch, nothing allocated |
| `sources/PTYSession/PTYSession.m` (0.9.0: `screenShellforgeAttentionRequested`, new) | Counts `iTermShellforgeSignals attention:` | OSC 9, OSC 777 notify and OSC 1337 Notification count as attention even with notifications off |
| `sources/VT100Screen/VT100ScreenDelegate.h` (0.9.0) | `screenShellforgeAttentionRequested`, `@optional` | Optional, so iTerm2's other delegates and the fakes in `ModernTests/VT100ScreenTests.swift` and `PerformanceTests/PerformanceTests.swift` need nothing |
| `sources/VT100Screen/VT100ScreenMutableState+TerminalDelegate.m` (0.9.0: `terminalPostUserNotification:rich:`) | Before the `postUserNotifications` check, a side effect calls `screenShellforgeAttentionRequested` when the delegate responds to it | As above |
| `sources/VT100/VT100Token.{h,m}` (0.9.0) | New `XTERMCC_RXVT_EXTENSION` case and its name | OSC 777 gets a token of its own |
| `sources/VT100/VT100XtermParser.m` (0.9.0) | `@777` maps to `XTERMCC_RXVT_EXTENSION` | As above |
| `sources/VT100/VT100Terminal.m`, `sources/VT100/VT100Terminal+Testing.h` (0.9.0: `executeRxvtExtension:`, `userNotificationMessageForOSC777Payload:`) | OSC 777 `notify;title;body` posts a notification as OSC 9 does; every other OSC 777 command is ignored; the payload's reading is declared for tests | Agents that ring with OSC 777 (urxvt's notify) reach the user and the guessed dot |
| `sources/TerminalView/iTermShellforgeSignals.swift` (new, 0.9.0), `iTerm2.xcodeproj/project.pbxproj` | Per-session output and attention counters, and the typed-prompt timer (`TypedPromptDriver`), in `iTerm2SharedARC` | What PTYSession counts, read into each session's report; a first prompt typed into an agent that takes it typed |
| `sources/TerminalView/iTermShellforgeSidebar.swift` (0.9.0) | Reports carry the custom agent's id and its signals (`SessionReport.reading`); a launch is armed with the helper before its command is typed; the report tick and the typed-prompt timer run in the common run-loop modes | Any agent's status dot and environment |
| `ModernTests/ShellforgeAgentsTest.swift` (new, 0.9.0) | The bundled `shellforge-status` and `shellforge-run`, the ready-made agents, the signal counters, OSC 777 parsing | Synchronized test folder: no project entry needed |
| `sources/AppKit/iTermApplicationDelegate.m` (`applicationDidFinishLaunching:`, `validateMenuItem:`) | `iTermShellforgeErrorLog configure` first; View › Backpack Mode (⌘B), Hide Sidebar (⌃⌘S), Show Sessions and Show Metrics (⌃⌘E, ⌃⌘M) and Tunnels; the Tasks menu after View; Help › Send Feedback… and Show Error Log | Shellforge's menus, made in code so `MainMenu.xib` stays upstream's |
| `sources/TerminalView/iTermShellforgeErrorLog.swift`, `iTermShellforgeFeedback.swift`, `iTermShellforgeBugReport.swift` (new) | `@objc` bridges: the error log in the running app's data folder and Help › Show Error Log; Help › Send Feedback…; Shellforge's bug form | Objective-C cannot import the Swift package |
| `sources/TerminalView/PseudoTerminal.h` | Declares `shellforgeShowTitlebarAccessory:shown:` and `canSplitPaneVertically:withBookmark:inTab:` | The sidebar's title-bar toggle before macOS 26, through iTerm2's own accessory code; a split in a task's tab that is not the current one |
| `sources/Settings/iTermRemotePreferences.{h,m}` | Keys starting `backpack.` never sync; `preferenceKeyIsSyncable:` declared for tests | Backpack Mode's crash marker and hotspot are this Mac's state: cleared by a sync at launch, the marker would be gone before crash recovery reads it |
| `plists/*-iTerm2.plist` | `NSLocationUsageDescription` and `NSLocationWhenInUseUsageDescription` say Backpack Mode reads nearby Wi-Fi names | The Location prompt says what Shellforge wants it for |
| `Makefile` | `SUITE` defaults to `<folder>-dev`; `APP_EXECUTABLE` (`Shellforge`) in `run-nobuild`, `pseudorun`, `runbg` and `watch` | A dev build keeps its own preferences and data folder (`shellforge` alone would be the installed app's `Shellforge` folder, as macOS folder names ignore case); the bundle runs `Shellforge` |
| `ModernTests/ShellforgeHostTest.swift`, `ShellforgeBugReportTest.swift`, `ShellforgeDefaultsSnapshot.swift`, `ShellforgeFeedbackTest.swift`, `ShellforgeSidebarZoomTest.swift`, `ShellforgeTerminalMatchTest.swift` (new) | Host tests: task tabs, the menus' keys, Backpack's unsynced keys, the update feed, bug links, feedback, the sidebar's text size, the terminal match; the defaults they change put back after each | Synchronized test folder: no project entry needed |
| `ModernTests/UKCrashReporterExplanationLayoutTests.m` | The crash explanation is read as English-only | Follows the UKCrashReporter change above |
| `CODE_OF_CONDUCT.md`, `.gitlab/issue_templates/` (removed); `CHANGELOG.md`, `CONTRIBUTING.md`, `FEATURES.md`, `SECURITY.md`, `SETUP.md`, `.github/` (new) | Shellforge's own project files in place of iTerm2's | Issues, change requests and security reports go to Shellforge's GitHub |

## Verification history

What was checked in the running app as the first hook points landed, kept for the next upstream merge.

### First verification: 9 October 2026

Built with Xcode 27.0 (`make paranoid-deps` without the `sfsymbolenum` step, whose output is
committed and which needs the SF Symbols app; then `make Development`).

1. The app builds with the package linked; `ShellforgeUI` is in `iTermSwiftPackages.framework`.
2. `ShellforgeSidebarLayoutTest` (4) and iTerm2's `iTermLayoutCalculatorTest` (31) pass; the
   package's 40 tests pass with swiftly.
3. The built app is `io.github.nathangel.shellforge`, named Shellforge, without an update feed. It
   runs beside stock iTerm2 and writes `~/Library/Application Support/Shellforge` and the
   `Shellforge` preferences suite.
4. A terminal window shows the sidebar on the left and the session to its right.

Known gap: `constrainToolbeltWidth` limits the toolbelt against the whole window width, not the
width left after the sidebar, so a very narrow window with the toolbelt open can squeeze the
session area.

### M1a: verified on 9 October 2026

In the running Development build, driven through the Accessibility API, against a scratch repository:

| Check | Result |
| --- | --- |
| Add a repository with `+` | Passed: listed and saved in `workspace.json` |
| Add a folder outside git | Passed: the sidebar shows git's "fatal: not a git repository" |
| New task | Passed: `.worktrees/try-shellforge` on branch `try-shellforge`, `.worktrees/` in `info/exclude`; its tab opens there, tagged with the task's id; no tab bar with two tabs |
| Click another task | Passed: the window shows that task's tab |
| Cmd-Shift-] | Passed: the sidebar's selection follows the tab shown |
| Close a task's only tab, click the task | Passed: the task stays listed; a click opens a new tab in its worktree |
| Native full screen | Passed: no tab bar, two tabs open |
| Two windows | Passed: both show the same projects and tasks |
| Window width when tabs open and close | Failed first (each refit dropped the sidebar's 240 pt until the window was 197 pt wide); fixed in `windowDecorationSize`, then 810 pt through two open/close rounds |
| Quit and relaunch | Not shown: macOS's "close windows when quitting" setting meant no windows were restored. Session variables are saved with each session in iTerm2's arrangement code (`PTYSession.m`), so tagged tabs should come back under their tasks when restoration is on. |

Seen in passing: a SwiftUI task row's accessibility press does not select it (a mouse click does), and the project header's ⊕ is only reachable as a named accessibility action.

### M1c-2b: verified on 9 October 2026

Development build, against the scratch `trial-repo`, with AiTerm's daemon (port 47821) running alongside.

1. At launch shellforged started within 4 s: `daemon.json` and the socket appeared, and the process
   is Homebrew's Python 3.14 (the interpreter `PythonFinder` resolved) running
   `-m shellforged run --socket …/Shellforge/shellforged.sock --hook-port 47831`. AiTerm's daemon
   was untouched.
2. `shellforged ctl sessions.list` listed every tab. A task's tab carried its lowercase `taskId`,
   its worktree as `cwd`, and `active: true`.
3. In a task tab running a binary named `codex`, the one-second tick moved the tab to agent `codex`.
   Codex hooks, sent as that tab, turned the task's and tab's dots blue (`UserPromptSubmit`) and
   then green (`Stop`). Selecting another task and then this one cleared the green dot, and the
   daemon said `idle`.
4. `kill -9` on the daemon cleared the dots, and the sidebar said "Reconnecting to Shellforge's
   helper…". The supervisor started a new daemon within about 1 s, which listed all three tabs
   again; the message went away, and a hook to the new daemon turned the dots blue.
5. Quitting Shellforge ended the daemon within about 1 s, and removed its socket and `daemon.json`.

A Claude hook from a plain shell tab changes nothing: Claude's hooks are placed by the agent's pid
file, and Codex's only on a tab whose foreground job is `codex`. That is shellforged's resolver
working as designed, not a gap.
6. After the review fixes, the same build was checked with a split pane. A task's tab, split, with
   a `codex` job in the new pane and the original pane selected: `sessions.list` reported both
   panes in the same tab. Only the selected pane was `active`, and the split carried no task id. A
   Codex hook from the split pane turned the task's and the tab's dots blue.

### M1c-3a: verified on 9 October 2026

Development build, on the user's real configuration, with AiTerm's hooks already installed.

1. Opening and probing Agent hooks changed no file: the modification times of `~/.claude/settings.json`
   and `~/.codex/config.toml` were the same before and after, and `~/.grok`, `~/.pi` and `hook-port`
   stayed absent. All four agents showed "Not installed".
2. The user clicked Install for Claude Code and Codex. `settings.json` then held both apps' hooks on
   all eight events (47821 and 47831). The status line ran Shellforge's shim, whose original was the
   user's own `~/.claude/statusline.sh`, carried over from AiTerm's record; AiTerm's shim was not kept.
   `config.toml` held Shellforge's block below AiTerm's, which was unchanged. Both files had a
   `.shellforge-backup`.
3. Run with a sample payload, the chained status line printed the user's status line byte for byte.
4. A real Claude Code turn in a Shellforge task tab turned the task's dot on, once the daemon matched
   folders by their resolved path. The scratch repo lies under `/tmp`, which iTerm2 reports as `/tmp/…`
   and Claude as `/private/tmp/…`.

### M1b-2: verified on 9 October 2026

The Development build next to AiTerm's own sidebar, both dark, at the same scale:

- **Header.** Muted "PROJECTS", with the Agent hooks button and +.
- **Project row.** Chevron, the provider's mark (plain git for the scratch repo), the name in body
  emphasis, and +.
- **Task rows.** The agent's mark (a shell's `>_`), title, mono branch, and AiTerm's idle ring.
- **Other tabs.** "OTHER TABS" as a heading, with the selected tab in AiTerm's accent pill.
- **The restart.** A `claude` running in a task tab outlived it, kept by iTerm2's session server.

The sidebar staying dark inside a light iTerm2 is held by `theSidebarDrawsDarkInALightWindow` and
`theHooksPanelIsDark`. It was not switched live.
