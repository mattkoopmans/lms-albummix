package Plugins::AlbumMix::ListenBrainz;

# ListenBrainz + MusicBrainz similarity provider for Album Mix.
#
# Provides the same five operations as the Last.fm path in Plugin.pm:
#   - getSimilarTracks  (labs.api.listenbrainz.org/similar-recordings/json)
#   - getTrackAlbum     (api.listenbrainz.org/1/metadata/recording/)
#   - getSimilarArtists (labs.api.listenbrainz.org/similar-artists/json)
#   - getTopAlbums      (api.listenbrainz.org/1/popularity/top-release-groups-for-artist/)
#   - getAlbumTracks    (musicbrainz.org/ws/2/release/)
#
# ListenBrainz endpoints are keyed by MusicBrainz IDs (MBIDs). When the seed
# track or artist doesn't already carry an MBID from the local LMS library:
#   - If a free ListenBrainz User Token is configured, text-to-MBID lookup
#     uses api.listenbrainz.org/1/metadata/lookup/ first (canonical mapping).
#   - Without a token (or if the lookup misses / token is rejected), it falls
#     back to the keyless MusicBrainz search API (respecting its 1 req/sec
#     rate limit and User-Agent policy).

use strict;
use warnings;

use File::Spec;
use JSON::XS qw(decode_json);
use Scalar::Util qw(blessed);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Prefs;
use Time::HiRes ();
use URI::Escape qw(uri_escape_utf8);

use constant LB_API_BASE           => 'https://api.listenbrainz.org/1/';
use constant LB_LABS_BASE          => 'https://labs.api.listenbrainz.org/';
use constant MB_API_BASE           => 'https://musicbrainz.org/ws/2/';
use constant USER_AGENT            => 'LMS-AlbumMix/2.2 ( https://github.com/mattkoopmans/lms-albummix )';

use constant LB_RECORDING_ALGORITHMS => (
	'session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30',
	'session_based_days_7500_session_300_contribution_5_threshold_15_limit_50_skip_30',
);

use constant LB_ARTIST_ALGORITHMS => (
	'session_based_days_7500_session_300_contribution_5_threshold_10_limit_100_filter_True_skip_30',
	'session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30',
);

use constant MAX_SIMILAR_TRACKS    => 50;
use constant MAX_SIMILAR_ARTISTS   => 20;
use constant MAX_TOP_ALBUMS        => 25;   # kept wider than Last.fm so filtering singles/EPs still leaves plenty of albums
use constant CACHE_MAX             => 2000;
use constant RETRY_DELAYS          => (2, 5);
use constant MAX_PARALLEL_LB       => 2;
use constant MB_MIN_INTERVAL_SECS  => 1.1;  # MusicBrainz policy: max 1 request/sec
use constant HTTP_TIMEOUT          => 15;
use constant BUDGET_SECS           => 30;
use constant SAVE_DELAY_SECS       => 300;

my $UUID_RE = qr/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

my %CACHE_TTL = (
	'lb.lookup'            => 7 * 86400,
	'lb.similarRecordings' => 86400,
	'lb.recordingMeta'     => 7 * 86400,
	'lb.similarArtists'    => 86400,
	'lb.topReleaseGroups'  => 86400,
	'mb.searchRecording'   => 7 * 86400,
	'mb.searchArtist'      => 7 * 86400,
	'mb.searchRelease'     => 7 * 86400,
	'mb.releaseTracks'     => 7 * 86400,
);

my ( $log, $prefs );

my %cache;          # key => { time, result }
my %pending;        # key => { method, url, host, auth, callbacks, attempt, started }
my @lbQueue;        # waiting ListenBrainz keys
my @mbQueue;        # waiting MusicBrainz keys (strictly 1 at a time, >= 1.1s apart)
my $lbRunning     = 0;
my $mbRunning     = 0;
my $mbLastAt      = 0;
my $mbNextTimer;
my $gen           = 0;
my $cacheDirty    = 0;
my $saveFailures  = 0;
my $noCacheLogged  = 0;
my $lastBadToken   = '';

sub init {
	my ( $class, $logger, $pluginPrefs ) = @_;
	$log   = $logger;
	$prefs = $pluginPrefs;
}

sub isValidMbid {
	my ( $class_or_id, $maybe_id ) = @_;
	my $id = defined $maybe_id ? $maybe_id : $class_or_id;
	return defined $id && !ref $id && $id =~ $UUID_RE ? 1 : 0;
}

sub _token {
	return '' unless $prefs;
	my $t = $prefs->get('listenbrainz_token') // '';
	$t =~ s/^\s+|\s+$//g;
	return $t;
}

# ============================================================
# Public provider operations
# ============================================================

# Find recordings similar to a seed track.
# $opts may contain { recordingMbid => $uuid, artistMbid => $uuid }.
# Calls $callback->(\@tracks), each item:
#   { title, artist, album, match, mbid, releaseMbid }
sub getSimilarTracks {
	my ( $class, $artist, $track, $opts, $callback ) = @_;
	$opts ||= {};

	my $seedMbid = isValidMbid($opts->{recordingMbid}) ? lc($opts->{recordingMbid}) : '';
	my $album    = defined $opts->{album} && length $opts->{album} ? $opts->{album} : '';

	my $runForMbids = sub {
		my ( $mbids, $onDone ) = @_;
		my @valid = grep { isValidMbid($_) } map { lc($_) } @{ $mbids || [] };
		return $onDone->([]) unless @valid;

		my %seedSet = map { $_ => 1 } @valid;

		_fetchSimilarRecordings(\@valid, 0, sub {
			my $raw = shift || [];

			# Deduplicate by recording_mbid when querying multiple pressings/remasters
			my %byId;
			my @rows;
			for my $r ( @$raw ) {
				next unless ref $r eq 'HASH'
					&& defined $r->{recording_name}     && length $r->{recording_name}
					&& defined $r->{artist_credit_name} && length $r->{artist_credit_name};
				my $rid = lc($r->{recording_mbid} // '');
				next if $rid && $seedSet{$rid};

				if ( $rid ) {
					if ( !$byId{$rid} || ($r->{score} || 0) > ($byId{$rid}->{score} || 0) ) {
						$byId{$rid} = $r;
					}
				} else {
					push @rows, $r;
				}
			}
			push @rows, values %byId;

			@rows = sort { ($b->{score} || 0) <=> ($a->{score} || 0) } @rows;
			splice(@rows, MAX_SIMILAR_TRACKS) if @rows > MAX_SIMILAR_TRACKS;

			my $maxScore = @rows ? ($rows[0]->{score} || 0) : 0;
			my @tracks;
			for my $r ( @rows ) {
				my $score = $r->{score} || 0;
				my $match = $maxScore > 0 ? sprintf('%.4f', $score / $maxScore) + 0 : 0;
				push @tracks, {
					title       => $r->{recording_name},
					artist      => $r->{artist_credit_name},
					album       => (defined $r->{release_name} && length $r->{release_name}) ? $r->{release_name} : undef,
					match       => $match,
					mbid        => $r->{recording_mbid} || '',
					releaseMbid => $r->{release_mbid}   || '',
				};
			}

			$onDone->(\@tracks);
		});
	};

	my $resolveAndRun = sub {
		_resolveRecordingMbids($artist, $track, $album, sub {
			my $mbids = shift || [];
			unless ( @$mbids ) {
				$log->info("Album Mix: ListenBrainz could not find a MusicBrainz recording ID for '$track' by '$artist'");
				return $callback->([]);
			}
			$runForMbids->($mbids, sub {
				my $tracks = shift || [];
				$log->info("Album Mix: ListenBrainz found " . scalar(@$tracks) . " similar recordings");
				$callback->($tracks);
			});
		});
	};

	if ( $seedMbid ) {
		return $runForMbids->([$seedMbid], sub {
			my $tracks = shift || [];
			if ( @$tracks ) {
				$log->info("Album Mix: ListenBrainz found " . scalar(@$tracks) . " similar recordings");
				return $callback->($tracks);
			}
			# Local tag may point to a reissue/remaster MBID without LB data: retry via canonical lookup
			$log->debug("Album Mix: Local MBID $seedMbid had no ListenBrainz matches, resolving by title/artist");
			$resolveAndRun->();
		});
	}

	$resolveAndRun->();
}

# Resolve a recording MBID's canonical album name via ListenBrainz metadata.
# (Only needed if similar-recordings omitted release_name for a track.)
sub getTrackAlbum {
	my ( $class, $artist, $track, $mbid, $callback ) = @_;

	my $lookupMeta = sub {
		my $id = shift;
		unless ( isValidMbid($id) ) {
			return $callback->(undef);
		}
		$id = lc($id);
		my $url = LB_API_BASE . "metadata/recording/?recording_mbids=$id&inc=release";
		_request('lb.recordingMeta', "mbid=$id", $url, 'lb', 0, sub {
			my $res = shift;
			my $rec = ref $res eq 'HASH' ? $res->{$id} : undef;
			my $album = ref $rec eq 'HASH' && ref $rec->{release} eq 'HASH'
				? $rec->{release}->{name} : undef;
			$callback->(defined $album && length $album ? $album : undef);
		});
	};

	return $lookupMeta->($mbid) if isValidMbid($mbid);
	_resolveRecordingMbids($artist, $track, '', sub {
		my $mbids = shift || [];
		$lookupMeta->($mbids->[0]);
	});
}

# Find artists similar to a seed artist.
# $opts may contain { artistMbid => $uuid }.
# Calls $callback->(\@artists), each item: { name, match, mbid }.
sub getSimilarArtists {
	my ( $class, $artist, $opts, $callback ) = @_;
	$opts ||= {};

	my $seedMbid = isValidMbid($opts->{artistMbid}) ? lc($opts->{artistMbid}) : '';

	my $onMbid = sub {
		my $mbid = shift;
		unless ( isValidMbid($mbid) ) {
			$log->info("Album Mix: ListenBrainz could not find a MusicBrainz artist ID for '$artist'");
			return $callback->([]);
		}

		_fetchSimilarArtists(lc($mbid), 0, sub {
			my $raw = shift || [];

			my @rows = grep {
				ref $_ eq 'HASH' && defined $_->{name} && length $_->{name}
			} @$raw;

			@rows = sort { ($b->{score} || 0) <=> ($a->{score} || 0) } @rows;
			splice(@rows, MAX_SIMILAR_ARTISTS) if @rows > MAX_SIMILAR_ARTISTS;

			my $maxScore = @rows ? ($rows[0]->{score} || 0) : 0;
			my @artists;
			for my $a ( @rows ) {
				my $score = $a->{score} || 0;
				my $match = $maxScore > 0 ? sprintf('%.4f', $score / $maxScore) + 0 : 0;
				push @artists, {
					name  => $a->{name},
					match => $match,
					mbid  => $a->{artist_mbid} || '',
				};
			}

			$log->info("Album Mix: ListenBrainz found " . scalar(@artists) . " similar artists to '$artist'");
			$callback->(\@artists);
		});
	};

	return $onMbid->($seedMbid) if $seedMbid;

	_resolveArtistMbid($artist, $onMbid);
}

# Fetch top release groups (albums) for an artist from ListenBrainz popularity API.
# $opts may contain { artistMbid => $uuid }.
# Calls $callback->(\@albums), each item: { name, mbid, releaseType, playcount }.
sub getTopAlbums {
	my ( $class, $artist, $opts, $callback ) = @_;
	$opts ||= {};

	my $artistMbid = isValidMbid($opts->{artistMbid}) ? lc($opts->{artistMbid}) : '';

	my $onMbid = sub {
		my $mbid = shift;
		unless ( isValidMbid($mbid) ) {
			$log->debug("Album Mix: ListenBrainz could not resolve artist MBID for '$artist'");
			return $callback->([]);
		}

		$mbid = lc($mbid);
		my $url = LB_API_BASE . "popularity/top-release-groups-for-artist/$mbid";
		_request('lb.topReleaseGroups', "artist_mbid=$mbid", $url, 'lb', 0, sub {
			my $res = shift;
			my @albums;
			my %seen;

			if ( ref $res eq 'ARRAY' ) {
				for my $item ( @$res ) {
					next unless ref $item eq 'HASH';
					my $rg   = ref $item->{release_group} eq 'HASH' ? $item->{release_group} : {};
					my $rel  = ref $item->{release}       eq 'HASH' ? $item->{release}       : {};
					my $name = $rg->{name} // $rel->{name};
					next unless defined $name && $name =~ /\S/;
					next if lc($name) eq '(null)';
					next if $seen{ lc($name) }++;

					my $type = $rg->{type} // $rel->{type} // '';
					push @albums, {
						name        => $name,
						mbid        => $item->{release_group_mbid} || '',
						releaseType => $type,
						playcount   => $item->{total_listen_count} || 0,
					};
					last if @albums >= MAX_TOP_ALBUMS;
				}
			}

			$log->debug("Album Mix: ListenBrainz found " . scalar(@albums) . " top release groups for '$artist'");
			$callback->(\@albums);
		});
	};

	return $onMbid->($artistMbid) if $artistMbid;

	_resolveArtistMbid($artist, $onMbid);
}

# Fetch track titles for an online seed album when "Include Seed" is unticked.
# Uses MusicBrainz release search + release lookup with inc=recordings.
sub getAlbumTracks {
	my ( $class, $artist, $album, $callback ) = @_;

	my $q = 'release:' . _mbQuote($album) . ' AND artist:' . _mbQuote($artist);
	my $key = 'artist=' . lc($artist // '') . '&album=' . lc($album // '');
	my $url = MB_API_BASE . 'release/?query=' . uri_escape_utf8($q) . '&limit=3&fmt=json';

	_request('mb.searchRelease', $key, $url, 'mb', 0, sub {
		my $res = shift;
		my $releases = ref $res eq 'HASH' && ref $res->{releases} eq 'ARRAY' ? $res->{releases} : [];
		my $relId = _pickBestRelease($artist, $album, $releases);

		unless ( isValidMbid($relId) ) {
			$log->debug("Album Mix: MusicBrainz found no release for '$album' by '$artist'");
			return $callback->([]);
		}

		$relId = lc($relId);
		my $detailUrl = MB_API_BASE . "release/$relId?inc=recordings&fmt=json";
		_request('mb.releaseTracks', "release=$relId", $detailUrl, 'mb', 0, sub {
			my $detail = shift;
			my @titles;
			if ( ref $detail eq 'HASH' && ref $detail->{media} eq 'ARRAY' ) {
				for my $m ( @{ $detail->{media} } ) {
					next unless ref $m eq 'HASH' && ref $m->{tracks} eq 'ARRAY';
					for my $t ( @{ $m->{tracks} } ) {
						next unless ref $t eq 'HASH' && defined $t->{title} && length $t->{title};
						push @titles, $t->{title};
					}
				}
			}
			$log->debug("Album Mix: MusicBrainz gave " . scalar(@titles) . " tracks for '$album'");
			$callback->(\@titles);
		});
	});
}

# ============================================================
# Labs similarity requests (with algorithm fallback)
# ============================================================

sub _fetchSimilarRecordings {
	my ( $mbids, $algoIdx, $callback ) = @_;

	my @algos = LB_RECORDING_ALGORITHMS;
	return $callback->([]) if $algoIdx >= @algos;

	my @ids = ref $mbids eq 'ARRAY' ? @$mbids : (defined $mbids && length $mbids ? ($mbids) : ());
	return $callback->([]) unless @ids;

	my $qs   = join('&', map { "recording_mbids=$_" } @ids);
	my $algo = $algos[$algoIdx];
	my $url  = LB_LABS_BASE . "similar-recordings/json?$qs&algorithm=" . uri_escape_utf8($algo);
	my $key  = 'mbids=' . join(',', @ids) . "&algo=$algo";

	_request('lb.similarRecordings', $key, $url, 'lb', 0, sub {
		my ( $res, $httpStatus ) = @_;
		if ( ref $res eq 'ARRAY' ) {
			return $callback->($res);
		}
		if ( $httpStatus && ($httpStatus == 400 || $httpStatus == 404) && $algoIdx + 1 < @algos ) {
			$log->info("Album Mix: ListenBrainz similar-recordings rejected algorithm '$algo', trying fallback");
			return _fetchSimilarRecordings($mbids, $algoIdx + 1, $callback);
		}
		$callback->([]);
	});
}

sub _fetchSimilarArtists {
	my ( $mbid, $algoIdx, $callback ) = @_;

	my @algos = LB_ARTIST_ALGORITHMS;
	return $callback->([]) if $algoIdx >= @algos;

	my $algo = $algos[$algoIdx];
	my $url  = LB_LABS_BASE . "similar-artists/json?artist_mbids=$mbid&algorithm=" . uri_escape_utf8($algo);
	my $key  = "mbid=$mbid&algo=$algo";

	_request('lb.similarArtists', $key, $url, 'lb', 0, sub {
		my ( $res, $httpStatus ) = @_;
		if ( ref $res eq 'ARRAY' ) {
			return $callback->($res);
		}
		if ( $httpStatus && ($httpStatus == 400 || $httpStatus == 404) && $algoIdx + 1 < @algos ) {
			$log->info("Album Mix: ListenBrainz similar-artists rejected algorithm '$algo', trying fallback");
			return _fetchSimilarArtists($mbid, $algoIdx + 1, $callback);
		}
		$callback->([]);
	});
}

# ============================================================
# Text -> MBID resolution
# ============================================================

# Resolve (artist, track, optional album) -> arrayref of candidate recording MBIDs.
# Uses ListenBrainz /1/metadata/lookup/ when a User Token is configured
# (returns the canonical MBID), falling back to MusicBrainz recording search
# (scoped to the album when known, returning up to 5 ranked candidates so
# alternate/remaster pressings don't miss ListenBrainz's canonical recording ID).
sub _resolveRecordingMbids {
	my ( $artist, $track, $album, $callback ) = @_;

	return $callback->([]) unless defined $artist && length $artist && defined $track && length $track;

	my $token = _token();
	if ( $token ) {
		my $qs = 'artist_name=' . uri_escape_utf8($artist)
			. '&recording_name=' . uri_escape_utf8($track);
		$qs .= '&release_name=' . uri_escape_utf8($album) if defined $album && length $album;
		my $url = LB_API_BASE . "metadata/lookup/?$qs";
		my $key = 'artist=' . lc($artist) . '&track=' . lc($track)
			. (defined $album && length $album ? '&album=' . lc($album) : '');

		return _request('lb.lookup', $key, $url, 'lb', 1, sub {
			my ( $res, $httpStatus ) = @_;

			if ( $httpStatus && $httpStatus == 401 ) {
				if ( $lastBadToken ne $token ) {
					$lastBadToken = $token;
					$log->warn("Album Mix: ListenBrainz User Token was rejected (HTTP 401); falling back to MusicBrainz search");
				}
			}

			my $mbid = ref $res eq 'HASH' ? $res->{recording_mbid} : undef;
			if ( isValidMbid($mbid) ) {
				$log->debug("Album Mix: ListenBrainz lookup mapped '$track' by '$artist' -> $mbid");
				return $callback->([ lc($mbid) ]);
			}

			$log->debug("Album Mix: ListenBrainz lookup had no match for '$track' by '$artist', trying MusicBrainz");
			_mbSearchRecording($artist, $track, $album, $callback);
		});
	}

	_mbSearchRecording($artist, $track, $album, $callback);
}

sub _cleanSearchText {
	my $s = shift // '';
	$s =~ s/\s*[\(\[][^\)\]]*[\)\]]//g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _mbSearchRecording {
	my ( $artist, $track, $album, $callback, $stage ) = @_;
	$stage ||= 0;

	my $cleanAlbum = defined $album && length $album ? _cleanSearchText($album) : '';
	my $cleanTrack = _cleanSearchText($track);

	# Stage 0: studio album-scoped search when album is known (avoids live bootlegs)
	# Stage 1: track + artist excluding live recordings (when album omitted or stage 0 missed)
	# Stage 2: plain track + artist (using stripped track title if different)
	my ( $q, $key );
	if ( $stage == 0 && length $cleanAlbum ) {
		$q   = 'recording:' . _mbQuote($track) . ' AND artist:' . _mbQuote($artist) . ' AND release:' . _mbQuote($cleanAlbum);
		$key = 's0&artist=' . lc($artist) . '&track=' . lc($track) . '&album=' . lc($cleanAlbum);
	} elsif ( $stage <= 1 ) {
		$stage = 1;
		$q   = 'recording:' . _mbQuote($track) . ' AND artist:' . _mbQuote($artist) . ' AND NOT secondarytype:live';
		$key = 's1&artist=' . lc($artist) . '&track=' . lc($track);
	} else {
		my $t = length $cleanTrack ? $cleanTrack : $track;
		$q   = 'recording:' . _mbQuote($t) . ' AND artist:' . _mbQuote($artist);
		$key = 's2&artist=' . lc($artist) . '&track=' . lc($t);
	}

	my $url = MB_API_BASE . 'recording/?query=' . uri_escape_utf8($q) . '&limit=10&fmt=json';

	_request('mb.searchRecording', $key, $url, 'mb', 0, sub {
		my $res   = shift;
		my $recs  = ref $res eq 'HASH' && ref $res->{recordings} eq 'ARRAY' ? $res->{recordings} : [];
		my $mbids = _pickBestRecordings($artist, $track, $recs);

		if ( @$mbids ) {
			$log->debug("Album Mix: MusicBrainz mapped '$track' by '$artist' (stage $stage) -> " . join(', ', @$mbids));
			return $callback->($mbids);
		}

		if ( $stage < 2 ) {
			return _mbSearchRecording($artist, $track, $album, $callback, $stage + 1);
		}

		$callback->([]);
	});
}

sub _resolveArtistMbid {
	my ( $artist, $callback ) = @_;

	return $callback->(undef) unless defined $artist && length $artist;

	my $q   = 'artist:' . _mbQuote($artist);
	my $key = 'artist=' . lc($artist);
	my $url = MB_API_BASE . 'artist/?query=' . uri_escape_utf8($q) . '&limit=5&fmt=json';

	_request('mb.searchArtist', $key, $url, 'mb', 0, sub {
		my $res     = shift;
		my $artists = ref $res eq 'HASH' && ref $res->{artists} eq 'ARRAY' ? $res->{artists} : [];
		my $mbid    = _pickBestArtist($artist, $artists);

		if ( isValidMbid($mbid) ) {
			$log->debug("Album Mix: MusicBrainz mapped artist '$artist' -> $mbid");
			return $callback->(lc($mbid));
		}

		$callback->(undef);
	});
}

sub _mbQuote {
	my $s = shift // '';
	$s =~ s/([\\"])/\\$1/g;
	return qq{"$s"};
}

sub _pickBestRecordings {
	my ( $artist, $track, $recs ) = @_;
	return [] unless @$recs;

	my $wantArtist = lc($artist // '');
	my $wantTrack  = lc($track  // '');
	my @ranked;
	my %seen;

	for my $r ( @$recs ) {
		next unless ref $r eq 'HASH' && isValidMbid($r->{id});
		my $id = lc($r->{id});
		next if $seen{$id}++;

		my $score = $r->{score} || 0;
		my $title = lc($r->{title} // '');
		my $rArtist = '';
		if ( ref $r->{'artist-credit'} eq 'ARRAY' && @{ $r->{'artist-credit'} } ) {
			$rArtist = lc(join('', map {
				ref $_ eq 'HASH'
					? (($_->{name} // (ref $_->{artist} eq 'HASH' ? $_->{artist}->{name} : '') // '') . ($_->{joinphrase} // ''))
					: ''
			} @{ $r->{'artist-credit'} }));
		}

		my $rank = $score;
		$rank += 50 if $title eq $wantTrack;
		$rank += 50 if $rArtist eq $wantArtist;

		# Prefer canonical studio audio recordings over music videos / live cuts
		my $disambig = lc($r->{disambiguation} // '');
		$rank -= 40 if $r->{video};
		$rank -= 30 if $disambig =~ /\b(?:video|live|demo|karaoke|instrumental)\b/;
		$rank += 15 if $disambig eq '';

		# Prefer recordings that belong to a studio Album release rather than a Compilation
		if ( ref $r->{releases} eq 'ARRAY' ) {
			for my $rel ( @{ $r->{releases} } ) {
				my $rg = ref $rel eq 'HASH' && ref $rel->{'release-group'} eq 'HASH' ? $rel->{'release-group'} : {};
				my $primary = lc($rg->{'primary-type'} // '');
				my @sec = ref $rg->{'secondary-types'} eq 'ARRAY' ? map { lc($_) } @{ $rg->{'secondary-types'} } : ();
				if ( $primary eq 'album' && !@sec ) {
					$rank += 15;
					last;
				}
			}
		}

		push @ranked, [ $id, $rank ];
	}

	@ranked = sort { $b->[1] <=> $a->[1] } @ranked;
	splice(@ranked, 5) if @ranked > 5;
	return [ map { $_->[0] } @ranked ];
}

sub _pickBestArtist {
	my ( $artist, $artists ) = @_;
	return unless @$artists;

	my $want = lc($artist // '');
	for my $a ( @$artists ) {
		next unless ref $a eq 'HASH' && isValidMbid($a->{id});
		return $a->{id} if lc($a->{name} // '') eq $want;
	}

	# Accept high-confidence top hit (e.g. minor punctuation or accent difference)
	my $first = $artists->[0];
	return $first->{id} if ref $first eq 'HASH' && isValidMbid($first->{id}) && ($first->{score} || 0) >= 80;
	return;
}

sub _pickBestRelease {
	my ( $artist, $album, $releases ) = @_;
	return unless @$releases;

	my $wantAlbum = lc($album // '');
	for my $r ( @$releases ) {
		next unless ref $r eq 'HASH' && isValidMbid($r->{id});
		return $r->{id} if lc($r->{title} // '') eq $wantAlbum;
	}

	my $first = $releases->[0];
	return $first->{id} if ref $first eq 'HASH' && isValidMbid($first->{id}) && ($first->{score} || 0) >= 80;
	return;
}

# ============================================================
# Response trimming (keeps cache small in memory and on disk)
# ============================================================

my %TRIM = (
	'lb.lookup' => sub {
		my $d = shift;
		return {} unless ref $d eq 'HASH';
		return {
			recording_mbid => $d->{recording_mbid},
			release_name   => $d->{release_name},
			release_mbid   => $d->{release_mbid},
			artist_mbids   => ref $d->{artist_mbids} eq 'ARRAY' ? $d->{artist_mbids} : [],
		};
	},
	'lb.similarRecordings' => sub {
		my $d = shift;
		return [] unless ref $d eq 'ARRAY';
		return [ map {
			{
				recording_mbid     => $_->{recording_mbid},
				recording_name     => $_->{recording_name},
				artist_credit_name => $_->{artist_credit_name},
				release_name       => $_->{release_name},
				release_mbid       => $_->{release_mbid},
				score              => $_->{score},
			}
		} grep { ref $_ eq 'HASH' } @$d ];
	},
	'lb.recordingMeta' => sub {
		my $d = shift;
		return {} unless ref $d eq 'HASH';
		my %out;
		for my $id ( keys %$d ) {
			my $rec = $d->{$id};
			next unless ref $rec eq 'HASH';
			my $rel = ref $rec->{release} eq 'HASH' ? $rec->{release} : {};
			$out{$id} = {
				release => (defined $rel->{name} ? { name => $rel->{name}, mbid => $rel->{mbid} } : {}),
			};
		}
		return \%out;
	},
	'lb.similarArtists' => sub {
		my $d = shift;
		return [] unless ref $d eq 'ARRAY';
		return [ map {
			{
				artist_mbid => $_->{artist_mbid},
				name        => $_->{name},
				score       => $_->{score},
			}
		} grep { ref $_ eq 'HASH' } @$d ];
	},
	'lb.topReleaseGroups' => sub {
		my $d = shift;
		return [] unless ref $d eq 'ARRAY';
		return [ map {
			my $rg  = ref $_->{release_group} eq 'HASH' ? $_->{release_group} : {};
			my $rel = ref $_->{release}       eq 'HASH' ? $_->{release}       : {};
			{
				release_group_mbid => $_->{release_group_mbid},
				total_listen_count => $_->{total_listen_count},
				release_group      => { name => $rg->{name},  type => $rg->{type} },
				release            => { name => $rel->{name}, type => $rel->{type} },
			}
		} grep { ref $_ eq 'HASH' } @$d ];
	},
	'mb.searchRecording' => sub {
		my $d = shift;
		return { recordings => [] } unless ref $d eq 'HASH' && ref $d->{recordings} eq 'ARRAY';
		return {
			recordings => [ map {
				my $r = $_;
				my $rels = ref $r->{releases} eq 'ARRAY'
					? [ map {
						my $rg = ref $_ eq 'HASH' && ref $_->{'release-group'} eq 'HASH' ? $_->{'release-group'} : {};
						{
							'release-group' => {
								'primary-type'    => $rg->{'primary-type'},
								'secondary-types' => ref $rg->{'secondary-types'} eq 'ARRAY' ? $rg->{'secondary-types'} : [],
							},
						};
					} @{ $r->{releases} } ]
					: [];
				my $ac = ref $r->{'artist-credit'} eq 'ARRAY'
					? [ map {
						ref $_ eq 'HASH'
							? { name => $_->{name}, joinphrase => $_->{joinphrase},
								artist => ref $_->{artist} eq 'HASH' ? { name => $_->{artist}->{name} } : {} }
							: {}
					} @{ $r->{'artist-credit'} } ]
					: [];
				{
					id              => $r->{id},
					title           => $r->{title},
					score           => $r->{score},
					disambiguation  => $r->{disambiguation},
					video           => $r->{video},
					'artist-credit' => $ac,
					releases        => $rels,
				};
			} grep { ref $_ eq 'HASH' } @{ $d->{recordings} } ],
		};
	},
	'mb.searchArtist' => sub {
		my $d = shift;
		return { artists => [] } unless ref $d eq 'HASH' && ref $d->{artists} eq 'ARRAY';
		return {
			artists => [ map {
				{ id => $_->{id}, name => $_->{name}, score => $_->{score} }
			} grep { ref $_ eq 'HASH' } @{ $d->{artists} } ],
		};
	},
	'mb.searchRelease' => sub {
		my $d = shift;
		return { releases => [] } unless ref $d eq 'HASH' && ref $d->{releases} eq 'ARRAY';
		return {
			releases => [ map {
				{ id => $_->{id}, title => $_->{title}, score => $_->{score} }
			} grep { ref $_ eq 'HASH' } @{ $d->{releases} } ],
		};
	},
	'mb.releaseTracks' => sub {
		my $d = shift;
		return { media => [] } unless ref $d eq 'HASH' && ref $d->{media} eq 'ARRAY';
		return {
			media => [ map {
				my $tracks = ref $_->{tracks} eq 'ARRAY'
					? [ map { { title => $_->{title} } } grep { ref $_ eq 'HASH' } @{ $_->{tracks} } ]
					: [];
				{ tracks => $tracks };
			} grep { ref $_ eq 'HASH' } @{ $d->{media} } ],
		};
	},
);

# ============================================================
# Async HTTP queue, rate limiting, retries, and cache
# ============================================================

sub _request {
	my ( $method, $keyPart, $url, $host, $requireAuth, $callback ) = @_;

	my $key = "$method?$keyPart";

	if ( my $hit = $cache{$key} ) {
		if ( time() - $hit->{time} < ($CACHE_TTL{$method} || 3600) ) {
			$log->debug("Album Mix: $method answered from cache");
			my $result = $hit->{result};
			Slim::Utils::Timers::setTimer(undef, time(), sub { _invoke($method, $callback, $result, 200) });
			return;
		}
		delete $cache{$key};
	}

	if ( my $p = $pending{$key} ) {
		push @{ $p->{callbacks} }, $callback;
		return;
	}

	$pending{$key} = {
		method      => $method,
		url         => $url,
		host        => $host,
		requireAuth => $requireAuth ? 1 : 0,
		callbacks   => [ $callback ],
		attempt     => 0,
	};

	_enqueue($key);
}

sub _invoke {
	my ( $method, $callback, $result, $status ) = @_;
	eval { $callback->($result, $status); 1 }
		or $log->error("Album Mix: Handling $method answer failed: $@");
}

sub _enqueue {
	my $key = shift;
	my $p = $pending{$key} || return;

	if ( $p->{host} eq 'mb' ) {
		push @mbQueue, $key;
		_pumpMb();
	} else {
		push @lbQueue, $key;
		_pumpLb();
	}
}

sub _pumpLb {
	while ( $lbRunning < MAX_PARALLEL_LB ) {
		@lbQueue = grep { $pending{$_} } @lbQueue;
		last unless @lbQueue;

		my $key = shift @lbQueue;
		$lbRunning++;
		_fetch($key);
	}
}

sub _pumpMb {
	return if $mbRunning;
	@mbQueue = grep { $pending{$_} } @mbQueue;
	return unless @mbQueue;

	my $now  = Time::HiRes::time();
	my $wait = ($mbLastAt + MB_MIN_INTERVAL_SECS) - $now;
	if ( $wait > 0 ) {
		return if $mbNextTimer;
		my $thisGen = $gen;
		$mbNextTimer = Slim::Utils::Timers::setTimer(undef, $now + $wait, sub {
			undef $mbNextTimer;
			return if $thisGen != $gen;
			_pumpMb();
		});
		return;
	}

	my $key = shift @mbQueue;
	$mbRunning = 1;
	$mbLastAt  = $now;
	_fetch($key);
}

sub _finish {
	my ( $key, $result, $keep, $status ) = @_;

	my $p = delete $pending{$key} || return;

	if ( $keep ) {
		$cache{$key} = { time => time(), result => $result };
		_trimCache();
		_cacheChanged();
	}

	_invoke($p->{method}, $_, $result, $status) for @{ $p->{callbacks} };
}

sub _fetch {
	my $key     = shift;
	my $p       = $pending{$key} || return;
	my $method  = $p->{method};
	my $isMb    = $p->{host} eq 'mb' ? 1 : 0;

	$p->{started} //= time();

	my $thisGen  = $gen;
	my $released = 0;
	my $watchdog;

	my $pump = sub { $isMb ? _pumpMb() : _pumpLb() };

	my $release = sub {
		return if $released++;
		if ( $thisGen == $gen ) {
			if ( $isMb ) {
				$mbRunning = 0;
				$mbLastAt  = Time::HiRes::time();
			} else {
				$lbRunning-- if $lbRunning > 0;
			}
		}
		if ( $watchdog ) {
			eval { Slim::Utils::Timers::killSpecific($watchdog) };
			undef $watchdog;
		}
	};

	my $mine = sub { $pending{$key} && $pending{$key} == $p };

	my $done = sub {
		my ( $result, $keep, $status ) = @_;
		$release->();
		_finish($key, $result, $keep, $status) if $mine->();
		$pump->();
	};

	my $retry = sub {
		my ( $why, $status ) = @_;
		$release->();
		return $pump->() unless $mine->();

		my @delays = RETRY_DELAYS;
		my $delay  = $delays[ $p->{attempt} ];

		if ( defined $delay && time() - $p->{started} + $delay < BUDGET_SECS ) {
			$log->info("Album Mix: $method failed ($why), trying again in ${delay}s");
			$p->{attempt}++;
			Slim::Utils::Timers::setTimer(undef, time() + $delay, sub {
				_enqueue($key) if $pending{$key} && $pending{$key} == $p;
			});
			$pump->();
			return;
		}

		$log->warn("Album Mix: $method failed ($why), giving up");
		_finish($key, undef, 0, $status);
		$pump->();
	};

	my %headers = (
		'User-Agent' => USER_AGENT,
		'Accept'     => 'application/json',
	);
	if ( !$isMb && index($p->{url}, LB_API_BASE) == 0 ) {
		my $token = _token();
		$headers{'Authorization'} = "Token $token" if $token;
	}

	my $ok = eval {
		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $http   = shift;
				my $result = eval { decode_json($http->content) };

				return $retry->('unreadable answer') if $@ || !(ref $result eq 'HASH' || ref $result eq 'ARRAY');

				my $trim = $TRIM{$method};
				$done->($trim ? $trim->($result) : $result, 1, 200);
			},
			sub {
				my ( $http, $error, $response ) = @_;
				$error ||= ( eval { $http->error } || 'unknown' );

				my $status = blessed($response) && $response->can('code') ? $response->code : undef;
				($status) = $error =~ /^\s*(\d{3})\b/ unless $status;

				# 404 on metadata/popularity means entity not found: don't retry
				if ( $status && $status =~ /^4/ && $status != 408 && $status != 429 ) {
					if ( $status == 404 ) {
						$log->debug("Album Mix: $method returned 404");
					} else {
						$log->warn("Album Mix: $method failed ($error)");
					}
					return $done->(undef, 0, $status);
				}

				$retry->("network/server error: $error", $status);
			},
			{ timeout => HTTP_TIMEOUT },
		)->get($p->{url}, %headers);
		1;
	};

	return $retry->("request failed: $@") unless $ok || $released;
	return if $released;

	$watchdog = Slim::Utils::Timers::setTimer(undef, time() + HTTP_TIMEOUT + 10, sub {
		return if $released || $thisGen != $gen;
		$log->warn("Album Mix: $method gave no answer at all");
		$retry->('no answer');
	});
}

sub reset {
	%pending   = ();
	@lbQueue   = ();
	@mbQueue   = ();
	$lbRunning = 0;
	$mbRunning = 0;
	if ( $mbNextTimer ) {
		eval { Slim::Utils::Timers::killSpecific($mbNextTimer) };
		undef $mbNextTimer;
	}
	$gen++;
}

# ============================================================
# Persistent disk cache (albummix-listenbrainz.json)
# ============================================================

sub _trimCache {
	return unless keys %cache > CACHE_MAX;
	my @oldest = sort { $cache{$a}->{time} <=> $cache{$b}->{time} } keys %cache;
	delete @cache{ @oldest[ 0 .. int(CACHE_MAX / 10) ] };
}

sub _cacheFile {
	my $dir = eval { preferences('server')->get('cachedir') };
	unless ( $dir && -d $dir ) {
		$log->info("Album Mix: No cache folder, ListenBrainz answers are not kept across restarts")
			unless $noCacheLogged++;
		return;
	}
	return File::Spec->catfile($dir, 'albummix-listenbrainz.json');
}

sub cacheDirty { return $cacheDirty }

sub _cacheChanged {
	return if $cacheDirty++;
	Slim::Utils::Timers::setTimer(undef, time() + SAVE_DELAY_SECS, sub { saveCache() if $cacheDirty });
}

sub saveCache {
	$cacheDirty = 0;

	my $file = _cacheFile() || return;
	my $now  = time();

	my %answers = map { $_ => $cache{$_} } grep {
		my ($method) = /^([^?]+)\?/;
		$method && $now - $cache{$_}->{time} < ($CACHE_TTL{$method} || 0);
	} keys %cache;

	my $ok = eval {
		my $json = JSON::XS->new->utf8->canonical->encode({ version => 1, answers => \%answers });
		open(my $fh, '>:raw', "$file.tmp") or die "$!\n";
		print $fh $json or die "$!\n";
		close($fh) or die "$!\n";
		rename("$file.tmp", $file) or die "$!\n";
		1;
	};

	if ( $ok ) {
		$saveFailures = 0;
		$log->debug("Album Mix: Saved " . scalar(keys %answers) . " ListenBrainz answers to $file");
	} else {
		$log->warn("Album Mix: Could not save ListenBrainz answers to $file: $@") unless $saveFailures;
		unlink "$file.tmp";

		if ( ++$saveFailures < 3 ) {
			_cacheChanged();
		} else {
			$cacheDirty = 1;
		}
	}
}

sub loadCache {
	my $file = _cacheFile() || return;
	return unless -r $file;

	my $data = eval {
		open(my $fh, '<:raw', $file) or die "$!\n";
		local $/;
		my $json = <$fh>;
		close $fh;
		JSON::XS->new->utf8->decode($json);
	};

	unless ( ref $data eq 'HASH' && ($data->{version} || 0) == 1 && ref $data->{answers} eq 'HASH' ) {
		$log->warn("Album Mix: Ignoring saved ListenBrainz answers in $file" . ($@ ? ": $@" : ''));
		return;
	}

	my $now = time();
	my $n   = 0;
	while ( my ( $key, $entry ) = each %{ $data->{answers} } ) {
		my ($method) = $key =~ /^([^?]+)\?/;
		next unless $method && $CACHE_TTL{$method};
		next unless ref $entry eq 'HASH' && $entry->{time} && (ref $entry->{result} eq 'HASH' || ref $entry->{result} eq 'ARRAY');
		next if $now - $entry->{time} >= $CACHE_TTL{$method} || $entry->{time} > $now + 60;

		$cache{$key} = { time => $entry->{time}, result => $entry->{result} };
		$n++;
	}

	_trimCache();
	$log->info("Album Mix: Loaded $n saved ListenBrainz answers");
}

1;
