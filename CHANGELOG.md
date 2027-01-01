# Changelog

What changed in each NotesFloat release. The section for a version becomes its GitHub release notes and is
shown in the in-app update window. Add changes under **Unreleased** as you go; when releasing, rename it to
the version and date, then tag.

## [Unreleased]

## [0.7.0] - 2027-01-02

### Changed
- **Smoother browsing (⌘P):** the notes list is read in the background instead of freezing the window as it opens,
  and searching note contents does far less work per keystroke.
- Switching notes no longer waits for the previous note's save to finish, and background work holds off
  while the window or a menu is opening.
- Typing in very long notes takes far less work per keystroke.

### Fixed
- ⌫ on a list item's only character deletes that character instead of the bullet.
- Delete keys, cut and typing over a selection no longer break list bullets or leave them in the text.
- ⌫ or ↩ on an empty nested item moves it out one level.
- The caret no longer stops inside a bullet or number.
- Tab and ⇧Tab nest every selected item and keep the selection.
- List numbers always match what Apple Notes shows.
- Pasting lines, lists or Markdown into a list makes proper items.
- Joining a heading with text gives one consistent style.
- Undo no longer triggers Markdown shortcuts.
- The highlight in ⌘K and ⌘P no longer jumps to the row under a mouse that isn't moving.
- The notes list keeps its selection and scroll position when it refreshes; a note you just edited moves to the
  top at once and keeps its pin icon.
- Opening a menu from ⌘K, or showing the window while it's fading out, no longer cuts the animation short.
- Changing the theme recolors notes that were already prepared in the background.

## [0.6.0] - 2026-11-27

### Added
- **Images show in notes.** Notes with photos, screenshots or other images display them in place, scaled to fit
  the window. They stay read-only here (Apple Notes deletes images when another app saves a note), and the bottom
  line says why: "Has images — edit in Apple Notes · ⌘O". Tables and other attachments are explained the same way.

### Changed
- **Smoother interactions:** the window grows in slightly as it fades in and settles out when hidden; ⌘K and ⌘P
  fade and settle in and out, and their height glides as results change; switching notes and themes fades in;
  the format bar slides smoothly, moving the note area with it. Short (0.1–0.2 s), and instant when Reduce Motion is on.
- The format bar hides for notes NotesFloat can't edit.

- **Instant note switching:** your pinned and most recently edited notes are prepared in the background shortly
  after launch (pausing while you type or scroll), as are notes you open or edit and the note highlighted in ⌘P.
  Switching to them takes 1–8 ms instead of 15–60 ms. Showing the window no longer waits on Apple Notes, and the
  background check for changes made elsewhere no longer briefly freezes the window. NotesFloat still reloads a
  note if it changed elsewhere.

### Fixed
- Notes always open at the top; one could open scrolled to where the previous note was.
- Reopening ⌘K or ⌘P while one is still fading out can't leave it hidden or half-transparent.
- Switching notes no longer leaves a strip of the previous note's text at the bottom of the window.

## [0.5.1] - 2026-11-05

### Fixed
- The locked-note screen shows its lock, title and button centred in the window; it was squeezed against the
  top bar with only the button visible.
- Toolbar icons no longer take keyboard focus (no stray focus ring around the sidebar button).

## [0.5.0] - 2026-11-05

### Added
- **Act on notes right from the list (⌘P)** without opening them: ⌃X delete, ⇧⌘P pin, ⌘D duplicate, ⌘O open in
  Apple Notes, ⇧⌘D copy deeplink. ⌘K or right-click shows all actions for the selected note, including Move to
  Folder. The list stays open and moves to the next note, so you can tidy up several in a row; Undo restores a
  deleted note.
- **Locked notes** show a lock in the list, and opening one shows a clear "This note is locked" screen with an
  Open in Apple Notes button.

### Changed
- Duplicating copies Apple Notes' own formatting, and refuses notes whose checklists or attachments would be lost.
- **About NotesFloat** sits below **Check for Updates…** in the menu bar menu.

## [0.4.0] - 2026-11-01

### Added
- **About NotesFloat** in Settings and the menu bar menu: version, website, GitHub and what's new.
- **Markdown shortcuts while typing:** `# `, `## `, `### ` make Title, Heading and Subheading; `**bold**`,
  `_italic_`, `~~strike~~`, `` `code` `` and `[text](url)` turn into formatting when you type the closing marker
  (⌘Z brings the markers back); ```` ``` ```` then ↩ starts a Monostyled paragraph. `snake_case`, `2*3*4` and
  `#tags` stay as typed.
- **Paste Markdown:** ⌘V turns copied Markdown (from ChatGPT, GitHub, READMEs…) into Apple Notes formatting:
  headings, bold, italic, code, links, and bulleted, numbered and nested lists. ⌥⌘V pastes plain text.
  Task items become ☐ / ☑ bullets, since Apple Notes doesn't accept checklists from other apps.

## [0.3.3] - 2026-11-01

### Added
- The welcome guide now introduces **quick capture** and offers the optional Accessibility permission it uses
  to grab selected text.

### Fixed
- **Arabic, Hebrew and other right-to-left notes** read and align like in Apple Notes: each paragraph takes its
  direction from its first letter, Arabic lines are right-aligned, and list bullets and numbers sit on the right.
- Dashed lists use "–" like Apple Notes. The plain "-" stuck to Arabic text.

## [0.3.2] - 2026-11-01

### Added
- **Quick capture** (⌃⌥⇧N): adds the selected text (with Accessibility) or the clipboard to a note without
  opening the window. Also in any app's **Services › Add to NotesFloat**. Choose the note with
  ⌘K › Capture Into This Note.
- **Undo** after deleting a note: the note goes back to its folder.
- Opening a note from a content search jumps to the match and highlights it.
- VoiceOver labels for icon buttons and list rows; messages are announced.

### Changed
- **Permissions now survive updates.** NotesFloat is signed with a stable certificate, so macOS stops asking for
  Apple Notes, Full Disk Access and Accessibility again after each update. (It asks once more after updating to
  this version.)
- Saving happens in the background, so typing never pauses while a note saves.
- Numbered lists renumber as you move or add items, and show "1." like Apple Notes.

## [0.3.0] - 2026-10-30

### Added
- **Welcome guide** on first launch that sets up access to Apple Notes and the optional Full Disk Access.
- **Automatic updates** via Sparkle, with Settings › Updates to turn checking and automatic install on or off.
- **Themes**: Apple Notes (default), Liquid Glass, Graphite and Paper.
- Settings reorganised into General, Appearance, Permissions and Updates.

## [0.2.3] - 2026-10-30

### Fixed
- Top bar buttons no longer overflow the window's top edge when the window is hidden from screen sharing.

## [0.2.2] - 2026-10-30

### Changed
- Renamed to **NotesFloat** everywhere; the project now has a website at alhassan.raoufs.me/work/NotesFloat.

## [0.2.1] - 2026-10-30

### Changed
- New app identifier `me.raoufs.alhassan.NotesFloat`; settings carry over automatically.

## [0.2.0] - 2026-10-30

### Added
- App icon: an Apple Notes page floating above its tile.

## [0.1.0] - 2026-10-30

### Added
- First release: a floating, Raycast Notes-style window for Apple Notes that stays above full-screen apps, with
  a ⌘K command panel, notes search, Apple Notes formatting, pins, export and hide-from-screen-sharing.
