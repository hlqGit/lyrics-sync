# Roadmap to 1.0

Small personal app; prioritize what makes syncing easier and fixes rough edges.

## Next up
- [ ] **Menu bar mode**: current lyric line in the menu bar; click to open the window
- [ ] **Save editor drafts**: survive quitting/crashing mid-sync

## Quick wins
- [ ] **Text size control**: setting or ⌘+/⌘− (now fixed at 22pt / 34pt full screen)
- [ ] **"My synced songs" list**: songs you published, with LRCLIB links, to revisit or re-edit

## Lyrics coverage
- [ ] **Fallback sources** when LRCLIB misses: NetEase, Musixmatch (like the `syncedlyrics` tool)
- [ ] **Open / drag in `.lrc` files**: load into the editor
- [ ] **Offline cache**: save found lyrics to disk

## Bigger features
- [ ] **Word-by-word karaoke**: per-word highlighting; LRCLIB supports word sync; editor taps per word
- [ ] **Translation / romanization line** under each lyric
- [ ] **Floating karaoke strip**: one-line transparent overlay above games/full-screen apps

## Maintenance
- [ ] **Intel support** (universal build)
- [ ] **Firefox / Arc** support (only if someone asks)

Not planned: Apple Developer ID ($99/yr, too expensive). So the app stays ad-hoc signed: first launch needs right-click → Open, and each update re-asks for Music/browser permission.

## Done
- [x] Synced lyrics for Apple Music, Spotify, YouTube (LRCLIB)
- [x] Media controls, album art, stay-on-top
- [x] Sync editor: tap sync, ♪ breaks, nudge arrows, line editing, preview, publish to LRCLIB, edit existing lyrics
- [x] Full-screen layout with album-colored theme
- [x] In-app updates (0.2.1+)
- [x] App icon (0.2.5)
- [x] Settings window with an all-songs offset; per-song offset remembered; bigger buttons, scrolling titles, faded lyric edges (0.2.6)
