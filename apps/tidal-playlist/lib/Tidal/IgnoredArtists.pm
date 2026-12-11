package Tidal::IgnoredArtists;
use v5.36;
use Exporter 'import';
use Tidal::Client  qw(load save);
use Tidal::Catalog qw(normalize);

our @EXPORT_OK = qw(ignore_policy ignored_track);

sub ignore_policy( $path, $exclude_polish, @additions ) {
    my $policy = -e $path ? load($path) : {};
    die "Ignore policy must be a JSON object in $path.\n" unless ref($policy) eq 'HASH';

    my $saved = $policy->{artists} // [];
    die "Ignored artists must be a JSON array of artist names in $path.\n"
        unless ref($saved) eq 'ARRAY';

    my $countries = $policy->{artist_countries} // [];
    die "Ignored artist countries must be a JSON array of two-letter country codes in $path.\n"
        unless ref($countries) eq 'ARRAY'
        && !grep { !defined($_) || ref($_) || !/\A[A-Za-z]{2}\z/ } @$countries;

    my %countries = map { uc($_) => 1 } @$countries;
    if ( defined $exclude_polish ) {
        if ($exclude_polish) {
            $countries{PL} = 1;
        } else {
            delete $countries{PL};
        }
    }

    my %names;
    for my $name ( @$saved, @additions ) {
        die "Use a nonempty artist name with --ignore.\n"
            unless defined($name) && !ref($name) && length( normalize($name) );

        my $trimmed = $name =~ s/^\s+|\s+$//gr;
        $names{ normalize($trimmed) } //= $trimmed;
    }

    if ( @additions || defined $exclude_polish ) {
        $policy->{artists}          = [ map { $names{$_} } sort keys %names ];
        $policy->{artist_countries} = [ sort keys %countries ];
        save( $path, $policy );
    }

    return ( \%names, \%countries );
}

sub ignored_track( $track, $names ) {
    return 0 unless keys %$names;
    return scalar grep { exists $names->{ normalize($_) } } ( $track->{artist}, @{ $track->{artists} // [] } );
}

1;
