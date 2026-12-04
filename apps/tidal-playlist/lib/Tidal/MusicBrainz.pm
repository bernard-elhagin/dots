package Tidal::MusicBrainz;
use v5.36;
use Exporter 'import';
use Time::HiRes   qw(clock_gettime sleep CLOCK_MONOTONIC);
use Tidal::Client qw(json query);

our @EXPORT_OK = qw(musicbrainz);

my $next_request = 0;

sub musicbrainz( $path, %params ) {
    my $url =
      "https://musicbrainz.org/ws/2/$path?" . query( fmt => 'json', %params );
    my $headers = {
        'User-Agent' => 'tidal-playlist/1.0 (personal playlist generator)',
        Accept       => 'application/json'
    };
    my ( $status, $body );
    for my $attempt ( 1 .. 3 ) {
        my $delay = $next_request - clock_gettime(CLOCK_MONOTONIC);
        sleep($delay) if $delay > 0;
        $next_request = clock_gettime(CLOCK_MONOTONIC) + 1.1;
        ( $status, $body ) =
          Tidal::Client::transport( 'GET', $url, $headers, undef );
        last if $attempt == 3 || ( $status // 0 ) !~ /\A(?:429|503)\z/;
        $next_request = clock_gettime(CLOCK_MONOTONIC) + 2**$attempt;
    }
    return {} if ( $status // 0 ) == 404 && $path =~ m{\Aisrc/};
    die "MusicBrainz lookup failed"
      . ( $status ? " (HTTP $status)" : '' )
      . ". Try again later.\n"
      unless ( $status // 0 ) == 200;

    return json()->decode($body);
}

1;
