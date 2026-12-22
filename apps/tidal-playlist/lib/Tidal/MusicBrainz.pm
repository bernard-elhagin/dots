package Tidal::MusicBrainz;
use v5.36;
use Exporter 'import';
use Time::HiRes   qw(clock_gettime sleep CLOCK_MONOTONIC);
use Tidal::Client qw(json query);

our @EXPORT_OK = qw(musicbrainz recording_genres);

my $next_request = 0;

sub musicbrainz( $path, %params ) { request( $path, \%params, 3, 30 ) }

sub request( $path, $params, $attempts, $timeout ) {
    my $url     = "https://musicbrainz.org/ws/2/$path?" . query( fmt => 'json', %$params );
    my $headers = {
        'User-Agent' => 'tidal-playlist/1.0 (personal playlist generator)',
        Accept       => 'application/json'
    };
    my ( $status, $body );
    for my $attempt ( 1 .. $attempts ) {
        my $delay = $next_request - clock_gettime(CLOCK_MONOTONIC);
        sleep($delay) if $delay > 0;
        $next_request = clock_gettime(CLOCK_MONOTONIC) + 1.1;
        ( $status, $body ) = Tidal::Client::transport( 'GET', $url, $headers, undef, $timeout );
        last if $attempt == $attempts || ( $status // 0 ) !~ /\A(?:429|503)\z/;
        $next_request = clock_gettime(CLOCK_MONOTONIC) + 2**$attempt;
    }

    return {} if ( $status // 0 ) == 404 && $path =~ m{\Aisrc/};
    die "MusicBrainz lookup failed" . ( $status ? " (HTTP $status)" : '' ) . ". Try again later.\n"
        unless ( $status // 0 ) == 200;

    return json()->decode($body);
}

sub recording_genres($isrc) {
    return [] unless ( $isrc // '' ) =~ /\A[A-Z]{2}[A-Z0-9]{3}[0-9]{7}\z/i;

    # Interactive lookups have a short deadline and do not retry.
    my $lookup = request( 'isrc/' . uc($isrc), {}, 1, 3 );
    my @recordings = @{ $lookup->{recordings} // [] };
    return [] unless @recordings == 1;
    my $id = $recordings[0]{id} // '';
    return [] unless $id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i;
    my $recording = request( "recording/$id", { inc => 'genres' }, 1, 3 );
    my @genres = sort { ( $b->{count} // 0 ) <=> ( $a->{count} // 0 ) }
        grep { ( $_->{count} // 0 ) > 0 && length( $_->{name} // '' ) } @{ $recording->{genres} // [] };

    return [ map { $_->{name} } @genres ];
}

1;
