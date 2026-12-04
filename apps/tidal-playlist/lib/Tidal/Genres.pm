package Tidal::Genres;
use v5.36;
use Exporter 'import';
use Tidal::Catalog qw(search track_details);
use Tidal::Client  qw(http_status progress);

our @EXPORT_OK = qw(genre_names genre_seeds);

my %presets = (
    'hip-hop' => [
        [ 'A Tribe Called Quest', 'Electric Relaxation',       '2860933' ],
        [ 'Nas',                  'N.Y. State of Mind',        '28104734' ],
        [ 'Dr. Dre',              qq{Nuthin' But A "G" Thang}, '274168241' ],
        [ 'The Pharcyde',         "Runnin'",                   '33887835' ],
        [ 'Gang Starr',           'Mass Appeal',               '158502' ],
        [ 'Eminem',               'The Real Slim Shady',       '586946' ],
        [ 'Snoop Dogg',           'Gin and Juice',             '280733977' ],
        [ 'Little Simz',          'Introvert',                 '252603950' ],
    ],
    'post-punk' => [
        [ 'Joy Division',              'Transmission' ],
        [ 'Gang of Four',              'Damaged Goods' ],
        [ 'Siouxsie and the Banshees', 'Hong Kong Garden' ],
        [ 'Wire',                      'Outdoor Miner' ],
        [ 'Public Image Ltd.',         'Public Image' ],
        [ 'The Slits',                 'Typical Girls' ],
        [ 'Magazine',                  'Shot by Both Sides' ],
        [ 'The Fall',                  'Totally Wired' ],
    ],
    'trip-hop' => [
        [ 'Portishead',     'Sour Times' ],
        [ 'Massive Attack', 'Safe from Harm' ],
        [ 'Tricky',         'Hell Is Round the Corner' ],
        [ 'DJ Shadow',      'Midnight in a Perfect World' ],
        [ 'Sneaker Pimps',  '6 Underground' ],
    ],
    'krautrock' => [
        [ 'Can',      'Vitamin C' ],
        [ 'Neu!',     'Hallogallo' ],
        [ 'Faust',    "It's a Rainy Day, Sunshine Girl" ],
        [ 'Harmonia', 'Watussi' ],
        [ 'Cluster',  'Hollywood' ],
    ],
);

sub genre_names() { sort keys %presets }

sub resolve_seed( $seed, $country, $limit ) {
    my ( $artist, $title, $id ) = @$seed;
    if ( defined $id ) {
        my ($track) = eval { track_details( $id, $country ) };
        my $error = $@;
        if ($error) {
            my $status = http_status($error);
            die $error unless $status == 404 || $status == 410;
        }
        return $track if $track && $track->{available};
    }

    my ($track) =
      search( { artist => $artist, title => $title }, $country, $limit );
    return $track;
}

sub genre_seeds( $value, $country, $limit ) {
    my $name = fc($value) =~ s/^[\s-]+|[\s-]+$//gr;
    $name =~ s/[\s-]+/-/g;
    my $preset = $presets{$name}
      // die "Unknown genre '$value'. Supported genres: "
      . join( ', ', genre_names() ) . ".\n";

    my ( @tracks, @missing );
    for my $seed (@$preset) {
        my ( $artist, $title ) = @$seed;
        my $track = resolve_seed( $seed, $country, $limit );
        if ($track) {
            push @tracks, $track;
        }
        else {
            push @missing, { artist => $artist, title => $title };
            progress("Skipping unresolved genre seed: $artist - $title");
        }
    }
    die
"No curated seeds for '$name' could be resolved in the $country catalog.\n"
      unless @tracks;

    return (
        {
            name   => $name,
            tracks => [
                map {
                    {
                        id     => $_->{id},
                        artist => $_->{artist},
                        title  => $_->{title}
                    }
                } @tracks
            ],
            unresolved => \@missing,
        },
        \@tracks
    );
}

1;
