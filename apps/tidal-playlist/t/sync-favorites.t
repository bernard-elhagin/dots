use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib";
use Tidal::Playlist qw(sync_favorites);

local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
no warnings 'redefine';
my @favorites = map { { id => "$_", available => 1, isrc => 'GBABC0100001', artists => ['Artist'], artist_credits_complete => 1 } } 1 .. 52;
push @favorites, $favorites[0], { id => '53', available => 0 };
my ( @owned, @items, @writes );
my $args = { country => 'GB', country_filter => sub ($row) { $row->{id} eq '52' } };
local *Tidal::Playlist::owned_playlists = sub { @owned };
local *Tidal::Playlist::favorite_tracks = sub { @favorites };
local *Tidal::Playlist::pages = sub ( $path, $visit ) {
    like( $path, qr{^/playlists/managed/relationships/items\?}, 'reads the original ID' );
    $visit->( { data => [@items] } );
};
local *Tidal::Playlist::catalog_additions = sub { return { map { $_->{id} => 1 } grep { $_->{id} ne '78' } @_ } };
local *Tidal::Playlist::playlist_tracks = sub { @items };
local *Tidal::Playlist::api = sub ( $method, $path, $body, %opts ) {
    push @writes, $method;
    if ( $path eq '/playlists' ) {
        is( $body->{data}{attributes}{accessType}, 'UNLISTED' );
        push @owned, { name => 'Favourites (Synced)', id => 'managed' };
        return { data => { id => 'managed' } };
    }
    is( $path, '/playlists/managed/relationships/items' );
    if ( $method eq 'POST' ) {
        push @items, map { { %$_, meta => { itemId => 'entry-' . $_->{id} } } } $body->{data}->@*;
    } elsif ( $method eq 'DELETE' ) {
        my $item = $body->{data}[0]{meta}{itemId};
        @items = grep { $_->{meta}{itemId} ne $item } @items;
    } else { die "Unexpected method $method" }
    return $body;
};

my $preview = sync_favorites($args);
is_deeply( [ @{$preview}{qw(tracks duplicates excluded unavailable)} ], [51, 1, 1, 1] );
is_deeply( \@writes, [], 'preview has no writes' );
$args->{yes} = 1;
push @owned, { name => 'Favourites (Synced)', id => 'unrelated' };
eval { sync_favorites($args) };
like( $@, qr/Refusing to take it over/ );
@owned = ();
ok( sync_favorites($args)->{verified}, 'initial creation verified' );
is_deeply( \@writes, [qw(POST POST POST)], 'creates once with two batches' );
@writes = ();
$owned[0]{name} = 'Renamed';
ok( sync_favorites($args)->{verified}, 'handles renamed playlist' );
is_deeply( \@writes, [], 'no changes on repeat' );
shift @favorites;
pop @favorites;
pop @favorites;
push @favorites, { id => '77', artist_credits_complete => 1, available => 1, isrc => 'GBABC0100001' };
push @favorites, { id => '78', artist_credits_complete => 1, available => 1, isrc => 'GBABC0100002' };
my $sync = sync_favorites($args);
is( $sync->{unavailable}, 1, 'skips stale catalogue IDs' );
is_deeply( [ @{$sync}{qw(added removed)} ], [1, 1] );
is_deeply( [map { $_->{id} } @items], [2 .. 51, 77], 'retains order and appends the new favourite' );
@writes = ();
push @items, { id => '100', type => 'tracks' };
eval { sync_favorites($args) };
like( $@, qr/manual addition/ );
@favorites = ();
eval { sync_favorites($args) };
like( $@, qr/empty selection/ );
@owned = ();
eval { sync_favorites($args) };
like( $@, qr/no longer owned/ );
is_deeply( \@writes, [], 'no writes on unsafe input' );
{
    local $ENV{XDG_STATE_HOME} = tempdir( CLEANUP => 1 );
    @owned = ();
    @items = ();
    @favorites = map { { id => "$_", available => 1, artists => ['Artist'], isrc => 'GBABC0100001', artist_credits_complete => 1 } } 1 .. 51;
    {
        my $post = \&Tidal::Playlist::api;
        local *Tidal::Playlist::api = sub ( $method, $path, $body, %opts ) {
            my $response = $post->( $method, $path, $body, %opts );
            die "Lost response\n" if @items == 50;
            return $response;
        };
        eval { sync_favorites($args) };
        like( $@, qr/Lost response/ );
    }
    @writes = ();
    is( sync_favorites($args)->{added}, 1, 'resumes a partial upload' );
    is_deeply( \@writes, ['POST'], 'no duplicate playlist or batch' );
}
done_testing();
