#!/usr/bin/env perl
use v5.36;
use HTML::LinkExtor;
use URI;
use URI::Escape qw(uri_unescape);

my $usage = "Usage: $0 ARCHIVE_URL > episodes.txt\n";
if (@ARGV == 1 && $ARGV[0] eq '--help') {
    print $usage;
    exit;
}
die $usage unless @ARGV == 1;

my $page_url = URI->new($ARGV[0]);
die "ARCHIVE_URL must be an absolute HTTP or HTTPS URL\n"
    unless is_web_url($page_url);

my ($html, $effective_url) = fetch($page_url);
$page_url = URI->new($effective_url);

my @episodes = mp3_links($html, $page_url);
if ($html =~ m{["']/getDirectory\.php\?folder=["']}) {
    # The archive inserts the listing into the page, so its links use the page's base URL.
    my ($folder) = $page_url->path =~ m{/([^/]+)/[^/]*\z};
    die "Could not determine the archive folder from $page_url\n" unless defined $folder;
    my $listing_url = URI->new_abs('/getDirectory.php', $page_url);
    $listing_url->query_form(folder => '/' . uri_unescape($folder));
    my ($listing) = fetch($listing_url);
    push @episodes, mp3_links($listing, $page_url);
}

die "No MP3 episode links found at $page_url\n" unless @episodes;
my %seen;
for my $episode (@episodes) {
    next if $seen{$episode}++;
    say $episode or die "Could not write the URL list: $!\n";
}
close STDOUT or die "Could not finish writing the URL list: $!\n";

sub is_web_url($url) {
    return ($url->scheme // '') =~ /\Ahttps?\z/i && length($url->host // '');
}

sub fetch($url) {
    open my $pipe, '-|', 'curl', '-q', '-fsSL', '--globoff', '--max-time', '20',
        '--proto', '=http,https', '--proto-redir', '=http,https',
        '--write-out', '\n%{url_effective}', '--', "$url"
        or die "Could not run curl: $!\n";
    local $/;
    my $output = <$pipe>;
    close $pipe or die "Could not fetch $url\n";
    my $end_of_html = rindex($output, "\n");
    return (substr($output, 0, $end_of_html), substr($output, $end_of_html + 1));
}

sub mp3_links($html, $base_url) {
    my $parser = HTML::LinkExtor->new;
    $parser->parse($html);
    $parser->eof;

    my @urls;
    for my $link ($parser->links) {
        my ($tag, %attributes) = $link->@*;
        next unless $tag eq 'a' && defined $attributes{href};

        my $url = URI->new_abs($attributes{href}, $base_url);
        next unless is_web_url($url) && uri_unescape($url->path) =~ /\.mp3\z/i;
        $url->fragment(undef);
        push @urls, $url->canonical->as_string;
    }
    return @urls;
}
