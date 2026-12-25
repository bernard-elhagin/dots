#!/usr/bin/env perl
use v5.36;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Encode        qw(decode encode FB_CROAK);
use Getopt::Long  qw(GetOptionsFromArray);
use POSIX         qw(isfinite);
use Tidal::Client qw(json state_dir lock_state login legacy_digest save progress);
use Tidal::Catalog
    qw(owned_playlists favorite_tracks playlist_id playlist_tracks track_details effective_features track_seed);
use Tidal::IgnoredArtists qw(ignore_policy);
use Tidal::ArtistCountries qw(artist_country_filter);
use Tidal::Genres         qw(genre_names);
use Tidal::MusicBrainz    qw(recording_genres);
use Tidal::Playlist       qw(resolve discover create sync_favorites append remove_current remove_from_source delete_playlist import_plan);

my %commands = (
    login   => [ 'Authorize through a local callback', [], 'client-id=s' ],
    resolve => [
        'Match artist/title suggestions and save a plan',
        ['input'], 'output=s', 'pages=i', 'ignore=s@', 'exclude-owned-playlists'
    ],
    create    => [ 'Create an unlisted playlist from a plan', ['plan'], 'yes', 'open', 'ignore=s@', 'exclude-owned-playlists' ],
    ignore    => [ 'List or save artist exclusions for generated playlists', [], 'ignore=s@', 'exclude-polish-artists!' ],
    playlists => [ 'List your owned playlists',                              [] ],
    'sync-favorites' => [ 'Mirror favorite tracks into a dedicated unlisted playlist', [], 'yes' ],
    favorites => [ 'Read your favorite tracks',                              [] ],
    features  => [ 'Read BPM, key and mood data', ['target'], 'playlist' ],
    'features-current' => [ 'Read metadata for the current TIDAL track', [], 'notify' ],
    'analyze-audio' => [
        'Estimate tempo, key and mood from a local audio file',
        ['file'], 'seconds=f', 'track-id=s', 'output=s'
    ],
    tracks => [ 'Read all tracks in a playlist', ['playlist'] ],
    append => [
        'Append a playlist without duplicate recordings', [ 'source?', 'destination?' ],
        'resume=s', 'yes', 'top-tracks=s'
    ],
    'remove-current' => [ 'Remove the playing track from its source or a specified playlist', ['destination?'], 'yes', 'notify' ],
    'append-current' => [ 'Append the track playing in TIDAL Hi-Fi', ['destination'], 'yes', 'notify' ],
    delete   => [ 'Delete a playlist and save a local backup', ['playlist?'], 'resume=s', 'yes' ],
    discover => [
        'Generate a local discovery plan', ['source?'],
        'from-favorites',                  'artist=s', 'top-tracks',
        'album=s@',                        'genre=s@',
        'track=s@',                        'covers=s@',
        'exclude-favorites',               'unfamiliar-artists', 'familiar-artists',
        'bpm-min=f',
        'bpm-max=f',                       'key=s',
        'scale=s',                         'mood=s@',
        'name=s',                          'count=i',
        'seed-limit=i',                    'pages=i',
        'max-per-artist=i',                'exclude-playlist=s@', 'exclude-owned-playlists',
        'allow-previous',                  'output=s',
        'ignore=s@'
    ],
    'import-plan' => [ 'Preserve a legacy plan and recommendation history', ['plan'] ],
);

my %without_country = map { $_ => 1 } qw(login create ignore favorites analyze-audio import-plan);

sub usage( $command = undef ) {
    if ( !defined $command ) {
        say "Usage: tidal-playlist [--json] COMMAND [OPTIONS]\n";
        printf "  %-15s %s\n", $_, $commands{$_}[0] for sort keys %commands;
        say '  --merge SOURCE DESTINATION   Merge missing recordings into DESTINATION (alias for append)';
        return;
    }

    my ( $description, $positionals, @options ) = @{ $commands{$command} };
    my @names = map { /\?\z/ ? '[' . substr( $_, 0, -1 ) . ']' : uc($_) } @$positionals;

    say join ' ', 'Usage: tidal-playlist [--json]', $command, @names, '[OPTIONS]';
    say $description;
    say 'Alias: tidal-playlist [--json] --merge SOURCE DESTINATION [--yes]'
        if $command eq 'append';
    say 'Top tracks: tidal-playlist [--json] append --top-tracks ARTIST DESTINATION [--yes]'
        if $command eq 'append';

    push @options, 'country=s' unless $without_country{$command};

    for my $option (@options) {
        my ( $flag, $value ) = split /=/, $option;
        if ( $flag =~ s/!\z// ) {
            say "  --$flag / --no-$flag";
            next;
        }
        say "  --$flag" . ( defined $value ? ' VALUE' : '' );
    }

    if ( $command eq 'discover' ) {
        say
            'Choose one seed source: SOURCE, --artist ARTIST, --album ALBUM, --genre GENRE, --track TRACK, --covers TRACK, or --from-favorites.';
        say 'ARTIST is an exact artist name, TIDAL artist ID, or TIDAL artist URL.';
        say 'ALBUM is an exact title, "Artist - Album title", TIDAL album ID, or TIDAL album URL.';
        say 'GENRE uses curated seed tracks. Supported genres: ' . join( ', ', genre_names() ) . '.';
        say 'TRACK is a TIDAL track ID, track URL, or "Artist - Track title".';
        say
            'Combine --track TRACK with --artist ARTIST to return only recommendations credited to that artist.';
        say '--covers finds covers of the seed composition, up to --count tracks.';
        say '--artist ARTIST --top-tracks plans up to five songs ranked by TIDAL popularity.';
        say '--unfamiliar-artists skips favorites and artists credited on seed or favorite tracks.';
        say '--familiar-artists favors followed artists and artists credited on favorite tracks.';
    }

    say '--open sends the finished playlist to a running TIDAL Hi-Fi Flatpak.' if $command eq 'create';
    say 'Omit DESTINATION to use the playing source reported by the TIDAL Hi-Fi local API.'
        if $command eq 'remove-current';
    say 'Repeat --ignore ARTIST to save multiple artists.' if grep { $_ eq 'ignore=s@' } @options;
}

sub options( $command, @argv ) {
    my ( undef, $positionals, @flags ) = @{ $commands{$command} };
    my %args;

    $args{pages}   = 3   if $command eq 'resolve';
    $args{seconds} = 120 if $command eq 'analyze-audio';

    push @flags, 'country=s' unless $without_country{$command};

    Getopt::Long::Configure(qw(no_auto_abbrev no_ignore_case permute));

    die "Invalid options. Run tidal-playlist $command --help.\n"
        unless GetOptionsFromArray( \@argv, \%args, @flags, 'help|h' );

    return { help => 1 } if $args{help};

    for my $positional (@$positionals) {
        my $name = $positional =~ s/\?\z//r;

        die "Missing $name. Run tidal-playlist $command --help.\n"
            unless @argv || $positional ne $name;

        $args{$name} = shift @argv if @argv;
    }

    die "Unexpected positional arguments. Run tidal-playlist $command --help.\n" if @argv;

    my $country_explicit = exists $args{country};
    $args{country} = uc( $args{country} // 'GB' );
    $args{country} = 'GB' if $args{country} eq 'UK';

    die "Use a two-letter country code, e.g. GB.\n" unless $args{country} =~ /\A[A-Z]{2}\z/;

    if ( $command eq 'append' && exists $args{'top-tracks'} ) {
        die "Use append --top-tracks ARTIST DESTINATION [--yes].\n"
            if $args{'top-tracks'} !~ /\S/ || !defined $args{source} || defined $args{destination} || defined $args{resume};
        $args{destination} = delete $args{source};
        $args{artist} = $args{'top-tracks'};
        $args{'top-tracks'} = 1;
        $args{country_explicit} = $country_explicit;
    }

    if ( $command eq 'discover' && $args{'top-tracks'} ) {
        die "--top-tracks requires --artist.\n" unless defined $args{artist};
        my %supported = map { $_ => 1 } qw(artist top-tracks country name output ignore exclude-playlist exclude-owned-playlists);
        my @unsupported = sort grep { !$supported{$_} } keys %args;
        die "--top-tracks cannot be combined with: @unsupported.\n" if @unsupported;
        $args{country_explicit} = $country_explicit;
        return \%args;
    }

    if ( $command eq 'discover' ) {
        %args = (
            'count'            => 20,
            'pages'            => 2,
            'seed-limit'       => 12,
            'mood'             => [],
            'exclude-playlist' => [],
            %args
        );
    }

    for my $flag (qw(pages count seed-limit max-per-artist bpm-min bpm-max seconds)) {
        next unless defined $args{$flag};
        die "--$flag must be a finite positive number.\n"
            unless isfinite( $args{$flag} ) && $args{$flag} > 0;
    }

    if ( $command eq 'discover' ) {
        for my $flag (qw(track covers album genre)) {
            next unless defined $args{$flag};

            die "Supply --$flag only once.\n" if @{ $args{$flag} } != 1;

            $args{$flag} = $args{$flag}[0];
        }

        my $sources = grep { defined $args{$_} } qw(source artist album genre track covers);

        $sources-- if defined( $args{track} ) && defined( $args{artist} );
        $sources++ if $args{'from-favorites'};

        die
            "discover requires one of a source playlist, --artist, --album, --genre, --track, --covers, or --from-favorites.\n"
            if $sources != 1;

        die "Playlist name is required. Use --name.\n" unless defined $args{name};

        die "--bpm-min must not exceed --bpm-max.\n"
            if defined( $args{'bpm-min'} )
            && defined( $args{'bpm-max'} )
            && $args{'bpm-min'} > $args{'bpm-max'};

        die "Invalid --key.\n"
            if defined( $args{key} )
            && $args{key} !~ /\A(?:C|CSharp|D|Eb|E|F|FSharp|G|Ab|A|Bb|B)\z/;

        $args{scale} = uc $args{scale} if defined $args{scale};

        die "Invalid --scale.\n"
            if defined( $args{scale} )
            && $args{scale} !~
            /\A(?:MAJOR|MINOR|AEOLIAN|BLUES|DORIAN|LOCRIAN|LYDIAN|MIXOLYDIAN|PENTATONIC_MAJOR|PENTATONIC_MINOR|HARMONIC_MINOR|MELODIC_MINOR)\z/;
    }

    return \%args;
}

sub current_track($country) {
    open my $player, '-|', 'playerctl', '--player=com.mastermindzh.tidal-hifi,tidal-hifi', 'metadata', '--format', "{{status}}\t{{xesam:url}}"
        or die "Cannot run playerctl: $!\n";
    my $metadata = readline($player) // '';
    close($player) or die "TIDAL Hi-Fi is not available.\n";
    chomp $metadata;
    my ( $status, $url ) = split /\t/, $metadata, 2;
    die "No track is playing in TIDAL Hi-Fi.\n" unless ( $status // '' ) eq 'Playing';
    die "TIDAL Hi-Fi did not supply a track URL.\n" unless ( $url // '' ) =~ m{\Ahttps?://}i;

    return track_seed( $url, $country, 1 );
}

sub current_playback() {
    open my $curl, '-|', 'curl', '-q', '--silent', '--show-error', '--fail',
        '--max-time', '3', '--noproxy', '*', 'http://127.0.0.1:47836/current'
        or die "Cannot query the TIDAL Hi-Fi local API: $!\n";
    local $/;
    my $body = readline($curl) // '';
    close($curl) or die "TIDAL Hi-Fi local playback API is unavailable.\n";

    return eval { json()->decode($body) } // die "Invalid TIDAL Hi-Fi playback information.\n";
}

sub notify( $title, @lines ) {
    my $detail = join "\n", map { s/\R.*//sr } grep { length } @lines;
    $detail =~ s/&/&amp;/g;
    $detail =~ s/</&lt;/g;
    $detail =~ s/>/&gt;/g;
    system 'notify-send', '--app-name=TIDAL', '--', encode( 'UTF-8', $title ), encode( 'UTF-8', $detail );
}

sub current_features($country) {
    my $playback = current_playback();
    die "No current track in TIDAL Hi-Fi.\n"
        unless ref($playback) eq 'HASH' && ( $playback->{status} // '' ) =~ /\A(?:playing|paused)\z/;
    my $url = $playback->{url} // '';
    die "TIDAL Hi-Fi did not supply a track URL.\n" unless !ref($url) && $url =~ m{\Ahttps?://}i;
    my $track  = track_seed( $url, $country, 1 );
    my $genres = eval { recording_genres( $track->{isrc} ) };

    return {
        track    => $track,
        title    => $playback->{title}   || $track->{title},
        artist   => $playback->{artists} || $track->{artist},
        album    => $playback->{album},
        duration => $playback->{duration},
        quality  => $playback->{audioQuality}{badgeText} // $playback->{audioQuality}{quality},
        genres   => $genres,
        genre_source => 'MusicBrainz',
    };
}

sub notify_features($result) {
    my $features = $result->{track}{audio_features};
    my $bpm   = defined $features->{bpm} ? sprintf( '%g', $features->{bpm} ) : 'Unknown';
    my $key   = join ' ', grep { defined && length } $features->{key}, $features->{scale};
    $key =~ s/Sharp/#/g;
    my $mood  = join ', ', @{ $features->{moods} // [] };
    my @genres = @{ $result->{genres} // [] };
    splice @genres, 2 if @genres > 2;
    my $genre = defined $result->{genres} ? join( ', ', @genres ) : 'Unavailable';

    notify(
        'TIDAL track metadata', "$result->{title} — $result->{artist}",
        'Album: ' . ( $result->{album} || 'Unknown' ),
        "BPM: $bpm | Key: " . ( $key || 'Unknown' ),
        'Mood: ' . ( $mood || 'Unknown' ),
        'Genre (MusicBrainz): ' . ( $genre || 'Unknown' ),
        join( ' | ', grep { defined && length } $result->{duration}, $result->{quality} ),
    );
}

sub open_playlist($url) {
    my $app = 'com.mastermindzh.tidal-hifi';
    my ($path) = $url =~ m{\Ahttps://tidal\.com/(playlist/[a-zA-Z0-9-]+)\z};
    return 'TIDAL returned an invalid playlist link.' unless defined $path;

    open my $apps, '-|', 'flatpak', 'ps', '--columns=application'
        or return "Cannot check for TIDAL Hi-Fi: $!";
    my $running = grep { chomp; $_ eq $app } <$apps>;
    close($apps) or return 'Could not list running Flatpak apps.';
    return 'TIDAL Hi-Fi is not running as a Flatpak.' unless $running;

    # The Flatpak launcher prints diagnostics to stdout. Keep the JSON result clean.
    open my $launcher, '-|', 'flatpak', 'run', $app, "tidal://$path"
        or return "Cannot open the playlist in TIDAL Hi-Fi: $!";
    while (<$launcher>) { }
    return 'TIDAL Hi-Fi could not open the playlist.' unless close $launcher;

    return;
}

sub command( $name, $args ) {
    if ( $name =~ /\A(?:discover|resolve|create|sync-favorites|ignore)\z/ || ( $name eq 'append' && $args->{'top-tracks'} ) ) {
        my ( $artists, $countries ) =
            ignore_policy( "$RealBin/ignore.json", $args->{'exclude-polish-artists'}, @{ $args->{ignore} // [] } );
        $args->{ignored_artists} = $artists;
        if ( $name eq 'ignore' ) {
            return {
                ignored_artists =>
                    [ map { $args->{ignored_artists}{$_} } sort keys %{ $args->{ignored_artists} } ],
                ignored_artist_countries => [ sort keys %$countries ],
                exclude_polish_artists   => $countries->{PL} // 0,
            };
        }
        $args->{country_filter} = artist_country_filter($countries);
    }

    return login( $args->{'client-id'} // 'OJ1xYPEKAPDjLC7r' ) if $name eq 'login';
    return sync_favorites($args)                               if $name eq 'sync-favorites';
    return resolve($args)                                      if $name eq 'resolve';
    return create($args)                                       if $name eq 'create';
    return append($args)                                       if $name eq 'append';
    return delete_playlist($args)                              if $name eq 'delete';
    return discover($args)                                     if $name eq 'discover';
    return import_plan($args)                                  if $name eq 'import-plan';
    return [ owned_playlists( $args->{country} ) ]             if $name eq 'playlists';
    return { tracks => [ favorite_tracks() ] }                 if $name eq 'favorites';
    return current_features( $args->{country} )                if $name eq 'features-current';

    if ( $name eq 'append-current' || $name eq 'remove-current' ) {
        return remove_from_source( $args, current_playback() )
            if $name eq 'remove-current' && !defined $args->{destination};
        $args->{current_track} = current_track( $args->{country} );
        return remove_current($args) if $name eq 'remove-current';
        return append( { %$args, track => $args->{current_track} } );
    }

    if ( $name eq 'tracks' ) {
        my $id = playlist_id( $args->{playlist}, $args->{country} );
        return { id => $id, tracks => [ playlist_tracks( $id, $args->{country} ) ] };
    }

    if ( $name eq 'features' ) {
        my @rows =
            $args->{playlist}
            ? playlist_tracks( playlist_id( $args->{target}, $args->{country} ), $args->{country} )
            : track_details( $args->{target}, $args->{country} );

        return {
            tracks => [
                map {
                    { %$_, effective_features => effective_features($_) }
                } @rows
            ]
        };
    }

    require Tidal::Audio;
    my $result = Tidal::Audio::analyze_file( $args->{file}, $args->{seconds} );

    if ( $args->{'track-id'} ) {
        $result->{track_id}    = $args->{'track-id'};
        $result->{association} = 'user-supplied; recording identity not independently verified';
        save( state_dir() . '/audio/' . legacy_digest( $args->{'track-id'} ) . '.json', $result );
    }

    save( $args->{output}, $result ) if defined $args->{output};

    return $result;
}

sub main(@argv) {
    my $machine = @argv && $argv[0] eq '--json';

    shift @argv if $machine;

    my $name = shift @argv;

    $name = 'append' if defined($name) && $name eq '--merge';

    if ( defined($name) && $name =~ /\A--ignore(?:=|\z)/ ) {
        unshift @argv, $name;
        $name = 'ignore';
    }

    if ( !defined($name) || $name eq '--help' || $name eq '-h' ) {
        usage();

        return defined($name) ? 0 : 2;
    }

    unless ( exists $commands{$name} ) {
        progress("Unknown command '$name'. Run tidal-playlist --help.");

        return 2;
    }

    my $args = eval { options( $name, @argv ) };

    if ($@) {
        progress( $@ =~ s/\s+\z//r );

        return 2;
    }

    if ( $args->{help} ) {
        usage($name);

        return 0;
    }

    local $SIG{INT} =
        sub { progress('Cancelled. Saved plans and operation records are retained.'); exit 130 };

    my $result = eval {
        my $lock = lock_state();
        command( $name, $args );
    };
    my $error = $@;
    my $track = $args->{current_track} // {};
    my $track_label = join ' — ', grep { defined && length } @{$track}{qw(title artist)};

    if ($error) {
        $error =~ s/\s+\z//;
        my $action = $name eq 'remove-current' ? 'remove' : 'add';
        notify( "Could not $action TIDAL track", $track_label, $error ) if $args->{notify} && $args->{yes};
        notify( 'Could not read TIDAL metadata', $error ) if $name eq 'features-current' && $args->{notify};

        if ($machine) {
            binmode STDERR, ':raw';
            say STDERR json()->encode( { error => $error } );
        } else {
            progress("Error: $error");
        }

        return 1;
    }

    if ( $args->{notify} && $args->{yes} ) {
        my $destination = $args->{destination};
        my $title = $result->{appended} ? "Added to $destination" : "Already in $destination";
        if ( $name eq 'remove-current' ) {
            $title = $result->{removed} ? "Removed from $destination" : "Already absent from $destination";
        }
        notify( $title, $track_label );
    }

    notify_features($result) if $name eq 'features-current' && $args->{notify};

    if ( $args->{open} ) {
        my $open_error = open_playlist( $result->{playlist} );
        progress("Playlist saved. $open_error") if defined $open_error;
    }

    say json()->pretty( !$machine )->encode($result) =~ s/\n\z//r;

    return 0;
}

binmode STDOUT, ':raw';
binmode STDERR, ':encoding(UTF-8)';

exit main( map { decode( 'UTF-8', $_, FB_CROAK ) } @ARGV );
