use v5.36;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use Time::HiRes           qw(time);
use Tidal::Client         qw(save load legacy_digest state_dir uuid);
use Tidal::Catalog        qw(album_seeds artist_match track_rows track_seed search);
use Tidal::IgnoredArtists qw(ignore_policy);
use Tidal::Playlist       qw(create append delete_playlist discover resolve remove_from_source);
use Tidal::Audio          ();
use Tidal::ArtistCountries qw(artist_country_filter);
use Tidal::MusicBrainz    qw(recording_genres);

local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
no warnings 'redefine';

sub catalog_doc(@rows) {
    my ( @data, @included );
    for my $row (@rows) {
        my ( $id, $artist, $title, $isrc ) = @$row;
        push @data, { type => 'tracks', id => $id };
        push @included,
            {
            type       => 'tracks',
            id         => $id,
            attributes => {
                title        => $title,
                isrc         => $isrc,
                availability => ['STREAM'],
            },
            relationships => { artists => { data => [ { type => 'artists', id => $artist } ] } }
            },
            { type => 'artists', id => $artist, attributes => { name => $artist } };
    }

    return { data => \@data, included => \@included };
}

subtest 'recording genres use a unique ISRC match and bounded requests' => sub {
    my $mbid = '01234567-89ab-cdef-0123-456789abcdef';
    my @recordings = ( { id => $mbid } );
    my $calls = 0;
    local *Tidal::MusicBrainz::request = sub ( $resource, $params, $attempts, $timeout ) {
        ++$calls;
        is( $attempts, 1, 'does not retry the interactive query' );
        is( $timeout, 3, 'short request timeout' );
        return { recordings => \@recordings } if $resource eq 'isrc/GBABC0100001';
        is( $resource, "recording/$mbid" );
        is_deeply( $params, { inc => 'genres' } );
        return { genres => [ { name => 'trip hop', count => 5 }, { name => 'downtempo', count => 8 },
                              { name => 'rock', count => 0 } ] };
    };
    is_deeply( recording_genres('GBABC0100001'), [ 'downtempo', 'trip hop' ] );
    is( $calls, 2 );
    push @recordings, { id => 'other' };
    is_deeply( recording_genres('GBABC0100001'), [], 'ambiguous recordings are not assigned a genre' );
    is( $calls, 3 );
    is_deeply( recording_genres(''), [] );
    is( $calls, 3, 'no lookup without a valid ISRC' );
};

subtest 'remove current track from the playing source' => sub {
    my $id = '01234567-89ab-cdef-0123-456789abcdef';
    my $playback = {
        status => 'playing', url => 'https://tidal.com/browse/track/123',
        playingFrom => 'My Playlist', album => 'My Album',
    };
    my @owned = ( { id => $id, name => 'My Playlist' } );
    my @items = ( { type => 'tracks', id => '123', meta => { itemId => 'entry-123' } } );
    my $writes = 0;
    local *Tidal::Playlist::track_seed = sub { return { id => '123', title => 'Song', artist => 'Artist' } };
    local *Tidal::Playlist::owned_playlists = sub { return @owned };
    local *Tidal::Playlist::pages = sub ( $path, $visit ) {
        like( $path, qr{\A/playlists/$id/relationships/items\?}, 'uses matched owned playlist ID' );
        $visit->( { data => \@items } );
    };
    local *Tidal::Playlist::api = sub ( $method, $path, $payload, %options ) {
        ++$writes;
        is( $method, 'DELETE' );
        is( $path, "/playlists/$id/relationships/items" );
        is_deeply( $payload->{data}, \@items, 'removes only the identified track entry' );
    };
    my $preview = remove_from_source( { country => 'GB' }, $playback );
    is( $preview->{source_name}, 'My Playlist' );
    ok( $preview->{present} && !$preview->{removed}, 'preview only' );
    is( $writes, 0 );
    my $result = remove_from_source( { country => 'GB', yes => 1 }, $playback );
    ok( $result->{removed}, 'removes a matching item' );

    @items = ();
    ok( !remove_from_source( { country => 'GB', yes => 1 }, $playback )->{removed}, 'absent item is not deleted' );
    push @owned, { id => 'different', name => 'My Playlist' };
    eval { remove_from_source( { country => 'GB', yes => 1 }, $playback ) };
    like( $@, qr/unique owned playlist/, 'ambiguous source is rejected' );
    eval { remove_from_source( { country => 'GB', yes => 1 }, { %$playback, playingFrom => 'My Album' } ) };
    like( $@, qr/same name as the album/, 'album source is rejected' );
    eval { remove_from_source( { country => 'GB', yes => 1 }, { %$playback, status => 'paused' } ) };
    like( $@, qr/No track is playing/, 'no playing track is rejected' );
    is( $writes, 1, 'no additional writes' );
};

subtest 'top tracks ranks the artist catalog and applies saved exclusions' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    local *Tidal::Playlist::artist_match = sub { return { id => '10', name => 'Main Artist' } };
    local *Tidal::Catalog::pages = sub ( $path, $visit ) {
        like( $path, qr{\A/artists/10/relationships/tracks\?}, 'uses the artist tracks endpoint' );
        like( $path, qr/collapseBy=NONE/, 'ranks all editions before deduplicating' );

        my $doc = catalog_doc( map { [ "$_", '10', "Track $_", "GBABC010000$_" ] } 1 .. 9 );
        my @tracks = grep { $_->{type} eq 'tracks' } @{ $doc->{included} };
        $_->{attributes}{popularity} = $_->{id} / 10 for @tracks;
        $tracks[8]{attributes}{availability} = [];
        $tracks[6]{attributes}{title} = 'Track 8';
        push @{ $tracks[5]{relationships}{artists}{data} }, { id => '11', type => 'artists' };
        push @{ $doc->{included} }, { id => '11', type => 'artists', attributes => { name => 'Ignored Act' } };
        $_->{attributes}{name} = 'Main Artist' for grep { $_->{type} eq 'artists' && $_->{id} eq '10' } @{ $doc->{included} };
        $visit->($doc);
    };

    my $args = {
        artist => 'Main Artist', country => 'GB', 'top-tracks' => 1,
        ignored_artists => { ignoredact => 'Ignored Act' },
        country_filter  => sub ($row) { $row->{id} eq '5' },
    };
    my $result = discover($args);
    is_deeply( [ map { $_->{id} } @{ $result->{tracks} } ], [qw(8 4 3 2 1)] );
    my $plan = load( $result->{plan} );
    is( $plan->{name}, 'Main Artist - Top Tracks' );
    is_deeply( [ map { $_->{selected}{id} } @{ $plan->{entries} } ], [qw(8 4 3 2 1)], 'saved in ranking order' );

    my @destination = ( { id => 'old', isrc => 'GBABC0100008' } );
    local *Tidal::Playlist::playlist_id = sub ( $selector, $country ) {
        is( $selector, 'Existing Playlist', 'only resolves the destination playlist' );
        return 'dest';
    };
    local *Tidal::Playlist::playlist_tracks = sub ( $id, $country ) { return @destination };
    my $posts = 0;
    local *Tidal::Playlist::api = sub ( $method, $endpoint, $payload, %options ) {
        ++$posts;
        is( $method, 'POST' );
        is( $endpoint, '/playlists/dest/relationships/items' );
        is_deeply( [ map { $_->{id} } @{ $payload->{data} } ], [qw(4 3 2 1)], 'appends in order and skips an existing ISRC' );
        push @destination, @{ $payload->{data} };
        return { data => $payload->{data} };
    };
    $args->{destination} = 'Existing Playlist';
    is_deeply( [ map { $_->{id} } @{ append($args)->{append} } ], [qw(4 3 2 1)], 'previews direct additions' );
    is( $posts, 0, 'preview does not write' );
    $args->{yes} = 1;
    my $append_result = append($args);
    is( $append_result->{appended}, 4 );
    is( append( { resume => $append_result->{operation}, yes => 1 } )->{appended}, 4, 'completed append can be resumed' );
    is( append($args)->{appended}, 0, 'repeating the request skips all five tracks' );
    is( $posts, 1, 'only one playlist write' );
};

subtest 'saved country exclusion checks guest credits and permits ambiguous matches' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    my $ignore_path = "$ENV{XDG_STATE_HOME}/ignore.json";
    my ( undef, $countries ) = ignore_policy( $ignore_path, undef );
    ok( !defined scalar artist_country_filter($countries), 'off until saved' );
    save( $ignore_path, { artists => ['Ignored Act'], artist_countries => ['DE'] } );
    ( undef, $countries ) = ignore_policy( $ignore_path, 1 );
    is_deeply( $countries, { DE => 1, PL => 1 }, 'adding Poland preserves other countries' );
    my $mbid = '11111111-2222-3333-4444-555555555555';
    my $guest = { name => 'Guest', artist => { id => $mbid, name => 'Guest', country => 'PL' } };
    local *Tidal::ArtistCountries::musicbrainz = sub ( $path, %params ) {
        unlike( $path, qr{\Aartist/}, 'embedded country avoids a separate artist request' );
        my @credits = ($guest);
        push @credits, { %$guest, artist => { %{ $guest->{artist} }, id => '22222222-2222-3333-4444-555555555555' } }
            if $path eq 'isrc/GBABC0100002';
        return { recordings => [ { 'artist-credit' => \@credits } ] };
    };
    my $filter = artist_country_filter($countries);
    my $row = {
        isrc => 'GBABC0100001', artists => [ 'Main Artist', 'Guest' ],
        artist_ids => [ '1', '2' ], artist_credits_complete => 1,
    };
    ok( $filter->($row), 'guest with a verified country excludes the track' );
    ok( !$filter->({ %$row, isrc => 'GBABC0100002', artist_ids => [ '3', '4' ] }),
        'ambiguous recording credit remains eligible' );
    local *Tidal::ArtistCountries::musicbrainz = sub {
        fail('cached country should skip the artist lookup');
        return {};
    };
    ok( artist_country_filter($countries)->({ %$row, isrc => undef }), 'confirmed country is cached across runs' );
    my $path = "$ENV{XDG_STATE_HOME}/old-plan.json";
    save( $path, {
        name => 'Older playlist', country => 'GB', write => { create_key => uuid() },
        entries => [ { selected => { %$row, id => '99', isrc => undef } } ],
    } );
    local *Tidal::Playlist::api = sub { fail('create must not attempt writes'); die "Unexpected write\n" };
    eval { create( { plan => $path, yes => 1, country_filter => artist_country_filter($countries) } ) };
    like( $@, qr/Track 99 credits an artist associated with an excluded country/, 'old plans are checked before create' );
    my ( $artists, $remaining_countries ) = ignore_policy( $ignore_path, 0 );
    is_deeply( [ values %$artists ], ['Ignored Act'], 'country toggle preserves artist names' );
    is_deeply( $remaining_countries, { DE => 1 }, 'disabling Poland preserves other countries' );
    ok( !artist_country_filter($remaining_countries)->({ %$row, isrc => undef }), 'cached Poland is eligible again' );
};

subtest 'genre discovery resolves curated seeds and records their provenance' => sub {
    local *Tidal::Genres::track_details = sub { return };
    local *Tidal::Genres::search = sub ( $wanted, $country, $limit ) {
        is( $country, 'GB', 'uses the requested market' ) if $wanted->{artist} eq 'Nas';
        return unless $wanted->{artist} eq 'Nas';
        return ( { %$wanted, id => '10', available => 1, isrc => 'nas-seed' } );
    };
    local *Tidal::Genres::progress = sub { };
    local *Tidal::Playlist::progress = sub { };
    local *Tidal::Client::api = sub ( $method, $path ) {
        is( $method, 'GET', 'discovery is read-only' );
        like( $path, qr{/tracks/10/relationships/similarTracks} );
        return catalog_doc(
            [ '11', 'Nas', 'Alternate edition', 'nas-seed' ],
            [ '12', 'Another Artist', 'Another Song', 'another-isrc' ],
        );
    };
    my $result = discover({
        genre => 'Hip Hop', country => 'GB', name => 'Hip-hop discovery', count => 1,
        'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => [],
        'allow-previous' => 1,
    });
    is( $result->{tracks}[0]{id}, '12', 'excludes another release of a seed recording' );
    my $source = load( $result->{plan} )->{source_genre};
    is( $source->{name}, 'hip-hop' );
    is_deeply( $source->{tracks}, [ { id => '10', artist => 'Nas', title => 'N.Y. State of Mind' } ] );
    ok( @{ $source->{unresolved} }, 'records the seeds that could not be resolved' );
};

subtest 'Python fingerprint and saved plan stay readable' => sub {
    my $payload = { name => 'Música — test', description => '', ids => [ '1', '2' ] };
    is( legacy_digest($payload),
        'c5958597b1536efc109fb4d78ba86204eff65cb347518f1158979bdd5c85c9d6' );
    my $path = "$ENV{XDG_STATE_HOME}/old-plan.json";
    save(
        $path,
        {
            %$payload,
            entries => [ map { { selected => { id => $_ } } } @{ $payload->{ids} } ],
            write   => {
                create_key   => uuid(),
                playlist_id  => 'legacy',
                attempted_at => time,
                complete     => JSON::PP::true,
                fingerprint  => legacy_digest($payload)
            }
        }
    );
    local *Tidal::Playlist::api = sub { die "Completed legacy plan must not make a request\n" };
    is( create( { plan => $path, yes => 1 } )->{tracks}, 2 );
};

subtest 'interrupted create reuses batch keys and verifies order' => sub {
    my $path = "$ENV{XDG_STATE_HOME}/create.json";
    my @ids  = map { "$_" } 1 .. 51;
    my $plan = {
        name    => 'Recovery',
        entries => [ map { { selected => { id => $_ } } } @ids ],
        write   => { create_key => uuid(), add_key => uuid() }
    };
    save( $path, $plan );
    my ( @tracked, $creates, @batch_keys );
    local *Tidal::Playlist::playlist_tracks = sub {
        return map { { id => $_ } } @tracked;
    };
    local *Tidal::Playlist::api = sub ( $method, $endpoint, $payload, %options ) {
        is( $method, 'POST' );
        if ( $endpoint eq '/playlists' ) {
            ++$creates;
            return { data => { id => 'example' } };
        }
        my @items = map { $_->{id} } @{ $payload->{data} };
        push @batch_keys, $options{key};
        if ( @batch_keys == 2 ) {
            die "Simulated lost batch response\n";
        }
        push @tracked, @items;

        return { data => $payload->{data} };
    };
    eval { create( { plan => $path, yes => 1 } ) };
    like( $@, qr/lost batch response/ );
    is( load($path)->{write}{added},                     50 );
    is( create( { plan => $path, yes => 1 } )->{tracks}, 51 );
    is( $batch_keys[1], $batch_keys[2], 'retry reused key' );
    is( $creates,       1,              'only one playlist creation' );
    is_deeply( \@tracked, \@ids );
};

subtest 'append deduplication and delete preview' => sub {
    my @before = track_rows( catalog_doc( [ 'old', 'Can', 'Song', 'original' ] ) );
    my @source = track_rows(
        catalog_doc(
            [ 'duplicate', 'Can', 'Song (Remastered)', 'original' ],
            [ 'new',       'Neu', 'Other',             'next' ]
        )
    );
    local *Tidal::Playlist::playlist_id = sub ( $name, $country ) { return $name };
    local *Tidal::Playlist::playlist_tracks =
        sub ( $id, $country ) { return $id eq 'source' ? @source : @before };
    local *Tidal::Playlist::api = sub ( $method, $endpoint ) {
        is( $method, 'GET', 'preview only makes a read request' );
        return { data => { attributes => { name => 'Destination' } } };
    };
    my $preview = append( { source => 'source', destination => 'dest', country => 'GB' } );
    is_deeply( [ map { $_->{id} } @{ $preview->{append} } ], ['new'] );
    is( delete_playlist( { playlist => 'dest', country => 'GB' } )->{tracks}, 1 );
};

subtest 'a single current track can be previewed and appended once' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    my ($track) = track_rows( catalog_doc( [ 'current', 'Artist', 'Current Track', 'current-isrc' ] ) );
    my @destination = ({ id => 'existing' });
    local *Tidal::Playlist::playlist_id = sub ( $name, $country ) {
        is( $name, 'ugotocooked', 'only the destination is resolved by name' );
        return 'dest';
    };
    local *Tidal::Playlist::playlist_tracks = sub ( $id, $country ) {
        is( $id, 'dest', 'only the destination playlist is read' );
        return @destination;
    };
    my $posts = 0;
    local *Tidal::Playlist::api = sub ( $method, $endpoint, $payload, %options ) {
        ++$posts;
        is( $method, 'POST' );
        is( $endpoint, '/playlists/dest/relationships/items' );
        is_deeply( $payload->{data}, [{ id => 'current', type => 'tracks' }] );
        push @destination, $track;
        return { data => $payload->{data} };
    };
    my $args = { track => $track, destination => 'ugotocooked', country => 'GB' };
    is_deeply( append($args)->{append}, [$track] );
    is( $posts, 0, 'preview does not write' );
    $args->{yes} = 1;
    is( append($args)->{appended}, 1 );
    is( append($args)->{appended}, 0 );
    is( $posts, 1, 'repeat invokes no second write' );
    is_deeply( [ map { $_->{id} } @destination ], [qw(existing current)] );
};

subtest 'append recovery reconciles against the live destination before writing' => sub {
    for my $outcome (qw(applied unchanged conflict)) {
        subtest $outcome => sub {
            local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
            my @destination = ('old');
            my @keys;
            my $path = state_dir() . '/operations/append.json';
            save($path, {
                kind => 'append', source => 'source', destination => 'dest', country => 'GB',
                before => ['old'], tracks => [ { id => 'new' }, { id => 'next' } ],
                write => { create_key => uuid(), add_key => uuid() }
            });
            local *Tidal::Playlist::playlist_tracks = sub { map { { id => $_ } } @destination };
            local *Tidal::Playlist::api = sub ( $method, $endpoint, $payload, %options ) {
                push @keys, $options{key};
                my @ids = map { $_->{id} } @{ $payload->{data} };
                push @destination, @ids if @keys > 1 || $outcome eq 'applied';
                die "Lost response\n" if @keys == 1;
                return { data => $payload->{data} };
            };
            my $args = { resume => $path, yes => 1 };
            eval { append($args) };
            like( $@, qr/Lost response/ );
            is( load($path)->{write}{batches}{0}, $keys[0], 'batch key was saved' );
            push @destination, 'new' if $outcome eq 'conflict';
            my $result = eval { append($args) };
            if ( $outcome eq 'conflict' ) {
                like( $@, qr/Destination playlist changed/ );
                is( scalar @keys, 1, 'no second POST on partial or conflicting edits' );
                is_deeply( \@destination, [qw(old new)] );
                ok( !load($path)->{write}{complete} );
            } else {
                is( $result->{appended}, 2 );
                is_deeply( \@destination, [qw(old new next)] );
                my @expected_keys = $outcome eq 'applied' ? ($keys[0]) : ($keys[0], $keys[0]);
                is_deeply( \@keys, \@expected_keys, 'replay only when the batch is missing' );
                ok( load($path)->{write}{complete} );
            }
        };
    }
};

subtest 'artist lookup reports duplicate names and accepts an explicit ID or URL' => sub {
    my @paths;
    local *Tidal::Catalog::api = sub ( $method, $path ) {
        push @paths, $path;
        return { data => { id => 'result' } } if $path =~ m{\A/searchResults\?};
        return { data => { id => '11949', type => 'artists', attributes => { name => 'Joy Division' } } };
    };
    local *Tidal::Catalog::pages = sub ( $path, $visit, @rest ) {
        $visit->({ data => [ map {
            { id => $_, type => 'artists', attributes => { name => 'Joy Division' } }
        } qw(58781034 11949) ] });
    };
    eval { artist_match( 'Joy Division', 'GB' ) };
    like( $@, qr/Multiple TIDAL artists.*11949.*58781034/s );
    for my $selector ( '11949', 'https://tidal.com/browse/artist/11949?foo=bar' ) {
        is_deeply( artist_match( $selector, 'GB' ), { id => '11949', name => 'Joy Division' } );
        is( $paths[-1], '/artists/11949?countryCode=GB', 'explicit selectors skip name search' );
    }
    eval { artist_match( 'https://example.com/artist/11949', 'GB' ) };
    like( $@, qr/Not a TIDAL artist URL/ );
};

subtest 'artist discovery saves a local plan with exclusions' => sub {
    my @seeds = track_rows( catalog_doc( [ 'seed', 'Can', 'Song', 'same' ] ) );
    local *Tidal::Playlist::artist_seeds =
        sub { return ( { id => 'artist', name => 'Can' }, \@seeds ) };
    local *Tidal::Client::api = sub ( $method, $endpoint ) {
        is( $method, 'GET' );
        like( $endpoint, qr{/tracks/seed/relationships/similarTracks\?} );
        return catalog_doc(
            [ 'copy',    'Can',         'Song',  'same' ],
            [ 'blocked', 'Ignored Act', 'Other', 'blocked' ],
            [ 'pick',    'Neu',         'Other', 'new' ]
        );
    };
    my $path   = "$ENV{XDG_STATE_HOME}/discover.json";
    my $result = discover(
        {
            artist             => 'Can',
            country            => 'GB',
            name               => 'Discovery',
            count              => 1,
            'seed-limit'       => 12,
            pages              => 2,
            'max-per-artist'   => 1,
            mood               => [],
            'exclude-playlist' => [],
            'allow-previous'   => 1,
            output             => $path,
            ignored_artists    => { ignoredact => 'Ignored Act' }
        }
    );
    ok( !$result->{created} );
    is( load($path)->{source_artist}{name}, 'Can' );
    is( $result->{tracks}[0]{id},           'pick' );
};

subtest 'album discovery resolves the release and excludes unsampled album tracks' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    my $album_resource = sub ( $id, $artist, $title = 'Album' ) {
        return { type => 'albums', id => $id, attributes => { title => $title, releaseDate => '1979-06-15' },
            relationships => { artists => { data => [{ type => 'artists', id => $artist }] } } };
    };
    my @albums = ($album_resource->('12', 'band'), $album_resource->('14', 'namesake'),
        $album_resource->('15', 'band', 'Second Album (Deluxe Edition)'));
    my @artists = (
        { type => 'artists', id => 'band', attributes => { name => 'The Band' } },
        { type => 'artists', id => 'namesake', attributes => { name => 'Another Band' } }
    );
    my @seed_requests;
    my $api = sub ( $method, $path ) {
        die "Unexpected write: $method\n" unless $method eq 'GET';
        return { data => { id => 'results' } } if $path =~ m{\A/searchResults\?};
        return { data => [ map { { type => 'albums', id => $_->{id} } } @albums ], included => [ @albums, @artists ] }
            if $path =~ m{\A/searchResults/results/relationships/albums\?};
        return { data => $albums[0], included => \@artists } if $path =~ m{\A/albums/12\?};
        if ( $path eq '/albums/12/relationships/items?page=two' ) {
            my $last = catalog_doc( [ '2', 'The Band', 'Last', 'last' ] );
            push @{ $last->{data} }, { type => 'tracks', id => '3' };
            return $last;
        }
        if ( $path =~ m{\A/albums/12/relationships/items\?} ) {
            my $first = catalog_doc( [ '1', 'The Band', 'First', 'first' ] );
            $first->{links}{next} = '/albums/12/relationships/items?page=two';
            return $first;
        }
        if ( $path =~ m{\A/tracks/([^/]+)/relationships/similarTracks\?} ) {
            push @seed_requests, $1;
            return catalog_doc(
                [ '2', 'The Band', 'Last', 'last' ],
                [ '4', 'The Band', 'Last (Remastered)', 'last' ],
                [ '3', 'The Band', 'Missing from album metadata', 'missing' ],
                [ '5', 'New Artist', 'New Song', 'new' ]
            );
        }
        die "Unexpected request: $path\n";
    };
    local *Tidal::Catalog::api = $api;
    local *Tidal::Client::api  = $api;
    local *Tidal::Playlist::progress = sub { };

    eval { album_seeds( 'Album', 'GB' ) };
    like( $@, qr/Multiple TIDAL albums.*\/album\/12.*\/album\/14/s );
    eval { album_seeds( 'The Band - Second Album', 'GB' ) };
    like( $@, qr/No exact album match.*Second Album \(Deluxe Edition\).*\/album\/15/s );
    eval { album_seeds( 'https://example.com/album/12', 'GB' ) };
    like( $@, qr/Not a TIDAL album URL/ );
    for my $selector ('12', 'https://tidal.com/browse/album/12?u') {
        my ( $album, $tracks ) = album_seeds( $selector, 'GB' );
        is( $album->{id}, '12' );
        is_deeply( [ map { $_->{id} } @$tracks ], [qw(1 2 3)], 'reads the full album in order' );
    }

    my $result = discover({
        album => 'The Band - Album', country => 'GB', name => 'Album discovery', count => 1,
        'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => []
    });
    is_deeply( \@seed_requests, ['1'] );
    is_deeply( $result->{unavailable_seeds}, ['3'] );
    is( $result->{tracks}[0]{id}, '5', 'album tracks and their alternate editions are excluded' );
    is_deeply( load($result->{plan})->{source_album}, {
        id => '12', title => 'Album', artists => ['The Band'], release_date => '1979-06-15'
    } );
};

subtest 'saved ignored artists exclude collaborators and guard older plans before writes' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    my $ignore_path = "$ENV{XDG_STATE_HOME}/ignore.json";
    ignore_policy( $ignore_path, 1, 'Ignored Act' );
    my ($ignored) = ignore_policy( $ignore_path, undef, ' ignored act ', 'Other Act' );
    is_deeply( [ sort values %$ignored ], [ 'Ignored Act', 'Other Act' ] );
    my ( $saved, $countries ) = ignore_policy( $ignore_path, undef );
    is_deeply( $saved, $ignored, 'names are reused without supplying flags again' );
    is_deeply( $countries, { PL => 1 }, 'artist changes preserve country rules' );

    my ( $input, $output ) = map { "$ENV{XDG_STATE_HOME}/$_.json" } qw(input output);
    save(
        $input,
        {
            name   => 'Resolved',
            tracks => [
                { artist => 'IGNORED ACT', title => 'Skip directly' },
                { artist => 'Guest',       title => 'Skip collaboration' },
                { artist => 'Allowed',     title => 'Keep' },
            ]
        }
    );
    my $blocked =
        { id => '1', artist => 'Guest, Ignored Act', artists => [ 'Guest', 'Ignored Act' ] };
    my ($allowed) = track_rows( catalog_doc( [ '2', 'Allowed', 'Keep', 'allowed' ] ) );
    local *Tidal::Playlist::progress = sub { };
    local *Tidal::Playlist::search   = sub ( $wanted, $country, $pages ) {
        isnt( $wanted->{artist}, 'IGNORED ACT', 'directly excluded suggestion never hits search' );
        return ( $wanted->{artist} eq 'Guest' ? $blocked : $allowed, [ $blocked, $allowed ] );
    };
    my $result = resolve(
        {
            input           => $input,
            output          => $output,
            country         => 'GB',
            pages           => 1,
            ignored_artists => $ignored
        }
    );
    is( $result->{skipped_ignored}, 2 );
    my $plan = load($output);
    is( $plan->{expected_tracks}, 1 );
    is_deeply( $plan->{entries}[0]{candidates}, [$allowed] );

    $plan->{entries}[0]{selected} = { id => '1' };
    save( $output, $plan );
    local *Tidal::Playlist::track_details = sub ( $id, $country ) { return $blocked };
    local *Tidal::Playlist::api =
        sub { fail('Ignored track must be caught before a write'); die "Unexpected write\n" };
    eval { create( { plan => $output, yes => 1, ignored_artists => $ignored } ) };
    like( $@, qr/Track 1 credits an ignored artist/ );
    ok( !load($output)->{write}{attempted_at} );
};

subtest 'partially expanded and legacy credits are verified before creation' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    my $doc = catalog_doc( [ '8', 'Lead', 'Single', 'song' ] );
    push @{ $doc->{included}[0]{relationships}{artists}{data} }, { type => 'artists', id => 'guest' };
    my ($partial) = track_rows($doc);
    is_deeply( $partial->{artist_ids}, ['Lead', 'guest'] );
    ok( !$partial->{artist_credits_complete} );
    my ($lead_only) = track_rows( catalog_doc( [ '8', 'Lead', 'Single', 'song' ] ) );
    push @{ $doc->{included} }, { type => 'artists', id => 'guest', attributes => { name => 'Ignored Guest' } };
    my ($complete) = track_rows($doc);
    ok( $complete->{artist_credits_complete} );

    my $path = "$ENV{XDG_STATE_HOME}/credits-plan.json";
    my $plan = { name => 'Credits', entries => [{ selected => $partial }], write => { create_key => uuid() } };
    my $args = { plan => $path, yes => 1, ignored_artists => { ignoredguest => 'Ignored Guest' } };
    local *Tidal::Playlist::api = sub { fail('unverified track must never be written'); die "Unexpected write\n" };
    my $lookup = $lead_only;
    local *Tidal::Playlist::track_details = sub ( $id, $country ) { return $lookup };
    save( $path, $plan );
    eval { create($args) };
    like( $@, qr/Cannot verify all artist credits/, 'a lookup that loses a known ID remains incomplete' );
    $lookup = $complete;
    eval { create($args) };
    like( $@, qr/credits an ignored artist/, 'a lookup that finds the guest blocks the write' );
    $plan->{entries}[0]{selected} = { id => '8', artist => 'Lead', artists => ['Lead'] };
    save( $path, $plan );
    eval { create($args) };
    like( $@, qr/credits an ignored artist/, 'a populated legacy artist list also gets checked' );
    ok( !load($path)->{write}{attempted_at} );

    my $recommendations = catalog_doc( [ '8', 'Lead', 'Single', 'song' ], [ '9', 'Allowed', 'Other', 'other' ] );
    push @{ $recommendations->{included}[0]{relationships}{artists}{data} }, { type => 'artists', id => 'guest' };
    local *Tidal::Playlist::track_seed = sub { return { id => 'seed' } };
    local *Tidal::Playlist::pages = sub ( $path, $visit, @rest ) { $visit->($recommendations) };
    my $result = discover({
        track => 'seed', country => 'GB', name => 'Verified discovery', count => 1,
        'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => [],
        ignored_artists => $args->{ignored_artists}
    });
    is( $result->{tracks}[0]{id}, '9', 'the recommendation with a hidden ignored artist is excluded' );
};

subtest 'track search checks fallback terms before accepting a remaster' => sub {
    my $remaster = catalog_doc( [ '1', 'Artist', 'Song', 'master' ] );
    $remaster->{included}[0]{attributes}{version} = '2020 Remaster';
    my $original = catalog_doc( [ '2', 'Artist', 'Song', 'original' ] );
    my ( $with_original, @queries );
    local *Tidal::Catalog::api = sub ( $method, $path ) {
        push @queries, $path;
        return { data => { id => scalar @queries } };
    };
    local *Tidal::Catalog::pages = sub ( $path, $visit, @rest ) {
        if ( $path =~ m{/1/} ) { $visit->($remaster) }
        elsif ($with_original) { $visit->($original) }
    };
    my ($selected) = search( { artist => 'Artist', title => 'Song' }, 'GB', 1 );
    is( $selected->{id}, '1', 'the sole remaster still works' );
    is( scalar @queries, 3 );
    @queries = ();
    $with_original = 1;
    ($selected) = search( { artist => 'Artist', title => 'Song' }, 'GB', 1 );
    is( $selected->{id}, '2', 'an original from the fallback wins' );
    is( scalar @queries, 2 );
};

subtest 'unavailable favorites do not consume successful seed slots' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    local *Tidal::Playlist::favorite_tracks = sub {
        return ({ id => 'known-unavailable', available => 0 }, { id => 'missing' }, { id => 'playable' });
    };
    my @requested;
    local *Tidal::Playlist::pages = sub ( $path, $visit, @rest ) {
        my ($id) = $path =~ m{\A/tracks/([^/]+)/};
        push @requested, $id;
        die "TIDAL HTTP 410: unavailable\n" if $id eq 'missing';
        $visit->(catalog_doc( [ 'known-unavailable', 'Unavailable', 'Old', '' ], [ 'pick', 'New', 'Other', '' ] ));
    };
    my $result = discover({
        'from-favorites' => 1, country => 'GB', name => 'Favorites', count => 1,
        'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => []
    });
    is_deeply( \@requested, [qw(missing playable)] );
    is_deeply( $result->{unavailable_seeds}, [qw(known-unavailable missing)] );
    is( $result->{tracks}[0]{id}, 'pick', 'unavailable favorite IDs still exclude matching candidates' );
    is_deeply( $result->{tracks}[0]{seeds}, ['playable'] );
};

subtest 'owned playlist exclusions survive allow-previous and are rechecked before publishing' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    local *Tidal::Playlist::playlist_id = sub { return $_[0] };
    local *Tidal::Playlist::owned_playlists = sub { return map { +{ id => $_ } } qw(seed other) };
    my @reads;
    my @other = ( [ 'old', 'Other Act', 'Old Title', 'shared-isrc' ] );
    local *Tidal::Playlist::playlist_tracks = sub {
        my ($id) = @_;
        push @reads, $id;
        return track_rows( catalog_doc( $id eq 'seed' ? [ 'seed1', 'Seed Act', 'Seed', '' ] : @other ) );
    };
    local *Tidal::Client::api = sub {
        return catalog_doc( [ 'reissue', 'New Credit', 'Other Title', 'shared-isrc' ],
            [ 'new', 'New Act', 'New Track', 'new-isrc' ] );
    };
    my $result = discover({
        source => 'seed', name => 'Test', country => 'GB', count => 1, pages => 1,
        'seed-limit' => 1, mood => [], 'exclude-owned-playlists' => 1,
        'exclude-playlist' => ['other'], 'allow-previous' => 1
    });
    is_deeply( \@reads, [qw(seed other)], 'reads overlapping playlists once' );
    is( $result->{tracks}[0]{id}, 'new', 'excludes another edition by ISRC' );
    push @other, [ 'new', 'New Act', 'New Track', 'new-isrc' ];
    local *Tidal::Playlist::api = sub { die "Unexpected write" };
    eval { create({ plan => $result->{plan}, yes => 1 }) };
    like( $@, qr/already exists in another owned playlist/, 'checks saved policy again before writing' );
};

subtest 'unfamiliar artists excludes favorites, known credits, and previous recommendations' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    save( state_dir() . '/records/old.json', { tracks => [ { id => 'previous' } ] } );

    local *Tidal::Playlist::playlist_id = sub ( $name, $country ) { return $name };
    local *Tidal::Playlist::playlist_tracks = sub ( $id, $country ) {
        return track_rows( catalog_doc(
            [ 'seed',    'Seed Act', 'Seed Track', 'seed-isrc' ],
            [ 'unsampled', 'Café', 'Another Seed Track', 'other-seed-isrc' ]
        ) );
    };
    local *Tidal::Playlist::favorite_tracks = sub {
        return track_rows( catalog_doc( [ 'favorite', 'Favorite Act', 'Favorite Track', 'favorite-isrc' ] ) );
    };
    local *Tidal::Client::api = sub ( $method, $endpoint ) {
        like( $endpoint, qr{\A/tracks/seed/relationships/similarTracks\?}, 'samples only the first seed' );
        my $doc = catalog_doc(
            [ 'known-seed-artist', 'Cafe', 'A Different Track', 'another-isrc' ],
            [ 'favorite-edition', 'Reissue Credit', 'Favorite Track (Remastered)', 'favorite-isrc' ],
            [ 'collaboration', 'Lead Act', 'Collaboration', 'collaboration-isrc' ],
            [ 'previous', 'Earlier Act', 'Previous Recommendation', 'previous-isrc' ],
            [ 'fresh', 'Unfamiliar Act', 'Fresh Track', 'fresh-isrc' ]
        );
        my ($collab) = grep { $_->{id} eq 'collaboration' } @{ $doc->{included} };
        push @{ $collab->{relationships}{artists}{data} }, { type => 'artists', id => 'Favorite Act' };
        return $doc;
    };
    local *Tidal::Playlist::track_details = sub ( $id, $country ) {
        is( $id, 'collaboration', 'checks incomplete collaborator credits' );
        return {
            artist => 'Lead Act', artists => [ 'Lead Act', 'Favorite Act' ],
            artist_ids => [ 'Lead Act', 'Favorite Act' ], artist_credits_complete => 1
        };
    };

    my $args = {
        source => 'Cooked', country => 'GB', name => 'New Artists',
        count => 1, 'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => [],
        'unfamiliar-artists' => 1, output => "$ENV{XDG_STATE_HOME}/unfamiliar.json"
    };
    is_deeply( [ map { $_->{id} } @{ discover($args)->{tracks} } ], ['fresh'] );
    like( load($args->{output})->{description}, qr/Excludes favorites and artists/ );
    my $repeat = discover({
        %$args, count => 2, 'allow-previous' => 1, output => "$ENV{XDG_STATE_HOME}/repeat.json"
    });
    is_deeply( [ map { $_->{id} } @{ $repeat->{tracks} } ], [qw(previous fresh)],
        '--allow-previous only relaxes recommendation history' );
};

subtest 'familiar artists prioritizes follows and favorite artists with a fallback' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    local *Tidal::Playlist::playlist_id = sub ( $name, $country ) { return $name };
    local *Tidal::Playlist::playlist_tracks = sub ( $id, $country ) {
        return track_rows( catalog_doc( [ 'seed', 'Seed Act', 'Seed Track', 'seed-isrc' ] ) );
    };
    local *Tidal::Playlist::favorite_tracks = sub {
        return track_rows( catalog_doc( [ 'favorite', 'Favorite Act', 'Favorite Track', 'favorite-isrc' ] ) );
    };
    local *Tidal::Client::api = sub ( $method, $endpoint ) {
        my $collection = '/userCollectionArtists/me/relationships/items';
        if ($endpoint eq $collection) {
            return {
                data => [ { type => 'artists', id => 'Followed Act' } ],
                links => { next => "$collection?page%5Bcursor%5D=2" }
            };
        }
        if ($endpoint eq "$collection?page%5Bcursor%5D=2") {
            return { data => [ { type => 'artists', id => 'Another Follow' } ] };
        }
        like( $endpoint, qr{\A/tracks/seed/relationships/similarTracks\?} );
        return catalog_doc(
            [ 'fallback', 'Other Act',     'Fallback',       'fallback-isrc' ],
            [ 'favorite', 'Favorite Act',  'Favorite Track', 'favorite-isrc' ],
            [ 'followed', 'Followed Act',  'Followed Track', 'followed-isrc' ],
            [ 'new-song', 'Favorite Act',  'New Track',      'new-song-isrc' ],
            [ 'page-two', 'Another Follow', 'Another Track', 'page-two-isrc' ]
        );
    };

    my $args = {
        source => 'Cooked', country => 'GB', name => 'Familiar Artists',
        count => 3, 'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => [],
        'familiar-artists' => 1, output => "$ENV{XDG_STATE_HOME}/familiar.json"
    };
    is_deeply( [ map { $_->{id} } @{ discover($args)->{tracks} } ],
        [qw(favorite followed page-two)], 'preference beats the top-scoring nonpreferred artist' );
    my $new_tracks = discover({
        %$args, count => 4, 'allow-previous' => 1, 'exclude-favorites' => 1,
        output => "$ENV{XDG_STATE_HOME}/familiar-new-tracks.json"
    });
    is_deeply( [ map { $_->{id} } @{ $new_tracks->{tracks} } ],
        [qw(fallback followed new-song page-two)], 'favorites can be excluded and other artists fill empty slots' );
};

subtest 'track discovery uses exactly one seed and excludes its recording' => sub {
    local *Tidal::Catalog::api = sub ( $method, $endpoint ) {
        is( $method, 'GET' );
        like( $endpoint, qr{\A/tracks/123\?} );
        return catalog_doc( [ '123', 'Can', 'Song', 'same' ] );
    };
    my @recommendation_requests;
    local *Tidal::Client::api = sub ( $method, $endpoint ) {
        is( $method, 'GET' );
        push @recommendation_requests, $endpoint;
        return catalog_doc( [ '456', 'Can', 'Song (Remastered)', 'same' ],
            [ '789', 'Neu', 'Other', 'new' ] );
    };
    my $path   = "$ENV{XDG_STATE_HOME}/track-discover.json";
    my $result = discover(
        {
            track              => 'https://tidal.com/browse/track/123?u',
            country            => 'GB',
            name               => 'Track discovery',
            count              => 1,
            'seed-limit'       => 12,
            pages              => 2,
            'max-per-artist'   => 1,
            mood               => [],
            'exclude-playlist' => [],
            'allow-previous'   => 1,
            output             => $path
        }
    );
    is( scalar @recommendation_requests, 1 );
    like( $recommendation_requests[0], qr{\A/tracks/123/relationships/similarTracks\?} );
    ok( !$result->{created} );
    my $plan = load($path);
    is( $plan->{source_track}{id},         '123' );
    is( $plan->{entries}[0]{selected}{id}, '789' );
    is_deeply( $plan->{entries}[0]{seed_track_ids}, ['123'] );
    is( track_seed( '123', 'GB', 2 )->{id}, '123' );
    eval { track_seed( 'https://example.org/track/123', 'GB', 2 ) };
    like( $@, qr/Not a TIDAL track URL/ );

    local *Tidal::Catalog::search = sub ( $wanted, $country, $limit ) {
        is_deeply( $wanted, { artist => 'Can', title => 'Song - Part Two' } );
        is( $country, 'GB' );
        is( $limit,   2 );
        return ( { id => '123' }, [] );
    };
    is( track_seed( 'Can - Song - Part Two', 'GB', 2 )->{id}, '123' );
};

subtest 'track and artist use the track seed and filter candidates by credited artist ID' => sub {
    local *Tidal::Playlist::track_seed = sub ( $value, $country, $limit ) {
        is( $value, '123' );
        return ( track_rows( catalog_doc( [ '123', 'Seed Act', 'Seed Song', 'source' ] ) ) )[0];
    };
    local *Tidal::Playlist::artist_match = sub ( $name, $country ) {
        is( $name, 'Target Act' );
        return { id => 'Target Act', name => 'Target Act' };
    };
    local *Tidal::Client::api = sub ( $method, $endpoint ) {
        is( $method, 'GET' );
        like( $endpoint, qr{\A/tracks/123/relationships/similarTracks\?} );
        my $doc = catalog_doc(
            [ '1', 'Namesake',   'Unrelated', 'wrong' ],
            [ '2', 'Target Act', 'First',     'first' ],
            [ '3', 'Target Act', 'Second',    'second' ]
        );
        for my $item ( @{ $doc->{included} } ) {
            $item->{attributes}{name} = 'Target Act' if $item->{id} eq 'Namesake';
        }
        return $doc;
    };

    my $path   = "$ENV{XDG_STATE_HOME}/artist-track-discovery.json";
    my $result = discover(
        {
            track              => '123',
            artist             => 'Target Act',
            country            => 'GB',
            name               => 'Target',
            count              => 20,
            'seed-limit'       => 12,
            pages              => 2,
            mood               => [],
            'exclude-playlist' => [],
            'allow-previous'   => 1,
            output             => $path
        }
    );
    is_deeply( [ map { $_->{id} } @{ $result->{tracks} } ], [ '2', '3' ] );
    my $plan = load($path);
    is( $plan->{source_track}{id},  '123' );
    is( $plan->{output_artist}{id}, 'Target Act' );
};

subtest 'covers require a marked performance of the seed composition and an exact ISRC match' =>
    sub {
    my $song        = { id => 'work-id', title => 'Song' };
    my $performance = sub ( $work, @attributes ) {
        return { type => 'performance', work => $work, attributes => \@attributes };
    };
    my $seed_isrc  = 'USAAA0100001';
    my $cover_isrc = 'USAAA0100002';
    local *Tidal::Playlist::track_seed = sub ( $value, $country, $limit ) {
        is( $value, '123' );
        return ( track_rows( catalog_doc( [ '123', 'Original', 'Song', $seed_isrc ] ) ) )[0];
    };
    local *Tidal::Covers::musicbrainz = sub ( $path, %params ) {
        if ( $path eq "isrc/$seed_isrc" ) {
            return {
                recordings => [ { id => 'original', relations => [ $performance->($song) ] } ] };
        }
        is( $path,         'recording' );
        is( $params{work}, $song->{id} );
        my @rows =
            $params{offset} == 0
            ? (
            {
                id        => 'original',
                isrcs     => [ $seed_isrc, 'USAAA0100006' ],
                relations => [ $performance->($song) ]
            },
            {
                id        => 'unrelated',
                isrcs     => ['USAAA0100003'],
                relations => [ $performance->( { id => 'other' }, 'cover' ) ]
            }
            )
            : (
            {
                id        => 'cover',
                isrcs     => [ $cover_isrc, 'USAAA0100007' ],
                relations => [ $performance->( $song, 'cover' ) ]
            },
            {
                id        => 'karaoke',
                isrcs     => ['USAAA0100004'],
                relations => [ $performance->( $song, 'cover', 'karaoke' ) ]
            },
            { id => 'unmarked', isrcs => ['USAAA0100005'], relations => [ $performance->($song) ] }
            );

        return { recordings => \@rows, 'recording-count' => 5 };
    };
    local *Tidal::Client::api = sub ( $method, $endpoint ) {
        is( $method, 'GET' );
        is( $endpoint,
            '/tracks?countryCode=GB&filter%5Bisrc%5D=USAAA0100002%2CUSAAA0100007&include=artists' );
        return catalog_doc(
            [ '456', 'Cover Artist',     'Song',              $cover_isrc ],
            [ '500', 'Another Credit',   'Alternative Title', 'USAAA0100007' ],
            [ '789', 'Unrelated Artist', 'Song',              'USAAA0100003' ]
        );
    };
    my $path   = "$ENV{XDG_STATE_HOME}/covers.json";
    my $result = discover(
        {
            covers             => '123',
            country            => 'GB',
            name               => 'Covers',
            count              => 12,
            pages              => 2,
            'max-per-artist'   => 1,
            mood               => [],
            'exclude-playlist' => [],
            'allow-previous'   => 1,
            output             => $path
        }
    );
    is_deeply( [ map { $_->{id} } @{ $result->{tracks} } ], ['456'] );
    ok( !$result->{created} );
    my $plan = load($path);
    is_deeply( $plan->{musicbrainz_work}, $song );
    is( $plan->{entries}[0]{selected}{musicbrainz_recording_id}, 'cover' );
    };

subtest 'off-origin pagination does not send a request' => sub {
    local *Tidal::Client::api = sub { die "Unexpected request\n" };
    eval {
        Tidal::Client::pages( 'https://example.com/path', sub { fail('Unexpected document') } );
    };
    like( $@, qr/off-origin/ );
};

subtest 'OAuth refresh preserves existing state and replays the write key' => sub {
    my $path = Tidal::Client::state_dir() . '/tokens.json';
    save(
        $path,
        {
            access_token  => 'old',
            refresh_token => 'refresh',
            client_id     => 'client',
            scope         => 'playlists.write',
            expires_at    => time + 600
        }
    );
    my @calls;
    local *Tidal::Client::transport = sub ( $method, $url, $headers, $body ) {
        push @calls, [ $method, $url, $headers, $body ];
        return ( 401, '{}',                     undef ) if @calls == 1;
        return ( 200, '{"access_token":"new"}', undef ) if @calls == 2;
        return ( 204, '',                       undef );
    };
    is_deeply( Tidal::Client::api( 'DELETE', '/playlists/test', undef, key => 'same-key' ), {} );
    is( $calls[0][2]{'Idempotency-Key'}, $calls[2][2]{'Idempotency-Key'} );
    is( $calls[2][2]{Authorization},     'Bearer new' );
    is( load($path)->{refresh_token},    'refresh' );
    is( ( stat($path) )[2] & 0777,       0600 );
};

subtest 'delete sends its saved key and verifies absence' => sub {
    my $path = "$ENV{XDG_STATE_HOME}/delete.json";
    my $key  = uuid();
    save(
        $path,
        {
            kind        => 'delete',
            playlist_id => 'example',
            name        => 'Example',
            tracks      => [],
            write       => { create_key => $key }
        }
    );
    my @methods;
    local *Tidal::Playlist::api = sub ( $method, $endpoint, $payload = undef, %options ) {
        push @methods, $method;
        die "TIDAL HTTP 404: Missing\n" if $method eq 'GET';
        is( load($path)->{write}{create_key}, $options{key}, 'key was saved before deletion' );
        return {};
    };
    is( delete_playlist( { resume => $path, yes => 1 } )->{deleted}, 'example' );
    is_deeply( \@methods, [ 'DELETE', 'GET' ] );
    ok( load($path)->{write}{complete} );
};

subtest 'deletion backups are preserved but do not add to recommendation history' => sub {
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    my $key  = uuid();
    my $path = "$ENV{XDG_STATE_HOME}/delete.json";
    save($path, {
        kind => 'delete', playlist_id => 'manual', name => 'Manual',
        tracks => [ { id => 'removed' } ], write => { create_key => $key }
    });
    save( state_dir() . '/records/create.json', { kind => 'create', tracks => [{ id => 'history' }] } );
    local *Tidal::Playlist::api = sub ( $method, $endpoint, $payload = undef, %options ) {
        die "TIDAL HTTP 404: Missing\n" if $method eq 'GET';
        return {};
    };
    my $result = delete_playlist({ resume => $path, yes => 1 });
    is( load($result->{backup})->{tracks}[0]{id}, 'removed' );
    is( load(state_dir() . "/records/$key.json")->{kind}, 'delete' );
    local *Tidal::Playlist::track_seed = sub { return { id => 'seed' } };
    local *Tidal::Playlist::pages = sub ( $path, $visit, @rest ) {
        $visit->(catalog_doc( [ 'history', 'Heard', 'Song', '' ], [ 'removed', 'Fresh', 'Song', '' ] ));
    };
    my $discovery = discover({
        track => 'seed', country => 'GB', name => 'History', count => 1,
        'seed-limit' => 1, pages => 1, mood => [], 'exclude-playlist' => []
    });
    is( $discovery->{tracks}[0]{id}, 'removed', 'the created track stays excluded and the deleted track can be picked' );
};

subtest 'audio measurements preserve silence and detect rhythmic attacks' => sub {
    my @samples = (0) x ( 22_050 * 5 );
    my $silent  = Tidal::Audio::measurements( \@samples );
    is( $silent->{bpm}, undef );
    is_deeply( $silent->{moods}, [] );
    for ( my $beat = 0 ; $beat < @samples ; $beat += 11_025 ) {
        $samples[ $beat + $_ ] = sin( $_ * .2 ) * exp( -$_ / 100 ) for 0 .. 299;
    }
    my $rhythm = Tidal::Audio::measurements( \@samples );
    ok(
        defined( $rhythm->{bpm} )
            && ( abs( $rhythm->{bpm} - 60 ) < 3 || abs( $rhythm->{bpm} - 120 ) < 3 ),
        'recognizes 120 bpm or half tempo'
    ) or diag explain $rhythm;
};

done_testing;
