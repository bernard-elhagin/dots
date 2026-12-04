package Tidal::ArtistCountries;
use v5.36;
use Exporter 'import';
use Unicode::Normalize qw(NFC);
use Tidal::Client      qw(load progress save state_dir);
use Tidal::MusicBrainz qw(musicbrainz);

our @EXPORT_OK = qw(exclude_polish_artists polish_artist_filter);

sub exclude_polish_artists( $setting = undef ) {
    my $path   = state_dir() . '/artist-country-policy.json';
    my $policy = -f $path ? load($path) : {};
    if ( defined $setting ) {
        $policy->{exclude_polish_artists} = $setting ? 1 : 0;
        save( $path, $policy );
    }
    return $policy->{exclude_polish_artists} // 0;
}

sub artist_name($name) { fc( NFC( ( $name // '' ) =~ s/^\s+|\s+$//gr ) ) }

sub polish_artist_filter() {
    return unless exclude_polish_artists();
    my $path  = state_dir() . '/artist-country-cache.json';
    my $cache = -f $path ? load($path) : {};
    my ( %recordings, %countries, $unavailable );
    my $lookup = sub ( $resource, %params ) {
        return {} if $unavailable;
        my $doc = eval { musicbrainz( $resource, %params ) };
        if ($@) {
            $unavailable = 1;
            progress(
'MusicBrainz lookup unavailable. Artists with unverified origin remain eligible.'
            );
        }
        return $doc // {};
    };

    return sub ($row) {
        my $names   = $row->{artists}    // [];
        my $ids     = $row->{artist_ids} // [];
        my $aligned = $row->{artist_credits_complete} && @$names == @$ids;
        my $isrc    = uc( $row->{isrc} // '' );
        for my $i ( 0 .. $#$names ) {
            my $id = $aligned ? $ids->[$i] : undef;
            if ( defined $id && exists $cache->{$id} ) {
                return 1 if $cache->{$id} eq 'PL';
                next;
            }
            next unless $isrc =~ /\A[A-Z]{2}[A-Z0-9]{3}[0-9]{7}\z/;
            my $name = artist_name( $names->[$i] );
            next unless length $name;

            my $doc = $recordings{$isrc} //=
              $lookup->( "isrc/$isrc", inc => 'artist-credits' );
            my %matches;
            for my $recording ( @{ $doc->{recordings} // [] } ) {
                for my $credit ( @{ $recording->{'artist-credit'} // [] } ) {
                    my $artist = $credit->{artist} // {};
                    my $mbid   = $artist->{id}     // '';
                    next
                      unless $mbid =~
                      /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i;
                    next
                      unless $name eq artist_name( $credit->{name} )
                      || $name eq artist_name( $artist->{name} );
                    my $country = $artist->{country} // '';
                    $matches{$mbid} //= {};
                    $matches{$mbid}{$country} = 1 if $country =~ /\A[A-Z]{2}\z/;
                }
            }
            next unless keys(%matches) == 1;
            my ($mbid) = keys %matches;
            my @embedded = keys %{ $matches{$mbid} };
            next if @embedded > 1;
            my $country = $embedded[0] //
              ( $countries{$mbid} //= $lookup->("artist/$mbid")->{country} // '' );
            next unless $country =~ /\A[A-Z]{2}\z/;
            if ( defined $id ) {
                $cache->{$id} = $country;
                save( $path, $cache );
            }
            return 1 if $country eq 'PL';
        }
        return 0;
    };
}

1;
