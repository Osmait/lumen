# Changelog

All notable changes are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.2.0] - 2026-11-28

A release of fixes and hardening, with some behaviour that changed on the
way. Read **Changed** before updating if you write extensions or scripts.

### Added

- Hyprland's Lua configuration (`hyprland.lua`, Hyprland 0.55 and later) is
  supported: focusing, closing, moving and resizing windows, fullscreen and
  the window layouts work with it, and Lumen picks the syntax each Hyprland
  instance expects.
- Calculator: `50 + 10%` gives 55 and `200 - 25%` gives 150; `0xff` alone
  and expressions of constants only (`pi+pi`, `sqrt(e)`) calculate.
- `lumen --dmenu` honours rofi's `nonselectable` row option, and a last row
  says how many lines are left out past its limits (the first 500 lines, or
  the best 200 matches once you type).
- Search File Contents finds text in Word headers and footers, in `.docx`
  files whose main part has another name, in spreadsheet cells stored as
  inline text, in the text results of formulas, and in the shared strings of
  large `.xlsx` files.
- Search File Contents says when its results are partial ("Matches
  (partial — refine query)") and when nothing matched in the files checked.
- In the main search, the rows after an extension's sections get a Results
  header.
- Images, audio and video files get a media icon chosen from their content
  type, and the detail pane names their type.
- A row that fails to open or run says so on the row (styled by
  `.hint.warn`), and Settings says when it could not save. Opening a file, an
  app or Open at Line that fails keeps the window open.
- `lumen --update` and Update in Settings > Extensions report the commits
  they pulled, or "up to date", for each extension. Installed commits are
  recorded in `extensions/lumen.lock`.
- install.sh warns on Ubuntu 24.04 and earlier, where gtk4-layer-shell has
  no package and must be built from source.
- Release archives include THIRD_PARTY_LICENSES (Lua, SQLite, Devicon).

### Changed

- The file index, the content index and the clipboard database changed
  format. The first start after updating rescans your home folder and
  rebuilds the content index once; cached document text is reused, except
  for some document types (spreadsheets among them), which are extracted
  once more, and
  documents that failed before are tried once more. The clipboard database
  drops an index that doubled its size, in place.
- Extensions: strings compare byte by byte (`"B" < "a"`, also in
  `table.sort`), whatever your language, and numbers read and print with a
  `.`.
- Extensions: one-line row fields are cut at 1 KB, `detail` and `markdown`
  at 128 KB (a detail pane shows the first 20 KB of `markdown`), and a list's
  rows can take 16 MB in all. `setmetatable` refuses `__gc`, there is no
  standard input, and `io.open` refuses FIFOs, sockets and most devices.
  Precompiled bytecode cannot be loaded. Extensions cannot be named `config`
  or `style`.
- Extensions: at most 64 files open at once. `lumen.exec` takes at most 64
  arguments (`lumen.action.exec` takes at most 32) and fails past 16 MB of
  output. `lumen.notify` shows at most 10 notifications a second. Error
  messages are cut at 4 KB.
- `lumen.keymap` and `lumen.icons` work only in init.lua; `lumen.theme`,
  `lumen.set` and `lumen.layout` work in init.lua and in a style. Any other
  extension that calls them gets an error.
- `lumen.storage` refuses tables that contain themselves, are nested more
  than 32 deep or hold more than 10,000 values. `lumen.json.encode` refuses
  tables that mix list items with named keys, and keys that are not UTF-8;
  `lumen.json.decode` keeps the last of duplicate keys.
- An extension whose `choice` preference defaults to a value that is not one
  of its choices fails to load. Theme colours must be exactly `#rrggbb`.
- Markdown links work only with `http`, `https` and `mailto`; other links
  show as plain text.
- Style names cannot contain `/` or be `.` or `..`. When `lumen.set` gets
  the same key twice, the last one wins.
- `lumen --uninstall` also removes the extension's data (storage,
  preferences and passwords), and an install refuses a name whose data
  folder is still there.
- Extensions are installed and updated only over https, ssh or a local path,
  without submodules or password prompts; a job is stopped after 10 minutes,
  and Update in Settings asks for confirmation.
- Script commands must be executable. They run in their own folder, or in
  `@raycast.currentDirectoryPath` (`~` is your home), and do not run when
  that folder does not exist. A script with a required `@raycast.argumentN`
  is not listed, since Lumen has no prompt for arguments.
- `lumen --dmenu`: Esc always closes it (exit 1), even with a filter typed;
  the back arrow is hidden, and init.lua shortcuts do not apply.
- `lumen` with no daemon running starts one apart from the terminal (its own
  session, no output, in your home folder). The daemon quits cleanly on
  SIGTERM, SIGINT and SIGHUP, saving its index and removing its socket.
- A daemon started from a terminal runs in the session's environment:
  terminal variables (`TERM`, `TMUX`, a virtualenv...) are dropped and a
  stale `HYPRLAND_INSTANCE_SIGNATURE` is replaced, so the apps it opens do
  not inherit them.
- Saving from Settings keeps settings.conf as it was written: comments,
  blank lines, inline comments, the order of keys, and sections, keys and
  values Lumen does not know.
- Search File Contents needs at least one word of three letters or more.
- Search ignores accents also when a file stores them as separate marks.
- The "cache" rule that hides results hides folders only, so files such as
  `cache.rs` rank normally.
- App ranking ages each use on its own, so one new launch no longer revives
  a long-unused app's old count. Existing history is converted.
- `clipboard_keep` goes up to 5000; a larger value is ignored. Delete All
  Entries (Ctrl Shift X) asks for a second press, and holding the key or
  Enter no longer confirms it.
- Network and automount folders (NFS, sshfs, FUSE, autofs) inside your home
  are listed by name but never opened or read, and their files are left out
  of content search. Mounts added after Lumen starts are noticed.
- Images whose size cannot be read from their header (JPEG XL, ICO, TGA...)
  are no longer previewed, and images larger than 8192×8192 are not either.
- Content indexing ignores your ripgrep configuration file.
- Building from source needs Zig 0.17.1.
- Release workflows pin their actions to commits and keep no credentials.

### Fixed

- `lumen.exec { "gio", "open", path }`, and any program that leaves an app
  running, returned only at its time limit and then killed the app it had
  opened. `cmd | head` run from an extension or a script ran until its
  deadline.
- Crashes on: truncating `files.idx` or `content.idx` while Lumen had it
  open (the index is now rebuilt), a remainder (`%`) by a negative or
  infinite number, a Markdown line of 256 or more `#`, text that starts in
  the middle of a character, some JPEG headers, reloading extensions,
  switching from one extension command to another, reloading apps when
  memory is short, and an extension's root-search rows replaced as you
  typed.
- A damaged content index no longer crashes Lumen at every start.
- The daemon no longer dies when a socket it writes to closes, and `lumen`
  no longer dies with exit 141 when the daemon hangs up. Programs it starts
  get normal SIGPIPE handling back.
- `lumen` could hang on a daemon whose socket queue was full, and waited
  without limit for an answer. An invalid option, or `--prompt X --dmenu`,
  started a daemon and left the command waiting. A second daemon no longer
  takes over the socket of one already running.
- Lumen no longer spins a CPU core when Hyprland's event socket closes, when
  waiting on a child fails, or when a rescan fails.
- Hyprland: window actions could be dropped or hold up the window; Maximize
  turned a window fullscreen; Close Window left the list stale; focus changes
  split across reads were missed; one window title that was not UTF-8
  emptied the window list.
- The window could freeze while the content index extracted documents or
  verified a slow search, while a large folder was moved, and while previews
  of files on slow network mounts loaded.
- An extension's time limit also stops code inside `pcall`, `xpcall` and
  coroutines, string patterns, `table.move`, `table.sort`, `string.rep`,
  `lumen.json`, loading a large file, and one costly operation on a long
  string. `coroutine.wrap` keeps the error of a dead coroutine.
- Quitting stops running extension code at once, and no longer waits for
  ripgrep or a text extraction to finish.
- Search Files: files created in a new folder right after it appeared were
  missing; `mv --exchange`, folders moved in, unmounted folders, folders that
  become readable later, a folder replaced by a link, `mv -T` over an empty
  folder, a file renamed twice in a row (a→b→c) and a name that changed
  between file and folder are all handled; moved folders leave no ghost
  files behind.
- Search Files could miss the best matches when many short paths near the
  top of your home also matched, and the main search's file results now
  match what Search Files shows. Fuzzy matching finds more: "ted" finds Text
  Editor, and symbols such as tabs, brackets, quotes, commas and `&` start a
  word. A recent file no longer loses against many old copies, and your home
  folder no longer shows up for unrelated queries.
- Content search no longer empties its index when ripgrep reports errors
  (an unreadable subfolder, an ignore glob it cannot parse), and no longer
  stops updating once the index passes 4 GiB. It picks up edits to
  `.gitignore`, `.ignore` and `.rgignore`, files that shrink under the size
  limit and files replaced keeping their size and date. Its results refresh
  when the index changes, keeping the selected row, the scroll position and
  the action panel.
- Content extraction: documents whose cached text was deleted, files
  blocked by permissions for a while, extractions interrupted by quitting,
  and documents that timed out because the machine was busy are extracted
  again; files that keep failing are retried with growing waits; a failed
  re-extraction no longer duplicates a document; an encrypted Office file no
  longer hangs extraction for 15 s; an Office file unzip reads with a warning
  is indexed; edits within the same second are picked up; deleting
  `~/.cache/lumen/text` while Lumen runs no longer breaks extraction;
  restarting in the middle of a large extraction keeps what was extracted;
  building over many large files stays within its memory bound.
- `lumen.storage` no longer erases storage.json after saving a file name that
  is not UTF-8, never writes over a file it cannot read, and no longer keeps a
  value that was never saved; `lumen.storage.all()` returns whatever `set`
  took. A preference typed during a reload could be saved to another
  extension.
- Extensions: an action or a form sent during a reload was lost; an action no
  longer waits for every root search to finish; `lumen.set` and
  `lumen.icons` applied part of their changes when they failed; a theme
  colour error showed the theme's table; editing a Lua file in a subfolder,
  an extension installed as a link, or one next to a folder of more than
  1,000 files did not reload it; one broken extension no longer leaves the
  others out of memory; extensions returning a plain table see their
  preferences' defaults; kept lists give way before an extension runs out of
  memory.
- Extension views keep the typed query and the selected row when they
  refresh, reload or come back from navigation; an action returning
  `"refresh"` reloads the rows (also in the main search); answers to an older
  query are ignored; actions pressed in quick succession all run; a query
  over 1 KB no longer makes a search ask again forever; going back to a
  command that a reload removed skips it.
- Extension installs: a failed `--install` no longer leaves a half-cloned
  folder; a second job on the same extension is refused; `--install ./path`
  is resolved from your current folder; invalid names are refused; git's
  errors show their useful line; updates are detected whatever git's
  language; a failed update no longer leaves `lumen.lock` stale; repositories
  in reftable format are recorded; `core.sshCommand` and `GIT_SSH_COMMAND`
  are honoured; `init.lua` as a link out of the clone, or as a folder, is
  refused.
- Clipboard History: slow copies are no longer dropped; an entry copied
  again within the same second goes to the top; the filter searches whole
  entries, not only their first 2,000 bytes; the selection stays in place
  after deleting an entry; Paste waits until the copy is ready;
  `clipboard = off` edited by hand and `clipboard = false` in init.lua apply
  to the next copy; `lumen --clip-store` exits with 1 when the database
  fails.
- `lumen --dmenu`: lines of several megabytes no longer freeze it; header
  rows no longer take the room of the lines to choose; a line that is not
  UTF-8 is shown and printed as read, also when a daemon answers; Backspace
  and a click on the back arrow never leave it with the window open; choices
  no longer affect app ranking.
- Settings: a save could write a file past its own read limit or undo edits
  made to the file meanwhile; a symbolic link stays a link; a file Lumen
  cannot read is never overwritten; `[open-with]` rules for compound
  extensions (`.tar.gz`) apply; `[open-with]` lines with an app Lumen does
  not accept are kept; a repeated key with an invalid value no longer resets
  the setting.
- After clicking a row, typing reaches the search bar again; clicking the
  footer no longer closes the window; clicking outside the action panel no
  longer activates the row under the pointer; a second click confirms a
  destructive action; Ctrl+X with text selected in the search bar cuts the
  text.
- Keyboard: Ctrl shortcuts work with Caps Lock on and with a non-Latin
  layout; the keypad's arrows and Page keys work with NumLock off; held
  Backspace no longer leaves several views; going back returns to the right
  command; the global shortcut closes the window even while a modifier is
  held.
- Window placement works outside Hyprland and follows layout changes at
  once; a detail pane below the list sizes the list correctly; a grid with a
  detail pane keeps its width; grid pictures are sharp.
- Pictures: photos show their EXIF rotation; huge images (a small file
  declaring 20000×20000 pixels) no longer take gigabytes to preview; a
  picture whose header disguises its format is not decoded past the limit.
- Text: snippets, previews and detail panes show invalid bytes as � instead
  of cutting the text short; a detail pane with invalid bytes no longer
  shows the previous row's text; a name with U+2028 or U+2029 shows on one
  line; dates from another year show the year, and "today" and "yesterday"
  are right around daylight-saving changes; words such as "Ñandú" are no
  longer taken for emoji.
- Calculator: dates, phone numbers and ISBNs are no longer taken for a
  calculation; `1e+3`, units such as `m2`, `km2`, `ft2` and `fl oz` at the
  end of a query, exact knots and large whole numbers work; correct results
  near zero no longer show 0; thousands commas inside decimals are kept; no
  rounding dust on screen or when copied.
- Markdown: bold and italic spans, headings, and links whose URL contains
  parentheses; many unclosed `**` or nested parentheses no longer take
  seconds.
- Terminals and editors: xfce4-terminal, terminator and mate-terminal open
  commands correctly; any terminal set in Settings is accepted; an empty
  `$EDITOR`, `$VISUAL` or `$TERMINAL` counts as unset; Open at Line works with
  `$EDITOR` or `$TERMINAL` holding arguments, with micro and with tilix;
  pasting into Ptyxis and other terminals sends Ctrl+Shift+V.
- `lumen --command` sent right after the daemon starts waits for extensions
  to load. More than 64 arguments print the usage instead of running a
  cut-off command, and `--prompt --help` is not taken for a request for help.
- Show in Folder works with a `'` in the path. Script and extension
  notifications whose text starts with `-` are shown, and long script output
  no longer loses the notification. A `chmod +x` alone refreshes the script
  list.
- install.sh: it checks both binaries before stopping the daemon and rolls
  back if replacing them fails; it stops only its own installation's daemon,
  and says when one would not stop; it restarts a daemon whose binary was
  replaced; it handles an install folder reached through a link, `CDPATH`,
  and a home behind a symlink (Fedora Silverblue); it no longer asks for a
  package Debian 12 and Ubuntu 24.04 lack.
- `lumen --version` after an incremental build could show an older revision.

### Security

- PDF and Office extraction runs sandboxed: at low priority, with memory and
  CPU limits, without new privileges and, where the kernel supports it, with
  Landlock (nothing written anywhere) and seccomp (no sockets). Timeouts stop
  the programs it started too. Office files that expand into huge XML are
  cut while being read.
- `io.open`, `loadfile` and `require` check the file they actually opened: a
  symbolic link can no longer reach `/proc/<pid>/mem`, FIFOs or devices.
- `lumen --update` never pulls a parent git repository when an extension
  folder is not a clone of its own. Installs ignore `CDPATH`.
- Each extension's data folder is owner-only (0700), and storage.json
  (0600) is written atomically. The clipboard database and its journal files
  are owner-only (0600), and deleted entries are overwritten on disk. Files
  Lumen makes private are never changed through a symbolic link.
- `lumen` checks that the daemon on the socket is yours, and the daemon
  refuses a socket folder it does not own. A `LUMEN_APP_ID` that is not a
  valid application id is refused.
- Lumen checks that the Hyprland sockets belong to you and validates the
  window addresses it is given.
- `lumen --dump` hides password preferences.
- File names with Unicode direction controls can no longer disguise their
  extension.

### Performance

- Filtering a long clipboard history runs off the window's thread: a key
  press costs microseconds where it took up to 140 ms. Clipboard History no
  longer keeps every entry's whole text in memory.
- The daemon reads its file index off the window's thread at start.
- Settings no longer searches `PATH` for every row, and Change Theme no
  longer rereads style.css on every arrow key. `style.css` and
  preferences.json over 1 MB are ignored.
- Image icons (`icon = "/path"`, dmenu icons) and grid pictures load off the
  window's thread.
- A slow content search no longer holds up index updates. Search Files no
  longer sets aside about 6 MB on every key press.
- `lumen --dmenu` fed line by line no longer rebuilds every row for each new
  line.
- Quitting no longer arms tens of thousands of inotify watches only to save
  the file index.

## [0.1.0] - 2026-10-30

First release.

### Added

- Apps, ranked by how often you open them.
- Calculator with unit conversion.
- Clipboard history, with a preview and paste into the previous app.
- File search over your home folder, kept live with inotify, with image and
  text previews.
- Search inside files (code, notes, PDFs, Office documents) through a
  trigram index; open the editor at the matching line.
- Window search and window management for Hyprland.
- System commands: lock, power, volume, microphone, media, dark mode, trash.
- Script commands from `~/.config/lumen/scripts`.
- Settings, 13 themes plus Automatic, and default apps per kind of file.
- Close on a click outside the window.
- Extensions in Lua 5.4 (`~/.config/lumen/extensions/<name>/init.lua`):
  commands with lists Lumen filters, searches asked again for every query, or
  a single run; rows with subtitles, sections, a detail pane and up to nine
  actions (open, copy, paste, start a program, or a Lua function). Lua runs on
  its own thread, with time and memory limits. See EXTENSIONS.md.
- `~/.config/lumen/init.lua`: themes, keyboard shortcuts and commands of your
  own.
- `~/.config/lumen/style.css`, loaded after Lumen's own styles.
- `lumen --command <extension>.<command>` and `lumen --reload`.
- Layout settings: window width and height, and density (row height and icon
  size), in Settings and settings.conf.
- `lumen.set` in init.lua fixes settings; Settings shows them as set there.
- `lumen --dmenu [--prompt TEXT]`: pick a line of stdin, like dmenu and
  `rofi -dmenu` (row icons and `meta` words included).
- Extension preferences (text, password, choice, toggle), edited in Settings >
  Extensions and read as `lumen.preferences`; `lumen.storage` keeps an
  extension's data between runs.
- Icons named without `-symbolic` show in full colour.
- `root = function(query)` on a command: its rows show in the main search,
  asked for on every query and never waited for.
- Rows can carry `markdown` (a safe subset, rendered in the detail pane) and
  up to 4 `metadata` pairs.
- Forms: a command with `fields` and `submit`; text fields use the new input
  view, required fields are checked before submitting.
- Grids: `grid = true` shows a command's rows as cells (large icons or
  image thumbnails), with 2D arrow keys.
- `lumen --install URL [--as NAME]`, `--update [NAME]` and `--uninstall NAME`:
  extensions from git repositories.
- `lumen.layout` in init.lua: the window's size in pixels and place (top,
  upper third, centre, bottom, with an offset), one panel or two, the search
  field at the top or the bottom, the detail pane right, left or below, a
  footer with what Enter does and Actions, subtitles inline, and which parts
  of a row show.
- Four complete styles in `examples/styles`: Raycast, Spotlight, Alfred and a
  minimal rofi-like one.
- `lumen.layout`'s `searchbar` and `row` order (and leave out) the search
  bar's and the rows' parts; `prompt` adds fixed text before the search field.
- Two programs: `lumen`, a tiny static program a shortcut runs, hands its
  arguments to the daemon (`lumen-gtk`) over a Unix socket without loading
  GTK, so the window is up about 8 ms after the key press; copies reach the
  clipboard history the same way.
- `lumen --help` lists the options, grouped, without starting or asking a
  daemon. Unknown options print the same list.
- Ctrl shortcuts on a row (Ctrl X, Ctrl O, Ctrl Shift C, Ctrl Shift F) run
  the action the action panel shows with those keys; extension actions get
  the shortcuts they declare.
- Styles in Change Theme: whole looks (layout, themes, settings and CSS)
  switched at once. The five in `examples/styles` are built in, and each
  folder in `~/.config/lumen/styles` is one more, under Custom. A style's
  `lumen.set` gives defaults instead of fixing settings.
- An Omarchy style (`examples/styles/omarchy`): its menu's look, its 23
  palettes, following Omarchy's current theme, with a theme-set hook.
- Change Theme opens on the theme in use, and a style row shows the theme
  in use.
- `lumen.layout`'s `placeholder`: the empty search field's text.
- Settings > Extensions lists every installed extension (failed ones too),
  with its preferences, Open Folder, Update (git) and Uninstall.
- Icons: image files (PNG, SVG) wherever an icon is given; `lumen.icons`
  replaces any app's, command's or file kind's icon by its key;
  `~/.config/lumen/icons/<name>.svg` replaces an icon by name everywhere; an
  Icon Theme setting for Lumen only.
- Example extensions: GitHub (through `gh`), processes, hello.
- `lumen --version` prints the version, and the running daemon's.
- `install.sh`: installs or updates the latest release in `~/.local/bin`
  (`curl -fsSL https://raw.githubusercontent.com/Osmait/lumen/main/install.sh | sh`).
  Releases are x86_64 tarballs that need GTK 4.16+ and gtk4-layer-shell;
  SQLite and Lua are built in.

### Performance

Measured on a desktop with 1.1 M files under the home folder and 49 k text
files indexed: the window opens about 8 ms after the key press (27 ms the
first time after starting); typing in Search Files takes about 10 ms per key
and in Search File Contents about 11; keeping the content index current
writes about 1.5 MB per change; idle, the daemon uses next to no CPU and
about 40 MB of memory of its own.

[Unreleased]: https://github.com/Osmait/lumen/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/Osmait/lumen/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/Osmait/lumen/releases/tag/v0.1.0
