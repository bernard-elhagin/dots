# TIDAL playlist tool

A Perl CLI for importing suggested tracks, generating similar-track discovery
plans, and managing TIDAL playlists. It requires Perl 5.36 or later and curl.
Local audio analysis additionally requires FFmpeg and the Linux `timeout` command.
The bundled
`ghosts-in-the-rhythm.json` is an example suggestion list.

## Login

Allow `playlists.read`, `playlists.write`, `search.read`, and `collection.read` in your TIDAL
developer application, with `http://127.0.0.1:8765/callback` registered exactly:

```bash
./bin/tidal-playlist login
```

Open the printed link in a browser on this computer and authorize access.
The local callback checks OAuth state and uses PKCE. The default Client ID
identifies the user's developer application; override it with
`login --client-id ID`. No client secret is needed.

Tokens live in `$XDG_STATE_HOME/tidal-playlist/tokens.json`, defaulting to
`~/.local/state/tidal-playlist/tokens.json`. They are saved atomically with
owner-only permissions and never belong in Git. Tokens refresh before expiry;
a server-side 401 triggers one refresh and replay. Rejected refreshes require
login again. Concurrent CLI operations are refused by a local lock to protect
refresh-token rotation and operation records.
After adding `collection.read` to an existing application, run `login` again:
changing allowed scopes does not add permissions to an already-issued token.

## Automatic matching

```bash
./bin/tidal-playlist resolve apps/tidal-playlist/ghosts-in-the-rhythm.json
./bin/tidal-playlist create ~/.local/state/tidal-playlist/plans/PLAN.json --yes
```

The catalog defaults to **GB**. `--country UK` is accepted as an alias for GB.
Override with the relevant account country on commands that read the catalog.
`resolve` reports the saved plan path; `--output PATH` overrides it.

Inputs contain `name`, optional `description`, and `tracks`, each with `artist`
and `title`. Supply an optional `version` to request a particular mix:

```json
{
  "name": "Example",
  "tracks": [
    {"artist": "Can", "title": "Moonshake"},
    {"artist": "A Certain Ratio", "title": "Shack Up", "version": "Work Mix"}
  ]
}
```

Matching searches artist+title, then title alone and artist alone if needed.
It reads up to three pages per query (`--pages N` changes the bound). Exact
artist identity is still required; loose search results cannot silently become
cover versions. Before accepting a remaster it checks the fallback queries for
an original. It rejects unrequested live, mix, remix,
edit, acoustic, instrumental, demo, karaoke, and tribute versions. Unknown
version labels are reviewed rather than assumed to be originals. Several
editions sharing one ISRC may resolve automatically; ambiguous distinct
recordings remain unresolved.

Inspect the plan's `candidates` and replace an entry's `selected` object with
the intended candidate, or remove an unwanted entry. Only edit **before** the
first creation attempt. Interrupted resolution is marked incomplete and cannot
be published: rerun resolution into a new output file. Search is bounded, so
unresolved does not prove that a track is absent from TIDAL.

`create` supports up to 1000 distinct track IDs, writes in batches of at most
50, preserves order, and reads back the playlist to verify the complete order.
It creates UNLISTED playlists: unlisted is not private; people with the link
can access them. No external playlist changes happen during `resolve`.

## Sync favourite tracks

`tidal-playlist sync-favorites` previews changes. Add `--yes` to create the unlisted
`Favourites (Synced)` playlist on the first run and update it by ID thereafter.
Anyone with the link can access it. Favourites are the source of truth.
Existing tracks keep their order and new favourites are appended. Repeated IDs,
unavailable tracks and saved artist exclusions are skipped. The limit is 1,000
eligible tracks. Sync stops on an empty selection, an inaccessible destination,
an unexpected manual addition or a first-run name collision.

The local binding and recovery plan live in
`${XDG_STATE_HOME:-~/.local/state}/tidal-playlist/favorites-sync.json`.
Keep that file when migrating. Run the timer on one machine per account.
After installing the dotfiles and logging in to TIDAL, run:

```sh
systemctl --user daemon-reload
systemctl --user enable --now tidal-favorites-sync.timer
systemctl --user status tidal-favorites-sync.timer
```

The timer runs two minutes after user-manager startup and 15 minutes after
each run finishes. Stop automatic updates with
`systemctl --user disable --now tidal-favorites-sync.timer`.
Inspect the latest run with `journalctl --user -u tidal-favorites-sync.service -n 15`.

## Read and manage playlists

Use an exact owned playlist name, ID, or TIDAL playlist URL. Duplicate names
require an ID/URL rather than guessing.

```bash
./bin/tidal-playlist playlists
./bin/tidal-playlist tracks Cooked
./bin/tidal-playlist append 'Cooked — Second Helping' Cooked
./bin/tidal-playlist append 'Cooked — Second Helping' Cooked --yes
./bin/tidal-playlist delete 'Cooked — Second Helping'
./bin/tidal-playlist delete 'Cooked — Second Helping' --yes
```

Use `tidal-playlist --merge SOURCE DESTINATION` to preview a merge, then add
`--yes` to apply it. This is an alias for `append`. The source is preserved,
and existing duplicates in the destination are left in place.

Use `append --top-tracks ARTIST DESTINATION` to append directly from an artist's
top five eligible songs by TIDAL popularity. Saved exclusions apply. Songs
already in the destination are skipped, so fewer than five may be added.

```bash
./bin/tidal-playlist append --top-tracks 'The Black Keys' Cooked
./bin/tidal-playlist append --top-tracks 'The Black Keys' Cooked --yes
```

`append` and `delete` **preview by default**; `--yes` performs the operation.
Append skips existing IDs, ISRCs, and artist/base-title duplicates (including
remastered editions), both against the destination and within the source. It
preserves destination order and appends in source order. Name matching is
conservative: different versions of the same song can be skipped as familiar.
Deletion saves the playlist name and track metadata locally before the request,
then checks that the playlist is no longer available. The backup is a track
snapshot, not a restoration of the original playlist ID or sharing settings.

All collection reads follow pagination, failing if their safety limit is
exceeded rather than treating an incomplete read as complete. Mixed playlists
containing videos are rejected by track-management commands.

`remove-current PLAYLIST` previews removal of the first entry matching the playing track ID.
Use `--yes --notify` to remove it and display the track title and artist. In Hyprland,
Super+Ctrl+Shift+T removes from ugotocooked and Super+Ctrl+Shift+I removes from INCOMING.

Omit the playlist argument to remove the track from its playing source.
Super+Shift+Delete runs `tidal-playlist remove-current --yes --notify`.
This uses TIDAL Hi-Fi's local API at `127.0.0.1:47836` for the track URL and source name.
The source must match exactly one owned playlist by name and differ from the
track's album name. TIDAL Hi-Fi supplies the source name without a playlist ID,
so same-name sources can be ambiguous. The command removes only a matching
track entry and previews the operation if `--yes` is omitted.

`append-current` reads the playing track URL from TIDAL Hi-Fi using `playerctl`
and applies the same duplicate checks. It previews by default. Use `--yes`
to append, and `--notify` to show the outcome with the track title and artist.

```bash
./bin/tidal-playlist append-current ugotocooked --yes --notify
```

## Discovery

```bash
./bin/tidal-playlist discover Cooked --name 'Cooked — Third Helping' --count 20 --exclude-playlist 'Ghosts in the Rhythm'
./bin/tidal-playlist discover Cooked --unfamiliar-artists --name 'Cooked — New Artists'
./bin/tidal-playlist discover Cooked --familiar-artists --exclude-favorites --name 'Cooked — Familiar Artists'
./bin/tidal-playlist discover --artist "Angine de Poitrine" --name "Angine de Poitrine discoveries"
./bin/tidal-playlist discover --album 1653024 --name "Unknown Pleasures discoveries"
./bin/tidal-playlist discover --genre hip-hop --name "Hip-hop discoveries"
./bin/tidal-playlist discover --track "King Crimson - 21st Century Schizoid Man" --name "Schizoid discoveries" --count 10
```

This creates a **local plan only**. Review it, then run `create PLAN.json --yes`.

Use `tidal-playlist create PLAN.json --yes --open` to open the published playlist in
the running TIDAL Hi-Fi Flatpak window. If the window is unavailable, the command
still returns the saved playlist link and prints a message to stderr.
Discovery samples evenly across the source tracks (12 seeds by default),
queries TIDAL's similar-track recommendations, scores repeated recommendations,
and limits artist repetition. It excludes seed tracks, explicit excluded
playlists, and previously recommended recordings by ID, ISRC, and normalized
artist/title. Favorites can optionally be excluded or used as seeds; they are
not a complete listening history.

`--artist` accepts an exact artist name (ignoring case and accents), a numeric
TIDAL artist ID, or a TIDAL artist URL. If a name matches multiple artists, the
tool lists their IDs and links so you can choose. It gathers playable tracks credited to the matched
TIDAL artist from up to 12 releases, deduplicates recordings, then uses the same
discovery options and seed limit as playlist mode. Choose exactly one seed source:
a playlist, `--artist`, `--album`, `--genre`, `--track`, `--covers`, or `--from-favorites`.

To make a plan of up to five songs by the artist, ranked highest to lowest
by TIDAL's catalog popularity score:

```bash
./bin/tidal-playlist discover --artist 'The Black Keys' --top-tracks
```

This mode uses the artist's catalog tracks and skips duplicate recordings and
excluded artists or tracks. It defaults to the name `The Black Keys - Top Tracks`
in this example. Use the same `create PLAN.json --yes` step to publish it.

`--genre` supports `hip-hop`, `krautrock`, `post-punk`, and `trip-hop`. Each preset looks
up curated seed tracks in the selected TIDAL catalog and uses their similar-track
recommendations. Results may include adjacent genres. The plan's `source_genre`
records resolved seeds and tracks that could not be resolved. Edit
`lib/Tidal/Genres.pm` to change the presets. An optional track ID pins a specific
edition, with artist and title search as a fallback if it is unavailable.

`--album` accepts an exact title, `"Artist - Album title"`, a numeric TIDAL
album ID, or a TIDAL album URL. When several releases match or a title only
matches a labelled edition, the tool prints links so you can pick the release.
This mode samples the
album's playable tracks in album order, excludes every track on that release
from the recommendations, and records the album in the plan's `source_album`.

`--track` accepts a numeric TIDAL track ID, a TIDAL track URL, or
`"Artist - Track title"`. Use an ID or URL to pick a specific edition or
when the text search cannot identify a single playable recording.

Combine `--track` and `--artist` to use the track as the seed and keep only
recommendations that credit the specified TIDAL artist. Collaborations can
qualify. This mode returns up to `--count` tracks, and an explicit
`--max-per-artist` still applies.

```bash
./bin/tidal-playlist discover --track 68714378 --artist "Talking Heads" --name "Similar Talking Heads"
```

Useful options:

- `--seed-limit N`: maximum representative seed tracks.
- `--pages N`: recommendation pages per seed (default 2).
- `--max-per-artist N`: cap per artist, including credited collaborators (default 1, or `--count` with `--track` plus `--artist`).
- `--exclude-owned-playlists`: skip recordings in any playlist you own, matching track ID, ISRC, or normalized artist/title. Also available on `resolve` and `create`. A plan generated with this flag is checked again before publication. If a track was added elsewhere since planning, publication stops for review.
- `--exclude-playlist NAME_OR_ID`: repeat for multiple playlists.
- `--allow-previous`: permit earlier recommendations, keeping other exclusions.
- `--country GB` and `--output PATH`: override catalog or plan location.
- `--from-favorites`: use favorite tracks instead of a source playlist.
- `--exclude-favorites`: omit your favorite tracks from recommendations.
- `--unfamiliar-artists`: omit favorite recordings and any track with an
  artist credit found on a seed or favorite track. For playlist seeds, this
  checks the full source playlist, including tracks that were not sampled.
  Earlier recommendations are still excluded unless you use `--allow-previous`.
  This option requires access to your favorites via `collection.read`.
- `--familiar-artists`: fill the plan with eligible tracks by artists you follow
  or who are credited on your favorite tracks first. Other artists can fill
  remaining slots. Pair with `--exclude-favorites` to skip recordings you have
  already favorited. This option also requires `collection.read`.
- `--bpm-min N`, `--bpm-max N`, `--key C`, `--scale MAJOR`: require audio features.
- `--mood TAG`: match any supplied mood tag (repeat for alternatives).

Unavailable seeds are reported and skipped, including seeds whose recommendation
requests return 404/410. The tool tries other seeds to fill the available slots
and keeps unavailable track IDs in the exclusion list. Other API failures stop
the operation. Similar-track discovery without an artist filter requires the
requested count. Sequencing follows the source's broad
seed order and relevance within each region; it does not analyze BPM, musical
key, or mood for sequencing. Requested audio-feature filters use catalog
metadata or explicitly linked local analysis; missing values fail the filter.
Planned suggestions count as previously recommended even if you
haven't published them. Deletion backups are separate from recommendation history.
To repeat past suggestions, use `--allow-previous`.

### Covers of a song

```bash
./bin/tidal-playlist discover --covers 22717450 --name "Watchtower Covers" --count 12
```

`--covers` accepts the same input as `--track`. It uses the seed's ISRC to
identify the composition in [MusicBrainz](https://musicbrainz.org/doc/How_to_Use_Works),
then matches recordings marked as covers to playable TIDAL tracks by ISRC.
It excludes the seed recording, karaoke, medleys, and partial performances.
The plan records the MusicBrainz work and recording IDs.

The result contains up to `--count` tracks and can be shorter when cover
credits, recording IDs, or regional catalog availability are limited.
`--pages` controls how many MusicBrainz recording pages to check, with up
to 100 recordings per page. Discovery exclusions and audio filters also apply.

## Playlist exclusion rules

Edit [ignore.json](ignore.json) beside `tidal_playlist.pl` to version-control
rules for discovery, resolution, and publication.

```json
{
  "artists": ["Artist One", "Artist Two"],
  "artist_countries": ["PL"]
}
```

Use artist names in `artists` and two-letter country codes in `artist_countries`.
An empty array disables that criterion. A track is excluded when any credited
artist matches either list.

```bash
./bin/tidal-playlist --ignore "Artist One" --ignore "Artist Two"
./bin/tidal-playlist ignore
./bin/tidal-playlist discover Cooked --name "Cooked Discoveries" --ignore "Artist Three"
```

Repeat `--ignore` for each artist. You can save names separately or pass
them to `discover`, `resolve`, or `create`. Names are matched against individual
artist credits, including guest artists, with case and accent differences
ignored. Discovery and cover plans can still use an ignored artist as a seed.
With an ignore list, the tool rechecks missing artist credits against the catalog.
To save a country exclusion for future `discover`, `resolve`, and `create` runs:

```bash
./bin/tidal-playlist ignore --exclude-polish-artists
./bin/tidal-playlist ignore --no-exclude-polish-artists
```

The first command adds `PL` and the second removes it. The tool uses
MusicBrainz's main associated country for each credited artist, matches credits
on the same recording by ISRC, and caches confirmed matches by TIDAL artist ID.
Unknown or ambiguous matches remain eligible.

`create` stops before issuing playlist writes if a track matches an exclusion
or if a name rule is active and the track's full artist credits cannot be verified.

## Favorites and audio features

```bash
./bin/tidal-playlist favorites
./bin/tidal-playlist discover --from-favorites --name 'Favorite-adjacent discoveries' --count 20
./bin/tidal-playlist discover Cooked --name 'New grooves' --exclude-favorites --bpm-min 100 --bpm-max 125
./bin/tidal-playlist features 16025705
./bin/tidal-playlist features Cooked --playlist
./bin/tidal-playlist features-current --notify
```

`favorites` reads all pages of your favorite tracks, preserving unavailable
track IDs for exclusions. It does not add, remove, or change favorites. The
endpoint uses the authenticated user's market. Playlist/catalog queries use
the selected country, GB by default.

`features` exposes TIDAL's optional `bpm`, `key`, `keyScale`, and `toneTags` as
`audio_features`, with `source=tidal_metadata`. Those are supplied metadata,
not measurements made by this tool. Missing, invalid, and UNKNOWN values stay
unknown. A live check found all four missing on one catalog track; do not assume
catalog-wide coverage. Arbitrary mood tags are matched case-insensitively;
there is no synonym translation or inference of emotions from the title.

`features-current` reads the current track from TIDAL Hi-Fi's local API and
retrieves its catalog audio features. It also checks MusicBrainz for recording
genres when the track's ISRC identifies a single recording. Missing or
unavailable genre data is shown as such. Super+Shift+M displays the metadata
as a desktop notification, including when the track is paused.

### Actual local audio analysis

The audio analysis runs in Perl after FFmpeg decodes the input.

```bash
./bin/tidal-playlist analyze-audio /path/to/track.flac --seconds 120 --track-id 16025705
```

This decodes the first 5–300 seconds of a local audio file (default 120), using
bounded FFT blocks. It estimates tempo from spectral-flux autocorrelation and
key/major-minor scale from chroma energy correlations with tonal profiles.
Weak/ambiguous estimates and silence return null. Results include tempo
strength and key correlation/margin; these are diagnostic scores, not calibrated
probabilities. Tempo can be half/double the perceived beat, and songs with
changing key/tempo or non-Western tuning can be poorly represented. Synthetic
beat, tonal, and silent fixtures are tested; accuracy on a real music benchmark
has not been established.

Local `moods` are explicitly **heuristic descriptors**: `bright`/`dark` derive
from spectral brightness; `energetic`/`calm` additionally use tempo and rhythmic
strength. They are not a trained emotion classifier and do not establish that
a track is happy, sad, or appropriate to a particular activity. Catalog mood
tags remain a separate source.

`--track-id` explicitly associates the file with a TIDAL recording for later
discovery filters; the tool cannot independently prove that association. Linked
estimates are saved under `audio/` and preferred when present, falling back to
catalog fields where local estimates are unknown. `effective_features` reports
field-level sources when combined. Without `--track-id`, results are printed
only, unless `--output PATH` is given. The audio segment hash is recorded;
decoded audio is not retained. This tool does not download, decrypt, or record
TIDAL streams for analysis.

## Durable state and recovery

State lives under `$XDG_STATE_HOME/tidal-playlist/` (normally
`~/.local/state/tidal-playlist/`):

- `plans/`: generated plans and durable checkpoints, including user-selected
  output plans originally written elsewhere.
- `operations/`: append/delete recovery records and deletion snapshots.
- `records/`: completed operations and recommendation history metadata.
- `audio/`: explicitly linked local measurements and their source information.
- `tokens.json`: credentials; never include this in shared diagnostics.

The command prints recovery paths before mutation. After interruption, rerun
`create` on the same plan or its durable `plans/record-KEY.json` checkpoint.
Append/delete have explicit recovery commands:

```bash
./bin/tidal-playlist append --resume ~/.local/state/tidal-playlist/operations/append-KEY.json --yes
./bin/tidal-playlist delete --resume ~/.local/state/tidal-playlist/operations/delete-KEY.json --yes
```

Stable idempotency keys are saved **before** each write. If an interrupted batch
needs to be replayed, it uses its original key. After roughly
58 minutes, unfinished operations stop for manual reconciliation because TIDAL
only retains idempotency responses for one hour. Do not change in-progress
operation files or reuse keys for other requests. Before each append batch the
tool checks the destination against the checkpoint. On resume it accepts an
already visible pending batch in the expected order and stops on conflicting
edits. Other TIDAL clients can still edit during a request, so final order
verification still runs. Avoid running another playlist editor during a mutation.

429 and transient server/network failures have at most two retries, retaining
write keys. `Retry-After` is respected; a delay over 30 seconds is reported to
the user instead of sleeping indefinitely. OAuth requests are not automatically
retried, avoiding ambiguous refresh-token rotation. A lost OAuth response may
require login again. Failed requests can still have succeeded server-side;
always reuse the saved recovery record.

Import older temporary plans into durable history before removing them:

```bash
./bin/tidal-playlist import-plan /tmp/bertold/ghosts-plan-gb.json
```

`import-plan` only saves local state; it never changes a TIDAL playlist. Keep
operation and plan files private: they contain listening-related metadata,
although no OAuth tokens are embedded. No automatic state cleanup is performed.

The Perl launcher reads existing login tokens, plan files, recommendation
history and linked audio metadata from the same state directory. If an older
append or delete record fails fingerprint validation, inspect the saved
operation and the playlist in TIDAL before attempting another write.

## Automation and checks

Place `--json` before the subcommand for machine-readable results. Progress
is printed to stderr; errors return a nonzero exit status. Login success alone
is not a live API permission test.

```bash
./bin/tidal-playlist --json playlists
prove -v apps/tidal-playlist/t/port.t
bash -n bin/tidal-playlist
```

The Perl tests use temporary state, mocked API responses and synthetic audio.
The installer links the launcher into `~/.local/bin/tidal-playlist`.

API contract: https://tidal-music.github.io/tidal-api-reference/
Authorization: https://developer.tidal.com/documentation/api-sdk/api-sdk-authorization
